# MySQL in the cluster. Not installed when the database is on Amazon RDS (rds.tf).
resource "helm_release" "mysql" {
  count      = local.rds == 1 ? 0 : 1
  name       = "mysql"
  repository = "https://charts.bitnami.com/bitnami"
  chart      = "mysql"
  version    = "14.0.3"
  namespace  = "default"

  values = [file("${path.module}/values/mysql-values.yaml")]

  set_sensitive = [{
    name  = "auth.rootPassword"
    value = var.mysql_root_password
    type  = "string"
  }]

  depends_on = [module.eks]
}