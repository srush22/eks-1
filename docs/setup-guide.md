# Step-by-step setup guide

Part A runs everything on your laptop for free (API + PostgreSQL + Redis). Part B builds the full stack on a real AWS account, starting with the VPC: VPC → EKS → RDS and ElastiCache → Route53 and ACM → controllers → app → Jenkins → alerting.
Do Part A first: once it works locally, AWS problems are only AWS problems.

Commands assume Linux, macOS or WSL2 on Windows, run from the repository root unless a step says otherwise.

---

# Part A: Local

## A1. Install tools

| Tool | Check | Used for |
|---|---|---|
| Git | `git --version` | |
| Python 3.12 | `python3 --version` | unit tests |
| Docker Desktop / Docker Engine | `docker version` | images, compose, kind |
| kind | `kind version` | local Kubernetes |
| kubectl | `kubectl version --client` | |
| Helm 3 | `helm version` | |

## A2. Get the code and run the unit tests

```bash
unzip eks-devops-platform.zip && cd eks-devops-platform     # or: git clone <your repo>
python3 -m venv .venv && source .venv/bin/activate
pip install -r app/requirements-dev.txt -r lambdas/requirements-dev.txt
(cd app && pytest -q && flake8 src tests)                    # 11 tests
(cd lambdas && pytest -q && flake8 --max-line-length 110 .)  # 10 tests
```
What you're proving: the API logic and both Lambdas work without AWS (the Lambda tests fake AWS with `botocore.Stubber`).

## A3. Run the app with Docker Compose

```bash
docker compose up --build -d
docker compose ps -a                    # postgres + redis healthy, migrate "Exited (0)", orders-api up
docker compose logs migrate             # "applied this run: ['001_create_orders', ...]"
curl localhost:8080/healthz
curl localhost:8080/readyz
curl -s -X POST localhost:8080/orders -H 'Content-Type: application/json' -d '{"item":"laptop","quantity":2}'
curl -i localhost:8080/orders/<id-from-above>   # X-Cache: MISS (read from Postgres)
curl -i localhost:8080/orders/<id-from-above>   # X-Cache: HIT  (served from Redis)
curl localhost:8080/orders?limit=5
curl localhost:8080/stats
docker compose exec postgres psql -U orders -c "select * from orders;" -c "select * from schema_migrations;"
curl localhost:8080/metrics | head -20
docker compose logs orders-api | tail   # one JSON line per request
```
Failure experiments (the liveness vs readiness and graceful-degradation points you'll explain in interviews):
- `docker compose stop redis`: `/readyz` still returns 200 with `"cache": "degraded"`, and orders still work (every read is a cache MISS). `docker compose start redis`.
- `docker compose stop postgres`: `/readyz` returns **503** while `/healthz` still returns 200. Kubernetes would take the pod out of the Service without restarting it. `docker compose start postgres`.

Also inspect the image: `docker image ls orders-api` (small), `docker run --rm --entrypoint id eks-devops-platform-orders-api` (uid 10001, not root).

Clean up: `docker compose down -v`.

## A4. Deploy to Kubernetes on kind

```bash
./scripts/kind-up.sh
```
The script creates a 3-node cluster (one control plane, two workers labelled as two zones), builds the image, loads it into kind, installs metrics-server, installs the Helm chart with `values-kind.yaml`, then runs `helm test` and the smoke test.

Look around:
```bash
kubectl -n orders-local get deploy,pods,svc -o wide        # pods spread across both workers
kubectl -n orders-local describe deploy orders-api         # probes, strategy, security context
kubectl -n orders-local logs deploy/orders-api | tail
helm -n orders-local history orders-api
```

Rolling update with zero downtime (run the watch in a second terminal):
```bash
kubectl -n orders-local get pods -w
helm upgrade orders-api helm/orders-api -n orders-local -f helm/orders-api/values-kind.yaml --set env.LOG_LEVEL=DEBUG
kubectl -n orders-local rollout status deploy/orders-api
```
New pods come up and go Ready before old ones terminate (`maxUnavailable: 0`).

Rollback:
```bash
helm -n orders-local rollback orders-api
helm -n orders-local history orders-api
```

Database and migrations:
```bash
kubectl -n orders-local logs deploy/orders-api -c migrate          # the init container's migration log
kubectl -n orders-local exec -it orders-api-postgres-0 -- psql -U orders -c "select * from schema_migrations;"
```

Readiness vs liveness on Kubernetes (the dev Postgres has no persistent volume, so its data resets):
```bash
kubectl -n orders-local scale statefulset/orders-api-postgres --replicas=0
kubectl -n orders-local get pods        # API pods go 0/1 READY but RESTARTS stays 0
kubectl -n orders-local scale statefulset/orders-api-postgres --replicas=1
kubectl -n orders-local rollout restart deploy/orders-api   # re-runs migrations on the fresh DB
```

HPA scaling:
```bash
helm upgrade orders-api helm/orders-api -n orders-local -f helm/orders-api/values-kind.yaml --set autoscaling.enabled=true
kubectl -n orders-local get hpa -w      # terminal 1
./scripts/load-test.sh orders-local     # terminal 2, Ctrl+C to stop
```
Replicas go up within a minute or two, and come down slowly (5-minute stabilisation window).

Clean up: `kind delete cluster --name orders-local`.

---

# Part B: AWS (from the VPC onwards)

What you'll end up with:

```
https://api.<domain>  ─ Route53 ─ ALB (ACM cert, public subnets)
                                   └─ EKS pods (private subnets) ─┬─ ElastiCache Redis (private subnets)
                                                                 └─ RDS PostgreSQL (isolated subnets)
```

> **Cost:** EKS control plane, 2x t3.medium nodes, one NAT gateway, RDS db.t4g.micro, 2x ElastiCache t4g.micro and two ALBs come to roughly **$10-12 per day**. Build it, take screenshots, practise, then destroy it (B16). Set a budget alert first (B0).

Region used throughout: `ap-south-1` (Mumbai). Change it in `terraform.tfvars`, the `Jenkinsfile`, `jenkins/Jenkinsfile.rollback` and `helm/orders-api/values.yaml` (`externalSecrets.region`) if you use another.

## B0. Prepare the AWS account and a domain

1. Sign in as root once, enable MFA on root, then create an IAM user (or IAM Identity Center user) with `AdministratorAccess` for this project. Don't use root keys.
2. Billing > Budgets > create a monthly cost budget (for example $40) with an email alert.
3. **Domain (for Route53 + HTTPS).** Easiest: Route53 > Registered domains > Register (a `.click` or `.link` domain is about $3-5/year). Route53 creates the hosted zone for you, so you'll use `create_hosted_zone = false`. If your domain is with another registrar, use `create_hosted_zone = true` and copy the name servers in B5.
   No domain? Leave `domain_name` empty: everything works over plain HTTP on the ALB's DNS name, and you skip the DNS/TLS steps.
4. Install and configure the tools:
   ```bash
   aws --version            # aws-cli/2.x
   terraform -version       # >= 1.6
   kubectl version --client && helm version
   aws configure            # access key, secret, region ap-south-1, output json
   aws sts get-caller-identity
   export AWS_REGION=ap-south-1
   export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
   ```

## B1. Remote Terraform state (recommended)

```bash
aws s3api create-bucket --bucket orders-platform-tfstate-$ACCOUNT_ID \
  --create-bucket-configuration LocationConstraint=$AWS_REGION
aws s3api put-bucket-versioning --bucket orders-platform-tfstate-$ACCOUNT_ID \
  --versioning-configuration Status=Enabled
aws s3api put-public-access-block --bucket orders-platform-tfstate-$ACCOUNT_ID \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws dynamodb create-table --table-name orders-platform-tflock \
  --attribute-definitions AttributeName=LockID,AttributeType=S \
  --key-schema AttributeName=LockID,KeyType=HASH --billing-mode PAY_PER_REQUEST
```
Then uncomment the `backend "s3"` block in `terraform/versions.tf` and put your account ID in the bucket name.

## B2. Configure and initialise Terraform

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
# edit: alert_email, domain_name = "yourdomain.com", create_hosted_zone = false (Route53-registered domain)
terraform init
terraform fmt -recursive
terraform validate
```

We apply in stages so you can see and verify each layer. (A single `terraform apply` also works.)

## B3. Stage 1: VPC (3 tiers x 3 AZs)

```bash
terraform plan  -target=module.vpc
terraform apply -target=module.vpc
```
Creates the VPC `10.20.0.0/16` with three subnet tiers in each of 3 AZs:

| Tier | CIDRs | What lives there | Route to internet |
|---|---|---|---|
| Public | 10.20.48.0/24 - .50.0/24 | ALBs, NAT gateway | Internet gateway |
| Private | 10.20.0.0/20 - .32.0/20 | EKS nodes and pods, ElastiCache | Outbound only, via NAT |
| Database | 10.20.64.0/24 - .66.0/24 | RDS | **None** |

Plus the RDS DB subnet group and the `kubernetes.io/role/elb` tags the load balancer controller needs.

Verify:
```bash
VPC_ID=$(terraform output -raw vpc_id)
aws ec2 describe-subnets --filters Name=vpc-id,Values=$VPC_ID \
  --query 'Subnets[].[Tags[?Key==`Name`]|[0].Value,AvailabilityZone,CidrBlock]' --output table
aws ec2 describe-route-tables --filters Name=vpc-id,Values=$VPC_ID \
  --query 'RouteTables[].[Tags[?Key==`Name`]|[0].Value,Routes[].GatewayId|join(`,`,@),Routes[].NatGatewayId|join(`,`,@)]' --output table
```
The database route table should have only the `local` route.

## B4. Stage 2: EKS cluster (about 15 minutes)

```bash
terraform apply -target=module.eks -target=aws_cloudwatch_log_group.application
```
Creates: EKS control plane (API/audit logs to CloudWatch), managed node group (2x t3.medium), OIDC provider for IRSA, add-ons (CoreDNS, kube-proxy, VPC CNI, **CloudWatch Observability** for Container Insights, **EBS CSI driver**), and the IAM roles they depend on, including the Jenkins agent role and the ECR repository it pushes to.

Verify:
```bash
$(terraform output -raw configure_kubectl)
kubectl get nodes -o wide                         # 2 nodes Ready, private IPs
kubectl get pods -n amazon-cloudwatch             # cloudwatch-agent + fluent-bit running
kubectl get pods -n kube-system | grep ebs-csi
kubectl apply -f ../k8s/storageclass-gp3.yaml     # default StorageClass for Jenkins' volume
```
If the apply fails saying the log group `/aws/containerinsights/orders-eks/application` already exists, import it and re-run:
`terraform import aws_cloudwatch_log_group.application /aws/containerinsights/orders-eks/application`

## B5. Stage 3: data, DNS and everything else (about 20 minutes)

```bash
terraform apply
terraform output
```
Creates:
- **RDS PostgreSQL 16** in the database subnets: encrypted gp3 storage with autoscaling, 7-day backups, TLS forced, slow queries (>500 ms) and connections logged to CloudWatch, enhanced monitoring. Its security group accepts 5432 only from the EKS node security group. The master password is generated by RDS and stored in **Secrets Manager**.
- **ElastiCache Redis** (2 nodes, multi-AZ) as the cache.
- **Route53 + ACM** (if `domain_name` is set): one certificate for `api.<domain>` and `jenkins.<domain>`, validated automatically with DNS records. With `create_hosted_zone = true`, set the `hosted_zone_name_servers` output as your domain's name servers at the registrar now, or validation waits forever.
- IRSA roles for **orders-api** (read only the DB secret) and **ExternalDNS** (change only your zone).
- SNS alerts topic, alerting secret (empty), DynamoDB lock table, SQS DLQ, both Lambdas, the nightly EventBridge schedule, log metric filters, alarms (app, pods, nodes, RDS), Logs Insights queries and the dashboard.

Confirm the SNS email subscription from your inbox.

Verify the database is private and the secret exists:
```bash
aws rds describe-db-instances --db-instance-identifier orders-prod-postgres \
  --query 'DBInstances[0].[DBInstanceStatus,PubliclyAccessible,StorageEncrypted,MultiAZ,Endpoint.Address]'
aws secretsmanager describe-secret --secret-id $(terraform output -raw rds_secret_arn) --query '[Name,RotationEnabled]'
aws acm describe-certificate --certificate-arn $(terraform output -raw acm_certificate_arn) --query Certificate.Status   # ISSUED
```

## B6. Push the first image to ECR by hand

```bash
cd ..
ECR=$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com
aws ecr get-login-password | docker login --username AWS --password-stdin $ECR
docker build -t $ECR/orders-api:v0.1.0 --build-arg APP_VERSION=v0.1.0 app
docker push $ECR/orders-api:v0.1.0
aws ecr describe-images --repository-name orders-api --query 'imageDetails[].imageTags'
```
On Apple Silicon add `--platform linux/amd64` to `docker build`; the nodes are x86. Tags are immutable, so pushing `v0.1.0` twice is rejected on purpose.

## B7. Install the cluster controllers

```bash
TF="terraform -chdir=terraform output -raw"

# 1. AWS Load Balancer Controller: turns Ingresses into ALBs
helm repo add eks https://aws.github.io/eks-charts
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller -n kube-system \
  --set clusterName=orders-eks --set vpcId=$($TF vpc_id) --set region=$AWS_REGION \
  --set serviceAccount.create=true --set serviceAccount.name=aws-load-balancer-controller \
  --set serviceAccount.annotations."eks\.amazonaws\.com/role-arn"=$($TF lb_controller_role_arn)

# 2. External Secrets Operator: syncs AWS Secrets Manager -> Kubernetes Secrets
helm repo add external-secrets https://charts.external-secrets.io
helm upgrade --install external-secrets external-secrets/external-secrets \
  -n external-secrets --create-namespace --set installCRDs=true

# 3. ExternalDNS: creates Route53 records from Ingress hosts (skip without a domain)
helm repo add external-dns https://kubernetes-sigs.github.io/external-dns/
helm upgrade --install external-dns external-dns/external-dns -n external-dns --create-namespace \
  --set provider.name=aws --set policy=upsert-only --set txtOwnerId=orders-eks \
  --set "domainFilters[0]=yourdomain.com" \
  --set serviceAccount.name=external-dns \
  --set serviceAccount.annotations."eks\.amazonaws\.com/role-arn"=$($TF external_dns_role_arn)

helm repo update
kubectl -n kube-system rollout status deploy/aws-load-balancer-controller
kubectl -n external-secrets get pods
kubectl get crd | grep external-secrets.io
kubectl -n external-dns logs deploy/external-dns | tail -3
```
The orders chart uses the `external-secrets.io/v1` API, so use a current External Secrets release (0.17 or later; v1beta1 was removed).

## B8. Fill in the prod values and deploy with Helm (by hand)

Edit `helm/orders-api/values-prod.yaml` and replace every `REPLACE_WITH_...` with the matching output:
```bash
TF="terraform -chdir=terraform output -raw"
echo "orders_api_role_arn = $($TF orders_api_role_arn)"
echo "rds_address         = $($TF rds_address)"
echo "rds_secret_arn      = $($TF rds_secret_arn)"
echo "redis_endpoint      = $($TF redis_endpoint)"
echo "acm_certificate_arn = $($TF acm_certificate_arn)"
```
Also set `ingress.host: api.yourdomain.com` and `ingress.certificateArn` (leave both empty without a domain). Commit the change: Jenkins deploys from this file later. None of these values are secrets.

Deploy dev (in-cluster Postgres and Redis) and prod (RDS, ElastiCache, External Secrets):
```bash
for ENV in dev prod; do
  helm upgrade --install orders-api helm/orders-api -n orders-$ENV --create-namespace \
    -f helm/orders-api/values.yaml -f helm/orders-api/values-$ENV.yaml \
    --set image.repository=$ECR/orders-api --set image.tag=v0.1.0 --atomic --wait --timeout 8m
  aws ssm put-parameter --name /orders-api/$ENV/deployed-tag --value v0.1.0 --type String --overwrite
done
```

Check the prod wiring layer by layer:
```bash
kubectl -n orders-prod get secretstore,externalsecret     # STATUS Valid / SecretSynced
kubectl -n orders-prod get secret orders-api-db           # created by External Secrets
kubectl -n orders-prod logs deploy/orders-api -c migrate  # migrations applied on RDS
kubectl -n orders-prod get pods,hpa,pdb,ingress
./scripts/smoke-test.sh orders-api orders-prod
```

Connect to RDS from inside the cluster (it is unreachable from your laptop by design):
```bash
kubectl -n orders-prod run psql --rm -it --restart=Never --image=postgres:16-alpine \
  --env PGPASSWORD="$(kubectl -n orders-prod get secret orders-api-db -o jsonpath='{.data.password}' | base64 -d)" \
  -- psql "host=$($TF rds_address) user=orders_admin dbname=orders sslmode=require" \
  -c "select count(*) from orders;" -c "select * from schema_migrations;"
```

Through DNS and HTTPS (the ALB takes 2-3 minutes, the DNS record about a minute after that):
```bash
kubectl -n external-dns logs deploy/external-dns | grep api.          # "Desired change: CREATE api.yourdomain.com A"
dig +short api.yourdomain.com
curl -I http://api.yourdomain.com/healthz                              # 301 -> https
curl https://api.yourdomain.com/readyz                                 # {"checks":{"cache":"ok","database":"ok"},...}
curl -s -X POST https://api.yourdomain.com/orders -H 'Content-Type: application/json' -d '{"item":"from-aws","quantity":1}'
```
Without a domain: `ALB=$(kubectl -n orders-prod get ingress orders-api -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')` and use `http://$ALB`.

## B9. Turn on the ALB alarms and dashboard panels

```bash
ALB=$(kubectl -n orders-prod get ingress orders-api -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
ALB_SUFFIX=$(aws elbv2 describe-load-balancers \
  --query "LoadBalancers[?DNSName=='$ALB'].LoadBalancerArn" --output text | sed 's#.*:loadbalancer/##')
echo $ALB_SUFFIX                                       # app/k8s-orders-xxxx/yyyy
echo "alb_arn_suffix = \"$ALB_SUFFIX\"" >> terraform/terraform.tfvars
terraform -chdir=terraform apply
```
This adds the 5xx-rate alarm (tagged `remediation=rollback`), the p95 latency alarm, the composite alarm and the ALB widgets.
The Ingress uses `group.name: orders`, so the ALB stays the same across redeploys.

## B10. Jenkins on EKS

```bash
kubectl create namespace jenkins
kubectl apply -f k8s/kaniko-ecr-config.yaml
helm repo add jenkins https://charts.jenkins.io && helm repo update
helm upgrade --install jenkins jenkins/jenkins -n jenkins -f jenkins/values.yaml \
  --set serviceAccountAgent.annotations."eks\.amazonaws\.com/role-arn"=$($TF jenkins_agent_role_arn) \
  --set controller.ingress.hostName=jenkins.yourdomain.com \
  --set controller.ingress.annotations."alb\.ingress\.kubernetes\.io/certificate-arn"=$($TF acm_certificate_arn) \
  --set-string controller.ingress.annotations."alb\.ingress\.kubernetes\.io/listen-ports"='[{"HTTPS":443}]'
kubectl -n jenkins rollout status statefulset/jenkins --timeout=10m
kubectl -n jenkins get secret jenkins -o jsonpath='{.data.jenkins-admin-password}' | base64 -d; echo
```
Open `https://jenkins.yourdomain.com` (ExternalDNS creates the record). Without a domain, drop the last three `--set` lines and use the ingress hostname: `kubectl -n jenkins get ingress jenkins`.
Lock the UI to your IP by setting `alb.ingress.kubernetes.io/inbound-cidrs` in `jenkins/values.yaml` to `<your-ip>/32` (`curl ifconfig.me`) and re-running the helm command. Open it back up only while you test the auto-rollback in B13.

In the Jenkins UI:
1. **Manage Jenkins > Clouds > kubernetes**: the chart already configured it. Set "Jenkins URL" to `http://jenkins.jenkins.svc.cluster.local:8080` if it's empty.
2. **Manage Jenkins > Credentials > (global) > Add**:
   - `aws-account-id`: Secret text, value = your 12-digit account ID
   - a GitHub username + personal access token (if the repo is private)
3. **Manage Jenkins > System > Slack**: workspace + token credential (from a Slack app with `chat:write`) and a default channel. Without it, `slackSend` in the `post` blocks will error; delete those lines if you skip Slack.
4. **New Item > Multibranch Pipeline** named `orders-api`: Branch source GitHub, your repo, "Scan Multibranch Pipeline Triggers" every 1 minute (or a GitHub webhook to `https://jenkins.yourdomain.com/github-webhook/`). Script path: `Jenkinsfile`.
5. **New Item > Pipeline** named exactly `orders-api-rollback`: "Pipeline script from SCM", same repo, script path `jenkins/Jenkinsfile.rollback`. Run it once so Jenkins learns its parameters.
6. **People > admin > Configure > API Token > Add new token**: copy it for B12. (Better: create a separate `alert-bot` user with only Build permission.)
7. **Manage Jenkins > Security**: create a group/user named `release-managers` for the prod approval step, or change `submitter:` in the `Jenkinsfile` to your username.

## B11. Run the pipeline end to end

Push a commit to `main` (or "Scan Multibranch Pipeline Now"). Watch the stages:
parallel quality gates, Kaniko build, Trivy scan, ECR push, Helm deploy to dev, smoke test, approval, prod deploy.
Each new pod runs the migrate init container against RDS before it starts. Afterwards:
```bash
aws ssm get-parameters-by-path --path /orders-api/ --recursive --query 'Parameters[].[Name,Value]' --output table
helm -n orders-prod history orders-api
curl https://api.yourdomain.com/healthz        # "version" is the new image tag
```

## B12. Alerting secret (Slack + Jenkins)

```bash
cat > secret.json <<'JSON'
{"slack_webhook_url":"https://hooks.slack.com/services/XXX/YYY/ZZZ",
 "jenkins_url":"https://jenkins.yourdomain.com",
 "jenkins_user":"admin",
 "jenkins_api_token":"<token from B10 step 6>"}
JSON
aws secretsmanager put-secret-value --secret-id orders-api/alerting --secret-string file://secret.json
rm secret.json
```
(Create the Slack webhook in your Slack app under "Incoming Webhooks".)

## B13. Test the self-healing loop

**Quick test, no traffic needed.** Force the alarm into ALARM:
```bash
aws cloudwatch set-alarm-state --alarm-name orders-api-prod-5xx-rate \
  --state-value ALARM --state-reason "manual test of auto-rollback"
aws logs tail /aws/lambda/orders-prod-alarm-notifier --follow
```
Expect: a Slack message saying "triggered Jenkins rollback", a new `orders-api-rollback` build in Jenkins, and `helm -n orders-prod history orders-api` showing a rollback revision. Run `set-alarm-state` again within 15 minutes: Slack says the rollback was **skipped** (DynamoDB cooldown).

**Realistic test.** Prod has chaos disabled, so make a bad release: deploy prod with `--set env.CHAOS_ENABLED=true`, then
```bash
for i in $(seq 1 3000); do curl -s -o /dev/null https://api.yourdomain.com/chaos/error; curl -s -o /dev/null https://api.yourdomain.com/healthz; done
```
After about 3-5 minutes the 5xx-rate alarm fires and the same chain runs.

## B14. Database operations to practise

- **Point-in-time restore**: RDS console > the instance > Actions > Restore to point in time, as a new instance. That's how you'd recover from a bad migration or a deleted table.
- **Snapshot**: `aws rds create-db-snapshot --db-instance-identifier orders-prod-postgres --db-snapshot-identifier orders-manual-1`.
- **Password rotation** (RDS also does this by itself every 7 days): Secrets Manager > the `rds!db-...` secret > Rotate secret immediately. External Secrets refreshes the Kubernetes Secret within `refreshInterval` (5m; to sync now: `kubectl -n orders-prod annotate externalsecret orders-api-db force-sync=$(date +%s) --overwrite`). The kubelet updates the mounted password file in place, and the app reads it for every new DB connection, so **no restart is needed**. Check with `kubectl -n orders-prod exec deploy/orders-api -- cat /var/run/secrets/db/password` before and after.
- **Multi-AZ failover** (set `db_multi_az = true` and apply first): `aws rds reboot-db-instance --db-instance-identifier orders-prod-postgres --force-failover` while watching `/readyz`; pods reconnect thanks to `pool_pre_ping`.
- **Slow queries**: run `select pg_sleep(1);` a few times through the psql pod (B8), then look at `/aws/rds/instance/orders-prod-postgres/postgresql` and the "Slow queries" dashboard panel.

## B15. Explore CloudWatch (take screenshots for the README)

- **Dashboards > orders-api-prod**: requests, 5xx, latency p50/p95/p99, pod CPU/memory, running pods, error logs, RDS CPU/connections/latency, slow queries, alarm status (`terraform output dashboard_url`).
- **Container Insights > Performance monitoring**: cluster, node, pod views.
- **Logs Insights**: Queries > Saved > `orders-api/slowest-requests` and `orders-api/5xx-by-path`.
- **Alarms**: open the 5xx-rate alarm and look at the metric-math expression and its `remediation` tag; the RDS alarms.
- **ECR cleanup Lambda** (dry run by default):
  ```bash
  aws lambda invoke --function-name orders-prod-ecr-cleanup --payload '{"dry_run": true}' \
    --cli-binary-format raw-in-base64-out out.json && cat out.json
  ```
  It lists the protected deployed tags and how many images it would delete. Set `ecr_cleanup_dry_run = false` and apply when you trust it.

## B16. Tear down (do this, or it keeps billing)

Order matters: delete the Kubernetes things that created AWS resources (ALBs, DNS records, EBS volumes) before Terraform removes the VPC, or the destroy hangs.
```bash
helm -n orders-prod uninstall orders-api
helm -n orders-dev uninstall orders-api
helm -n jenkins uninstall jenkins
kubectl delete namespace jenkins orders-prod orders-dev     # removes Jenkins' EBS volume
sleep 120                                                     # let the controller delete the ALBs
aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName'   # should be empty
helm -n external-dns uninstall external-dns                   # upsert-only policy leaves records: delete api./jenkins. A and TXT records in Route53
helm -n external-secrets uninstall external-secrets
helm -n kube-system uninstall aws-load-balancer-controller

# ECR repo must be empty to be destroyed
aws ecr batch-delete-image --repository-name orders-api \
  --image-ids "$(aws ecr list-images --repository-name orders-api --query 'imageIds[*]' --output json)"
terraform -chdir=terraform destroy
```
With `db_deletion_protection = false` (the default here) RDS is deleted without a final snapshot. Leave the state bucket, the lock table and your domain's hosted zone (about $0.50/month) so you can rebuild later with B2 to B15.

---

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Pods `ImagePullBackOff` on EKS | Wrong image repo/tag, or image built on ARM. Check `kubectl describe pod`; rebuild with `--platform linux/amd64`. |
| Pods `0/1 Ready` in prod | Redis host wrong in `values-prod.yaml`. `kubectl logs` shows `redis not reachable`. |
| Ingress has no address | LB controller not running, or public subnets missing the `kubernetes.io/role/elb` tag. `kubectl -n kube-system logs deploy/aws-load-balancer-controller`. |
| Jenkins pod stuck `Pending` | No default StorageClass or EBS CSI driver missing. `kubectl get sc`, apply `k8s/storageclass-gp3.yaml`. |
| Kaniko push `401/403` to ECR | Agent pod isn't using the `jenkins-agent` SA or the role annotation is wrong. `kubectl -n jenkins get sa jenkins-agent -o yaml`. |
| `helm upgrade` fails with "Unauthorized" in Jenkins | The Jenkins agent role has no EKS access entry. Check `aws eks list-access-entries --cluster-name orders-eks`. |
| Alarm fires but no rollback | Lambda logs: secret not set, Jenkins URL blocked by `inbound-cidrs`, or job name isn't `orders-api-rollback`. |
| `terraform destroy` hangs on subnets | An ALB or ENI still exists: see B16 order. |
| ExternalSecret `SecretSyncedError` | `kubectl -n orders-prod describe externalsecret orders-api-db`. Usually the ServiceAccount role annotation or `remoteSecret` ARN in `values-prod.yaml` is wrong, or the region differs. |
| Pods stuck `Init:0/1` | The migrate init container can't reach RDS: `kubectl logs <pod> -c migrate`. Check the RDS security group allows the node SG and `database.host` is the RDS address. |
| `password authentication failed` after a rotation | The Kubernetes Secret hasn't refreshed yet: force-sync the ExternalSecret (B14). The kubelet can take up to about a minute more to update the mounted file. |
| ACM certificate stuck `PENDING_VALIDATION` | New hosted zone whose name servers weren't set at the registrar (B5). `dig NS yourdomain.com` must show the Route53 servers. |
| No DNS record for `api.` | `kubectl -n external-dns logs deploy/external-dns`: wrong `domainFilters`, role annotation, or the Ingress has no `host`. |
