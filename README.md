# College Placement Portal: AWS & DevOps Assessment

Design and validation artifacts for a two-AZ AWS deployment, GitHub Actions CI/CD pipeline, PostgreSQL schema, and CloudWatch monitoring plan. No live AWS resources were provisioned, and no application frontend code is included. All capacity numbers are pre-deployment estimates for 2 to 10 KB JSON REST requests and need load testing before claiming any SLO target.

## Project requirements

| Requirement | Target |
| --- | --- |
| Opening spike | 09:00 IST |
| Normal / peak traffic | 20 req/s normal, 200 req/s for 30 minutes |
| Client retries | Expected on slow connections; must not create duplicate rows |
| Database | PostgreSQL (RDS Multi-AZ in production) |
| Availability | Two AZs (`ap-south-1a`, `ap-south-1b`) |
| Latency / errors | p95 under 800 ms, HTTP 5xx under 1% (untested until load test) |

## Repository layout

```text
task_1/
├── README.md
├── .github/workflows/deploy.yml
├── architecture/
│   ├── aws-deployment.drawio
│   ├── aws-deployment.png
│   ├── aws-deployment.pdf
│   └── aws-design-notes.md
├── cicd/
│   ├── deployment-pipeline.drawio
│   ├── deployment-pipeline.png
│   ├── deployment-pipeline.pdf
│   └── pipeline-explanation.md
├── database/
│   ├── schema.sql
│   ├── queries.sql
│   ├── validation.sql
│   └── README.md
└── monitoring/
    ├── monitoring-plan.md
    ├── alarms.md
    └── incident-response.md
```

Each folder covers one deliverable:
- `architecture/`: VPC, two-AZ layout, security groups, scaling, IAM roles, and NAT cost trade-off.
- `cicd/` and `.github/workflows/deploy.yml`: build-once GitHub Actions workflow using OIDC, Trivy, immutable ECR digests, staging checks, production approval, and rollback.
- `database/`: schema, queries, concurrency-safe retry pattern, validation SQL, and backup/restore notes.
- `monitoring/`: CloudWatch metrics, alarm thresholds, PII-safe tracing, and incident playbooks.

## Stack

Route 53, ACM, Application Load Balancer, VPC (public, private app, and isolated DB subnets), two NAT Gateways, S3 Gateway VPC Endpoint, ECS on Fargate, ECR, RDS for PostgreSQL 16 (Multi-AZ), IAM (least privilege + GitHub OIDC), Secrets Manager, KMS, GitHub Actions, Hadolint, Trivy, CloudWatch, AWS X-Ray (OpenTelemetry/ADOT), and Draw.io.

## Local validation commands and results

### 1. Diagrams
Verifies both `.drawio` files are valid XML and exports them to PNG and PDF with Draw.io CLI (`33.0.6`).

```powershell
python -c "import xml.etree.ElementTree as ET; [ET.parse(p) for p in ('architecture/aws-deployment.drawio','cicd/deployment-pipeline.drawio')]; print('XML OK')"
draw.io.exe --export --format png --scale 2 --border 20 --output architecture/aws-deployment.png architecture/aws-deployment.drawio
draw.io.exe --export --format pdf --crop --border 20 --output architecture/aws-deployment.pdf architecture/aws-deployment.drawio
```

Result: `PASS` (`DRAWIO XML: VALID`, PNG and PDF exports exited `0` for both diagrams, visually checked).

### 2. GitHub Actions workflow
Verifies YAML syntax and checks workflow semantics with `actionlint` (`1.7.12`).

```powershell
python -c "import yaml; d=yaml.safe_load(open('.github/workflows/deploy.yml', encoding='utf-8')); print('jobs:', list(d['jobs']))"
actionlint -color=false .github/workflows/deploy.yml
```

Result: `PASS` (`jobs: ['test-and-validate', 'build-scan-push', 'deploy-staging', 'deploy-production']`, `actionlint` exited `0` with no errors).

### 3. PostgreSQL schema, queries, concurrency, and backup/restore
Tested on a temporary local PostgreSQL 18 cluster (stopped and removed after testing).

```powershell
psql -v ON_ERROR_STOP=1 -d placement_portal -f database/schema.sql
psql -v ON_ERROR_STOP=1 -d placement_portal -f database/validation.sql
```

Result: `PASS` (exit code `0`):
```text
PASS [1/6]: Schema constraints and indexes verified.
PASS [2/6]: Duplicate (student_id, job_id) rejected with SQLSTATE 23505.
PASS [3/6]: Reused idempotency_key rejected with SQLSTATE 23505.
PASS [4/6]: Invalid status rejected with SQLSTATE 23514.
PASS [5/6]: Idempotent retry returned original application_id.
PASS [6/6]: Latest 20 query returned 20 rows in DESC order.
```

The `EXPLAIN` output on the fresh database confirmed `Index Scan using idx_applications_job_submitted_desc` (no Sort node). A separate two-session parallel test confirmed Session 2 waited `1.19 s` on the unique index lock, inserted `0` rows, and returned Session 1's `application_id` (`final count: 1`). Backup and restore (`pg_dump -Fc` to a `9,255`-byte file, then `pg_restore` into a clean database) restored row count `1` and passed `validation.sql` again.

### 4. Not tested locally
- Docker image build and Trivy scan (no application `Dockerfile` exists in this repo).
- Live staging load test for p95 latency and HTTP 5xx rate.

## Main trade-offs and limitations

- Scheduled scaling at 08:50 IST adds complexity compared to reactive scaling, but avoids the 2 to 5 minute Fargate warm-up lag when traffic jumps at 09:00.
- Dual NAT Gateways cost more than a single NAT Gateway (~$82/mo vs ~$41/mo estimate in `ap-south-1`), but remove a single-AZ egress failure point.
- RDS Proxy is skipped in the baseline because bounded pools (`16 tasks x 10 = 160` connections max) fit within `db.m6g.large`.
- Redis is omitted until profiling shows read bottlenecks.
- Single region (`ap-south-1`) does not survive a full regional outage, and RDS Multi-AZ failover briefly pauses writes (~60 to 120 s).
- The CI/CD workflow rolls back ECS container revisions only, so schema changes must stay backward compatible (expand-and-contract).

## Optional AWS validation plan (do not deploy without approval)

No AWS resources exist yet. If you decide to validate on a live account, set an AWS Budgets alert (for example, $20) and tear everything down after a short run.

| Resource (4-hour staging test) | Config | Approx. hourly cost (`ap-south-1`) | Est. 4-hour cost |
| --- | --- | --- | --- |
| VPC, subnets, IGW, S3 VPCE, SGs | `10.0.0.0/16`, 2 AZs | $0.00 | $0.00 |
| NAT Gateway (1x for temp test) | `ap-south-1a` | ~$0.056/hr | ~$0.22 (+data) |
| Application Load Balancer | 2 public subnets | ~$0.025/hr | ~$0.10 (+LCU) |
| ECS Fargate (2 to 10 tasks) | `0.5 vCPU / 1 GiB` | ~$0.025/hr per task | ~$0.40 to $0.80 |
| RDS PostgreSQL (Single-AZ test) | `db.t4g.small`, 20 GiB `gp3` | ~$0.036/hr + storage | ~$0.20 |
| CloudWatch Logs / metrics | 1-day test | ~$0.50/GB ingested | under $0.50 |
| **Total (4 hours)** | | | **~$1.50 to $2.50** |

A full always-on production Multi-AZ stack (2 NAT Gateways, `db.m6g.large` Multi-AZ, ALB, 2 to 10 Fargate tasks) is roughly $320 to $480/month at `ap-south-1` list prices before data transfer. Check the AWS Pricing Calculator before approving any deployment.

### Cleanup steps
1. Scale ECS tasks to `0`, then delete the ECS service and cluster.
2. Delete the ALB, target group, and listeners.
3. Delete the test RDS instance (`--skip-final-snapshot` only for disposable data).
4. Delete the ECR repository (`--force`).
5. Delete NAT Gateway(s) and release any Elastic IP(s) so they stop billing.
6. Delete VPC endpoints, subnets, route tables, IGW, and VPC.
7. Delete test Secrets Manager secrets, CloudWatch log groups, alarms, SNS topics, and IAM OIDC roles.
8. Check Cost Explorer and Resource Explorer the next day to confirm nothing is still running.
