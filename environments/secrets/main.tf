# ------------------------------------------------------------------------------
# Secrets Environment
# ------------------------------------------------------------------------------
# Provisions a single shared Azure Key Vault used by production + devtest.
# Lives in its own resource group (lib-main-secrets-rg) so its lifecycle is
# decoupled from any application environment.
#
# Application envs consume the vault via `data "azurerm_key_vault"` and grant
# their own VMSS managed identities Key Vault Secrets User at vault scope.
#
# Deployment:
#   terraform init -backend-config="resource_group_name=lib-main-tfstate-rg" \
#     -backend-config="storage_account_name=libmaintfstate5a6e642c" \
#     -backend-config="container_name=tfstate" \
#     -backend-config="key=secrets/terraform.tfstate"
#   terraform apply
#
# State key: secrets/terraform.tfstate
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

  backend "azurerm" {}
}

provider "azurerm" {
  features {
    key_vault {
      purge_soft_deleted_secrets_on_destroy = true
      recover_soft_deleted_secrets          = true
    }
  }
  subscription_id = var.subscription_id
}

locals {
  environment = "secrets"
  common_tags = {
    Environment = local.environment
    ManagedBy   = "terraform"
    Project     = "lib-main"
    CostCenter  = "10-1100001-102500-240-0000"
  }
}

data "azurerm_client_config" "current" {}

# Resource group for the shared Key Vault.
#
# READ, not created. bootstrap/azure-setup.sh creates and owns every lib-main
# resource group, because the GitHub Actions service principal holds Contributor
# on those named groups only - not on the subscription - so it cannot create a
# group, and must never delete one: deleting a group also deletes the SP's role
# assignment scoped to it, which the SP cannot regrant itself.
data "azurerm_resource_group" "secrets" {
  name = "lib-main-secrets-rg"
}

# Random suffix keeps the vault name globally unique without depending on a hand-picked value.
resource "random_id" "kv_suffix" {
  byte_length = 4
}

resource "azurerm_key_vault" "shared" {
  name                = "lib-main-kv-${random_id.kv_suffix.hex}"
  location            = data.azurerm_resource_group.secrets.location
  resource_group_name = data.azurerm_resource_group.secrets.name
  tenant_id           = data.azurerm_client_config.current.tenant_id
  sku_name            = "standard"

  rbac_authorization_enabled = true
  purge_protection_enabled   = true
  soft_delete_retention_days = 90

  # Network ACLs intentionally permissive: RBAC is the primary authn boundary.
  # GitHub-hosted runner egress IPs change frequently, and locking ip_rules to
  # them creates ongoing maintenance. Tightening is tracked as a follow-up TODO
  # (subnet allowlist via Microsoft.KeyVault service endpoint on the web subnet).
  network_acls {
    bypass         = "AzureServices"
    default_action = "Allow"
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

# GitHub Actions service principal: needs to set + read secrets during apply
# and read for pg_dump/pg_restore. Object ID (not app/client ID) required.
resource "azurerm_role_assignment" "gh_actions_secrets_officer" {
  scope                = azurerm_key_vault.shared.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = var.gh_actions_sp_object_id
}

# Operators: full read/write on secrets for manual rotation and troubleshooting.
resource "azurerm_role_assignment" "operator_secrets_officer" {
  for_each             = toset(var.operator_object_ids)
  scope                = azurerm_key_vault.shared.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = each.value
}

# asimov AKS External Secrets Operator: reads lib-main's two Solr connector
# passwords (production-solr-drupal-mainsite-prod-password, written by
# environments/production; dev-solr-drupal-mainsite-password, written by
# environments/devtest) and mirrors them into the cluster, where a CronJob
# creates the matching Solr logins. Vault scope, like the VMSS and dev VM grants.
#
# Lives in this manually applied stack on purpose: environments/production is
# applied by CI on every main merge, and a required variable there that no
# workflow passed broke the deploy (PR #15, reverted as PR #16).
resource "azurerm_role_assignment" "asimov_eso_secrets_user" {
  count                = var.asimov_eso_principal_id == null ? 0 : 1
  scope                = azurerm_key_vault.shared.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = var.asimov_eso_principal_id
  principal_type       = "ServicePrincipal"
}
