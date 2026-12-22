# ------------------------------------------------------------------------------
# Dev Environment — Ephemeral validation VM (CI-driven; do not apply locally)
# ------------------------------------------------------------------------------
# What this stack owns (in lib-main-dev-rg):
#   - A single Drupal VM, replaced on every lib-main dev-branch merge
#
# Backing services come from environments/devtest/:
#   - PostgreSQL:     var.devtest_db_host -> drupal-devtest-psql.postgres.database.azure.com
#   - Blob storage:   var.devtest_storage_account -> drupaldevtest05q0a0t6
#   - Storage key + hash salt: read from the shared Key Vault (lib-main-kv-*)
#
# Lifecycle (fully automated by GitHub Actions — do not run terraform locally):
#   1. Push to lib-main `dev` branch triggers repository_dispatch (drupal-dev-merge)
#   2. build-on-dispatch.yml: Packer builds new image, prod DB synced into
#      devtest PostgreSQL, blob assets synced into devtest storage, then THIS
#      stack is `terraform apply`-ed to deploy the VM with the new image.
#   3. Developer validates the dev VM, then merges dev -> main.
#   4. deploy-on-main-merge.yml: production deploys, then THIS stack is
#      `terraform destroy`-ed.
#
# State key: dev/terraform.tfstate
# ------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.57"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }

  # Backend configuration for Terraform state
  # Uses partial configuration - remaining values passed via -backend-config
  # State key: dev/terraform.tfstate (shared across dev deploys)
  backend "azurerm" {}
}

provider "azurerm" {
  features {}
}

# Random hash salt for Drupal security
resource "random_password" "drupal_hash_salt" {
  length  = 64
  special = true
}

# Shared Key Vault provisioned by environments/secrets/.
data "terraform_remote_state" "secrets" {
  backend = "azurerm"
  config = {
    resource_group_name  = "lib-main-tfstate-rg"
    storage_account_name = "libmaintfstate5a6e642c"
    container_name       = "tfstate"
    key                  = "secrets/terraform.tfstate"
  }
}

# Allow the dev VM managed identity to read secrets from the shared vault at boot.
# The dev VM connects to the devtest PostgreSQL server, so it reads
# devtest-db-admin-password.
resource "azurerm_role_assignment" "dev_vm_kv_secrets_user" {
  scope                = data.terraform_remote_state.secrets.outputs.key_vault_id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = module.dev_vm.vm_identity_principal_id
}

# Persist the dev VM's hash salt to KV so it survives state churn.
resource "azurerm_key_vault_secret" "drupal_hash_salt" {
  name         = "dev-drupal-hash-salt"
  value        = random_password.drupal_hash_salt.result
  key_vault_id = data.terraform_remote_state.secrets.outputs.key_vault_id
  content_type = "text/plain"
}

# Read the devtest storage account key from KV. Provisioned by environments/devtest/.
data "azurerm_key_vault_secret" "devtest_storage_key" {
  name         = "devtest-storage-account-key"
  key_vault_id = data.terraform_remote_state.secrets.outputs.key_vault_id
}

# Data source: Get image version from Azure Compute Gallery
data "azurerm_shared_image_version" "drupal" {
  name                = var.image_version
  image_name          = var.image_name
  gallery_name        = var.gallery_name
  resource_group_name = var.gallery_resource_group_name
}

# SAS token for Apache reverse proxy to serve blob storage files (read-only, 2-year expiry).
# Scoped to the media container, not the whole account.
data "azurerm_storage_account_blob_container_sas" "media_read" {
  connection_string = "DefaultEndpointsProtocol=https;AccountName=${var.devtest_storage_account};AccountKey=${data.azurerm_key_vault_secret.devtest_storage_key.value};EndpointSuffix=core.windows.net"
  container_name    = "drupal-media"
  https_only        = true
  start             = "2026-01-01T00:00:00Z"
  expiry            = "2028-01-01T00:00:00Z"

  permissions {
    read   = true
    add    = false
    create = false
    write  = false
    delete = false
    list   = false
  }
}

# Resource group for dev resources.
#
# READ, not created. bootstrap/azure-setup.sh creates and owns every lib-main
# resource group, because the GitHub Actions service principal holds Contributor
# on those named groups only - not on the subscription - so it cannot create a
# group, and must never delete one: deleting a group also deletes the SP's role
# assignment scoped to it, which the SP cannot regrant itself.
#
# This matters most here. cleanup-dev in deploy-on-main-merge.yml runs an
# UNTARGETED `terraform destroy` on this stack after every promotion to main.
# While Terraform owned the group, that destroy deleted it - harmless while the
# SP had subscription-wide Contributor, fatal without it: the next dev deploy
# could neither find nor recreate the group. Destroy still tears down everything
# inside the group, which is where the cost is; only the empty shell survives.
#
# The per-PR name (lib-main-dev-pr-N-rg) is gone with it. No workflow sets
# TF_VAR_pr_number, and bootstrap does not create per-PR groups.
data "azurerm_resource_group" "dev" {
  name = "lib-main-dev-rg"
}

# Dev VM (validation stage)
module "dev_vm" {
  source = "../../modules/drupal-dev-vm"

  environment          = "dev"
  pr_number            = var.pr_number
  resource_group_name  = data.azurerm_resource_group.dev.name
  location             = var.location
  subnet_id            = var.subnet_id
  source_image_id      = data.azurerm_shared_image_version.drupal.id
  vm_size              = var.vm_size
  admin_username       = var.admin_username
  admin_ssh_public_key = var.admin_ssh_public_key
  assign_public_ip     = var.assign_public_ip

  # Pass database connection info via cloud-init (uses permanent devtest PostgreSQL)
  custom_data = templatefile("${path.module}/cloud-init.tftpl", {
    db_host                 = var.devtest_db_host
    db_name                 = var.db_name
    db_user                 = var.db_admin_username
    kv_name                 = data.terraform_remote_state.secrets.outputs.key_vault_name
    env_name                = "devtest"
    hash_salt_secret_name   = azurerm_key_vault_secret.drupal_hash_salt.name
    storage_account         = var.devtest_storage_account
    storage_key_secret_name = data.azurerm_key_vault_secret.devtest_storage_key.name
    # Escape % so mod_rewrite doesn't interpret %2B / %2F / %3D as backreferences (%N).
    # The escaped \% becomes a literal % in the substitution; combined with [NE] flag
    # in the RewriteRule and proxy-nocanon env, the SAS reaches Azure verbatim.
    storage_sas_token = replace(data.azurerm_storage_account_blob_container_sas.media_read.sas, "%", "\\%")
    # Solr search backend (dev collection + scoped credential)
    solr_host                 = var.solr_host
    solr_port                 = var.solr_port
    solr_path                 = var.solr_path
    solr_core                 = var.solr_core
    solr_username             = var.solr_username
    solr_password_secret_name = var.solr_password_secret_name
    drupal_search_server_id   = var.drupal_search_server_id
  })

  tags = {
    Environment  = "dev"
    PRNumber     = var.pr_number != null ? var.pr_number : "none"
    Project      = "lib-main"
    Stage        = "dev-validation"
    ImageVersion = var.image_version
    CostCenter   = "10-1100001-102500-240-0000"
  }
}
