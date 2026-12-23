# CloudWatch alarms and thresholds

All alarms notify an SNS topic (`portal-prod-alerts`) connected to on-call paging for P1 and email/Slack/ticketing for P2 and P3. Set `TreatMissingData = notBreaching` on request-rate and error-rate alarms so quiet overnight periods do not cause false alarms.

| Metric (Namespace) | Source | Threshold | Evaluation window | Severity | First response | Escalation |
| --- | --- | --- | --- | --- | --- | --- |
| API request count (`RequestCount`, `AWS/ApplicationELB`) | ALB target group | > 250 req/s, or > 80% drop during 09:00 to 09:30 IST | 3 of 3 x 1 min | P2 | Check if traffic is retries or abuse; verify ECS scaled up. On sudden drop, check Route 53 and ALB | Escalate to Incident Lead within 10 min if > 300 req/s or traffic cannot reach ALB |
| API latency p95 (`TargetResponseTime` `p95`, `AWS/ApplicationELB`) | ALB target group | Warn > 600 ms; Crit > 800 ms | Warn: 3 of 5 x 1 min; Crit: 3 of 3 x 1 min | P3 / P1 | Inspect X-Ray traces > 800 ms (ALB queue vs API CPU vs DB wait). Confirm healthy tasks match schedule | If unresolved in 10 min or paired with 5xx, page Senior Cloud/DB On-Call; scale out or roll back |
| HTTP 5xx rate (metric math, `AWS/ApplicationELB`) | ALB target group & ELB | Warn > 0.5%; Crit > 1.0% (only when `RequestCount >= 20/min`) | Warn: 2 of 3 x 1 min; Crit: 2 of 2 x 1 min | P3 / P1 | Filter CloudWatch Logs by `status_code >= 500` and `error_code`. Distinguish 502/503/504 from 500. Roll back if post-deploy | Immediate P1 page; if > 5% for 3 min or > 10 min total, escalate to Engineering Manager and DB Architect |
| ECS CPU (`CPUUtilization`, `AWS/ECS`) | ECS service | Warn > 70%; Crit > 85% | Warn: 3 of 5 x 1 min; Crit: 3 of 3 x 1 min | P3 / P2 | Confirm target tracking is launching tasks. If already at 16 tasks, check for hot endpoints or loops | Escalate within 10 min if tasks fail to launch (quotas or subnet IPs) or CPU stays > 85% |
| ECS memory (`MemoryUtilization`, `AWS/ECS`) | ECS service | Warn > 75%; Crit > 88% | Warn: 3 of 5 x 1 min; Crit: 2 of 2 x 1 min | P3 / P2 | Check stopped task exit codes (137 / OOM) and compare memory against last deploy digest | Escalate to API owner and roll back to `PREV_TD` if OOM kills cause 5xx or churn |
| DB connections (`DatabaseConnections`, `AWS/RDS`) | RDS PostgreSQL | Warn > 240; Crit > 300 (against ~350 limit) | Warn: 3 of 3 x 1 min; Crit: 2 of 2 x 1 min | P3 / P1 | Check `pg_stat_activity` for `idle in transaction` leaks, lock waits, or rolling deploy surge | Escalate to DB Architect if still > 300 after clearing stuck sessions; evaluate RDS Proxy |
| DB CPU (`CPUUtilization`, `AWS/RDS`) | RDS PostgreSQL | Warn > 70%; Crit > 85% | Warn: 3 of 5 x 1 min; Crit: 3 of 3 x 1 min | P3 / P1 | Check Performance Insights / `pg_stat_statements` for slow queries, Seq Scans, or lock contention | Escalate to DB Architect within 10 min; plan query fix or instance resize |
| DB free storage (`FreeStorageSpace`, `AWS/RDS`) | RDS PostgreSQL | Warn < 20 GiB; Crit < 10 GiB | 2 of 2 x 5 min | P3 / P1 | Confirm storage autoscaling (`maxAllocatedStorage = 500 GiB`) is working; check WAL or table bloat | Escalate immediately at < 10 GiB (full disk puts RDS into outage) |
| Target health-check failures (`UnHealthyHostCount`, `AWS/ApplicationELB`) | ALB target group | Warn >= 1; Crit >= 2 (or > 25% of tasks) | Warn: 3 of 3 x 1 min; Crit: 2 of 2 x 1 min | P2 / P1 | Check stopped task reasons, `/health/ready` logs, DB connectivity, and AZ balance | Escalate to Primary + Secondary On-Call if >= 50% unhealthy or one AZ drops out; roll back if post-deploy |
| Deployment failures (`SERVICE_DEPLOYMENT_FAILED` / GitHub run failure) | EventBridge + GitHub Actions | Any failed deployment, circuit-breaker rollback, or failed prod run | Immediate (1 event) | P2 (P1 if post-rollback != 200) | Verify `PREV_TD` is active and `/health/ready` returns 200. Check failed task logs and workflow summary | If rollback leaves service unhealthy, escalate to P1 On-Call + Lead and freeze deploys |

## 5xx rate metric math expression

```text
m1 = HTTPCode_Target_5XX_Count (Sum, 60s)
m2 = HTTPCode_ELB_5XX_Count    (Sum, 60s)
m3 = RequestCount              (Sum, 60s)
e1 = IF(m3 >= 20, ((FILL(m1,0) + FILL(m2,0)) / m3) * 100, 0)
```

The `m3 >= 20` guard avoids paging on-call when 1 out of 2 overnight requests returns an error. SNS alarm payloads include only the alarm name, metric value, timestamp, region, and console link (no PII).
