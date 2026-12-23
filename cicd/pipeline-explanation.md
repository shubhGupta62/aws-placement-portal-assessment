# CI/CD pipeline explanation

Workflow file: [`.github/workflows/deploy.yml`](../.github/workflows/deploy.yml).

The pipeline builds one container image per commit on `main`, scans it, pushes it to Amazon ECR, deploys that exact digest to staging, waits for manual approval, promotes the same digest to production, and rolls back if health checks or alarms fail.

## Stages

| Stage | Job | What happens | If it fails |
| --- | --- | --- | --- |
| 1 to 3 | `test-and-validate` | Checks repo files, placeholder for app tests, lints `Dockerfile` with Hadolint | Stops before build |
| 4 to 5 | `build-scan-push` | Builds image once with tag `sha-<commit>`; scans with Trivy (`CRITICAL,HIGH`, `ignore-unfixed: true`) | Blocks ECR push |
| 6 | `build-scan-push` | Authenticates via AWS IAM OIDC, pushes image to ECR, records `@sha256:...` digest | Fails job |
| 7 to 8 | `deploy-staging` | Saves active staging task definition (`PREV_TD`), deploys exact digest, polls `/health/ready` (12 x 10 s) | Reverts staging to `PREV_TD`, skips prod |
| 9 to 11 | `deploy-production` | Waits for GitHub `production` environment approval, deploys same digest, runs 5-minute soak (10 x 30 s) checking `/health/ready` and CloudWatch alarms | Reverts prod to `PREV_TD`, re-checks health, exits `1` |

`concurrency.cancel-in-progress: false` queues overlapping runs on `main` instead of cancelling an active rollout mid-flight.

## Immutable image promotion

Rebuilding between staging and production can pull different OS patches or dependencies, so production might not match what passed staging. To avoid that:
- The image is built once on `push` to `main`.
- ECR tag immutability prevents overwriting `sha-<commit>`.
- Both staging and production task definitions reference `repo@sha256:<digest>`. Mutable tags like `:latest` are not used.

## Authentication and secrets

No long-lived AWS keys are stored in GitHub. Jobs request short-lived credentials through AWS IAM OIDC federation (`id-token: write` and `aws-actions/configure-aws-credentials@v4`). Permissions are split across three roles: one for ECR push, one scoped to the `staging` environment and cluster, and one scoped to the `production` environment and cluster. Database credentials stay in AWS Secrets Manager and are injected by ECS at task startup.

## How rollback works

There are two layers:
1. ECS deployment circuit breaker (`enable: true, rollback: true`): if new tasks fail ALB health checks or crash before stabilizing, ECS reverts automatically.
2. Workflow rollback: before deploying, the job saves `PREV_TD`. If the health check or 5-minute production alarm check fails, the `if: failure()` step runs `aws ecs update-service --task-definition "$PREV_TD" --force-new-deployment`, waits for `services-stable`, checks `/health/ready` again, writes a summary to `$GITHUB_STEP_SUMMARY`, and still exits `1` so the failure gets investigated.

| Failure point | Automatic behavior | Manual follow-up |
| --- | --- | --- |
| Tests / Hadolint / Trivy | Pipeline stops before push | Fix issue and push a new commit |
| Staging health check fails | Staging reverts to `PREV_TD`; prod is skipped | Check staging CloudWatch logs |
| Production approval denied | Production unchanged | Re-run after review |
| Production soak / alarm fails | Prod reverts to `PREV_TD`; health re-checked; job fails | Inspect logs/alarms and ship fix |
| Rollback health check != 200 | Job logs error and exits `1` | Page on-call; follow `monitoring/incident-response.md` |

## Setup needed for live AWS

This repo has no `Dockerfile` or AWS credentials yet, so build, scan, and deploy steps skip gracefully until configured. When connecting to a real repo and AWS account:
- Create GitHub Environments `staging` (auto-deploy) and `production` (required reviewer, branch restricted to `main`).
- Configure these non-secret GitHub Variables (`vars.*`):

| Scope | Variable | Example |
| --- | --- | --- |
| Repo | `AWS_ECR_PUSH_ROLE_ARN` | `arn:aws:iam::<acct>:role/gha-ecr-push` |
| `staging` | `AWS_DEPLOY_ROLE_ARN` | `arn:aws:iam::<acct>:role/gha-ecs-deploy-staging` |
| `staging` | `ECS_CLUSTER_NAME` / `ECS_SERVICE_NAME` | `placement-portal-staging` / `portal-api-staging` |
| `staging` | `STAGING_HEALTH_URL` | `https://staging-api.example.edu/health/ready` |
| `production` | `AWS_DEPLOY_ROLE_ARN` | `arn:aws:iam::<acct>:role/gha-ecs-deploy-prod` |
| `production` | `ECS_CLUSTER_NAME` / `ECS_SERVICE_NAME` | `placement-portal-prod` / `portal-api-prod` |
| `production` | `PROD_HEALTH_URL` | `https://portal-api.example.edu/health/ready` |
| `production` | `PROD_ALARM_NAMES` | `portal-prod-5xx-rate portal-prod-p95-latency portal-prod-unhealthy-hosts` |

## Limitation: database migrations

Rollback only reverts the container revision. It does not undo schema changes, so production migrations need to stay backward compatible (add new columns first, deploy code, drop old columns in a later release).
