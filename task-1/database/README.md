# PostgreSQL database notes

Files in this folder target PostgreSQL 14+ (RDS for PostgreSQL 16 Multi-AZ in production):
- [`schema.sql`](./schema.sql): tables, foreign keys, checks, unique constraints, indexes, and `updated_at` trigger.
- [`queries.sql`](./queries.sql): latest-20 query, concurrency-safe submission pattern, student history query, and `EXPLAIN` template.
- [`validation.sql`](./validation.sql): runnable test script (seeds synthetic rows, runs 6 assertions, prints `EXPLAIN`, then rolls back).

## Schema summary

| Table | Primary key | Main constraints |
| --- | --- | --- |
| `students` | `student_id UUID` | Unique `roll_number` and `email` |
| `jobs` | `job_id UUID` | `CHECK (closes_at > opens_at)`, `is_active` boolean |
| `applications` | `application_id UUID` | FKs to `students` and `jobs` (`ON DELETE RESTRICT`), `CHECK` on `status`, `UNIQUE (student_id, job_id)`, optional `idempotency_key`, `submitted_at TIMESTAMPTZ`, `updated_at TIMESTAMPTZ` |

UUID keys avoid exposing sequential counts or letting callers guess other students' application IDs. The `status` column uses a `CHECK` constraint instead of a PostgreSQL `ENUM` so adding statuses later avoids awkward `ALTER TYPE` migrations.

## Concurrency, retries, and transaction handling

Checking with `SELECT` before `INSERT` leaves a race condition when two requests hit different ECS tasks at the same time. Instead, writes rely on `UNIQUE (student_id, job_id)` inside a short `READ COMMITTED` transaction with `SET LOCAL lock_timeout = '2s'` and `SET LOCAL statement_timeout = '3s'`:

1. Run `INSERT ... ON CONFLICT (student_id, job_id) DO NOTHING RETURNING ...` (Step A).
   - If 1 row is returned, it is a new submission (`201 Created`).
2. If Step A returns 0 rows, run a separate `SELECT` for `(student_id, job_id)` inside the same transaction (Step B).
   - Running Step B as its own statement matters in PostgreSQL: under `READ COMMITTED`, a fallback `SELECT` inside the same CTE shares the earlier snapshot and misses a row committed while Step A waited on the unique index lock. The two-session test below caught this bug and verified the two-statement fix.
   - If Step B returns 0 rows, the job is missing, inactive, or closed.
   - If Step B's `idempotency_key` matches the request key, replay the original `application_id` (`200 OK`).
   - Otherwise return `409 Conflict` (duplicate application).

Reusing the same `idempotency_key` for a different `job_id` fails with `SQLSTATE 23505` from `uq_applications_student_idem_key`.

## Indexes on `applications`

Kept minimal to limit write overhead at 200 req/s:

| Index | Columns / condition | Purpose |
| --- | --- | --- |
| `applications_pkey` | `(application_id)` | Primary key and tie-breaker |
| `uq_applications_student_job` | `(student_id, job_id)` UNIQUE | Blocks duplicate applications and supports student lookups |
| `idx_applications_job_submitted_desc` | `(job_id, submitted_at DESC, application_id DESC)` | Serves the latest-20 query without sorting |
| `uq_applications_student_idem_key` | `(student_id, idempotency_key) WHERE idempotency_key IS NOT NULL` | Ensures retry keys stay unique per student |
| `idx_applications_active_by_job` | `(job_id, status) WHERE status IN ('submitted','under_review','shortlisted')` | Keeps active recruiter queue scans small |

On very small tables, PostgreSQL may pick a Seq Scan because reading one page is cheaper than touching an index. Re-run `EXPLAIN (ANALYZE, BUFFERS)` with realistic row counts before tuning.

## Backup and restore testing

In production (RDS): enable automated backups with 14-day retention (point-in-time recovery via WAL), take a manual snapshot before major placement drives (for example, 08:00 IST), and test restoration monthly onto a separate temporary RDS instance (record restore time, run row counts and `validation.sql`, then delete the temporary instance).

Locally or before migrations:
```bash
pg_dump -Fc -h <host> -p <port> -U <user> -d placement_portal -f portal_backup.dump
createdb -h <host> -p <port> -U <user> placement_portal_restore
pg_restore -h <host> -p <port> -U <user> -d placement_portal_restore --no-owner --exit-on-error portal_backup.dump
psql -h <host> -p <port> -U <user> -d placement_portal_restore -c "SELECT count(*) FROM applications;"
```

## Validation commands

```bash
psql -v ON_ERROR_STOP=1 -h localhost -p 5432 -U postgres -d placement_portal -f database/schema.sql
psql -v ON_ERROR_STOP=1 -h localhost -p 5432 -U postgres -d placement_portal -f database/validation.sql
```

Verified locally on PostgreSQL 18 (temporary cluster, deleted after test): `schema.sql` succeeded, all 6 checks in `validation.sql` passed, two parallel sessions inserting the same `(student_id, job_id)` left exactly 1 row (Session 2 waited `1.19 s` and returned Session 1's `application_id`), and `pg_dump -Fc` / `pg_restore` preserved the data and passed `validation.sql` again.
