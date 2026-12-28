resource "random_string" "suffix" {
  length  = 6
  special = false
  upper   = false
}

locals {
  tags = {
    Project     = "MedCloud"
    Environment = "primary"
    ManagedBy   = "OpenTofu"
  }
}

resource "azurerm_resource_group" "primary" {
  name     = "rg-${var.project_name}-azure-primary"
  location = var.location
  tags     = local.tags
}

resource "azurerm_virtual_network" "vnet" {
  name                = "vnet-${var.project_name}-primary"
  location            = azurerm_resource_group.primary.location
  resource_group_name = azurerm_resource_group.primary.name
  address_space       = ["10.10.0.0/16"]
  tags                = local.tags
}

resource "azurerm_subnet" "aks" {
  name                 = "snet-aks"
  resource_group_name  = azurerm_resource_group.primary.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.10.1.0/24"]
}

# Managed Kubernetes (Primary Active Cluster)
resource "azurerm_kubernetes_cluster" "aks" {
  name                = "aks-${var.project_name}-primary"
  location            = azurerm_resource_group.primary.location
  resource_group_name = azurerm_resource_group.primary.name
  dns_prefix          = "${var.project_name}-aks"
  kubernetes_version  = var.aks_kubernetes_version
  sku_tier            = "Free"
  tags                = local.tags

  depends_on = [
    azurerm_postgresql_flexible_server.postgres
  ]

  default_node_pool {
    name                 = "system"
    node_count           = var.aks_node_count
    vm_size              = var.aks_vm_size
    orchestrator_version = var.aks_kubernetes_version
    vnet_subnet_id       = azurerm_subnet.aks.id

    upgrade_settings {
      max_surge                     = "10%"
      drain_timeout_in_minutes      = 0
      node_soak_duration_in_minutes = 0
    }
  }

  identity {
    type = "SystemAssigned"
  }

  network_profile {
    network_plugin    = "azure"
    network_policy    = "azure"
    load_balancer_sku = "standard"
  }
}

# Managed PostgreSQL Flexible Server (Primary Publisher)
resource "azurerm_postgresql_flexible_server" "postgres" {
  name                          = "psql-${var.project_name}-${random_string.suffix.result}"
  resource_group_name           = azurerm_resource_group.primary.name
  location                      = azurerm_resource_group.primary.location
  version                       = "16"
  administrator_login           = var.db_admin_user
  administrator_password        = var.db_password
  storage_mb                    = 32768
  sku_name                      = var.pg_sku_name
  public_network_access_enabled = true
  tags                          = local.tags
}

# Enable Logical Replication (wal_level = logical) for cross-cloud AWS RDS sync
resource "azurerm_postgresql_flexible_server_configuration" "wal_level" {
  name      = "wal_level"
  server_id = azurerm_postgresql_flexible_server.postgres.id
  value     = "logical"
}

# Allow Azure internal services (AKS outbound traffic)
resource "azurerm_postgresql_flexible_server_firewall_rule" "azure_services" {
  name             = "AllowAzureServices"
  server_id        = azurerm_postgresql_flexible_server.postgres.id
  start_ip_address = "0.0.0.0"
  end_ip_address   = "0.0.0.0"
}

# Allow cross-cloud replication from AWS RDS (narrow to AWS NAT EIP in production)
resource "azurerm_postgresql_flexible_server_firewall_rule" "cross_cloud_replication" {
  name             = "AllowCrossCloudReplication"
  server_id        = azurerm_postgresql_flexible_server.postgres.id
  start_ip_address = "0.0.0.1"
  end_ip_address   = "255.255.255.255"
}

resource "azurerm_postgresql_flexible_server_database" "medcloud" {
  name      = "medcloud"
  server_id = azurerm_postgresql_flexible_server.postgres.id
  collation = "en_US.utf8"
  charset   = "utf8"
}

# ------------------------------------------------------------------------------
# Azure Container Registry (medcloud-app images for the primary AKS cluster)
# See ADR-006: one registry per cloud so each cluster pulls from its own provider.
# ------------------------------------------------------------------------------
resource "azurerm_container_registry" "acr" {
  name                = "acr${var.project_name}${random_string.suffix.result}" # alphanumeric, globally unique
  resource_group_name = azurerm_resource_group.primary.name
  location            = azurerm_resource_group.primary.location
  sku                 = "Basic"
  admin_enabled       = false # pulls via AKS kubelet identity, pushes via GitHub OIDC
  tags                = local.tags
}

# AKS kubelet identity -> AcrPull. Requires the constrained
# "Role Based Access Control Administrator" assignment created by
# scripts/bootstrap-azure.sh (Contributor alone cannot assign roles).
resource "azurerm_role_assignment" "aks_acr_pull" {
  scope                            = azurerm_container_registry.acr.id
  role_definition_name             = "AcrPull"
  principal_id                     = azurerm_kubernetes_cluster.aks.kubelet_identity[0].object_id
  skip_service_principal_aad_check = true
}
