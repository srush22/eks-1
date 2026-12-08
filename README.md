# Orders Platform on AWS: Route53 → ALB → EKS → RDS, with CI/CD, Observability and Self-Healing

<!-- Replace OWNER/REPO with your GitHub path to get a live CI badge -->
[![validate](https://github.com/OWNER/REPO/actions/workflows/validate.yml/badge.svg)](https://github.com/OWNER/REPO/actions/workflows/validate.yml)

A production-style, end-to-end AWS platform for a containerised Python microservice (`orders-api`).
A request travels **Route53 → ALB (HTTPS, ACM) → EKS pods → ElastiCache Redis (cache) → RDS PostgreSQL**,
and a commit travels **GitHub → Jenkins → ECR → Helm → EKS**. When a release breaks, CloudWatch and Lambda roll it back.

* **Networking**: 3-tier VPC across 3 AZs (public: ALBs, private: EKS nodes + Redis, isolated: RDS with no internet route)
* **DNS and TLS**: Route53 hosted zone, ACM certificate validated through DNS, ExternalDNS creating records from Ingress hosts, HTTP→HTTPS redirect
* **Database**: RDS PostgreSQL 16 (encrypted, TLS enforced, automated backups, storage autoscaling, optional Multi-AZ, slow-query logging), password generated and rotated in Secrets Manager and synced into Kubernetes by **External Secrets** via IRSA; versioned, advisory-locked schema migrations in an init container

* **Docker**: multi-stage, non-root, read-only-filesystem image with a health check
* **Kubernetes (EKS)**: Helm chart with HPA, PDB, startup/liveness/readiness probes, zero-downtime rolling updates, topology spread, NetworkPolicies, IRSA
* **Jenkins**: declarative pipeline on Kubernetes agents: parallel quality gates, Kaniko build, Trivy scan, ECR push, atomic Helm deploy, smoke tests, manual prod approval, plus a rollback job
* **AWS Lambda**: (1) alarm notifier that posts to Slack and **auto-triggers a Jenkins rollback** with DynamoDB-based cooldown, (2) scheduled **deploy-aware ECR cleanup**
* **CloudWatch**: Container Insights, log metric filters on structured JSON logs, metric-math 5xx-rate alarm, composite alarm, Logs Insights queries, dashboard
* **Terraform**: VPC, EKS, ECR, RDS, ElastiCache, Route53, ACM, IAM/IRSA, SNS, Lambda, EventBridge, DynamoDB, Secrets Manager, CloudWatch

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

    user[User] -->|https://api.domain| r53[Route53]
    r53 --> alb[ALB + ACM cert<br/>public subnets]
    subgraph EKS["Amazon EKS (private subnets)"]
      alb --> svc[orders-api Service]
      svc --> pods[orders-api pods<br/>HPA 3-15<br/>init: migrations]
      eso[External Secrets] -->|K8s Secret| pods
      xdns[ExternalDNS] -.records.-> r53
      fb[CloudWatch agent +<br/>Fluent Bit] -.logs/metrics.-> cw
    end
    pods --> redis[(ElastiCache Redis<br/>cache)]
    pods --> rds[(RDS PostgreSQL<br/>isolated subnets)]
    rds -.master secret.-> sm[(Secrets Manager)]
    sm --> eso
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
app/                    Flask API: Postgres (SQLAlchemy), Redis cache, migrations, JSON logs, /metrics, tests
helm/orders-api/        Helm chart (Deployment + migrate init container, HPA, PDB, HTTPS Ingress,
                        ExternalSecret, NetworkPolicies, dev-only Postgres and Redis)
Jenkinsfile             Main CI/CD pipeline
jenkins/                Rollback pipeline + Kubernetes agent pod template
lambdas/
  alarm_notifier/       SNS -> Slack + auto-rollback with cooldown
  ecr_cleanup/          Deploy-aware ECR image cleanup with dry-run
  tests/                Unit tests with botocore Stubber
terraform/              All AWS infrastructure
k8s/                    Cluster add-ons (gp3 StorageClass, Kaniko ECR config)
scripts/                kind bootstrap, smoke test, load test
docs/interview-guide.md Resume bullets, design decisions, interview Q&A
.github/workflows/      Lightweight validation on every push
```

---

## Run it locally (no AWS needed)

> Full walkthrough with every command, local and AWS: **[docs/setup-guide.md](docs/setup-guide.md)**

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

> Every step, with commands and checks, is in **[docs/setup-guide.md](docs/setup-guide.md)** (Part B: VPC → EKS → RDS/Redis → Route53/ACM → controllers → app → Jenkins → alerting → teardown).

> Cost warning: EKS, NAT gateway, nodes, RDS, ElastiCache and ALBs cost roughly **$10-12/day**, plus a domain (~$3-15/year). Tear it down when you finish practising.

In short:

1. `terraform apply` in stages: VPC, then EKS, then everything else (RDS, Redis, Route53/ACM, Lambdas, CloudWatch).
2. Install the cluster controllers: AWS Load Balancer Controller, External Secrets Operator, ExternalDNS.
3. Fill `helm/orders-api/values-prod.yaml` from `terraform output` (RDS address, secret ARN, IRSA role, cert ARN, hostname).
4. Push the first image to ECR and `helm upgrade --install` dev and prod; open `https://api.<your-domain>/readyz`.
5. Install Jenkins with `jenkins/values.yaml`, create the multibranch pipeline and the `orders-api-rollback` job; from then on, pushes to `main` deploy.
6. Store the Slack/Jenkins alerting secret, set `alb_arn_suffix`, re-apply, and test the auto-rollback with `aws cloudwatch set-alarm-state`.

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
| RDS in isolated subnets, SG allows only EKS nodes | The database has no route to or from the internet |
| `manage_master_user_password` + External Secrets | The DB password is never in Git, Terraform state or Jenkins, and rotation flows into pods automatically |
| Postgres = source of truth, Redis = cache | Redis outage degrades latency only; `/readyz` requires the DB, not the cache |
| Migrations in an init container with an advisory lock | Schema is ready before the app starts; parallel pods don't race; Helm pre-install hooks can't see the chart's own Secrets |
| ExternalDNS + ACM DNS validation | DNS and certificates are automated; no manual records to forget |

## Resume bullets and interview prep

See **[docs/interview-guide.md](docs/interview-guide.md)**.
