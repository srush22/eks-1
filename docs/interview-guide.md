# Interview guide

How to talk about this project for a DevOps role with ~2.5-3 years of experience.
Make it yours: change numbers to what you actually measured, and be ready to open any file and explain it.

## Resume bullets (pick 3-5)

- Built an end-to-end CI/CD platform on **AWS EKS** with a **Jenkins** declarative pipeline running on ephemeral Kubernetes agents (parallel lint/test/IaC validation, Kaniko build, Trivy scan, ECR push, Helm deploy, smoke test, manual prod gate).
- Designed a **self-healing release process**: CloudWatch 5xx-rate alarm -> SNS -> **AWS Lambda** that notifies Slack and triggers an automated Helm rollback via Jenkins, with a DynamoDB cooldown lock to prevent rollback storms.
- Achieved **zero-downtime deployments** using rolling updates (`maxUnavailable: 0`), startup/liveness/readiness probes, preStop hooks, PodDisruptionBudgets and `helm --atomic`.
- Implemented **observability with CloudWatch**: Container Insights, metric filters on structured JSON logs, metric-math and composite alarms, Logs Insights queries and a service dashboard.
- Wrote a scheduled **Lambda** that cleans ECR images while protecting any tag currently deployed (read from SSM), with dry-run mode and a custom CloudWatch metric.
- Provisioned all infrastructure (VPC, EKS, ECR, ElastiCache, IAM/IRSA, SNS, Lambda, EventBridge, DynamoDB) with **Terraform**; removed static AWS keys from CI by using IRSA.
- Hardened containers: multi-stage **Docker** builds, non-root user, read-only root filesystem, dropped capabilities, NetworkPolicies, image scanning gating the pipeline.

## 2-minute walkthrough (say this out loud)

1. "It's an orders microservice in Python with Redis. The point isn't the app, it's the platform around it."
2. "A push to main triggers Jenkins. Agents are pods on EKS, so builds scale and there's no long-lived build server state."
3. "Quality gates run in parallel. Then Kaniko builds the image without Docker-in-Docker, Trivy blocks HIGH/CRITICAL CVEs, and the image is pushed to ECR with an immutable tag of commit SHA plus build number."
4. "Helm deploys with `--atomic`. If new pods don't become ready, Helm rolls back on its own. After a good deploy we write the tag to SSM."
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

**What would you improve next?**
GitOps with Argo CD instead of push-based deploys; canary releases with Argo Rollouts or Flagger driven by the same CloudWatch metrics; Karpenter for node autoscaling; OpenTelemetry tracing with X-Ray; separate AWS accounts for dev and prod.

## Things to practise before the interview

- Run `make kind-up` and do a rolling update and a `helm rollback` live.
- Break readiness on purpose (`kubectl scale deploy/orders-api-redis --replicas=0`) and watch pods go NotReady but not restart.
- Explain every stage in the `Jenkinsfile` without looking.
- Run the Lambda unit tests and explain how `botocore.Stubber` fakes AWS.
