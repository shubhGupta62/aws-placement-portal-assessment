# Incident Runbook: SQS Notification Queue Delay and Partner 429 Throttling

Practical response and recovery plan for the delayed SQS delivery notification queue. Do not assume any configuration marked **unverified** below matches the live account; check it first. No code or AWS changes in this runbook have been deployed or tested.

## 1. Incident impact and metrics

Target SLO: oldest message age under `120 s`. Partner API limit: `50 req/s` (about `1 s` per call, `1` API call per message).

| UTC | Incoming/s | Sent/s | Gap (`Sent - In`) | Partner 429/s | Est. calls/s (`Sent + 429`) | 429 share | DLQ total | Oldest age |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 13:55 | 30 | 30 | `0/s` | 0 | 30 | 0% | 0 | 8 s |
| 14:05 | 80 | 48 | `-32/s` | 31 | 79 | 39.2% | 4 | 146 s |
| 14:15 | 35 | 22 | `-13/s` | 65 | 87 | 74.7% | 39 | 410 s |
| 14:20 | 35 | 21 | `-14/s` | 68 | 89 | 76.4% | 61 | 530 s |

- Age crossed the `120 s` target by `14:05` (`146 s`) and grew at roughly `24-26 s/min` through `14:20` (`530 s`, `4.4x` target).
- Between `14:15` and `14:20`, external traffic (`35/s`) was below the partner limit (`50/s`), yet successful sends dropped to `21-22/s` while total calls stayed near `88/s`.
- DLQ growth accelerated from `+0.4/min` (`13:55-14:05`) to `+3.5/min` (`14:05-14:15`) and `+4.4/min` (`14:15-14:20`).

## 2. Confirmed facts vs hypotheses

**Confirmed**
- Lambda worker concurrency was raised from `20` to `100` at `14:00 UTC`.
- Partner API limit is `50 req/s`; observed combined calls reached `79`, `87`, and `89 req/s`.
- The handler catches HTTP `429`, sends a new copy to SQS immediately, and returns success.
- Logs show repeated attempts for the same notification within seconds.
- Lambda `Errors` remained near zero because `429` was swallowed as success.
- DLQ count reached `61` and has not been inspected.

**Hypotheses (verify during triage)**
- The partner may enforce a sliding window, burst penalty, or shared account quota, which would explain why `Sent/s` fell from `48/s` to `21/s` under `~88 req/s` load.
- Pure `429` re-enqueueing resets `ApproximateReceiveCount` on each new `SendMessage`, so the `61` DLQ messages likely hit a separate failure path (timeouts, unhandled 5xx/exceptions, visibility expiry, or `SendMessage` failures).
- Total calls plateaued at `87-89/s` rather than `100/s`, likely due to SQS polling lag, batching, cold starts, or >`1 s` call latency.
- `Incoming/sec` is assumed to reflect external producers only; verify CloudWatch `NumberOfMessagesSent` to separate external inflow from handler re-enqueues.
- Whether any duplicate notifications were delivered after timeouts or ambiguous responses is unknown.

## 3. First 15-minute response timeline

| Minutes | Owner | Action |
|---|---|---|
| 0-2 | On-call | Acknowledge alert, open incident channel, record current `ApproximateAgeOfOldestMessage`, `NumberOfMessagesVisible`, `429/s`, `Sent/s`, and DLQ depth. |
| 2-5 | On-call | Verify live Lambda reserved concurrency, event source mapping batch size, SQS visibility timeout, `maxReceiveCount`, and Lambda timeout (do not guess). |
| 5-8 | On-call (with lead approval) | Apply temporary reversible concurrency reduction to slow outbound bursts (see Section 5). Do not purge either queue. |
| 8-12 | On-call | Peek 5-10 DLQ messages without deleting them; check CloudWatch Logs for error types, partner response headers (including whether `Retry-After` exists), and repeated notification IDs. |
| 12-15 | On-call + IC | Confirm with partner whether the `50 req/s` limit or a cooldown penalty is active, check upstream producer traffic after `14:05`, and prepare the hotfix/rollback decision. |

## 4. Escalation and approval requirements

| Action | Approval needed | Escalate to |
|---|---|---|
| Read-only inspection (logs, metrics, DLQ peek) | None | On-call engineer |
| Temporary Lambda concurrency change (reversible) | On-call + notify Incident Lead | Primary on-call / Service Owner |
| Emergency handler deploy (stop `SendMessage` loop) | Peer review or Incident Commander | Engineering Lead |
| Changing SQS `visibilityTimeout` or `maxReceiveCount` | Service Owner | Cloud / DevOps Lead |
| DLQ redrive or deleting any message | Service Owner + verification of idempotency/root cause | Incident Commander + Partner contact if duplicates risk exists |
| Raising partner limit or clearing account penalty | Partner approval | Vendor / Account Manager |

## 5. Immediate reversible mitigation

1. **Lower Lambda reserved concurrency temporarily** (for example, `30` to `35` while partner calls average ~`1 s`) and record the previous value (`100`) so it can be restored cleanly.
   - Important: concurrency is **not** a requests-per-second cap. Concurrency limits simultaneous executions; actual RPS is `concurrency / avg_latency`. If partner latency drops from `1 s` to `0.2 s`, `30` concurrent workers can send `150 req/s`. Treat this strictly as an emergency brake until a real outbound rate limiter is in place.
2. **Watch `Partner 429/s` and `Sent/s` for 2-3 minutes.**
   - If `429/s` stays high even below `40 req/s`, stop blaming concurrency alone: check for another client sharing the partner quota, a partner-side outage, or a lowered limit.
3. **Do not purge the main queue or DLQ.**
4. **Stop the immediate `SendMessage` loop as soon as a hotfix can ship** (Section 6). Check `maxReceiveCount` and visibility timeout before letting `429` return as failures so healthy messages do not jump straight into the DLQ.

## 6. Handling HTTP 429, 5xx, timeouts, and partial batch failures

### Do not duplicate messages on HTTP 429
Remove the `SendMessage` call inside the `429` catch block. Never delete/acknowledge a failed message and push a copy back to the queue; that creates a new `MessageId`, resets `ApproximateReceiveCount` to `1`, and hides failures from SQS redrive and Lambda error alarms.

### Outbound rate limiter (real RPS control)
Use a shared token-bucket or sliding-window rate limiter outside individual Lambda instances, starting with **`35-40 req/s` as an initial configurable target** (not a verified optimal rate; leaves `10-15 req/s` headroom under the `50 req/s` partner limit and should be tuned using live `429` and latency metrics):
- Implementation options (pick one based on existing stack; neither is confirmed present today): ElastiCache Redis Lua token bucket (preferred for low latency) or DynamoDB conditional atomic counter / lease table.
- Every outbound partner call must pass through this limiter before hitting the partner API. If a worker cannot acquire a token within a short wait (for example, `50-100 ms`), do **not** call the partner API; delay the original SQS message using `ChangeMessageVisibility` with jitter and report it in `batchItemFailures`.
- Keep Lambda reserved concurrency as a **secondary** safeguard against runaway scaling, not as the rate limiter.

### Classification of responses

SQS does **not** automatically route individual messages based on Lambda error type. SQS's native redrive policy only moves a message to the DLQ after `ApproximateReceiveCount` exceeds `maxReceiveCount`. Any early quarantine for non-retryable errors must be coded explicitly in the handler.

| Outcome | Action on original SQS message | DLQ / quarantine behavior |
|---|---|---|
| `2xx` success | Record `SENT` in idempotency store; allow SQS delete (omit from `batchItemFailures`) | Not sent to DLQ |
| `429` throttle | Do **not** call `SendMessage`. Set delayed retry via `ChangeMessageVisibility` and return message ID in `batchItemFailures` | Moves to DLQ automatically once `maxReceiveCount` is reached |
| `5xx` or network/connect timeout | Same delayed retry path; keep outbound HTTP timeout well below Lambda and SQS visibility timeouts | Moves to DLQ automatically once `maxReceiveCount` is reached |
| Non-retryable `4xx` (e.g., `400`, `422` payload error) or auth failure (`401`/`403`) | Explicitly publish the message plus failure metadata (`error_code`, `http_status`, `notification_id`, `failed_at`, no PII) to a quarantine/DLQ with `SendMessage`. **Only after `SendMessage` succeeds**, omit the original message ID from `batchItemFailures` so SQS deletes it. If `SendMessage` fails, include the original message ID in `batchItemFailures` so it is not lost. | Explicitly quarantined immediately (for systemic `401`/`403`, also alert and pause consumption rather than draining valid messages into quarantine) |
| Poison / unparseable message | Same explicit write-then-acknowledge flow: write raw payload reference and parse error to quarantine/DLQ, verify `SendMessage` succeeded, then let SQS delete the original | Explicitly quarantined immediately for inspection |

### Partial batch failures (`ReportBatchItemFailures`)
Enable `FunctionResponseTypes: ["ReportBatchItemFailures"]` on the SQS event source mapping (verify current setting first; unverified today).
- When a batch of `N` messages runs, successful messages are excluded from the response and deleted by SQS.
- Only failed or deferred message IDs are returned in `{"batchItemFailures": [{"itemIdentifier": "<messageId>"}]}`.
- Without this setting, one `429` in a batch can cause the whole batch to fail and resend already-delivered notifications.

## 7. Explicit delayed retry strategy (exponential backoff + jitter)

SQS Standard/FIFO queues do **not** automatically apply exponential backoff on retries. Without explicit delay handling, a failed message becomes visible again after the queue's fixed `VisibilityTimeout`.

On each retryable failure (`429`, `5xx`, timeout), compute the delay explicitly before calling `ChangeMessageVisibility` on the **original** `ReceiptHandle`:

1. **Read `Retry-After` only if present and valid.** Do not assume the partner returns it. If present (integer seconds or HTTP-date), clamp it between `1 s` and a safe ceiling (for example, `300 s`, always below SQS's `12 h` maximum visibility timeout).
2. **Fallback when `Retry-After` is absent or invalid:** use capped exponential backoff with **full jitter** based on SQS's `ApproximateReceiveCount`:
   - `base = 2 s`, `cap = 300 s`
   - `max_delay = min(cap, base * 2^(attempt - 1))`
   - `delay = random(0, max_delay)` (or floor at `1 s` so retries never fire instantly)
   - Example upper bounds (before jitter): attempt 1 -> `2 s`, attempt 2 -> `4 s`, attempt 3 -> `8 s`, attempt 4 -> `16 s`, attempt 5 -> `32 s`, capped at `300 s`.
3. Call `ChangeMessageVisibility(ReceiptHandle, VisibilityTimeout = delay)` and include the `MessageId` in `batchItemFailures` so SQS does not delete it.
4. Set `maxReceiveCount` (for example, `6-8` attempts, pending confirmation against live SLA) on the SQS redrive policy so persistently failing messages move to the DLQ instead of looping.
5. Verify `Lambda timeout < SQS VisibilityTimeout` (typically visibility timeout is at least `6x` Lambda timeout for the normal path) and note that calling `ChangeMessageVisibility` overrides visibility for that single receive only.

*(Alternative if delays longer than `12 h` or complex workflows are ever needed: Step Functions `Wait` state or EventBridge Scheduler. Not required for a `300 s` cap.)*

## 8. Persistent idempotency and duplicate prevention

Because SQS Standard provides at-least-once delivery, use a persistent store keyed by the logical `notification_id` (for example, a DynamoDB table with conditional writes; unverified if one already exists):

- **Before calling the partner:** run a conditional write (`attribute_not_exists(notification_id)` or lease expired) setting `status = IN_PROGRESS`, `lease_until = now + short_lease`, and `attempt_count`.
  - If `status == SENT`: skip the partner call and mark the SQS message as succeeded (delete).
  - If `status == IN_PROGRESS` and lease is still active: defer briefly (do not double-send).
- **On partner `2xx`:** update `status = SENT`, `sent_at`, and partner confirmation ID (if returned), with a TTL covering the maximum replay/redrive window (for example, `7-30 days`, matching business requirements).
- **On confirmed `429` or pre-send rate-limit refusal:** release/clear the `IN_PROGRESS` lease so the scheduled retry can proceed cleanly.
- **Limit on ambiguous timeouts (important):** a local idempotency store **cannot** guarantee exactly-once external delivery when a partner request times out after bytes leave the worker, because the partner may have processed the notification without returning a response. Handle that gap in one of two ways:
  1. **Partner-side idempotency (preferred if supported):** send a stable `Idempotency-Key` (for example, `notification_id`) on every attempt so the partner deduplicates retries safely.
  2. **Reconciliation (if partner has no idempotency key):** mark the local record `UNKNOWN_OUTCOME` instead of blindly resending, then check the partner's status/lookup endpoint or reconcile delivery logs before replaying or moving the message to quarantine/DLQ for review.

*(Keep personal recipient details out of idempotency records and logs; store only opaque IDs and delivery status.)*

## 9. DLQ inspection and controlled replay

Never blindly redrive the DLQ. The `61` messages arrived while the handler was swallowing `429` as success, so they may represent a separate bug.

1. **Sample without deleting:** receive a small batch with a short visibility timeout (or use SQS console message polling) and inspect:
   - `ApproximateReceiveCount`, `SentTimestamp`, `ApproximateFirstReceiveTimestamp`.
   - Error logs matched by `messageId` / `notification_id` (no PII).
   - Group counts by failure reason (`429`, `5xx`, timeout, `4xx` schema/auth, malformed JSON).
2. **Decide per group:**
   - Poison or permanently invalid payload -> fix upstream producer or archive for manual follow-up; do not replay.
   - Auth/config error (`401/403`) -> fix credentials first.
   - Valid transient failures (`429`, `5xx`, timeout) -> confirm they are still within the business freshness window (no stale/expired notifications).
3. **Replay safely (only after the rate limiter, retry fix, and idempotency check are live):**
   - Use SQS DLQ redrive (or a controlled replay script) at a **low rate** (for example, `5-10 msg/s` while watching `429/s` and oldest age on the main queue).
   - Stop immediately if `429/s` rises or new messages land back in the DLQ.

## 10. CloudWatch dashboard and actionable alarms

### Key dashboard widgets
- **Queue flow:** `ApproximateNumberOfMessagesVisible`, `ApproximateNumberOfMessagesNotVisible`, `NumberOfMessagesSent` (split external vs handler if custom metric added), `NumberOfMessagesDeleted`.
- **Queue health:** `ApproximateAgeOfOldestMessage` (line at `120 s`), DLQ `ApproximateNumberOfMessagesVisible`.
- **Partner outcomes (custom metrics / EMF):** `PartnerRequestsAttempted/s`, `PartnerSent2xx/s`, `Partner429/s`, `Partner5xx/s`, `PartnerTimeouts/s`, `PartnerLatencyMs` (p50/p95).
- **Worker & limiter:** Lambda `Invocations`, `ConcurrentExecutions`, `Duration`, `Throttles`, `Errors`, plus `RateLimiterDenied/s` and `IdempotencyDuplicatesSkipped/s`.

### Two actionable alarms (published to SNS -> on-call paging)

| Alarm | Metric & condition | Evaluation window | Severity | First action |
|---|---|---|---|---|
| **1. Queue age SLO breach** | `ApproximateAgeOfOldestMessage` > **`120 s`** on main SQS queue (optional warning at `90 s`) | `3 of 3` datapoints x `1 min` | P1 (SLO breach) | Verify `Sent/s` vs `Incoming/s`, `Partner429/s`, and rate-limiter cap. Run Section 5 if `429/s` is spiking; check Lambda errors/throttles if `429/s` is `0`. |
| **2. Sustained 429 throttle OR DLQ growth** | Custom EMF metric `Partner429Rate %` (`429 / total_calls * 100`) > **`5%`** (only when `total_calls >= 10/min`), **or** DLQ `ApproximateNumberOfMessagesVisible` increases by **`>= 5` messages** in 5 min (separate alarm expression or composite) | `2 of 2` x `1 min` (429 rate) / `1 of 1` x `5 min` (DLQ growth) | P1 / P2 | For `429`: confirm rate limiter cap is below `50 req/s` and check partner status/quota. For DLQ: inspect 5-10 messages immediately without deleting and halt replay if active. |

*(Avoid relying on Lambda `Errors` alone; during this incident, swallowing `429` kept Lambda `Errors` near zero while the queue backed up.)*

## 11. Measurable recovery criteria

Declare the incident recovered only after **all** conditions hold continuously for at least **15 minutes** under normal traffic:

- `ApproximateAgeOfOldestMessage` stays **below `120 s`** and trends down to baseline (~`8-30 s`).
- `Sent/s` matches or exceeds `Incoming/s` with no growing visible backlog.
- `Partner 429/s` stays **near `0`** (below `1%` of attempted calls) and total outbound calls stay within the configured limiter target (initially `<= 40 req/s`, adjusted once tested).
- Zero unapproved immediate `SendMessage` re-enqueues appear in logs or metrics for the same `notification_id`.
- DLQ message count stops growing (`+0` new messages over 15 minutes); existing `61` messages are inspected and either replayed cleanly or tracked with documented disposition.
- Verify no duplicate deliveries were recorded in the idempotency store (and reconcile any ambiguous timeout records).
