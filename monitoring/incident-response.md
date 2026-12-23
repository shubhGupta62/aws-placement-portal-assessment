# Incident response runbook

## Severity levels

| Severity | Meaning | Ack target | Updates |
| --- | --- | --- | --- |
| P1 | Active SLO breach (`5xx > 1%`, `p95 > 800 ms`), DB outage, failed rollback, or data integrity issue | <= 5 min | Every 15 min |
| P2 | Reduced redundancy (1 AZ impacted, rollback triggered, high CPU/memory, unhealthy target) | <= 15 min | Every 30 min |
| P3 | Early warning before user impact (storage < 20%, connections > 240, p95 600 to 800 ms) | <= 1 hr (next business day off-peak) | As needed |

## General steps

1. Acknowledge the alert and check what changed recently (recent deploy, migration, scaling event, traffic jump).
2. Stabilize first: roll back if a deploy happened within the last 30 minutes, or raise ECS `desiredCount` if the 08:50 IST scale-out missed. Avoid destructive SQL during an incident.
3. Isolate the layer using trace IDs (edge/ALB, ECS/API, RDS, or AZ/network). Do not paste student PII into tickets or chat.
4. Confirm recovery for 10 straight minutes (`/health/ready = 200`, `5xx < 1%`, `p95 < 800 ms`, `UnHealthyHostCount = 0`).
5. Write a short post-incident note within 48 hours covering timeline, root cause, duplicate-row check, and follow-up fixes.

## Common playbooks

### High latency (`p95 > 800 ms`) or 5xx spike at 09:00
1. Check `RunningTaskCount` vs `DesiredTaskCount` (expected >= 10 by 08:50 IST).
2. If short on tasks, raise count manually:
   ```bash
   aws ecs update-service --cluster placement-portal-prod --service portal-api-prod --desired-count 12
   ```
3. Check X-Ray traces to separate task saturation from DB pool waits.
4. Check CloudWatch Logs for `lock_timeout`, `statement_timeout`, or pool acquire timeouts.
5. Let placement coordinators know retries are safe because submissions are idempotent.

### RDS connection exhaustion or high DB CPU
1. Connect through an approved SSM/bastion session and inspect sessions:
   ```sql
   SELECT state, wait_event_type, wait_event, count(*)
   FROM pg_stat_activity
   WHERE datname = current_database()
   GROUP BY 1, 2, 3
   ORDER BY 4 DESC;
   ```
2. Find queries running longer than 5 s:
   ```sql
   SELECT pid, now() - query_start AS duration, state, left(query, 120) AS query_prefix
   FROM pg_stat_activity
   WHERE state <> 'idle' AND now() - query_start > interval '5 seconds'
   ORDER BY duration DESC;
   ```
3. Cancel stuck queries with `pg_cancel_backend(<pid>)` before considering `pg_terminate_backend`.
4. Confirm a rolling deployment did not briefly push task count too high.

### Bad deployment or failed rollback
1. Verify whether ECS circuit breaker or GitHub Actions already restored `PREV_TD` and `/health/ready` returns `200`.
2. For manual rollback:
   ```bash
   aws ecs list-task-definitions --family-prefix portal-api-prod --sort DESC --max-items 5
   aws ecs update-service --cluster placement-portal-prod --service portal-api-prod \
     --task-definition portal-api-prod:<KNOWN_GOOD_REV> --force-new-deployment
   aws ecs wait services-stable --cluster placement-portal-prod --services portal-api-prod
   ```
3. Check whether a schema migration ran; involve the DB owner before reopening writes if it is not backward compatible.

### Single AZ degradation
1. Confirm RDS Multi-AZ failover finished (60 to 120 s DNS switch).
2. Confirm ALB sends traffic only to healthy targets in the surviving AZ and capacity holds up.
3. Verify no duplicates slipped through:
   ```sql
   SELECT student_id, job_id, count(*)
   FROM applications
   GROUP BY student_id, job_id
   HAVING count(*) > 1;
   ```
   Expected result: `0` rows.

## Contacts and privacy

Fill in on-call contacts (Primary On-Call, Secondary On-Call, DB Architect, Placement Coordinator) before launch. Refer to incidents using IST timestamps, `trace_id`, error codes, and counts only. Never share student emails, names, roll numbers, tokens, or DB passwords.
