output "cluster_name" {
  value = module.eks.cluster_name
}

output "cluster_endpoint" {
  value = module.eks.cluster_endpoint
}

# Host name of the RDS instance, for configData.DB_SERVER. Null without RDS.
output "rds_endpoint" {
  value = one(aws_db_instance.mysql[*].address)
}
