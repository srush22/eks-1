# Orders Platform on AWS EKS: CI/CD, Observability and Self-Healing

[![validate](https://github.com/mihirnarkar/eks-devops-platform/actions/workflows/validate.yml/badge.svg)](https://github.com/mihirnarkar/eks-devops-platform/actions/workflows/validate.yml)

A production-style DevOps platform for a containerised Python microservice (`orders-api`).
It covers the full path from commit to production and back again when things break:

* **Docker**: multi-stage, non-root, read-only-filesystem image with a health check
* **Kubernetes (EKS)**: Helm chart with HPA, PDB, startup/liveness/readiness probes, zero-downtime rolling updates, topology spread, NetworkPolicies, IRSA
* **Jenkins**: declarative pipeline on Kubernetes agents: parallel quality gates, Kaniko build, Trivy scan, ECR push, atomic Helm deploy, smoke tests, manual prod approval, plus a rollback job
* **AWS Lambda**: (1) alarm notifier that posts to Slack and **auto-triggers a Jenkins rollback** with DynamoDB-based cooldown, (2) scheduled **deploy-aware ECR cleanup**
* **CloudWatch**: Container Insights, log metric filters on structured JSON logs, metric-math 5xx-rate alarm, composite alarm, Logs Insights queries, dashboard
* **Terraform**: VPC, EKS, ECR, ElastiCache Redis, IAM/IRSA, SNS, Lambda, EventBridge, DynamoDB, Secrets Manager, CloudWatch

---

## Architecture

```mermaid
flowchart LR
    dev[Developer] -->|git push| gh[GitHub]
    gh -->|webhook| jenkins[Jenkins on EKS<br/>K8s agent pods]

    subgraph CI/CD
      jenkins --> qg[Lint + unit tests<br/>helm lint + tf validate]
      qg --> build[Kaniko build]
      build --> scan[Trivy scan]
      scan --> ecr[(Amazon ECR)]
      ecr --> deploydev[Helm deploy dev<br/>--atomic]
      deploydev --> smoke[Smoke test]
      smoke --> approve{Manual approval}
      approve --> deployprod[Helm deploy prod]
      deployprod --> ssm[(SSM: deployed-tag)]
    end

    subgraph EKS["Amazon EKS (private subnets)"]
      alb[ALB Ingress] --> svc[orders-api Service]
      svc --> pods[orders-api pods<br/>HPA 3-15]
      pods --> redis[(ElastiCache Redis)]
      fb[CloudWatch agent +<br/>Fluent Bit] -.logs/metrics.-> cw
    end
    deployprod --> EKS

    subgraph Observability
      cw[CloudWatch<br/>Logs, Metrics, Dashboard] --> alarms[Alarms<br/>5xx rate, p95, restarts]
      alarms --> sns[SNS alerts topic]
      sns --> notifier[Lambda: alarm_notifier]
      notifier --> slack[Slack]
      notifier -->|remediation=rollback| rb[Jenkins rollback job]
      notifier --> ddb[(DynamoDB cooldown lock)]
      rb --> EKS
    end

    eb[EventBridge cron] --> cleanup[Lambda: ecr_cleanup]
    cleanup -->|keeps deployed tags| ecr
    cleanup --> ssm
```

### Self-healing flow (the interesting part)

```mermaid
sequenceDiagram
    participant App as orders-api (bad release)
    participant ALB
    participant CW as CloudWatch Alarm
    participant SNS
    participant L as Lambda alarm_notifier
    participant D as DynamoDB
    participant J as Jenkins rollback job
    participant K as EKS / Helm
    App->>ALB: 5xx responses
    ALB->>CW: HTTPCode_Target_5XX_Count / RequestCount
    CW->>CW: metric math: 5xx rate > 5% (3 of 5 min)
    CW->>SNS: state ALARM
    SNS->>L: invoke
    L->>CW: read alarm tags (remediation=rollback?)
    L->>D: conditional put (cooldown lock 15 min)
    L->>J: POST buildWithParameters
    J->>K: helm rollback orders-api
    J->>J: update SSM deployed-tag
    L->>L: post Slack message with action taken
```

---

## Repository layout

```
app/                    Flask + Redis microservice, JSON logs, /metrics, probes, tests
helm/orders-api/        Helm chart (Deployment, HPA, PDB, Ingress, NetworkPolicy, Redis for dev)
Jenkinsfile             Main CI/CD pipeline
jenkins/                Rollback pipeline + Kubernetes agent pod template
lambdas/
  alarm_notifier/       SNS -> Slack + auto-rollback with cooldown
  ecr_cleanup/          Deploy-aware ECR image cleanup with dry-run
  tests/                Unit tests with botocore Stubber
terraform/              All AWS infrastructure
scripts/                kind bootstrap, smoke test, load test
docs/interview-guide.md Resume bullets, design decisions, interview Q&A
.github/workflows/      Lightweight validation on every push
```

---

## Run it locally (no AWS needed)

**Prerequisites:** Docker, Python 3.12. For Kubernetes: kind, kubectl, helm.

### 1. Unit tests
```bash
cd app && pip install -r requirements-dev.txt && pytest -q
cd ../lambdas && pip install -r requirements-dev.txt && pytest -q
```

### 2. Docker Compose
```bash
make up
curl localhost:8080/healthz
curl -X POST localhost:8080/orders -H 'Content-Type: application/json' -d '{"item":"laptop","quantity":1}'
curl localhost:8080/orders/<id>
curl localhost:8080/metrics | head
make down
```

### 3. Kubernetes on kind (3 nodes, 2 "zones")
```bash
make kind-up                         # build, load image, helm install, helm test, smoke test
kubectl -n orders-local get pods -o wide
# Zero-downtime rolling update demo
helm upgrade orders-api helm/orders-api -n orders-local -f helm/orders-api/values-kind.yaml --set env.LOG_LEVEL=DEBUG
kubectl -n orders-local rollout status deploy/orders-api
# Rollback demo
helm rollback orders-api -n orders-local
make kind-down
```
To see the HPA scale, enable `autoscaling` in `values-kind.yaml`, then run `scripts/load-test.sh` and `kubectl get hpa -n orders-local -w`.

---

## Deploy to AWS

> Cost warning: EKS control plane, NAT gateway, nodes and ElastiCache cost money (roughly $8-10/day). Run `terraform destroy` when done.

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars   # edit values
terraform init && terraform apply
$(terraform output -raw configure_kubectl)
```

Then:

1. **Install the AWS Load Balancer Controller** with the role from `terraform output lb_controller_role_arn`
   (`helm install aws-load-balancer-controller eks/aws-load-balancer-controller -n kube-system --set clusterName=orders-eks --set serviceAccount.annotations."eks\.amazonaws\.com/role-arn"=<arn>`).
2. **Install Jenkins** in the `jenkins` namespace (official `jenkins/jenkins` Helm chart) with plugins:
   kubernetes, workflow-aggregator, git, pipeline-utility-steps, slack, junit, timestamper.
   Create service account `jenkins-agent` annotated with `terraform output jenkins_agent_role_arn`,
   and ConfigMap `kaniko-ecr-config` containing `{"credsStore":"ecr-login"}`.
3. Create a **multibranch pipeline** pointing at this repo (uses `Jenkinsfile`) and a pipeline job
   **`orders-api-rollback`** using `jenkins/Jenkinsfile.rollback`. Add credential `aws-account-id` (secret text).
4. **Set the alerting secret** (Slack webhook, Jenkins URL, user and API token):
   ```bash
   cat > secret.json <<'JSON'
   {"slack_webhook_url":"https://hooks.slack.com/services/...","jenkins_url":"https://jenkins.example.com",
    "jenkins_user":"alert-bot","jenkins_api_token":"..."}
   JSON
   aws secretsmanager put-secret-value --secret-id orders-api/alerting --secret-string file://secret.json && rm secret.json
   ```
5. Push to `main`. After the first prod deploy, copy the ALB ARN suffix into `alb_arn_suffix` and run `terraform apply` again to enable the ALB alarms and dashboard panels.
6. Turn `ecr_cleanup_dry_run = false` once you have checked the dry-run output in the Lambda logs.

### Try the self-healing loop
In dev, `CHAOS_ENABLED=true` exposes `/chaos/error`, which always returns 500.
Hit it in a loop, watch the 5xx-rate alarm fire, the Slack message arrive, and the Jenkins rollback job start.

---

## Key design decisions

| Decision | Why |
|---|---|
| Kaniko instead of Docker-in-Docker | No privileged pods on the cluster that runs Jenkins agents |
| IRSA everywhere | No static AWS keys in Jenkins or pods |
| `helm upgrade --atomic` | Failed readiness rolls the release back automatically during deploy |
| `maxUnavailable: 0` + `preStop sleep` + readiness on Redis | True zero-downtime rollouts behind the ALB |
| 5xx **rate** via metric math, minimum 20 requests | Raw counts alert falsely at night and miss problems at peak |
| Composite alarm | Page humans only when errors and latency are both bad |
| DynamoDB conditional write as a lock | A flapping alarm can't trigger a rollback storm |
| ECR cleanup reads deployed tags from SSM | Lifecycle policies can't know which image is running; we never delete it |
| Immutable ECR tags `<sha>-<build>` | Every deploy is traceable to a commit and can't be overwritten |

## Resume bullets and interview prep

See **[docs/interview-guide.md](docs/interview-guide.md)**.
