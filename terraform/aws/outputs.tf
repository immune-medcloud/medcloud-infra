
output "vpc_id" {
  description = "AWS Secondary VPC ID"
  value       = aws_vpc.secondary.id
}

output "eks_cluster_name" {
  description = "AWS EKS Secondary Cluster Name"
  value       = aws_eks_cluster.secondary.name
}

output "eks_update_kubeconfig_command" {
  description = "Command to configure kubectl for AWS EKS"
  value       = "aws eks update-kubeconfig --region ${var.aws_region} --name ${aws_eks_cluster.secondary.name}"
}

output "rds_endpoint" {
  description = "AWS RDS PostgreSQL Endpoint (host:port)"
  value       = aws_db_instance.postgres.endpoint
}

output "rds_address" {
  description = "AWS RDS PostgreSQL Hostname"
  value       = aws_db_instance.postgres.address
}

output "postgres_db_name" {
  value = aws_db_instance.postgres.db_name
}

output "postgres_admin_user" {
  value = aws_db_instance.postgres.username
}
output "ecr_repository_urls" {
  description = "ECR repository URLs for medcloud-app images"
  value       = { for name, repo in aws_ecr_repository.app : name => repo.repository_url }
}
