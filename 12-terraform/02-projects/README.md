# EKS environments with Terraform: Jenkins pipelines, and GitHub Actions with Argo CD

**Technologies:** Terraform, AWS (VPC, EKS, Fargate, EBS, RDS, IAM, S3, ECR, Secrets Manager), Helm, Helmfile, Kubernetes, Cluster Autoscaler, Jenkins, GitHub Actions, OIDC, Argo CD, External Secrets Operator, Claude, Docker, Gradle, Java, MySQL, Flyway, Minikube

One Terraform project creates the VPC, the EKS cluster with a node group and a Fargate profile, the EBS CSI driver, the Cluster Autoscaler and MySQL. The same code creates separate `dev`, `test` and `staging` environments, each with its own state in S3. Two Jenkins pipelines split the work the way a platform team and an app team would: one manages the infrastructure with Terraform, the other builds the Java app and deploys it into the cluster.

The project has a second version of the same delivery, next to the Jenkins one: [GitHub Actions with OIDC, Argo CD and a Claude plan review](#github-actions-and-argo-cd-version).

A third part adds [schema migrations that run before a release](#schema-migrations-before-a-release-flyway-argo-cd-presync-hook), tried on a local cluster and then on EKS with MySQL on Amazon RDS.

## How it works

```
                 platform team                               app team
          ┌──────────────────────────┐            ┌──────────────────────────────┐
GitHub ──>│ terraform-eks pipeline   │            │ java-app-tf pipeline         │<── GitHub
          │ init → plan → approve →  │            │ version bump → gradle build →│
          │ apply                    │            │ docker push → helmfile sync →│
          └────────────┬─────────────┘            │ commit version               │
                       │                          └───────┬──────────────┬───────┘
          state in S3 <┤                                  │              │
                       ▼                                  ▼              ▼
          VPC, EKS, node group, Fargate profile,        ECR      java-app + phpMyAdmin
          EBS CSI, Cluster Autoscaler, MySQL ──────────────────> on the same cluster
```

Terraform builds the environment, including the database. The app pipeline only deploys the application into it.

| Namespace | What | Runs on | Installed by |
|---|---|---|---|
| `default` | MySQL (1 primary + 2 secondaries) | EC2 node group | Terraform (`helm_release`) |
| `kube-system` | Cluster Autoscaler, EBS CSI driver, CoreDNS | EC2 node group | Terraform |
| `default` | phpMyAdmin | EC2 node group | app pipeline (Helmfile) |
| `my-app` | java-app (3 replicas) | Fargate | app pipeline (Helmfile) |

| File | What it does |
|---|---|
| `terraform/providers.tf` | AWS provider with default tags, Helm provider connected to the new cluster, S3 backend with a lock file. |
| `terraform/variables.tf`, `terraform/environments/*.tfvars` | Environment name and CIDR ranges per environment. The cluster, VPC and IAM names are built from the environment name. |
| `terraform/vpc.tf` | 3 private and 3 public subnets in 3 AZs, one NAT gateway, the subnet tags EKS needs. |
| `terraform/eks-cluster.tf` | EKS cluster, managed add-ons, EBS CSI driver with Pod Identity, node group `main` (`t3.medium`, 2–4 nodes), Fargate profile for `my-app`. |
| `terraform/autoscaler.tf` | IAM role for the Cluster Autoscaler through Pod Identity and the autoscaler Helm chart. |
| `terraform/mysql.tf`, `terraform/values/mysql-values.yaml` | Bitnami MySQL chart in replication mode with 2 secondaries, each pod with an 8Gi EBS volume. |
| `terraform/Jenkinsfile` | Infrastructure pipeline with `ENV` and `ACTION` parameters. |
| `app/Jenkinsfile`, `app/helm/`, `app/java-app/` | App pipeline: version bump, build, push to ECR, Helmfile deploy of `java-app` and `phpmyadmin`. |

### Decisions

- **One codebase, many environments.** Each environment is a Terraform workspace with its own state file in S3 (`env:/dev/...`). Resource names include the environment name, because IAM role names are global in the account and a second environment would otherwise clash.
- **Shared state with locking.** State lives in a versioned S3 bucket, and `use_lockfile = true` stops two runs from changing it at the same time.
- **No secrets in files.** The MySQL root password is a `sensitive` variable with no default, passed as `TF_VAR_mysql_root_password` from a Jenkins credential and set with `set_sensitive` so it doesn't show in the plan. `type = "string"` keeps a password of only digits from being sent to the chart as a number.
- **Helm provider without a kubeconfig.** It connects with the EKS module outputs and gets a token with `aws eks get-token`.
- **Least privilege through Pod Identity.** The EBS CSI driver and the Cluster Autoscaler each get their own IAM role, bound to their service account only, not to every pod on the node.
- **Default StorageClass from the add-on.** New EKS versions have no default StorageClass and the MySQL chart doesn't set one, so its PVCs would stay `Pending` without it.
- **Network plugin before the nodes.** `vpc-cni` and `eks-pod-identity-agent` are installed with `before_compute`, because nodes don't become `Ready` without a network plugin.
- **Cluster primary security group on the nodes.** Fargate pods use the cluster primary security group, which the default node security group doesn't accept. Attaching it to the node group lets the java-app pods on Fargate reach CoreDNS and MySQL on the EC2 nodes.
- **MySQL waits for the whole EKS module.** `depends_on = [module.eks]` also waits for the EBS CSI add-on, which MySQL needs for its volumes.
- **Plan, approve, apply.** The pipeline applies exactly the plan that was approved. `ACTION=destroy` goes through the same plan and approval steps. `-input=false` and `TF_IN_AUTOMATION=true` make Terraform fail instead of waiting for input in Jenkins.
- **Shared ECR repository.** The `java-app` repository is used by all environments, so it is created once outside the per-environment Terraform project.
- **Control plane logs off.** `enabled_log_types = []` turns off CloudWatch logging, which the module enables by default and which costs money.
- **Known limitation: one node group across 3 AZs.** An EBS volume can only be attached in its own AZ. If no node is left in that AZ, the MySQL pod stays `Pending`, and the Cluster Autoscaler can't help because it can't choose the AZ of a new node in a multi-AZ group. One node group per AZ with `balance-similar-node-groups` would fix this.

## Requirements

- Terraform, AWS CLI, `kubectl`
- An S3 bucket for the state (`emre-myapp-tfstate-10`) with versioning on
- Jenkins with Terraform, Docker, AWS CLI, Helm and Helmfile, a Gradle tool named `gradle-8`
- Jenkins credentials: `jenkins_aws_access_key_id`, `jenkins_aws_access_secret_key`, `mysql-root-password` (Secret text) and `github-credentials`
- Pipeline jobs `terraform-eks` (Script Path `12-terraform/02-projects/terraform/Jenkinsfile`) and `java-app-tf` (Script Path `12-terraform/02-projects/app/Jenkinsfile`)

## Usage

Once, the state bucket and the ECR repository:

```bash
aws s3api create-bucket --bucket emre-myapp-tfstate-10 --region eu-central-1 \
  --create-bucket-configuration LocationConstraint=eu-central-1
aws s3api put-bucket-versioning --bucket emre-myapp-tfstate-10 \
  --versioning-configuration Status=Enabled
aws ecr create-repository --repository-name java-app --region eu-central-1
```

Then in Jenkins: run `terraform-eks` with `ENV=dev` and `ACTION=apply`, approve the plan, then run `java-app-tf`. To delete the environment, run `terraform-eks` with `ACTION=destroy`.

Locally, for checks:

```bash
cd terraform
export TF_VAR_mysql_root_password='***'
terraform workspace select dev
terraform plan -var-file=environments/dev.tfvars
aws eks update-kubeconfig --name dev-myapp-eks-cluster --region eu-central-1
```

## Result

Only `dev` was applied. `test` and `staging` use the same pipeline with a different `ENV`.

- The Terraform pipeline planned, waited for approval and applied. State was written to `env:/dev/myapp/terraform.tfstate` in the S3 bucket.
- Terraform installed the Cluster Autoscaler (`9.59.0`) and MySQL (`14.0.3`). The three MySQL PVCs were `Bound` to 8Gi EBS volumes from `ebs-csi-default-sc`.
- The Cluster Autoscaler ran with its IAM role and evaluated the nodes for scale-down.
- The app pipeline built version `1.2.0`, pushed `java-app:1.2.0-1` to ECR, deployed `java-app` and `phpmyadmin` with Helmfile and pushed the version commit.
- Final state: 3 EC2 nodes in 3 AZs running MySQL and phpMyAdmin, and the three java-app pods on Fargate with 0 restarts.
- The app and phpMyAdmin opened through `kubectl port-forward` (`localhost:8080`, `localhost:8081`).

## GitHub Actions and Argo CD version

The same environments, delivered without Jenkins and without stored AWS keys. GitHub Actions gets short-lived AWS credentials through OIDC. The infrastructure workflow keeps the plan, approve, apply flow. The app workflow doesn't deploy anymore: it writes the new image tag to Git, and Argo CD in the cluster syncs it. On pull requests, Claude reads the Terraform plan and comments a risk summary.

The Jenkins files are unchanged. Everything new in the Terraform project is behind `gitops_enabled`, which only the GitHub Actions workflow sets, so a Jenkins run still creates exactly the environment described above.

### How it works

```
bootstrap/ (once per account)   GitHub OIDC provider + 3 IAM roles
                                  gha-terraform-plan   read-only     sub = pull_request | ref:main
                                  gha-terraform-apply  admin         sub = environment:dev|test|staging
                                  gha-ecr-push         push java-app sub = ref:main

pull request ──> terraform-eks.yml
                   plan (plan role) ──> plan.txt ──> Claude ──> risk summary comment on the PR

manual run ────> terraform-eks.yml
                   plan (plan role) ──> tfplan artifact ──> approval in GitHub Environment ──> apply tfplan (apply role)
                                                                                                   │
                     Secrets Manager <env>/myapp/db, External Secrets, Argo CD + root app <────────┘

app change ────> java-app-gitops.yml
                   version bump ──> gradle build ──> push to ECR (ecr-push role)
                   ──> appVersion in app/gitops/envs/<env>/values/java-app.yaml ──> commit to main
                                                                                       │
Argo CD (in the cluster) <── watches app/gitops/envs/<env>/ on main ───────────────────┘
  ├ secrets     ClusterSecretStore + ExternalSecret ──> Secret db-secret in my-app
  ├ java-app    chart app/helm/charts/java-app + env values ──> my-app (Fargate)
  └ phpmyadmin  chart app/helm/charts/phpmyadmin ──> default
```

| File | What it does |
|---|---|
| `bootstrap/` | Separate Terraform project, applied once by hand. GitHub OIDC provider and the three roles. State in the same bucket under `bootstrap/`. |
| `.github/workflows/terraform-eks.yml` | Infrastructure workflow. PR: fmt, validate, plan for `dev`, Claude review. Manual run with `env` and `action`: plan, approval, apply of the saved plan. |
| `.github/workflows/java-app-gitops.yml` | App workflow. Version bump, build, image to ECR, new tag in the environment's values file, commit to `main`. |
| `terraform/gitops.tf` | Secrets Manager secret with the DB credentials, External Secrets Operator with a Pod Identity role, Argo CD, and the root Application for the environment. |
| `terraform/variables.tf` | `gitops_enabled`, the Argo CD repository and branch, the plan role name and `cluster_admin_arns` for your own `kubectl` access. |
| `app/gitops/envs/<env>/` | What Argo CD deploys into one environment: the `secrets`, `java-app` and `phpmyadmin` Applications, the values file and the External Secrets manifests. |
| `app/helm/charts/java-app` | New `existingSecret` value. When set, the chart creates no Secret and loads the keys of an existing one with `envFrom`. Empty by default, so the Helmfile output is the same as before. |

### Decisions

- **No AWS keys in GitHub.** Each job gets a GitHub OIDC token, and AWS exchanges it for temporary credentials of one role. The trust policies check the `sub` claim, so a token from another repository or another branch is refused.
- **Plan and apply are different roles.** Plans run with a read-only role. Only the apply job has the admin role, and its trust policy accepts only tokens that carry `environment:<env>`. A job gets that claim only by running in the GitHub Environment, and the environment has required reviewers. The approval and the permission are the same gate: nobody can skip the approval and still get the role.
- **The approved plan is the applied plan.** The plan job uploads the binary `tfplan`, the apply job downloads it and runs `terraform apply tfplan`. The provider lock file is committed, so both jobs use the same provider versions. The binary plan can contain the MySQL password, so the artifact is kept for 1 day.
- **The plan role can read the cluster, not change it.** Refreshing the Helm releases needs the cluster, so the plan role gets an EKS access entry with `AmazonEKSAdminViewPolicy` (the View policy can't read Secrets, where Helm keeps its releases). The apply role gets `AmazonEKSClusterAdminPolicy` through its own access entry.
- **Cluster admin is named, not taken from the caller.** The EKS module makes "whoever runs Terraform" the cluster admin, and it decides that at plan time. Here the plan and the apply run as different roles, so the read-only plan role would have become cluster admin and the apply role would have had no access to the cluster. With `gitops_enabled` the module's creator entry is off and the apply role is named in `access_entries` and as the KMS key administrator. The Claude review found this on the first PR, before anything was applied.
- **Clean up inside the cluster before destroy.** Terraform removes the Helm releases in parallel. In the first destroy, External Secrets was removed while an `ExternalSecret` still existed, its finalizer blocked the uninstall, and the run stopped halfway. The MySQL volumes also outlived the EBS CSI driver's IAM policy, so they couldn't be detached. I fixed both by hand (see Result). The destroy now first deletes Argo CD's apps, the `my-app` namespace and the MySQL volumes while those controllers still run. This step uses the same commands as the manual fix. It ran in a full destroy for the first time on 2026-12-28: one run, `90 destroyed`, no volume left behind.
- **CI has no access to the cluster.** The app workflow only pushes an image and a commit. Argo CD pulls the change. What runs in the cluster is always what is in Git, and `selfHeal` reverts manual changes.
- **App of apps per environment.** Terraform installs Argo CD and one root Application that points to `app/gitops/envs/<env>/`. Adding an app to an environment means adding a manifest there, not changing Terraform.
- **Charts reused, values per environment.** The Argo CD Applications use the existing charts in `app/helm/charts` with a second source (`ref: values`) for the environment's values file. Promoting a version to `test` or `staging` is a change to that environment's `appVersion`.
- **No passwords in Git.** The Helmfile values have the DB password in the file. In this version Terraform writes the credentials to Secrets Manager (`<env>/myapp/db`), and External Secrets copies them into the `db-secret` Secret. The operator's Pod Identity role can read only this one secret. `recovery_window_in_days = 0` deletes the secret at once on destroy, so the environment can be created again with the same name.
- **Claude can't write to GitHub.** The review job gives Claude only `Read` and `Write` and tells it to treat the plan as data. It writes `risk-summary.md`, and a normal step posts that file with `gh pr comment --edit-last`, so every push updates one comment instead of adding a new one. The job doesn't run for fork PRs.
- **A bot commit can't start a loop.** A push made with `GITHUB_TOKEN` doesn't start new workflow runs.
- **Known limitation: Argo CD follows `main`.** Manual runs (`workflow_dispatch`) only show up for workflows on the default branch, and Argo CD reads `main`, so this version is tested after the PR is merged.

### Requirements

- Everything from the Jenkins version except Jenkins: the state bucket and the `java-app` ECR repository.
- Terraform `1.16.1` locally, once, for `bootstrap/`.
- GitHub repository settings:
  - Environments `dev`, `test`, `staging`, each with a required reviewer
  - Secrets `MYSQL_ROOT_PASSWORD` and `CLAUDE_CODE_OAUTH_TOKEN` (from `claude setup-token`, uses a Claude subscription instead of API billing)
  - Variables `AWS_PLAN_ROLE_ARN`, `AWS_APPLY_ROLE_ARN`, `AWS_ECR_PUSH_ROLE_ARN` (from the `bootstrap` outputs), and `CLUSTER_ADMIN_ARNS`, a JSON list with your IAM user ARN, e.g. `["arn:aws:iam::<account>:user/<name>"]`

### Usage

Once, the OIDC provider and the roles:

```bash
cd bootstrap
terraform init
terraform apply
terraform output
```

If the account already has an OIDC provider for `token.actions.githubusercontent.com`, import it first with `terraform import aws_iam_openid_connect_provider.github <its ARN>`.

Then:

1. Open a PR that changes `terraform/`. The `terraform-eks` workflow plans `dev` and Claude comments the risk summary.
2. After the merge, run `terraform-eks` with `env=dev` and `action=apply`, and approve the `dev` deployment when the plan looks right.
3. Run `java-app-gitops` with `env=dev`. It pushes a new image and commits the tag, and Argo CD deploys it.
4. Check it:

```bash
aws eks update-kubeconfig --name dev-myapp-eks-cluster --region eu-central-1
kubectl get applications -n argocd
kubectl get externalsecret,secret db-secret -n my-app
kubectl get pods -n my-app
kubectl port-forward svc/argocd-server -n argocd 8080:443
kubectl get secret argocd-initial-admin-secret -n argocd -o jsonpath="{.data.password}" | base64 -d
```

5. Delete it: run `terraform-eks` with `env=dev` and `action=destroy` and approve.
6. Check that nothing is left. The EKS module's KMS key stays in `PendingDeletion` for 30 days (AWS doesn't allow less than 7):

```bash
aws ec2 describe-volumes --region eu-central-1 --query 'Volumes[].[VolumeId,State]'
aws ec2 describe-nat-gateways --region eu-central-1 --filter Name=state,Values=available
aws kms list-keys --region eu-central-1
aws secretsmanager list-secrets --region eu-central-1 --include-planned-deletion
```

To remove everything for good: `terraform destroy` in `bootstrap/`, delete the ECR repository and the state bucket.

### Result

Only `dev` was applied, on 2026-11-22.

**Pull request with the plan review.** The first plan failed on my own bug: the External Secrets role name was 39 characters, and IAM allows 38 for a name prefix. After the fix, Claude's risk summary on the PR found the cluster admin problem described in Decisions. I fixed it, and the next comment confirmed that the plan role only had `AmazonEKSAdminViewPolicy`. Every push updated the same comment.

**Apply.** The `dev` run planned, waited for my approval in the `dev` environment and applied the saved plan: `Apply complete! Resources: 87 added, 0 changed, 0 destroyed.` My IAM user had `kubectl` access through `CLUSTER_ADMIN_ARNS`:

```
$ aws eks list-access-entries --cluster-name dev-myapp-eks-cluster
arn:aws:iam::731872836472:role/gha-terraform-apply
arn:aws:iam::731872836472:role/gha-terraform-plan
arn:aws:iam::731872836472:user/admin
...
```

**Argo CD and External Secrets.** Argo CD synced the root app and its three apps from `main`. External Secrets read `dev/myapp/db` from Secrets Manager into `db-secret`:

```
$ kubectl get applications -n argocd
NAME         SYNC STATUS   HEALTH STATUS
java-app     Synced        Healthy
phpmyadmin   Synced        Healthy
root         Synced        Healthy
secrets      Synced        Healthy

$ kubectl get externalsecret,secret db-secret -n my-app
NAME                                           STORETYPE            STORE                 REFRESH INTERVAL   STATUS         READY
externalsecret.external-secrets.io/db-secret   ClusterSecretStore   aws-secrets-manager   1h                 SecretSynced   True

NAME               TYPE     DATA   AGE
secret/db-secret   Opaque   3      8m18s
```

The java-app pods first failed with `ImagePullBackOff`, because the new ECR repository had no `1.0.0` image yet. That was expected.

**App workflow.** `java-app-gitops` bumped the version to `1.3.0`, pushed `java-app:1.3.0-1` to ECR with the OIDC role and committed `ci: deploy java-app 1.3.0-1 to dev` to `main`. Argo CD picked up the commit and rolled out the new image. The app answered on `/get-data` with the rows from MySQL.

```
$ kubectl get pods -n my-app
NAME                                   READY   STATUS    RESTARTS   AGE
java-app-deployment-8589f7cfc8-7zk7x   1/1     Running   0          2m38s
java-app-deployment-8589f7cfc8-cwmgc   1/1     Running   0          108s
java-app-deployment-8589f7cfc8-n78ml   1/1     Running   0          3m26s
```

![Argo CD root app with its three apps](./images/argocd-root-app.png)

![java-app in Argo CD after the rollout, old and new ReplicaSet](./images/argocd-java-app.png)

**Argo CD tests.**

| Test | What I did | Result |
|---|---|---|
| Self-heal | `kubectl scale deployment java-app-deployment --replicas=1` | Argo CD scaled it back to 3 within about a second |
| Change from Git | PR #2 set `appReplicas: 2` in the `dev` values | 2 replicas 133 s after the merge, no manual sync |
| Rollback | PR #3 reverted PR #2 with `git revert` | 3 of 3 pods ready 218 s after the merge (including the Fargate start) |

**Destroy.** The first destroy run stopped after 30 resources: `Unable to uninstall Helm release external-secrets: ... context deadline exceeded`. The `db-secret` ExternalSecret still had its finalizer and the controller was already gone, so its CRD stayed in `Terminating`. I removed the finalizer, deleted the apps Argo CD had left and the MySQL PVCs. The volumes stayed attached: `failed to detach ... context deadline exceeded`, because the EBS CSI driver's IAM policy had been deleted in the first run. A second destroy run removed the remaining 56 resources. When the nodes were gone, the three 8 GiB volumes were `available` and I deleted them with `aws ec2 delete-volume`. That's why the destroy now has the cleanup step.

**Leftovers check after the destroy.** No EKS cluster, EC2 instance, EBS volume, NAT gateway, Elastic IP, load balancer, VPC, CloudWatch log group or Secrets Manager secret was left. The cluster's KMS key was `PendingDeletion`, which I shortened to 7 days. The check also found a second `PendingDeletion` key from an earlier run of this project, deleted on its own a few days later.


## Schema migrations before a release (Flyway, Argo CD PreSync hook)

A release that changes the database as well as the application. The schema changes are numbered SQL files in Git. Flyway runs them in a Job that Argo CD starts before it applies the new version, so the application is never released onto a database that isn't ready. I ran it on a local Minikube cluster first: broke it on purpose, repaired it and rolled the application back. Then I ran it in the `dev` environment on EKS, with the migrations image in ECR and the database on Amazon RDS instead of in the cluster.

Like the GitHub Actions version, it changes nothing for the others: the Job is behind `migrations.enabled`, which is `false` by default, so the chart renders exactly as before for Helmfile and for `test` and `staging`. The RDS instance is behind `rds_enabled` in the Terraform project, off by default and on for `dev` only.

### How it works

```
app/migrations/sql/V2__*.sql, V3__*.sql, ...
        │  docker build (FROM flyway/flyway, COPY sql)
        ▼
image java-app-migrations:<highest version>     Minikube: built in the cluster | EKS: pushed to ECR
        │
commit: migrations.version and the app change in envs/<env>/values/java-app.yaml
        │
        ▼
Argo CD sync
  ├ PreSync   Job java-app-db-migrate   flyway -baselineOnMigrate=true migrate
  │             ├ fails    ──> the sync stops, Deployment untouched, the old pods keep serving
  │             └ succeeds ──┐
  └ Sync      ConfigMap, Service, Deployment  <──┘

MySQL                        Minikube: Bitnami chart | EKS: Amazon RDS (terraform/rds.tf)
  ├ team_members             the application's table
  └ flyway_schema_history    which file ran, when, and whether it succeeded
```

| File | What it does |
|---|---|
| `app/migrations/sql/` | The migrations. `V<number>__<description>.sql`, one change per file. Flyway runs each one once, in order. |
| `app/migrations/Dockerfile` | Flyway `13.15.0` with the `sql` folder copied in, and `FLYWAY_LOCATIONS` pointing at it. |
| `app/helm/charts/java-app/templates/db-migrate-job.yaml` | The Job, with `argocd.argoproj.io/hook: PreSync`. Only rendered when `migrations.enabled` is true. Reads the database user, password and name from the same Secret as the application. |
| `app/helm/charts/java-app/values.yaml` | New `migrations` block: `enabled`, `image`, `version`. Off by default. |
| `app/gitops/envs/local/` | The Argo CD Application and the values file for a local cluster. It follows the branch named in `targetRevision`: `main`, or a feature branch while a change is being tried (the tests below ran from `feat/schema-migrations`). |
| `app/gitops/envs/dev/values/java-app.yaml` | On EKS: `DB_SERVER` is the RDS endpoint (`terraform output rds_endpoint`), and the `migrations` block names the image in ECR. |
| `terraform/rds.tf` | The RDS instance (MySQL 8.4, `db.t4g.micro`, encrypted, in the private subnets), its subnet group, and a security group that lets in port 3306 from the cluster's security group only. Behind `rds_enabled`. |
| `terraform/mysql.tf`, `terraform/gitops.tf` | With `rds_enabled` the MySQL chart is not installed, and the DB secret in Secrets Manager gets the RDS user and database name. |

### Decisions

- **The migration runs before the release, not inside the application.** A PreSync hook has to finish before Argo CD applies anything else. If the Job fails, the sync fails and the old version keeps running on the old schema.
- **The migrations have their own image.** The files have to exist before the sync starts. A ConfigMap in the same application would be applied only after the PreSync phase, so the Job would not find them. The image tag is the highest migration version in it.
- **A baseline instead of a V1 file.** The application creates `team_members` itself at start-up, so the database was not empty and had no history. `-baselineOnMigrate=true` marks what is there as version 1 and runs only the files above it.
- **One change per file.** MySQL commits every statement that changes a table at once. A file with two statements that fails on the second leaves the first one in place, and the database is half migrated. With one statement per file there is nothing half done. I learned this by doing it wrong first (see Testing).
- **New columns can be empty.** The migrations only add things the running version can ignore (`NULL` columns, an index). That is what makes it safe to roll the application back and leave the schema where it is.
- **`backoffLimit: 0`.** A failed migration is not tried again by the Job. Somebody has to look at the database first.
- **No password in Git.** The Job reads `DB_USER`, `DB_PWD` and `DB_NAME` from the `db-secret` Secret, as the application does. On the local cluster I create that Secret by hand.
- **`hook-delete-policy: BeforeHookCreation`.** The Job of the last sync stays until the next one starts, so its log can still be read.
- **The database is reachable from the cluster only.** The RDS instance is in the private subnets and not publicly accessible. Its security group has one rule: port 3306 from the cluster's primary security group. The Fargate pods of `my-app` and the nodes both carry that group, so the application, the migration Job and a client pod for checks get in, and nothing else does.
- **RDS is a switch, like GitOps.** `rds_enabled` is off by default and only counts together with `gitops_enabled`. With it on, the MySQL chart is not installed: one database, not two. `test`, `staging` and the Jenkins version are unchanged.
- **The endpoint is in Git, the password is not.** The host name of the instance is a Terraform output and goes into the environment's values file. User, password and database name stay in Secrets Manager and reach the pods through External Secrets, as before. RDS allows no hyphen in a database name, so there it is `myappdb`, with the master user `admin`.
- **The application runs once before the migrations are switched on.** The application creates `team_members` at start-up, and the PreSync Job runs before the application. On an empty database `V2` would try to alter a table that isn't there yet (I did not try it). So the first release onto the new database has `migrations.enabled` off, and the next one turns it on. A `V1` file that creates the table would remove this order; I kept the baseline.
- **A snapshot before each release with a migration.** Flyway's free edition has no undo, and dropping a column loses what was written into it. The way back for the database is a snapshot, taken by hand and named after the version it comes before. Restoring one creates a new instance with a new address, so it is the last resort. Terraform doesn't know these snapshots: `skip_final_snapshot` lets a destroy run through, and I delete the manual ones by hand.

Four things I did not expect:

- **A change to the hook alone starts no sync.** Hooks are not part of what Argo CD compares. My first push only added the Job, the application stayed `Synced` and nothing ran until I started a sync by hand. A real release also changes the application, so this does not come up there.
- **Argo CD retries a failed sync by itself.** After the failed migration it started the Job again and again. Flyway refused each time, which is right. But once I had repaired the history, the next retry would have run the broken file again. The order has to be: stop the release first (stop the sync or revert the commit), then repair the database.
- **RDS checks the password when it creates the instance, not at plan time.** The plan was fine and the review found nothing. The apply created the whole environment and then failed on the last resource, because the password in `MYSQL_ROOT_PASSWORD` was shorter than 8 characters. A rule like this has to be known before the apply.
- **A changed password reaches the pods late.** I set a new password and applied again. Secrets Manager had it at once, but External Secrets refreshes every hour, so the Secret in the cluster still held the old one and the application crashed on its login. Forcing a refresh and starting new pods fixed it (see Testing).

### Requirements

On Minikube:

- Minikube, `kubectl`, Helm, Docker
- Argo CD in the cluster, namespace `argocd`
- MySQL in the namespace `default` (I used the Bitnami chart, `architecture=standalone`, database `my-app-db`)
- The Secret `db-secret` in `my-app` with `DB_USER`, `DB_PWD` and `DB_NAME`

On EKS:

- Everything from the [GitHub Actions and Argo CD version](#requirements-1)
- A second ECR repository, `java-app-migrations`
- `MYSQL_ROOT_PASSWORD` with 8 to 41 characters and without `/`, `"`, `@` or spaces: it becomes the RDS master password

### Usage

On Minikube:

1. Build the migrations image inside the cluster. The tag is the highest version in `sql/`:

```bash
minikube image build -t java-app-migrations:4 12-terraform/02-projects/app/migrations
```

2. Set `migrations.version` in `app/gitops/envs/local/values/java-app.yaml` to the same tag, commit and push to the branch named in `targetRevision`.
3. Give the application to Argo CD, once:

```bash
kubectl apply -f 12-terraform/02-projects/app/gitops/envs/local/java-app.yaml
```

4. Watch the release and read what Flyway did:

```bash
kubectl -n my-app get pods -w
kubectl -n my-app logs job/java-app-db-migrate
kubectl -n argocd get application java-app
```

5. After a failed migration on MySQL: stop the release, undo by hand what the file already changed, then remove the failed entry from the history and release a corrected file:

```bash
kubectl -n my-app run flyway-repair --rm -i --restart=Never --image=java-app-migrations:<tag> \
  --image-pull-policy=IfNotPresent --env=FLYWAY_URL=jdbc:mysql://mysql.default:3306/my-app-db \
  --env=FLYWAY_USER=root --env=FLYWAY_PASSWORD=<password> -- repair
```

On EKS, with the database on RDS:

1. Push the migrations image to its own ECR repository (created once):

```bash
aws ecr create-repository --repository-name java-app-migrations --region eu-central-1
aws ecr get-login-password --region eu-central-1 | docker login --username AWS --password-stdin <account>.dkr.ecr.eu-central-1.amazonaws.com
docker build -t <account>.dkr.ecr.eu-central-1.amazonaws.com/java-app-migrations:5 12-terraform/02-projects/app/migrations
docker push <account>.dkr.ecr.eu-central-1.amazonaws.com/java-app-migrations:5
```

2. Set `rds_enabled = true` in `terraform/environments/<env>.tfvars`, open a PR for the plan and the review, merge it and run `terraform-eks` with `action=apply`.
3. Put the `rds_endpoint` output into `configData.DB_SERVER` of `app/gitops/envs/<env>/values/java-app.yaml` and run `java-app-gitops`. The application starts against RDS and creates its table.
4. Before a release with a migration, take a snapshot and wait for it:

```bash
aws rds create-db-snapshot --db-instance-identifier dev-myapp-db \
  --db-snapshot-identifier dev-myapp-db-before-v5 --region eu-central-1
aws rds wait db-snapshot-available --db-snapshot-identifier dev-myapp-db-before-v5 --region eu-central-1
```

5. Release: `migrations.enabled: true`, the ECR image and `migrations.version` in the same values file, together with the application change, through a PR to `main`.
6. Read the schema history from inside the cluster (the instance has no public address):

```bash
kubectl -n default run db-check --restart=Never --image=mysql:8.4 \
  --env=DB_PWD="$(kubectl -n my-app get secret db-secret -o jsonpath='{.data.DB_PWD}' | base64 -d)" -- \
  sh -c 'mysql -h <rds endpoint> -u admin -p"$DB_PWD" myappdb -t -e "SELECT version, description, success FROM flyway_schema_history;"'
kubectl -n default logs db-check
kubectl -n default delete pod db-check
```

7. After a password change, don't wait for the hourly refresh of External Secrets:

```bash
kubectl -n my-app annotate externalsecret db-secret force-sync=$(date +%s) --overwrite
kubectl -n my-app delete pod -l app=java-app
```

8. After the destroy, delete the manual snapshots: `aws rds delete-db-snapshot --db-snapshot-identifier <name>`.

### Testing

On Minikube first, then on EKS, both on 2026-12-28. The output is from those runs.

#### On Minikube

**1. The first migration, on a database that already had a table.** `V2` adds the column `member_email`. Flyway created its history table, took the existing schema as version 1 and applied version 2. The application pod was not restarted.

```
$ kubectl -n my-app logs job/java-app-db-migrate
Flyway OSS Edition 13.15.0 by Redgate
...
Database: jdbc:mysql:******** (MySQL 9.3)
Schema history table `my-app-db`.`flyway_schema_history` does not exist yet
Successfully validated 1 migration (execution time 00:00.035s)
Creating Schema History table `my-app-db`.`flyway_schema_history` with baseline ...
Successfully baselined schema with version: 1
Current version of schema `my-app-db`: 1
Migrating schema `my-app-db` to version "2 - add member email"
Successfully applied 1 migration to schema `my-app-db`, now at version v2 (execution time 00:00.035s)
```

**2. The same release again.** Nothing ran a second time:

```
Successfully validated 2 migrations (execution time 00:00.046s)
Current version of schema `my-app-db`: 2
Schema `my-app-db` is up to date. No migration necessary.
```

**3. A migration that fails halfway.** I released two things together: two replicas instead of one, and a `V3` with two statements, the second one with a wrong column name.

```sql
ALTER TABLE team_members ADD COLUMN member_start_date DATE NULL;
ALTER TABLE team_members ADD INDEX idx_member_email (member_emial);
```

The Job failed, Argo CD stopped, and the release did not go out. The application stayed at one replica and the old pod kept running:

```
$ kubectl -n my-app get pods
NAME                                   READY   STATUS    RESTARTS   AGE
java-app-db-migrate-dxvp5              0/1     Error     0          14s
java-app-deployment-56b6f86c59-jn5kw   1/1     Running   0          48m

$ kubectl -n argocd get application java-app
NAME       SYNC STATUS   HEALTH STATUS
java-app   OutOfSync     Healthy
```

But the database was half migrated. The first statement had been committed, the history showed version 3 as failed, and the column was there:

```
+---------+--------------------------------+---------+
| version | description                    | success |
+---------+--------------------------------+---------+
| 1       | << Flyway Baseline >>          |       1 |
| 2       | add member email               |       1 |
| 3       | add start date and email index |       0 |
+---------+--------------------------------+---------+

| member_email      | varchar(255) | YES  |     | NULL    |                |
| member_start_date | date         | YES  |     | NULL    |                |
```

Argo CD retried the sync, and Flyway refused to go on:

```
ERROR: Validate failed: Migrations have failed validation
Detected failed migration to version 3 (add start date and email index).
Please remove any half-completed changes then run repair to fix the schema history.
```

The log of the first attempt, with MySQL's own error, was gone by then: the retry had replaced the Job.

**4. Repair.** I dropped the column by hand and ran `flyway repair`, which removed the failed entry. The history was back at versions 1 and 2.

```
Successfully repaired schema history table `my-app-db`.`flyway_schema_history` (execution time 00:00.045s).
Manual cleanup of the remaining effects of the failed migration may still be required.
```

Argo CD was still retrying the broken release at that moment, and the next attempt would have run the broken file again. The pending operation had to be stopped before it did.

**5. The corrected release.** One change per file: `V3__add_start_date.sql` and `V4__add_email_index.sql`. The Job applied both, and only then did the second replica start:

```
Successfully validated 4 migrations (execution time 00:00.031s)
Current version of schema `my-app-db`: 2
Migrating schema `my-app-db` to version "3 - add start date"
Migrating schema `my-app-db` to version "4 - add email index"
Successfully applied 2 migrations to schema `my-app-db`, now at version v4 (execution time 00:00.111s)

$ kubectl -n my-app get pods
NAME                                   READY   STATUS      RESTARTS   AGE
java-app-db-migrate-7zrm2              0/1     Completed   0          3m42s
java-app-deployment-56b6f86c59-jn5kw   1/1     Running     0          63m
java-app-deployment-56b6f86c59-vxg6v   1/1     Running     0          3m31s
```

**6. Rolling the application back, leaving the schema.** I set the replicas back to one in Git and pushed. The Job ran and had nothing to do, the application went back to one pod, and the schema stayed at version 4:

```
Successfully validated 4 migrations (execution time 00:00.057s)
Current version of schema `my-app-db`: 4
Schema `my-app-db` is up to date. No migration necessary.

$ kubectl -n my-app get pods
NAME                                   READY   STATUS      RESTARTS   AGE
java-app-db-migrate-mlxds              0/1     Completed   0          5m21s
java-app-deployment-56b6f86c59-jn5kw   1/1     Running     0          74m
```

The application still answered with the two columns and the index it knows nothing about:

```
$ curl -s localhost:8081/get-data
[{"name":"Sarah","role":"Full stack developer"},{"name":"Bobby","role":"React developer"},{"name":"Ari","role":"Java developer"},{"name":"Andrea","role":"DevOps engineer"},{"name":"Bruno","role":"IT operations"}]
```

#### On EKS, with the database on RDS

In the `dev` environment of the GitHub Actions and Argo CD version. The application pods run on Fargate, the database is a MySQL 8.4 instance on Amazon RDS.

**7. The environment with RDS.** The plan on the PR had the four RDS resources among `Plan: 91 to add, 0 to change, 0 to destroy.` Claude's summary rated it MEDIUM for the public EKS endpoint and the cost, and confirmed for RDS: not publicly accessible, encrypted, port 3306 from the cluster security group only. The review job itself failed first: the plan text had grown to 2,578 lines and Claude used up its 6 turns reading it, so I raised `--max-turns` to 15.

The first apply created everything but the database:

```
Error: creating RDS DB Instance (dev-myapp-db): operation error RDS: CreateDBInstance, https response error StatusCode: 400, ... api error InvalidParameterValue: The parameter MasterUserPassword is not a valid password because it is shorter than 8 characters.
```

I set a longer password in the repository secret and, in the same PR, stopped installing the MySQL chart when RDS is on. The second run:

```
Apply complete! Resources: 2 added, 0 changed, 2 destroyed.

Outputs:
cluster_endpoint = "https://8BB762D886B8E985752AB4B636C29A8F.gr7.eu-central-1.eks.amazonaws.com"
cluster_name = "dev-myapp-eks-cluster"
rds_endpoint = "dev-myapp-db.crco8ageeqwo.eu-central-1.rds.amazonaws.com"

$ aws rds describe-db-instances --db-instance-identifier dev-myapp-db --region eu-central-1 \
    --query "DBInstances[0].[DBInstanceStatus,EngineVersion,PubliclyAccessible]" --output text
available       8.4.13  False
```

**8. The application against RDS, and a stale password.** I pointed `DB_SERVER` at the endpoint and ran `java-app-gitops`, which pushed `java-app:1.4.0-2`. The three pods went into `Error` and restarted again and again. The Secret in the cluster still held the first password (7 characters): External Secrets had read it at 13:31 UTC, Secrets Manager got the new one at 13:40 UTC, and the next refresh was an hour away. After a forced refresh and new pods:

```
$ kubectl -n my-app annotate externalsecret db-secret force-sync=$(date +%s) --overwrite
$ kubectl -n my-app get secret db-secret -o jsonpath='{.data.DB_PWD}' | base64 -d | wc -c
32
$ kubectl -n my-app delete pod -l app=java-app
$ kubectl get pods -n my-app -w
...
java-app-deployment-84bcd7ddb-fn7lb   1/1     Running             0          44s
java-app-deployment-84bcd7ddb-72bng   1/1     Running             0          45s
java-app-deployment-84bcd7ddb-wdccj   1/1     Running             0          52s

$ curl -s localhost:8081/get-data
[{"name":"Sarah","role":"Full stack developer"},{"name":"Bobby","role":"React developer"},{"name":"Ari","role":"Java developer"},{"name":"Andrea","role":"DevOps engineer"},{"name":"Bruno","role":"IT operations"}]
```

The application had created `team_members` on RDS and filled it. Flyway was not involved yet.

**9. The first release with migrations on RDS.** After the snapshot `dev-myapp-db-before-v4`, one PR turned `migrations` on with the image `java-app-migrations:4` from ECR and set the replicas from three to two. The Job started on Fargate, finished, and only then a pod was removed:

```
$ kubectl get pods -n my-app -w
...
java-app-db-migrate-tth7r             1/1     Running             0          45s
java-app-db-migrate-tth7r             0/1     Completed           0          50s
...
java-app-deployment-84bcd7ddb-wdccj   1/1     Terminating         0          13m

$ kubectl -n my-app logs job/java-app-db-migrate
Flyway OSS Edition 13.15.0 by Redgate
...
Database: jdbc:mysql:******** (MySQL 8.4)
Schema history table `myappdb`.`flyway_schema_history` does not exist yet
Successfully validated 3 migrations (execution time 00:00.097s)
Creating Schema History table `myappdb`.`flyway_schema_history` with baseline ...
Successfully baselined schema with version: 1
Current version of schema `myappdb`: 1
Migrating schema `myappdb` to version "2 - add member email"
Migrating schema `myappdb` to version "3 - add start date"
Migrating schema `myappdb` to version "4 - add email index"
Successfully applied 3 migrations to schema `myappdb`, now at version v4 (execution time 00:00.089s)
```

The same as on Minikube: the table the application had made became version 1, and the three files ran on top of it. Read from a client pod in the cluster:

```
+---------+-----------------------+---------+
| version | description           | success |
+---------+-----------------------+---------+
| 1       | << Flyway Baseline >> |       1 |
| 2       | add member email      |       1 |
| 3       | add start date        |       1 |
| 4       | add email index       |       1 |
+---------+-----------------------+---------+
+-------------------+--------------+------+-----+---------+----------------+
| Field             | Type         | Null | Key | Default | Extra          |
+-------------------+--------------+------+-----+---------+----------------+
| member_id         | int          | NO   | PRI | NULL    | auto_increment |
| member_name       | varchar(255) | YES  |     | NULL    |                |
| member_role       | varchar(255) | YES  |     | NULL    |                |
| member_projects   | varchar(255) | YES  |     | NULL    |                |
| member_email      | varchar(255) | YES  | MUL | NULL    |                |
| member_start_date | date         | YES  |     | NULL    |                |
+-------------------+--------------+------+-----+---------+----------------+
```

**10. One more migration, on a database Flyway already manages.** The everyday case. I took the snapshot `dev-myapp-db-before-v5`, added `V5__add_member_location.sql`, pushed the image with the tag `5`, and released it together with a third replica:

```
$ aws rds describe-db-snapshots --db-instance-identifier dev-myapp-db --snapshot-type manual --region eu-central-1 \
    --query "DBSnapshots[].[DBSnapshotIdentifier,Status,SnapshotCreateTime]" --output text
dev-myapp-db-before-v4	available	2026-12-28T14:05:36.813000+00:00
dev-myapp-db-before-v5	available	2026-12-28T14:23:36.042000+00:00

$ kubectl -n my-app logs job/java-app-db-migrate
Flyway OSS Edition 13.15.0 by Redgate
Database: jdbc:mysql:******** (MySQL 8.4)
Successfully validated 5 migrations (execution time 00:00.117s)
Current version of schema `myappdb`: 4
Migrating schema `myappdb` to version "5 - add member location"
Successfully applied 1 migration to schema `myappdb`, now at version v5 (execution time 00:00.102s)

$ kubectl get pods -n my-app
NAME                                  READY   STATUS      RESTARTS   AGE
java-app-db-migrate-mjhlj             0/1     Completed   0          3m49s
java-app-deployment-84bcd7ddb-72bng   1/1     Running     0          30m
java-app-deployment-84bcd7ddb-fn7lb   1/1     Running     0          30m
java-app-deployment-84bcd7ddb-rrqdw   1/1     Running     0          2m53s
```

The history shows the two releases by their times, and the new column is in the table:

```
+---------+-----------------------+---------+---------------------+
| version | description           | success | installed_on        |
+---------+-----------------------+---------+---------------------+
| 1       | << Flyway Baseline >> |       1 | 2026-12-28 14:15:39 |
| 2       | add member email      |       1 | 2026-12-28 14:15:39 |
| 3       | add start date        |       1 | 2026-12-28 14:15:40 |
| 4       | add email index       |       1 | 2026-12-28 14:15:40 |
| 5       | add member location   |       1 | 2026-12-28 14:29:30 |
+---------+-----------------------+---------+---------------------+
+-------------------+--------------+------+-----+---------+----------------+
| Field             | Type         | Null | Key | Default | Extra          |
+-------------------+--------------+------+-----+---------+----------------+
| member_id         | int          | NO   | PRI | NULL    | auto_increment |
| member_name       | varchar(255) | YES  |     | NULL    |                |
| member_role       | varchar(255) | YES  |     | NULL    |                |
| member_projects   | varchar(255) | YES  |     | NULL    |                |
| member_email      | varchar(255) | YES  | MUL | NULL    |                |
| member_start_date | date         | YES  |     | NULL    |                |
| member_location   | varchar(255) | YES  |     | NULL    |                |
+-------------------+--------------+------+-----+---------+----------------+
```

The application, which knows none of the three new columns, still answered:

```
$ curl -s localhost:8093/get-data
[{"name":"Sarah","role":"Full stack developer"},{"name":"Bobby","role":"React developer"},{"name":"Ari","role":"Java developer"},{"name":"Andrea","role":"DevOps engineer"},{"name":"Bruno","role":"IT operations"}]
```

### Result

On Minikube the whole path works: a migration before the release, a failed migration that stops the release while the old version keeps serving, the repair, and an application rollback that leaves the schema in place. The same pod (`java-app-deployment-56b6f86c59-jn5kw`) served through all of it, 74 minutes without a restart.

On EKS the same Job ran twice against MySQL on Amazon RDS, from an image in ECR, as a PreSync hook on Fargate: first on a database that had a table and no history (baseline, then versions 2 to 4), then one new migration on top (version 5), each after a snapshot. Both times the application changed only after the Job had finished, and it kept answering.

**Destroy.** One run of `terraform-eks` with `action=destroy` removed the environment, the RDS instance included. The cleanup step found three volumes that the MySQL chart of the first apply had left behind, and deleted them before Terraform started:

```
All MySQL volumes deleted.
...
Apply complete! Resources: 0 added, 0 changed, 90 destroyed.
```

The leftovers check afterwards found no EKS cluster, running instance, EBS volume, NAT gateway, Elastic IP, load balancer, VPC, RDS instance, automated backup, DB subnet group, log group or Secrets Manager secret. The cluster's KMS key was `PendingDeletion`. What was left of the database were the two manual snapshots, which Terraform doesn't know; I deleted them with `aws rds delete-db-snapshot`.


