variable "aws_region" {
  description = "AWS region for secondary warm standby (Spanish data residency)"
  type        = string
  default     = "eu-south-2"
}

variable "project_name" {
  description = "Project prefix for AWS resources"
  type        = string
  default     = "medcloud"
}

variable "github_actions_role_arn" {
  description = "IAM Role ARN assumed by GitHub Actions OIDC (granted EKS cluster admin)"
  type        = string
}

variable "eks_cluster_version" {
  description = "Kubernetes version for EKS (keep on standard support to avoid $0.60/hr extended support)"
  type        = string
  default     = "1.31"
}

variable "eks_node_instance_type" {
  description = "ARM64 Graviton instance type for EKS warm standby node"
  type        = string
  default     = "t4g.small"
}

variable "eks_node_count" {
  description = "Desired worker node count in the EKS standby node group"
  type        = number
  default     = 1
}

variable "rds_instance_class" {
  description = "RDS PostgreSQL instance class for warm standby subscriber"
  type        = string
  default     = "db.t4g.micro"
}

variable "db_admin_user" {
  description = "PostgreSQL administrator username"
  type        = string
  default     = "pgadmin"
}

variable "db_password" {
  description = "PostgreSQL administrator password (must match Azure primary DB password)"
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