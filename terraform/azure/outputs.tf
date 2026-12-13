output "resource_group_name" {
  description = "Azure Primary Resource Group"
  value       = azurerm_resource_group.primary.name
}

output "aks_cluster_name" {
  description = "AKS Cluster Name"
  value       = azurerm_kubernetes_cluster.aks.name
}

output "aks_get_credentials_command" {
  description = "Command to configure local or CI kubectl access for AKS"
  value       = "az aks get-credentials --resource-group ${azurerm_resource_group.primary.name} --name ${azurerm_kubernetes_cluster.aks.name} --overwrite-existing"
}

output "postgres_fqdn" {
  description = "Azure PostgreSQL Flexible Server FQDN"
  value       = azurerm_postgresql_flexible_server.postgres.fqdn
}

output "postgres_db_name" {
  value = azurerm_postgresql_flexible_server_database.medcloud.name
}

output "postgres_admin_user" {
  value = azurerm_postgresql_flexible_server.postgres.administrator_login
}