# ------------------------------------------------------------------------------
# Production Environment
# ------------------------------------------------------------------------------
# Deploys the complete lib-main Drupal application stack:
#   - Resource Group: lib-main-production-rg
#   - Networking: VNet, subnets, NSG with load balancer rules
#   - Load Balancer: Public Standard LB with health probes
#   - PostgreSQL: Flexible Server with 14-day backup retention
#   - Blob Storage: Media files accessed via az_blob_fs (Azure Blob File System)
#   - VMSS: Single instance with rolling updates
#
# Deployment:
#   terraform init -backend-config="resource_group_name=lib-main-tfstate-rg" \
#     -backend-config="storage_account_name=<tfstate-storage-account>" \
#     -backend-config="container_name=tfstate" \
#     -backend-config="key=production/terraform.tfstate"
#   terraform apply -var="image_version=1.0.0"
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
    azapi = {
      source  = "Azure/azapi"
      version = "~> 2.0"
    }
  }

  # Remote backend for CI/CD - values provided via -backend-config
  # For local development, run: terraform init -backend=false
  # For CI/CD, run: terraform init -backend-config="resource_group_name=..." -backend-config="storage_account_name=..." ...
  backend "azurerm" {}
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

locals {
  environment = "production"
  common_tags = {
    Environment = local.environment
    ManagedBy   = "terraform"
    Application = "drupal"
    Project     = "lib-main"
    CostCenter  = "10-1100001-102500-240-0000"
  }
}

# Generate random hash salt for Drupal security
resource "random_password" "drupal_hash_salt" {
  length  = 64
  special = false
}

# Generate random Drupal admin password if not provided
# Use only shell-safe special characters to avoid escaping issues in cloud-init
resource "random_password" "drupal_admin" {
  length           = 24
  special          = true
  override_special = "!@#%^&*-_=+?"
}

# Resource group for all production resources.
#
# READ, not created. bootstrap/azure-setup.sh creates and owns every lib-main
# resource group, because the GitHub Actions service principal holds Contributor
# on those named groups only - not on the subscription - so it cannot create a
# group, and must never delete one: deleting a group also deletes the SP's role
# assignment scoped to it, which the SP cannot regrant itself.
data "azurerm_resource_group" "production" {
  name = "lib-main-production-rg"
}

# Shared Key Vault provisioned by environments/secrets/.
# Read its outputs so consumers don't need to know the name's random suffix.
data "terraform_remote_state" "secrets" {
  backend = "azurerm"
  config = {
    resource_group_name  = "lib-main-tfstate-rg"
    storage_account_name = "libmaintfstate5a6e642c"
    container_name       = "tfstate"
    key                  = "secrets/terraform.tfstate"
  }
}

data "azurerm_key_vault_secret" "db_admin_password" {
  name         = "production-db-admin-password"
  key_vault_id = data.terraform_remote_state.secrets.outputs.key_vault_id
}

# Allow the VMSS managed identity to read secrets from the shared vault at boot.
resource "azurerm_role_assignment" "vmss_kv_secrets_user" {
  scope                = data.terraform_remote_state.secrets.outputs.key_vault_id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = module.vmss.vmss_identity_principal_id
}

# Persist the hash salt and Drupal admin password to Key Vault so they can be
# retrieved without TF state access (e.g., for admin login or to rebuild a VM).
# Values are mirrored from the existing random_password resources; no rotation.
resource "azurerm_key_vault_secret" "drupal_hash_salt" {
  name         = "production-drupal-hash-salt"
  value        = random_password.drupal_hash_salt.result
  key_vault_id = data.terraform_remote_state.secrets.outputs.key_vault_id
  content_type = "text/plain"
}

resource "azurerm_key_vault_secret" "drupal_admin_password" {
  name         = "production-drupal-admin-password"
  value        = var.drupal_admin_password != null ? var.drupal_admin_password : random_password.drupal_admin.result
  key_vault_id = data.terraform_remote_state.secrets.outputs.key_vault_id
  content_type = "text/plain"
}

# Mirror the storage account access key into KV so cloud-init can fetch it via
# managed identity instead of receiving it through templatefile() substitution.
# Long-term goal is to eliminate this entirely by switching az_blob_fs to MI auth.
resource "azurerm_key_vault_secret" "storage_account_key" {
  name         = "production-storage-account-key"
  value        = module.blob_storage.primary_access_key
  key_vault_id = data.terraform_remote_state.secrets.outputs.key_vault_id
  content_type = "text/plain"
}

# lib-main's production Solr login. Terraform is the only writer. asimov's
# External Secrets Operator mirrors this secret into the cluster, where the
# solr-drupal-users CronJob creates the login drupal-mainsite-prod with access
# to the mainsite_prod collection only. The VMSS reads it at boot. The ESO's
# read access to the vault is granted in environments/secrets.
# Restricted special set, same as random_password.drupal_admin above.
resource "random_password" "solr_drupal_mainsite_prod" {
  length           = 32
  special          = true
  override_special = "!@#%^&*-_=+?"
}

resource "azurerm_key_vault_secret" "solr_drupal_mainsite_prod_password" {
  name         = "production-solr-drupal-mainsite-prod-password"
  value        = random_password.solr_drupal_mainsite_prod.result
  key_vault_id = data.terraform_remote_state.secrets.outputs.key_vault_id
  content_type = "text/plain"
}

# Data source: Get image version from Azure Compute Gallery
data "azurerm_shared_image_version" "drupal" {
  count               = var.use_gallery_image ? 1 : 0
  name                = var.image_version
  image_name          = var.image_name
  gallery_name        = var.gallery_name
  resource_group_name = var.gallery_resource_group_name
}

# Networking: VNet, subnets, NSG with Load Balancer rules
module "networking" {
  source = "../../modules/networking"

  environment                             = local.environment
  resource_group_name                     = data.azurerm_resource_group.production.name
  location                                = var.location
  vnet_address_space                      = var.vnet_address_space
  web_subnet_address_prefix               = var.web_subnet_prefix
  private_endpoints_subnet_address_prefix = var.private_endpoints_prefix
  enable_load_balancer_rules              = true
  enable_front_door_rules                 = false
  allowed_ssh_cidr_blocks                 = var.allowed_ssh_cidr_blocks

  tags = local.common_tags
}

# Peer the Drupal VNet with the asimov AKS VNet so the VMSS and the dev VM can
# reach Solr's internal Azure LB on a private IP. Same subscription, no aliased
# provider. The aks-to-lib-main half lives in the AKS-managed resource group;
# the CI service principal has Network Contributor on that one VNet
# (bootstrap/azure-setup.sh), which covers the peering and the data source.
data "azurerm_virtual_network" "asimov" {
  name                = var.asimov_vnet_name
  resource_group_name = var.asimov_vnet_resource_group
}

resource "azurerm_virtual_network_peering" "drupal_to_aks" {
  name                         = "lib-main-to-aks"
  resource_group_name          = data.azurerm_resource_group.production.name
  virtual_network_name         = module.networking.vnet_name
  remote_virtual_network_id    = data.azurerm_virtual_network.asimov.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = false
  allow_gateway_transit        = false
  use_remote_gateways          = false
}

resource "azurerm_virtual_network_peering" "aks_to_drupal" {
  name                         = "aks-to-lib-main"
  resource_group_name          = var.asimov_vnet_resource_group
  virtual_network_name         = var.asimov_vnet_name
  remote_virtual_network_id    = module.networking.vnet_id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = false
  allow_gateway_transit        = false
  use_remote_gateways          = false
}

# Private DNS for the internal Solr endpoint. Linked only to the Drupal VNet
# so resolution is scoped to the consumer side; asimov pods continue to use
# their cluster-local Service DNS.
resource "azurerm_private_dns_zone" "search_internal" {
  name                = "search.utklib.internal"
  resource_group_name = data.azurerm_resource_group.production.name
  tags                = local.common_tags

  lifecycle {
    ignore_changes = [
      # OIT governance owns these tags: a CostCenter policy (modify) and Event
      # Grid auto-tagging on every create/update. Ours still apply on create.
      tags["CostCenter"],
      tags["CreatorUPN"], tags["CreatorName"], tags["CreatorObjectID"], tags["CreationTimeStamp"],
      tags["LastModifierUPN"], tags["LastModifierName"], tags["LastModifierObjectID"], tags["LastModifiedTimeStamp"],
    ]
  }
}

resource "azurerm_private_dns_zone_virtual_network_link" "drupal" {
  name                  = "drupal-vnet-link"
  resource_group_name   = data.azurerm_resource_group.production.name
  private_dns_zone_name = azurerm_private_dns_zone.search_internal.name
  virtual_network_id    = module.networking.vnet_id
  registration_enabled  = false
  tags                  = local.common_tags

  lifecycle {
    ignore_changes = [
      # OIT governance owns these tags: a CostCenter policy (modify) and Event
      # Grid auto-tagging on every create/update. Ours still apply on create.
      tags["CostCenter"],
      tags["CreatorUPN"], tags["CreatorName"], tags["CreatorObjectID"], tags["CreationTimeStamp"],
      tags["LastModifierUPN"], tags["LastModifierName"], tags["LastModifierObjectID"], tags["LastModifiedTimeStamp"],
    ]
  }
}

resource "azurerm_private_dns_a_record" "solr" {
  name                = "solr"
  zone_name           = azurerm_private_dns_zone.search_internal.name
  resource_group_name = data.azurerm_resource_group.production.name
  ttl                 = 300
  records             = [var.solr_internal_lb_ip]
}

# Load Balancer: Public Standard LB
module "load_balancer" {
  source = "../../modules/load-balancer"

  environment          = local.environment
  resource_group_name  = data.azurerm_resource_group.production.name
  location             = var.location
  dns_label            = var.public_ip_id == null ? var.lb_dns_label : null
  public_ip_id         = var.public_ip_id
  health_probe_path    = var.health_probe_path
  enable_https         = var.enable_https
  enable_outbound_rule = true

  tags = local.common_tags
}

# PostgreSQL: Flexible Server
module "postgresql" {
  source = "../../modules/postgresql"

  environment                  = local.environment
  resource_group_name          = data.azurerm_resource_group.production.name
  location                     = var.location
  sku_name                     = var.postgresql_sku
  storage_mb                   = var.postgresql_storage_mb
  administrator_login          = var.db_admin_username
  administrator_password       = data.azurerm_key_vault_secret.db_admin_password.value
  database_name                = var.db_name
  postgresql_version           = var.postgresql_version
  backup_retention_days        = 14
  geo_redundant_backup_enabled = false
  allow_azure_services         = true

  # Public access - add your IP for management
  allowed_ip_addresses = var.db_allowed_ips

  tags = local.common_tags
}

# Blob Storage: Drupal media files
module "blob_storage" {
  source = "../../modules/blob-storage"

  environment                = local.environment
  resource_group_name        = data.azurerm_resource_group.production.name
  location                   = var.location
  container_name             = "drupal-media"
  replication_type           = "LRS"
  soft_delete_retention_days = 7
  enable_versioning          = false

  # Two-pass deployment: set false initially, true after VMSS exists
  enable_vmss_blob_access = var.enable_vmss_blob_access
  vmss_principal_id       = var.enable_vmss_blob_access ? module.vmss.vmss_identity_principal_id : null

  tags = local.common_tags
}

# SAS token for Apache reverse proxy to serve blob storage files (read-only, 2-year expiry).
# Scoped to the media container. The account holds tls-certs too, private key
# included, and an account SAS would read it.
data "azurerm_storage_account_blob_container_sas" "media_read" {
  connection_string = module.blob_storage.primary_connection_string
  container_name    = module.blob_storage.container_name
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

# TLS certificate storage container (certs persist across VMSS instance replacements)
resource "azurerm_storage_container" "tls_certs" {
  name                  = "tls-certs"
  storage_account_id    = module.blob_storage.storage_account_id
  container_access_type = "private"
}

# Azure Files share backing Drupal's private:// filesystem (editor-only webform/media uploads).
# Mounted over /var/www/drupal/private on each VMSS instance at boot (see cloud-init
# /opt/mount-private-files.sh). Replaces the ephemeral per-instance local dir with durable,
# shared storage so private uploads survive VMSS reimages/rolling deploys and stay consistent
# across the surge instances during a zero-downtime deploy. Served only through Drupal's
# access-controlled /system/files/ route — never via the public /drupal-media/ SAS proxy.
#
# Deliberately on its own storage account rather than module.blob_storage: SMB requires
# shared-key auth, so a share on the media account would pin shared-key access there
# (blocking its planned move to MI-only auth), and the media account's key/SAS exist to
# serve public content — a dedicated account keeps one consumer per credential, lets the
# two keys rotate independently, and lets backup/retention policy differ.
resource "random_string" "private_files_suffix" {
  length  = 8
  special = false
  upper   = false
}

resource "azurerm_storage_account" "private_files" {
  name                = "drupalprivate${random_string.private_files_suffix.result}"
  resource_group_name = data.azurerm_resource_group.production.name
  location            = var.location

  account_tier             = "Standard"
  account_replication_type = "LRS"
  account_kind             = "StorageV2"

  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
  # CIFS/SMB authenticates with the account key; MI/OAuth is not an option for kernel mounts.
  shared_access_key_enabled = true

  # Share-level soft delete (accidental share deletion; file-level restore via snapshots)
  share_properties {
    retention_policy {
      days = 7
    }
  }

  tags = local.common_tags

  lifecycle {
    ignore_changes = [
      # OIT governance owns these tags: a CostCenter policy (modify) and Event
      # Grid auto-tagging on every create/update. Ours still apply on create.
      tags["CostCenter"],
      tags["CreatorUPN"], tags["CreatorName"], tags["CreatorObjectID"], tags["CreationTimeStamp"],
      tags["LastModifierUPN"], tags["LastModifierName"], tags["LastModifierObjectID"], tags["LastModifiedTimeStamp"],
    ]
  }
}

resource "azurerm_storage_share" "drupal_private" {
  name               = "drupal-private"
  storage_account_id = azurerm_storage_account.private_files.id
  quota              = 100
  access_tier        = "TransactionOptimized"
}

# Defender for Storage override (same pattern as modules/blob-storage): the
# subscription-level plan bills per account, but its malware scanning only hooks
# blob uploads — this account's sole data path is the SMB share, which Defender
# cannot scan. The blob-based media account stays enrolled.
resource "azapi_resource" "private_files_defender_off" {
  type      = "Microsoft.Security/DefenderForStorageSettings@2022-12-01-preview"
  name      = "current"
  parent_id = azurerm_storage_account.private_files.id

  body = {
    properties = {
      isEnabled                         = false
      overrideSubscriptionLevelSettings = true
      malwareScanning = {
        onUpload = {
          isEnabled     = false
          capGBPerMonth = -1
        }
      }
      sensitiveDataDiscovery = {
        isEnabled = false
      }
    }
  }
}

# Mirror the private-files account key into KV so cloud-init can fetch it via
# managed identity at boot (same pattern as production-storage-account-key).
resource "azurerm_key_vault_secret" "private_files_storage_key" {
  name         = "production-private-files-storage-key"
  value        = azurerm_storage_account.private_files.primary_access_key
  key_vault_id = data.terraform_remote_state.secrets.outputs.key_vault_id
  content_type = "text/plain"
}

# VMSS: Single instance with rolling updates
module "vmss" {
  source = "../../modules/drupal-vmss"

  environment         = local.environment
  resource_group_name = data.azurerm_resource_group.production.name
  location            = var.location
  subnet_id           = module.networking.web_subnet_id

  # Image source: gallery or marketplace fallback
  source_image_id = var.use_gallery_image ? data.azurerm_shared_image_version.drupal[0].id : null

  vm_size        = var.vm_size
  instance_count = 1
  min_instances  = 1
  max_instances  = 2

  admin_username       = var.admin_username
  admin_ssh_public_key = var.admin_ssh_public_key
  os_disk_size_gb      = var.os_disk_size_gb

  health_probe_path = var.health_probe_path
  health_probe_port = 80

  enable_autoscaling = false

  # Connect to Load Balancer
  load_balancer_backend_pool_id = module.load_balancer.backend_pool_id

  # Cloud-init with database, storage, and Drupal configuration
  custom_data = templatefile("${path.module}/cloud-init.tftpl", {
    db_host                 = module.postgresql.fqdn
    db_name                 = module.postgresql.database_name
    db_user                 = var.db_admin_username
    kv_name                 = data.terraform_remote_state.secrets.outputs.key_vault_name
    env_name                = local.environment
    hash_salt_secret_name   = azurerm_key_vault_secret.drupal_hash_salt.name
    storage_account         = module.blob_storage.storage_account_name
    storage_container       = module.blob_storage.container_name
    storage_endpoint        = module.blob_storage.primary_blob_endpoint
    storage_key_secret_name = azurerm_key_vault_secret.storage_account_key.name
    # Azure Files share mounted over /var/www/drupal/private (durable private:// backing)
    private_files_account         = azurerm_storage_account.private_files.name
    private_files_share           = azurerm_storage_share.drupal_private.name
    private_files_key_secret_name = azurerm_key_vault_secret.private_files_storage_key.name
    # Escape % so mod_rewrite doesn't interpret %2B / %2F / %3D as backreferences (%N).
    # The escaped \% becomes a literal % in the substitution; combined with [NE] flag
    # in the RewriteRule and proxy-nocanon env, the SAS reaches Azure verbatim.
    storage_sas_token                 = replace(data.azurerm_storage_account_blob_container_sas.media_read.sas, "%", "\\%")
    lb_fqdn                           = module.load_balancer.public_ip_fqdn
    drupal_admin_password_secret_name = azurerm_key_vault_secret.drupal_admin_password.name
    drupal_site_uuid                  = var.drupal_site_uuid
    domain_name                       = var.domain_name
    enable_https                      = var.enable_https
    postmark_token_secret_name        = var.postmark_token_secret_name
    postmark_sender_signature         = var.postmark_sender_signature
    # Solr search backend
    solr_host                 = var.solr_host
    solr_port                 = var.solr_port
    solr_path                 = var.solr_path
    solr_core                 = var.solr_core
    solr_username             = var.solr_username
    solr_password_secret_name = azurerm_key_vault_secret.solr_drupal_mainsite_prod_password.name
    drupal_search_server_id   = var.drupal_search_server_id
  })

  tags = merge(local.common_tags, {
    ImageVersion = var.use_gallery_image ? var.image_version : "marketplace"
  })
}
