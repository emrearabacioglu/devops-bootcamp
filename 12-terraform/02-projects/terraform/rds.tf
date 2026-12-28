# MySQL on Amazon RDS for the GitHub Actions + Argo CD version (var.rds_enabled).
# The application and the migration Job reach it from the cluster; nothing
# outside the VPC can. The endpoint goes into the environment's values file
# (configData.DB_SERVER), the credentials into the same Secrets Manager secret
# as before (gitops.tf).

locals {
  rds = var.gitops_enabled && var.rds_enabled ? 1 : 0

  # RDS allows only letters, digits and underscores in a database name, so
  # "my-app-db" can't be used. "admin" is the master user instead of "root".
  db_user = local.rds == 1 ? "admin" : "root"
  db_name = local.rds == 1 ? "myappdb" : "my-app-db"
}

resource "aws_db_subnet_group" "mysql" {
  count      = local.rds
  name       = "${var.env_prefix}-myapp-db"
  subnet_ids = module.myapp-vpc.private_subnets
}

resource "aws_security_group" "rds" {
  count       = local.rds
  name        = "${var.env_prefix}-myapp-rds"
  description = "MySQL from the pods of the EKS cluster only"
  vpc_id      = module.myapp-vpc.vpc_id
}

# Fargate pods (namespace my-app) and the node group both carry the cluster's
# primary security group, so one rule covers the application, the migration
# Job and a client pod for checks.
resource "aws_vpc_security_group_ingress_rule" "rds_from_cluster" {
  count                        = local.rds
  security_group_id            = aws_security_group.rds[0].id
  referenced_security_group_id = module.eks.cluster_primary_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
}

resource "aws_db_instance" "mysql" {
  count      = local.rds
  identifier = "${var.env_prefix}-myapp-db"

  engine         = "mysql"
  engine_version = "8.4"
  instance_class = "db.t4g.micro"

  allocated_storage = 20
  storage_type      = "gp3"
  storage_encrypted = true

  db_name  = local.db_name
  username = local.db_user
  password = var.mysql_root_password

  db_subnet_group_name   = aws_db_subnet_group.mysql[0].name
  vpc_security_group_ids = [aws_security_group.rds[0].id]
  publicly_accessible    = false
  multi_az               = false

  # A study environment: destroy must not wait for a last snapshot. The
  # snapshot before a release is taken by hand and deleted by hand.
  skip_final_snapshot = true
}
