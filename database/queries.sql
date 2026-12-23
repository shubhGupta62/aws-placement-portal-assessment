-- Common PostgreSQL queries for the placement portal API.
-- All examples use bind parameters ($1, $2, $3) rather than string interpolation.

-- Q1: Latest 20 applications for a given job
-- Uses idx_applications_job_submitted_desc to avoid sorting.
-- Selects only needed columns instead of SELECT * so student email/name are not exposed by default.
SELECT
    a.application_id,
    a.student_id,
    a.job_id,
    a.status,
    a.submitted_at
FROM applications AS a
WHERE a.job_id = $1::uuid
ORDER BY a.submitted_at DESC, a.application_id DESC
LIMIT 20;

-- Q2: Concurrency-safe, idempotent submission pattern
-- Under READ COMMITTED, run Step A and Step B as two separate statements in the
-- same transaction (not inside one CTE). A fallback SELECT inside the same CTE
-- shares the earlier snapshot and can miss a row committed while INSERT waited
-- on the unique index lock.
--
--   BEGIN;
--   SET LOCAL lock_timeout = '2s';
--   SET LOCAL statement_timeout = '3s';
--
--   -- Step A: try atomic insert
--   INSERT INTO applications (student_id, job_id, status, idempotency_key)
--   SELECT $1::uuid, $2::uuid, 'submitted', NULLIF(btrim($3::text), '')
--   WHERE EXISTS (
--       SELECT 1
--       FROM jobs j
--       WHERE j.job_id = $2::uuid
--         AND j.is_active = TRUE
--         AND now() BETWEEN j.opens_at AND j.closes_at
--   )
--   ON CONFLICT (student_id, job_id) DO NOTHING
--   RETURNING application_id, student_id, job_id, status, submitted_at,
--             idempotency_key;
--
--   -- Step B: run only if Step A returned 0 rows (gets a fresh snapshot)
--   SELECT application_id, student_id, job_id, status, submitted_at,
--          idempotency_key
--   FROM applications
--   WHERE student_id = $1::uuid
--     AND job_id     = $2::uuid;
--
--   COMMIT;
--
-- API response handling:
--   Step A returned 1 row                          -> 201 Created
--   Step A = 0, Step B = 0                         -> 400/404/409 (job missing, inactive, or closed)
--   Step A = 0, Step B = 1, matching key           -> 200 OK (safe retry replay)
--   Step A = 0, Step B = 1, different or NULL key  -> 409 Conflict (duplicate application)
--   SQLSTATE 23505 on uq_applications_student_idem_key -> 422/409 (key reused for another job)

-- Q3: A student's own applications (uses leading student_id column of uq_applications_student_job)
SELECT
    a.application_id,
    a.job_id,
    j.company_name,
    j.title,
    a.status,
    a.submitted_at
FROM applications AS a
JOIN jobs AS j ON j.job_id = a.job_id
WHERE a.student_id = $1::uuid
ORDER BY a.submitted_at DESC;

-- Q4: Check query plan for Q1 after loading realistic data
-- EXPLAIN (ANALYZE, BUFFERS)
-- SELECT application_id, student_id, job_id, status, submitted_at
-- FROM applications
-- WHERE job_id = '<job-uuid>'::uuid
-- ORDER BY submitted_at DESC, application_id DESC
-- LIMIT 20;
