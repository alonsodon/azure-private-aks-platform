data "azurerm_resource_group" "this" {
  name = var.resource_group_name
}

data "azurerm_client_config" "current" {}

locals {
  name_prefix = "${var.project}-${var.environment}"

  tags = {
    project     = var.project
    environment = var.environment
    managed_by  = "opentofu"
    stack       = "infra"
  }

  private_dns_zones = {
    key_vault = "privatelink.vaultcore.azure.net"
    blob      = "privatelink.blob.core.windows.net"
  }
}

module "network" {
  source = "../modules/network"

  name_prefix         = local.name_prefix
  resource_group_name = data.azurerm_resource_group.this.name
  location            = var.location
  address_space       = var.address_space
  aks_subnet_prefix   = var.aks_subnet_prefix
  pe_subnet_prefix    = var.pe_subnet_prefix
  private_dns_zones   = local.private_dns_zones
  tags                = local.tags
}

module "key_vault" {
  source = "../modules/key-vault"

  name                       = "kv-${local.name_prefix}"
  resource_group_name        = data.azurerm_resource_group.this.name
  location                   = var.location
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  allowed_ip_cidrs           = concat(var.allowed_ip_cidrs, var.runner_ip_cidrs) # deployer + current runner
  pe_subnet_id               = module.network.pe_subnet_id
  private_dns_zone_id        = module.network.private_dns_zone_ids["key_vault"]
  soft_delete_retention_days = var.kv_soft_delete_retention_days
  purge_protection_enabled   = var.kv_purge_protection_enabled
  tags                       = local.tags
}

module "storage" {
  source = "../modules/storage"

  name                          = "st${var.project}${var.environment}"
  resource_group_name           = data.azurerm_resource_group.this.name
  location                      = var.location
  public_network_access_enabled = var.storage_public_network_access_enabled
  allowed_ip_cidrs              = var.allowed_ip_cidrs
  pe_subnet_id                  = module.network.pe_subnet_id
  private_dns_zone_id           = module.network.private_dns_zone_ids["blob"]
  tags                          = local.tags
}

module "aks" {
  source = "../modules/aks"

  name_prefix          = local.name_prefix
  resource_group_name  = data.azurerm_resource_group.this.name
  location             = var.location
  tenant_id            = data.azurerm_client_config.current.tenant_id
  subnet_id            = module.network.aks_subnet_id
  node_vm_size         = var.aks_node_vm_size
  node_count           = var.aks_node_count
  os_disk_size_gb      = var.aks_os_disk_size_gb
  pod_cidr             = var.aks_pod_cidr
  service_cidr         = var.aks_service_cidr
  dns_service_ip       = var.aks_dns_service_ip
  authorized_ip_ranges = var.allowed_ip_cidrs
  tags                 = local.tags
}

# Identity of the demo pod (and, in variant A, of the secrets operator)
module "demo_identity" {
  source = "../modules/workload-identity"

  name                 = "${local.name_prefix}-demo"
  resource_group_name  = data.azurerm_resource_group.this.name
  location             = var.location
  oidc_issuer_url      = module.aks.oidc_issuer_url
  namespace            = "demo"
  service_account_name = "kv-reader"
  tags                 = local.tags

  role_assignments = {
    kv_secrets = { scope = module.key_vault.id, role = "Key Vault Secrets User" }
    app_blob   = { scope = module.storage.id, role = "Storage Blob Data Contributor" }
  }
}

# External Secrets Operator: second caller of the same module (reuse, no new module code)
module "eso_identity" {
  source = "../modules/workload-identity"

  name                 = "${local.name_prefix}-eso"
  resource_group_name  = data.azurerm_resource_group.this.name
  location             = var.location
  oidc_issuer_url      = module.aks.oidc_issuer_url
  namespace            = "external-secrets" # namespace the ESO Helm chart will run in
  service_account_name = "external-secrets" # ServiceAccount the chart creates by default
  tags                 = local.tags

  role_assignments = {
    kv_secrets = { scope = module.key_vault.id, role = "Key Vault Secrets User" } # read-only on secret values
  }
}