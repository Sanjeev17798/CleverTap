
## Section 1 — Infrastructure Architecture & IaC

### EKS Cluster Module

The Terraform code in `main.tf` provisions a production-hardened EKS cluster. The API server endpoint is set to **private-only** (`endpoint_public_access = false`, `endpoint_private_access = true`), meaning the Kubernetes control plane is never reachable from the public internet — only from within the VPC.

**IRSA (IAM Roles for Service Accounts)** is enabled by provisioning an OIDC identity provider from the EKS cluster's issuer URL (using `aws_iam_openid_connect_provider`). This allows individual pods to assume scoped IAM roles without sharing node-level credentials — following the principle of least privilege.

**Node Groups** are split into two groups defined in `main.tf`:
- **On-Demand** (`m5.large`) — for stable, latency-sensitive workloads. Desired: 3, Min: 2, Max: 6.
- **Spot** (`m5.large`, `m5.xlarge`) — for fault-tolerant, stateless workloads. Desired: 2, Min: 0, Max: 6. Spot instances are evicted by AWS with a 2-minute warning, so only workloads that can restart gracefully run here.

**EKS Managed Add-ons** (`vpc-cni`, `coredns`, `kube-proxy`) are declared as `aws_eks_addon` resources in `main.tf`, keeping add-on lifecycle management inside Terraform rather than relying on manual `kubectl apply`.

### VPC Module

The VPC (`10.1.0.0/16`) is defined in `main.tf` with three subnet tiers as specified in `terraform.tfvars`:
- **Public** (`10.1.1.0/24`) — for load balancers and NAT gateways
- **Private** (`10.1.2.0/24`) — for EKS worker nodes (no direct internet access)
- **Intra** (`10.1.3.0/24`) — for databases and internal services, fully isolated

**VPC Flow Logs** capture ALL traffic and ship to a dedicated S3 bucket (`<cluster-name>-flow-logs`) for audit and security analysis.

### State & Drift Management

Terraform state is structured per account (dev / staging / prod) and per region using separate S3 backends with DynamoDB locking. Each team owns its own state file to prevent blast radius from concurrent changes. Drift is detected by running `terraform plan` in a scheduled CI job — any diff triggers a Slack alert. Remediation always goes through a PR and apply, never via manual console changes.

### EU Data Residency

EU workloads are isolated in a dedicated `eu-west-1` cluster. IAM permission boundaries prevent any cross-region data movement. The CI/CD pipeline enforces residency by tagging EU deployments and running OPA policy checks that reject resources targeting non-EU regions — ensuring a single deployment control plane without compromising data sovereignty.

---

## Section 2 — Reliability, Observability & Incident Response

### Observability Stack Design

As documented in the `Architecture` and `Tool` files, the platform uses a **four-pillar observability model**:

**Metrics → Prometheus + Grafana**
Chosen because it is Kubernetes-native, uses a pull-based model that scales well, and supports PromQL for flexible querying across microservices on EKS. Grafana provides unified dashboards across all services.

**Logs → Fluent Bit + CloudWatch / ELK**
Fluent Bit runs as a DaemonSet and collects structured JSON logs from every pod. Logs flow into either CloudWatch (for AWS-native alerting) or Elasticsearch/Kibana (for full-text search, filtering, and audit trails).

**Traces → Jaeger**
Jaeger provides distributed tracing across microservices — critical for identifying latency bottlenecks and getting end-to-end request visibility in a Kafka-driven event pipeline.

**Events → Apache Kafka**
Kafka handles high-throughput event ingestion (billions of events per day), is durable and fault-tolerant, and decouples producers from consumers — making it the right backbone for the campaign event pipeline.

**Data Flow** (from `data_flow` file):
```
Application
  → Collection  (Prometheus exporters / Fluent Bit / Jaeger Collector / Kafka producers)
  → Aggregation (Thanos / Logstash / Jaeger)
  → Storage     (TSDB / S3+Elasticsearch / Jaeger backend / Kafka topics)
  → Visualization (Grafana / Kibana)
  → Alerting    (Alertmanager → PagerDuty / SNS / Slack)
```

### Cardinality Management

As documented in the `Cardinality_Management` file, high cardinality is the primary scaling risk at 30B events/day. Too many unique label combinations (e.g., `user_id`, `request_id`, `session_id`) cause exponential metric growth that can crash Prometheus.

The solution applied across five strategies:

- **Label restrictions** — only `service`, `endpoint`, and `status_code` are permitted as metric labels. `user_id` and `request_id` are explicitly forbidden.
- **Recording rules** — metrics are pre-aggregated before storage, reducing raw data volume significantly.
- **Trace sampling** — only 10% of requests are traced at full fidelity; high-volume paths use tail sampling.
- **Downsampling** — high-resolution data is stored short-term, automatically downsampled for long-term retention.
- **Thanos** — extends Prometheus horizontally for multi-cluster, long-term metric storage and global querying.
- **Label governance** — metric labels are audited regularly; new labels require explicit approval.

Result: controlled storage growth, improved query performance, reduced cost, and stable observability at scale.

### SLO-Based Alerting

As documented in the `SLO_based_alerting` file, traditional threshold alerts (`CPU > 80%`, `Memory > 90%`) are replaced entirely. The problems with threshold alerts are that they generate too many notifications, have no connection to user impact, and cause high noise and fatigue.

The SLO-based approach works in four steps:

**Step 1 — Define the SLO:** Example: 99.9% request success rate over a rolling 30-day window.

**Step 2 — Define the Error Budget:** 0.1% allowed failures. This is the budget the team can "spend" before the SLO is breached.

**Step 3 — Calculate Burn Rate:** `Burn Rate = Actual Error Rate / Allowed Error Rate`. A burn rate of 1 means the budget is being consumed at exactly the sustainable rate. A burn rate of 10 means it will be exhausted 10x faster than expected.

**Step 4 — Create Two Alert Tiers:**
- **Fast Burn (Critical)** — 5–10 minute window. Fires when a sudden failure threatens to exhaust the error budget rapidly. Pages on-call immediately.
- **Slow Burn (Warning)** — 1–6 hour window. Fires when gradual degradation is quietly draining the budget. Requires investigation but not an immediate page.

Why this works: alerts only fire when users are actually impacted, noisy infra alerts are eliminated, and the on-call team focuses on business-critical signals.

### Incident Runbook — KubePodCrashLooping

As documented in the `2b` file, the following structured triage applies when the `KubePodCrashLooping` alert fires for the event-ingestion service:

**Step 1 — Check Pod Status**
Run `kubectl get pods -n <namespace>` and `kubectl describe pod <pod-name>`. Look for `CrashLoopBackOff`, high restart counts, `OOMKilled`, and non-zero exit codes.

**Step 2 — Check Logs**
Run `kubectl logs <pod-name> --previous`. Look for stack traces, unhandled exceptions, config errors, or failed dependency connections.

**Step 3 — Check Cluster Events**
Run `kubectl get events --sort-by=.metadata.creationTimestamp`. Identify scheduling failures, image pull errors, or resource limit violations.

**Step 4 — Check Resource Usage**
Run `kubectl top pod`. Identify CPU spikes or memory exhaustion that may be causing OOMKill.

**Step 5 — Check Dependencies**
Verify Kafka connectivity, external API health, and correctness of ConfigMaps and Secrets.

**Decision Tree:**

| Symptom | Root Cause | Action |
|---------|-----------|--------|
| Exceptions in logs after a recent deploy | Bad deployment | `kubectl rollout undo deployment <name>` |
| OOMKilled / CPU throttling | Resource exhaustion | Scale out (`--replicas=5`) or increase memory/CPU limits |
| Config mismatch / small bug | Config or code error | Hotfix and redeploy immediately |
| Kafka down / external API failure | Dependency failure | Enable retry mechanism, circuit breaker, and failover |

### Alert Noise Reduction

As documented in the `2c` file, 60% of alerts auto-resolve within 5 minutes with no human action — a clear sign of a broken alerting system that causes fatigue and erodes trust.

**Systematic approach in five steps:**

1. **Audit** — collect all firing alerts from Prometheus and CloudWatch. Identify which are auto-resolving, duplicated, or consistently non-actionable.
2. **Classify** — noise alerts are removed, infra alerts are aggregated by service (not per pod), symptom-based alerts are converted to SLO burn rate alerts, and only genuinely critical alerts are kept.
3. **Implement SLO alerting** — replace `CPU > 80%` with error rate and latency SLOs as described above.
4. **Optimize** — add alert suppression windows during planned deployments, tune thresholds from real usage data, and group alerts to avoid per-pod notification spam.
5. **Measure ongoing health** — track alert-to-incident ratio, percentage of auto-resolving alerts, MTTA (Mean Time to Acknowledge), MTTR (Mean Time to Resolve), and alert volume per engineer per week.

---

## Section 3 — CI/CD & Developer Platform

### Pipeline Design

The GitHub Actions pipeline is split across two workflow files:

**PR Stage (`per-stage-pipeline.yml`)** — triggered on every pull request to `main`:
- Installs dependencies and runs lint (`npm run lint`) and unit tests (`npm test`)
- Builds a Docker image tagged with `github.sha` for full traceability
- Runs **Trivy** security scan against the built image — the pipeline exits with code 1 (blocking merge) if critical CVEs are found
- Authenticates to AWS using OIDC role assumption (`role-to-assume`) — no static AWS keys stored anywhere
- Pushes the scanned image to Amazon ECR

**Staging Stage (`promote-to-staging.yaml`)** — triggered on merge to `main`:
- Configures AWS credentials and updates `kubeconfig` for the EKS cluster
- Deploys to the `staging` namespace via Helm, setting `image.tag` to the commit SHA
- Runs a smoke test (`curl -f http://staging-service/health`) to confirm the deployment is live
- Requires a **manual approval gate** before any production promotion proceeds

**Production Stage (`Prod-argo-rollouts.yaml`)** — canary delivery via Argo Rollouts:
- Traffic shifts in steps: **10% → wait 2 min → 50% → wait 5 min → 100%**
- An `AnalysisTemplate` named `success-rate` runs continuously during the rollout. If the success rate drops below the threshold at any step, Argo Rollouts automatically aborts and rolls back — no human intervention needed.
- 5 replicas in production ensure there is always healthy capacity during the shift.

**Secret Management (`Secret-management.yml`)** — secrets never appear in YAML manifests or CI environment variables:
- Secrets are stored in **AWS Secrets Manager** (e.g., `prod/db.password`)
- **External Secrets Operator (ESO)** syncs them into Kubernetes Secrets via a `ClusterSecretStore` reference
- Pods consume secrets as environment variables (`DB_PASSWORD`) at runtime — the secret value never touches the filesystem or the pipeline

### Internal Developer Platform (IDP)

As documented in the `3b` file, developers currently wait on the DevOps team for every new environment, creating a bottleneck for feature testing. The IDP solves this with four core components:

**Self-Service Portal** — a Backstage UI or custom CLI where developers request environments (RDS databases, SQS queues, Redis caches) without writing Terraform themselves. Templates abstract the infrastructure complexity.

**Infrastructure as Code Templates** — pre-approved Terraform, Crossplane, or Pulumi modules for common resources (RDS/DynamoDB, SQS/Kafka, Redis). Developers fill in parameters; the template handles the rest.

**GitOps Workflow** — every environment request creates a pull request. Approved PRs auto-deploy via ArgoCD. This provides a full audit trail of who requested what and when.

**Kubernetes Namespace Isolation** — each feature branch gets a dedicated namespace with its own isolated resources, preventing cross-team interference.

**Security guardrails** are enforced via IAM roles with least-privilege per namespace, VPC-level network isolation, and OPA/Gatekeeper policies that prevent provisioning outside approved patterns.

**Cost governance** is enforced via TTL labels (24–48 hour auto-expiry), resource quotas per namespace, and scheduled cleanup jobs that delete idle environments automatically.

---

## Section 4 — Cost Engineering

### 90-Day Cost Reduction Plan

Against a $420K/month bill, the target is $105–126K in savings (25–30%). As documented in `3a`, the plan runs in three phases:

**Phase 1 — Quick Wins (Week 1–2)**

| Action | Estimated Saving | Effort | Risk |
|--------|-----------------|--------|------|
| Delete idle EC2 instances, unused EBS volumes, unattached Elastic IPs | 5–10% (~$20–40K/month) | Low | Low |
| Right-size EKS worker nodes using AWS Compute Optimizer + CloudWatch metrics | 10–15% (~$40–60K/month) | Medium | Medium |
| Enable S3 lifecycle policies — move old objects to Glacier/IA | 3–5% | Low | Low |
| Clean up untagged and old ECR images | Small but ongoing | Low | Low |
| Shut down dev/QA environments off-hours | 5–10% | Medium | Low |

**Phase 2 — Medium Term (Month 1–2)**

- **EKS Autoscaling** — deploy Cluster Autoscaler or Karpenter with mixed instance types. Spot instances for stateless, non-critical workloads save 30–50% on compute for those node groups.
- **Commitment Strategy** — Savings Plans (flexible, covers EC2 + Fargate + Lambda) for dynamic EKS workloads with variable usage. Reserved Instances (fixed capacity, lower price) for stable workloads like RDS and predictable EC2 usage. Combined saving: 20–30%.
- **RDS Optimization** — right-sized instances, storage autoscaling enabled, Reserved Instances for production databases. Saving: 10–20%.
- **Data Transfer Optimization** — heavy cross-region transfer is a major hidden cost. Solutions: consolidate to same-region architecture where possible, use VPC peering / PrivateLink, introduce ElastiCache to reduce repeated cross-region data fetches, and compress payloads before transfer. Saving: 10–15%.

**Phase 3 — Architectural Changes (Month 2–3)**

- **Active-Passive DR** instead of active-active multi-region — eliminates the cost of running full duplicate infrastructure in a second region. Saving: 10–20%, Effort: High.
- **Spot + On-Demand Hybrid** — Spot for all stateless workloads, On-Demand only for critical services with strict availability requirements. Saving: 30–50% on compute.
- **Serverless adoption** — Lambda for event-driven and scheduled workloads, Fargate for containerised batch jobs. Removes always-on EC2 costs for irregular workloads. Saving: 10–20%, Risk: Low.
- **Data architecture optimization** — reduce cross-region replication, introduce local caching layers, and shift to event-driven patterns that minimize unnecessary data movement. Saving: 10–25%.

### FinOps Process

Cost visibility is institutionalized through three mechanisms:

**Tagging Strategy** — every AWS resource is tagged at creation with `team`, `environment`, `service`, and `cost-center`. Untagged resources are flagged automatically and blocked from production by SCP (Service Control Policy).

**Showback / Chargeback** — AWS Cost Explorer is configured with tag-based cost allocation. Each engineering team gets a monthly showback report showing their exact spend by service. Teams that exceed budget are accountable to their own engineering manager, not the DevOps team.

**Alerting Thresholds** — budget alerts fire at 80% (warning) and 100% (critical) of each team's monthly target. Anomaly detection alerts fire when spend increases more than 20% week-over-week, catching runaway resources early before they compound.