# AWS deployment architecture notes

Region: `ap-south-1` (Mumbai), across `ap-south-1a` and `ap-south-1b`. All task counts, instance classes, and latency figures below are starting estimates for 2 to 10 KB JSON REST requests. Load testing is required before claiming the p95 < 800 ms or 5xx < 1% targets.

## VPC and subnet layout

VPC CIDR is `10.0.0.0/16` with DNS hostnames and DNS support enabled.

| Subnet | AZ | CIDR | Tier | Route | Resources |
| --- | --- | --- | --- | --- | --- |
| `snet-public-a` | `ap-south-1a` | `10.0.1.0/24` | Public | `0.0.0.0/0` to `igw-portal` | ALB node, NAT Gateway A |
| `snet-public-b` | `ap-south-1b` | `10.0.2.0/24` | Public | `0.0.0.0/0` to `igw-portal` | ALB node, NAT Gateway B |
| `snet-app-a` | `ap-south-1a` | `10.0.11.0/24` | Private | `0.0.0.0/0` to `nat-a`; S3 to `vpce-s3` | ECS Fargate tasks |
| `snet-app-b` | `ap-south-1b` | `10.0.12.0/24` | Private | `0.0.0.0/0` to `nat-b`; S3 to `vpce-s3` | ECS Fargate tasks |
| `snet-db-a` | `ap-south-1a` | `10.0.21.0/24` | Isolated | Local `10.0.0.0/16` only | RDS Primary |
| `snet-db-b` | `ap-south-1b` | `10.0.22.0/24` | Isolated | Local `10.0.0.0/16` only | RDS Standby |

Database subnets have no route to the internet gateway or NAT gateways, so RDS cannot be reached from outside the VPC even if a security group is misconfigured. Both private app route tables use a free S3 Gateway VPC Endpoint (`vpce-s3`) so ECR image layer pulls bypass the NAT gateways and avoid per-GB NAT processing charges.

## Request flow

1. Clients resolve `portal-api.example.edu` via Route 53 (Alias A/AAAA record pointing to the ALB).
2. HTTPS (TCP 443) reaches the ALB in both public subnets using an ACM TLS certificate (`ELBSecurityPolicy-TLS13-1-2-2021-06`). HTTP (TCP 80) redirects with `301` to HTTPS.
3. The ALB forwards traffic on TCP 8080 (cross-zone load balancing enabled) to healthy ECS Fargate tasks in both private app subnets.
4. Target group health checks call `GET /health/ready` every 15 s (5 s timeout, healthy threshold 2, unhealthy threshold 3, deregistration delay 30 s).
5. ECS tasks connect to the RDS PostgreSQL Multi-AZ writer endpoint on TCP 5432 with TLS (`rds.force_ssl = 1`, `sslmode=verify-full`).
6. Container images are pulled from ECR (layers over `vpce-s3`), database credentials are read from Secrets Manager at startup, and logs/metrics/traces go to CloudWatch and X-Ray.

## Security groups

| Security group | Attached to | Direction | Port | Source or destination | Purpose |
| --- | --- | --- | --- | --- | --- |
| `sg-alb` | ALB | Inbound | TCP 443 | `0.0.0.0/0`, `::/0` | Public HTTPS API traffic |
| `sg-alb` | ALB | Inbound | TCP 80 | `0.0.0.0/0`, `::/0` | Redirect to HTTPS |
| `sg-alb` | ALB | Outbound | TCP 8080 | `sg-ecs-api` | Forward to API tasks |
| `sg-ecs-api` | ECS tasks | Inbound | TCP 8080 | `sg-alb` | Traffic from ALB only |
| `sg-ecs-api` | ECS tasks | Outbound | TCP 5432 | `sg-rds-pg` | PostgreSQL TLS |
| `sg-ecs-api` | ECS tasks | Outbound | TCP 443 | `0.0.0.0/0` (or S3 PL + Interface VPCEs) | ECR, Logs, Secrets Manager, X-Ray |
| `sg-rds-pg` | RDS | Inbound | TCP 5432 | `sg-ecs-api` | DB access from API tasks only |
| `sg-rds-pg` | RDS | Outbound | None | Default egress removed | DB initiates no outbound calls |

RDS storage, automated backups, and Secrets Manager entries are encrypted with KMS. AWS WAF can be added to the ALB later if rate limiting is needed for abusive retry traffic.

## Container sizing and autoscaling (20 to 200 req/s)

- Task size estimate: `0.5 vCPU / 1 GiB RAM` on Fargate (Linux `ARM64` or `x86_64`).
- Rough per-task assumption: 25 to 30 req/s at 55 to 65% CPU for simple JSON + DB calls (must be verified with a load test).
- Baseline capacity: `minCapacity = 2` (1 task per AZ), giving headroom above the 20 req/s normal load while tolerating one AZ outage.
- Upper limit: `maxCapacity = 16` (8 per AZ), roughly 400 to 480 req/s theoretical ceiling.

Reactive autoscaling alone is too slow for a sharp jump at 09:00. Waiting for CloudWatch alarm evaluation (1 to 3 minutes) plus Fargate startup and ALB health checks (1 to 2 minutes) leaves baseline tasks overloaded when students start submitting.

To handle that opening spike, ECS uses both:
1. Scheduled scaling: set `minCapacity = 10` and `desiredCount = 10` at **08:50 IST**, then return `minCapacity = 2` at **09:45 IST**.
2. Target tracking (safety net): `ALBRequestCountPerTarget = 1,200 req/min/target` (20 req/s/task) and `ECSServiceAverageCPUUtilization = 55%`, with a 60 s scale-out cooldown and 300 s scale-in cooldown.

## Database availability and connection management

- Engine: RDS for PostgreSQL 16, Multi-AZ DB instance with synchronous replication from `ap-south-1a` to `ap-south-1b`.
- Failover: automatic DNS switch in roughly 60 to 120 s. Writes pause briefly during promotion and rely on client retries with idempotency keys.
- Instance estimate: `db.m6g.large` (2 vCPU, 8 GiB RAM, avoids `t`-series CPU credit drain during peak). Use `db.t4g.small` Single-AZ only for short staging tests.
- Storage: `gp3` SSD, 100 GiB allocated (3,000 IOPS baseline), autoscaling enabled up to 500 GiB.
- Pooling: each ECS task uses a bounded pool (`min = 2`, `max = 10`, acquire timeout `3 s`, idle timeout `30 s`, `statement_timeout = 3 s`). At `maxCapacity = 16`, total connections peak at `160` (or up to `240` briefly during a rolling deploy capped at `maximumPercent = 150`). A custom Parameter Group sets `max_connections` around `350` to leave memory for `shared_buffers` and `work_mem`.
- RDS Proxy is omitted for now to keep cost and complexity low; reconsider it if task counts grow past ~30 to 50 or failover reconnect spikes become an issue in testing.

## IAM least-privilege roles

No static AWS access keys are stored in source code, images, or GitHub secrets.

| Role | Trusted principal | Allowed actions (scoped) |
| --- | --- | --- |
| `ecsTaskExecutionRole` | `ecs-tasks.amazonaws.com` | Pull images only from `placement-portal-api` ECR repo; read only the portal DB secret ARN from Secrets Manager (with `kms:Decrypt` via Secrets Manager); write logs only to `/ecs/placement-portal-api:*` |
| `ecsTaskRole` | `ecs-tasks.amazonaws.com` | Runtime only: `xray:PutTraceSegments`, `xray:PutTelemetryRecords`, and `cloudwatch:PutMetricData` scoped to namespace `PlacementPortal` |
| `githubActionsDeployRole` | GitHub OIDC (`environment:staging` or `production`) | Push/describe the portal ECR repo, register task definitions, update the matching ECS service, and `iam:PassRole` only for the two roles above |

## Cost trade-off: NAT Gateway options

| Option | Availability | Approx. monthly baseline (`ap-south-1`, before data) | Use |
| --- | --- | --- | --- |
| Dual NAT Gateways (1 per AZ) + S3 Gateway VPCE | Independent egress per AZ; losing `ap-south-1a` does not block `ap-south-1b` | ~$82/mo (2 x ~$0.056/hr) | Production |
| Single NAT Gateway + S3 Gateway VPCE | Single point of failure in AZ-a; cross-AZ transfer fee ($0.01/GB each way) for AZ-b | ~$41/mo | Staging / temporary validation |
| Interface VPC Endpoints (no NAT) | No NAT dependency; private AWS backbone traffic | ~$58 to $73+/mo (4+ endpoints x 2 AZs x ~$7.30/mo) | Only if compliance forbids internet egress |

Pricing figures are rough `ap-south-1` list-price estimates and should be re-checked in the AWS Pricing Calculator before provisioning.

## Other trade-offs

- Single region: protects against single-AZ failure, not a full `ap-south-1` outage.
- No Redis cache: the main bottleneck at 09:00 is transactional writes, so caching is left out until profiling shows read pressure.
- HTTP inside the VPC (ALB to ECS): kept simple behind `sg-ecs-api`; end-to-end TLS can be added if institutional policy requires it.
- Unscheduled spikes outside 08:50 to 09:45 IST can still experience brief latency while Fargate launches new tasks.
