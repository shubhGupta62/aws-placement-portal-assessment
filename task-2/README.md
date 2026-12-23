# Task 2: Recovering a Delayed SQS Delivery Notification Queue

Incident runbook and proposed flow redesign for an SQS-to-Lambda worker delivering notifications to a partner API limited to 50 requests/sec.

No application code was written, no AWS resources were created or changed, and nothing in this folder has been deployed or tested live. All Task 1 files remain untouched.

## Incident summary

At `14:00 UTC`, Lambda worker concurrency was raised from `20` to `100`. During a burst (`80 req/s` at `14:05 UTC`), outbound calls exceeded the partner's `50 req/s` limit. The handler caught HTTP `429`, sent a new copy back to SQS with no delay, and returned success. Even after external traffic fell to `35 req/s` (below the `50 req/s` limit), total partner calls stayed at `87-89 req/s`, successful deliveries fell to `21-22 req/s`, oldest message age climbed from `8 s` to `530 s` (target: under `120 s`), and the DLQ grew to `61` uninspected messages.

## Deliverables

- [`README.md`](./README.md): overview, incident summary, and assumptions.
- [`runbook.md`](./runbook.md): on-call response plan, mitigation, retry and rate-limiting design, idempotency, DLQ handling, CloudWatch dashboard/alarms, and recovery criteria.
- [`architecture-flow.drawio`](./architecture-flow.drawio): editable Draw.io diagram showing the current faulty flow (red) and proposed reliable flow (green).
- [`architecture-flow.png`](./architecture-flow.png): PNG exported directly from `architecture-flow.drawio`.

## Assumptions and unverified details

Verify these against the live AWS account and partner API before making permanent changes:

- `Incoming/sec` in the incident table measures external upstream traffic, not the handler's self-requeued `429` copies (since `429/sec` hit `68/s` while `Incoming/sec` was `35/s`).
- SQS queue type (Standard vs FIFO), visibility timeout, redrive `maxReceiveCount`, Lambda timeout, and event source mapping batch size are not provided.
- Whether Lambda runs inside a VPC/NAT or shares egress IPs with other services is unknown.
- Whether the partner API returns a `Retry-After` header, supports a client idempotency key, or applies a penalty/cooldown window when throttled is unverified.
- Why `61` messages reached the DLQ is unverified because the DLQ has not been inspected yet.
- Proposed supporting stores (DynamoDB for idempotency and Redis or DynamoDB for the shared token-bucket rate limiter) are design choices, not existing resources confirmed in the account.
