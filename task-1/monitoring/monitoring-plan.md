# Monitoring and observability plan

Monitoring uses Amazon CloudWatch (metrics, logs, alarms, Container Insights) and AWS X-Ray via an OpenTelemetry / ADOT collector sidecar. Target thresholds are p95 latency under 800 ms and HTTP 5xx under 1%; neither target is verified until load testing runs against staging.

## Telemetry sources

| Signal | Source | Retention | Notes |
| --- | --- | --- | --- |
| Metrics | ALB, ECS Container Insights, RDS Enhanced Monitoring | 15 months | Do not use `student_id` or `application_id` as custom metric dimensions |
| Logs | Structured JSON stdout to `/ecs/placement-portal-api` | 30 days | Log `trace_id`, `request_id`, route template, status code, latencies, and error code only |
| Traces | ALB, API container (OTel/ADOT), PostgreSQL driver to X-Ray | 30 days | Sample 100% of 5xx and requests > 800 ms; 5% baseline on healthy traffic |
| Deploy events | ECS events via EventBridge, GitHub Actions summary | 90 days | Forward failed deployments and rollbacks to SNS |

Exact alarm thresholds, windows, severities, and escalation steps are in [`alarms.md`](./alarms.md).

## Distributed tracing without student PII

```text
Student (HTTPS 443)
  -> ALB: sets/forwards X-Amzn-Trace-Id
  -> ECS API (OTel/ADOT): reads trace header, emits span with route template
     ("POST /v1/jobs/:job_id/applications") and safe tags only
     (http.method, status_code, db.operation, db.table, retry.replayed, error_code)
  -> RDS PostgreSQL: child DB span with parameterized SQL only (no bind values)
  -> AWS X-Ray: full waterfall (ALB -> API -> DB pool wait -> SQL)
```

Privacy rules:
- Never emit `full_name`, `email`, `roll_number`, raw `student_id`, `Authorization` headers, cookies, request bodies, or SQL bind parameters into logs, traces, or metrics.
- Use an explicit field allow-list in the logger and OTel span processor instead of dumping full request objects.
- Encrypt CloudWatch log groups with KMS and limit log-read IAM access to engineering/on-call roles.
- Return `X-Request-Id` / `trace_id` in error responses so students can report an opaque ID for debugging without putting personal data into logs.

## Opening-window checks (IST)

- 08:45: confirm ECS scheduled scaling brought `desiredCount` to 10 healthy tasks across both AZs, RDS CPU is low, free storage is above 20%, and no alarms are firing.
- 09:00 to 09:30: watch ALB latency p95, 5xx rate, and DB connections. Pause deployments during this window.
- 09:45: confirm scale-back to baseline completes without latency spikes, then record peak RPS, max DB connections, p95/p99, and 5xx count to adjust future schedules.
