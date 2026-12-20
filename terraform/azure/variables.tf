variable "location" {
  description = "Azure region for primary deployment (Spanish data residency)"
  type        = string
  default     = "spaincentral"
}

variable "project_name" {
  description = "Project prefix applied to Azure resource names"
  type        = string
  default     = "medcloud"
}

variable "aks_kubernetes_version" {
  description = "Kubernetes minor version for AKS (aligned with AWS EKS; minor alias selects latest GA patch)"
  type        = string
  default     = "1.37"
}

variable "aks_node_count" {
  description = "Worker node count in the AKS default node pool"
  type        = number
  default     = 1
}

variable "aks_vm_size" {
  description = "VM SKU for AKS worker nodes"
  type        = string
  default     = "Standard_B2s"
}

variable "pg_sku_name" {
  description = "SKU for Azure Database for PostgreSQL Flexible Server"
  type        = string
  default     = "GP_Standard_D2ds_v5"
}

variable "db_admin_user" {
  description = "PostgreSQL administrator username"
  type        = string
  default     = "pgadmin"
}

variable "db_password" {
  description = "PostgreSQL administrator password (supplied via TF_VAR_db_password)"
  type        = string
  sensitive   = true
}

variable "state_passphrase" {
  description = "Passphrase for OpenTofu AES-GCM state encryption (min 16 chars)"
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.state_passphrase) >= 16
    error_message = "OpenTofu PBKDF2 state encryption requires a passphrase of at least 16 characters."
  }
}