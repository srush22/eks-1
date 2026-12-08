# Interview guide

How to talk about this project for a DevOps role at the 3+ years level.
Make it yours: change numbers to what you actually measured, and be ready to open any file and explain it.

## Resume bullets (pick 4-6)

- Designed and built an end-to-end AWS platform with **Terraform**: 3-tier multi-AZ VPC, **EKS**, **RDS PostgreSQL**, ElastiCache, **Route53** + ACM, ALB ingress, IAM/IRSA, Lambda, SNS, EventBridge and CloudWatch, applied in stages and fully reproducible.
- Secured the data tier: RDS in isolated subnets reachable only from EKS nodes, TLS enforced, encrypted storage, automated backups with point-in-time restore; DB credentials generated and rotated by RDS in **Secrets Manager** and synced to pods via **External Secrets** + IRSA, with zero-restart password rotation.
- Automated DNS and TLS with **ExternalDNS** and DNS-validated **ACM** certificates, serving the API over HTTPS on a custom domain with HTTP→HTTPS redirect.
- Implemented safe schema changes: versioned migrations run in a Kubernetes init container with a Postgres advisory lock, following backward-compatible (expand/contract) rules so rolling updates and rollbacks never break.

- Built an end-to-end CI/CD platform on **AWS EKS** with a **Jenkins** declarative pipeline running on ephemeral Kubernetes agents (parallel lint/test/IaC validation, Kaniko build, Trivy scan, ECR push, Helm deploy, smoke test, manual prod gate).
- Designed a **self-healing release process**: CloudWatch 5xx-rate alarm -> SNS -> **AWS Lambda** that notifies Slack and triggers an automated Helm rollback via Jenkins, with a DynamoDB cooldown lock to prevent rollback storms.
- Achieved **zero-downtime deployments** using rolling updates (`maxUnavailable: 0`), startup/liveness/readiness probes, preStop hooks, PodDisruptionBudgets and `helm --atomic`.
- Implemented **observability with CloudWatch**: Container Insights, metric filters on structured JSON logs, metric-math and composite alarms, Logs Insights queries and a service dashboard.
- Wrote a scheduled **Lambda** that cleans ECR images while protecting any tag currently deployed (read from SSM), with dry-run mode and a custom CloudWatch metric.
- Provisioned all infrastructure (VPC, EKS, ECR, ElastiCache, IAM/IRSA, SNS, Lambda, EventBridge, DynamoDB) with **Terraform**; removed static AWS keys from CI by using IRSA.
- Hardened containers: multi-stage **Docker** builds, non-root user, read-only root filesystem, dropped capabilities, NetworkPolicies, image scanning gating the pipeline.

## 2-minute walkthrough (say this out loud)

1. "It's an orders microservice in Python on PostgreSQL with a Redis cache. The point isn't the app, it's the platform around it. A request goes Route53, ALB with an ACM certificate, EKS pods in private subnets, Redis for reads, RDS in isolated subnets as the source of truth."
2. "A push to main triggers Jenkins. Agents are pods on EKS, so builds scale and there's no long-lived build server state."
3. "Quality gates run in parallel. Then Kaniko builds the image without Docker-in-Docker, Trivy blocks HIGH/CRITICAL CVEs, and the image is pushed to ECR with an immutable tag of commit SHA plus build number."
4. "Every new pod first runs a migrate init container against RDS. The DB password never touches Git, Terraform or Jenkins: RDS generates it in Secrets Manager and External Secrets syncs it into the namespace. Helm deploys with `--atomic`. If new pods don't become ready, Helm rolls back on its own. After a good deploy we write the tag to SSM."
5. "In production, CloudWatch watches the ALB 5xx rate. If it goes above 5% for 3 of 5 minutes, SNS invokes a Lambda that posts to Slack and, because the alarm is tagged for remediation, triggers a Jenkins rollback job. A DynamoDB conditional write makes sure we roll back at most once per 15 minutes."
6. "A second Lambda cleans old ECR images nightly but never deletes what's running, by reading the deployed tags from SSM."

## Questions you should expect, with answers

**Why liveness and readiness probes on different endpoints?**
Liveness (`/healthz`) only checks the process. If it checked Redis, a Redis outage would make Kubernetes restart every pod, which makes things worse. Readiness (`/readyz`) checks Redis, so a pod that can't serve is removed from the Service without being killed.

**What is the startup probe for?**
It protects slow starts. Until it passes, liveness isn't run, so a slow boot isn't killed in a restart loop.

**How do you get zero downtime?**
`maxUnavailable: 0` and `maxSurge: 25%` so capacity never drops; readiness gates traffic; `preStop: sleep 10` lets the ALB deregister the pod before SIGTERM; PDB stops node drains from removing too many pods; `--atomic` reverts a bad release.

**How does the HPA avoid flapping?**
`behavior.scaleDown.stabilizationWindowSeconds: 300` and at most one pod per minute removed. Scale-up is immediate (up to 100% every 30s). Requests must be set on the container, otherwise CPU utilisation can't be calculated.

**Why Kaniko?**
Docker-in-Docker needs privileged pods, which is a cluster-wide security risk. Kaniko builds from userspace.

**How do Jenkins and pods get AWS access without keys?**
IRSA: the service account is annotated with an IAM role; EKS's OIDC provider lets the pod assume that role through STS web identity. Credentials are short-lived and scoped per service account.

**Why alarm on rate instead of count?**
100 errors is nothing at 1M requests and a disaster at 200. Metric math `100 * errors / requests` with a minimum request floor avoids false alarms at low traffic.

**What is a composite alarm?**
An alarm whose state is a boolean expression of other alarms. Here: page only when 5xx rate AND p95 latency are both in ALARM, which cuts noise.

**How do you stop the Lambda rolling back again and again?**
DynamoDB `PutItem` with `ConditionExpression = attribute_not_exists(alarm_name) OR expires_at < :now`. Only the first invocation in the window wins; others get `ConditionalCheckFailedException` and only notify. TTL on `expires_at` cleans up old items.

**What if the Lambda fails?**
SNS invokes Lambda asynchronously, which retries twice, then the event goes to an SQS dead-letter queue. There is also a CloudWatch alarm on the Lambda `Errors` metric.

**Why not just an ECR lifecycle policy?**
Lifecycle policies only know age and count. They can delete the image that prod is running, and then a pod reschedule fails with `ImagePullBackOff`. The Lambda protects deployed tags. The lifecycle policy is kept only as a hard cap.

**How are logs turned into metrics?**
The app logs one JSON line per request. Container Insights ships them to CloudWatch Logs. Metric filters (`$.log = "*ERROR*"`) create custom metrics that alarms use; Logs Insights `parse` extracts path, status and latency for ad-hoc queries.

**How is Terraform state handled?**
S3 backend with DynamoDB locking and encryption (block in `versions.tf`). Secrets like the Slack webhook are never in Terraform; the secret value is set with the CLI so it doesn't land in state.

**Walk me through what happens when I open https://api.yourdomain.com/orders/123.**
Route53 resolves `api.` to the ALB (an alias record ExternalDNS created from the Ingress host). The ALB terminates TLS with the ACM certificate and forwards to pod IPs directly (`target-type: ip`, via the VPC CNI). The pod checks Redis (`X-Cache: HIT`); on a miss it reads RDS through a small connection pool, caches the JSON for 5 minutes, and returns it. Logs go to CloudWatch via Fluent Bit; ALB metrics feed the alarms.

**Why three subnet tiers?**
Public for things that must be reachable from the internet (ALB, NAT). Private for compute that needs outbound internet (image pulls, AWS APIs) through NAT. Isolated for the database, with no route out at all, so even a compromised DB can't exfiltrate directly; only the node security group can reach 5432.

**How does the app get the DB password?**
Terraform sets `manage_master_user_password = true`, so RDS generates the password and stores it in Secrets Manager; it's never in code, state or CI. External Secrets Operator, authenticating as the `orders-api` ServiceAccount through IRSA (allowed to read only that one secret ARN), creates the Kubernetes Secret `orders-api-db`. Pods mount it as a file.

**RDS rotates that password every 7 days. Why don't your pods break?**
External Secrets refreshes the Kubernetes Secret every 5 minutes; the kubelet updates mounted Secret files in place (env vars would never update); and SQLAlchemy's `do_connect` hook re-reads the file for every new connection. Existing connections stay authenticated. So rotation needs no restart. (I tested it locally by changing the password and the file under a running engine.)

**How do you run DB migrations safely with rolling updates and auto-rollback?**
Migrations run in an init container before the app starts; a Postgres advisory lock means parallel pods wait instead of racing; applied versions are recorded in `schema_migrations`. Because old and new pods run side by side, and a rollback puts old code back on the new schema, every migration must be backward compatible: expand (add nullable column / new table), deploy code that uses it, contract (drop old column) in a later release. I avoided a Helm pre-install hook Job because pre-install hooks run before the chart's own Secret and ServiceAccount exist.

**What's Redis for, and what happens if it dies?**
Read-through cache and counters only. All cache calls are best-effort; if Redis is down, reads go to Postgres and `/readyz` still returns 200 with `cache: degraded`. Readiness requires the database because without it the pod truly can't serve.

**How did you size the DB connection pool?**
Total connections = pods × gunicorn workers × (pool_size + max_overflow). At HPA max 15 pods × 2 workers × 10 = 300, more than a db.t4g.micro allows (~80-110), so in real prod I'd either size the instance up, lower the pool, or put RDS Proxy in front. There's a CloudWatch alarm on `DatabaseConnections` for exactly this. `pool_pre_ping` and `pool_recycle` handle failovers and idle timeouts.

**Multi-AZ vs read replica?**
Multi-AZ is for availability: a synchronous standby that takes over in 1-2 minutes with the same endpoint; you can't read from it (for the classic single-standby setup). A read replica is asynchronous, has its own endpoint, scales reads, and can be promoted for DR (for example cross-region).

**What are your RPO and RTO?**
Automated backups with 7-day retention give point-in-time restore to within about 5 minutes (RPO ≈ 5 min). Restore creates a new instance (RTO tens of minutes). Multi-AZ covers an AZ failure with RPO 0 and RTO 1-2 minutes. The whole stack is Terraform, so a region rebuild is `apply` plus a snapshot restore.

**How do DNS and certificates get created?**
Terraform requests an ACM certificate for `api.` and `jenkins.` and writes the DNS validation CNAMEs into the hosted zone, then waits for ISSUED. ExternalDNS (IRSA-scoped to that zone only, `upsert-only` policy) watches Ingresses and creates the alias records and TXT ownership records. The ALB controller attaches the certificate from the Ingress annotation and redirects HTTP to HTTPS.

**What would you improve next?**
GitOps with Argo CD instead of push-based deploys; canary releases with Argo Rollouts driven by the same CloudWatch metrics; RDS Proxy and a least-privilege application DB user instead of the master user; Karpenter for node autoscaling; WAF on the ALB; Route53 health checks with failover to a second region; OpenTelemetry tracing; separate AWS accounts for dev and prod.

## Things to practise before the interview

- Run `make kind-up` and do a rolling update and a `helm rollback` live.
- Break readiness on purpose (scale the dev Postgres StatefulSet to 0) and watch pods go NotReady but not restart; stop Redis and show the API still works.
- Connect to RDS through a `psql` pod, show `schema_migrations`, and explain why you can't connect from your laptop.
- Rotate the RDS password and show the pods keep working without a restart.
- Explain every stage in the `Jenkinsfile` without looking.
- Run the Lambda unit tests and explain how `botocore.Stubber` fakes AWS.
