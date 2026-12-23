-- Validation script for a disposable local test database (do not run on production).
-- Usage:
--   psql -v ON_ERROR_STOP=1 -d placement_portal -f database/schema.sql
--   psql -v ON_ERROR_STOP=1 -d placement_portal -f database/validation.sql
--
-- Checks:
--   1. Required constraint and indexes exist.
--   2. Duplicate (student_id, job_id) raises SQLSTATE 23505.
--   3. Reusing idempotency_key on another job raises SQLSTATE 23505.
--   4. Invalid status raises SQLSTATE 23514.
--   5. Two-statement ON CONFLICT retry returns the existing row.
--   6. Latest 20 query returns 20 rows in DESC order with tie-breaking.
--   7. EXPLAIN plan for the latest 20 query.
--
-- Note: Parallel two-session testing and pg_dump/pg_restore steps are in database/README.md.

\set ON_ERROR_STOP on

BEGIN;

-- Seed sample data inside a transaction (rolled back at the end)
INSERT INTO students (student_id, roll_number, full_name, email)
SELECT
    ('00000000-0000-4000-8000-' || lpad(i::text, 12, '0'))::uuid,
    'CS2026-' || lpad(i::text, 3, '0'),
    'Student ' || i,
    'student' || i || '@example.edu'
FROM generate_series(1, 30) AS i;

INSERT INTO jobs (job_id, company_name, title, opens_at, closes_at, is_active)
VALUES
    ('11111111-1111-4111-8111-000000000001'::uuid, 'Example Software Ltd', 'Backend Engineer', now() - interval '1 hour', now() + interval '1 day', TRUE),
    ('11111111-1111-4111-8111-000000000002'::uuid, 'Example Cloud Ltd',    'Cloud Engineer',   now() - interval '1 hour', now() + interval '1 day', TRUE);

-- Rows 24 and 25 share the same timestamp to verify tie-breaking on application_id DESC
INSERT INTO applications (application_id, student_id, job_id, status, submitted_at, idempotency_key)
SELECT
    ('22222222-2222-4222-8222-' || lpad(i::text, 12, '0'))::uuid,
    ('00000000-0000-4000-8000-' || lpad(i::text, 12, '0'))::uuid,
    '11111111-1111-4111-8111-000000000001'::uuid,
    'submitted',
    CASE
        WHEN i IN (24, 25) THEN TIMESTAMPTZ '2026-12-23 03:30:25+00'
        ELSE TIMESTAMPTZ '2026-12-23 03:30:00+00' + make_interval(secs => i)
    END,
    'idem-job1-' || i
FROM generate_series(1, 25) AS i;

-- Check 1: constraint and indexes exist
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'uq_applications_student_job'
    ) THEN
        RAISE EXCEPTION 'FAIL: missing constraint uq_applications_student_job';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_indexes
        WHERE indexname = 'idx_applications_job_submitted_desc'
    ) THEN
        RAISE EXCEPTION 'FAIL: missing index idx_applications_job_submitted_desc';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_indexes
        WHERE indexname = 'uq_applications_student_idem_key'
    ) THEN
        RAISE EXCEPTION 'FAIL: missing index uq_applications_student_idem_key';
    END IF;

    RAISE NOTICE 'PASS [1/6]: Schema constraints and indexes verified.';
END $$;

-- Check 2: duplicate (student_id, job_id) is rejected
DO $$
DECLARE
    v_caught BOOLEAN := FALSE;
BEGIN
    BEGIN
        INSERT INTO applications (student_id, job_id, status)
        VALUES (
            '00000000-0000-4000-8000-000000000001'::uuid,
            '11111111-1111-4111-8111-000000000001'::uuid,
            'submitted'
        );
    EXCEPTION WHEN unique_violation THEN
        v_caught := TRUE;
    END;

    IF NOT v_caught THEN
        RAISE EXCEPTION 'FAIL: duplicate (student_id, job_id) insert was allowed';
    END IF;

    RAISE NOTICE 'PASS [2/6]: Duplicate (student_id, job_id) rejected with SQLSTATE 23505.';
END $$;

-- Check 3: reusing the same idempotency_key for a different job is rejected
DO $$
DECLARE
    v_caught BOOLEAN := FALSE;
BEGIN
    BEGIN
        INSERT INTO applications (student_id, job_id, status, idempotency_key)
        VALUES (
            '00000000-0000-4000-8000-000000000001'::uuid,
            '11111111-1111-4111-8111-000000000002'::uuid,
            'submitted',
            'idem-job1-1'
        );
    EXCEPTION WHEN unique_violation THEN
        v_caught := TRUE;
    END;

    IF NOT v_caught THEN
        RAISE EXCEPTION 'FAIL: reused idempotency_key on another job was allowed';
    END IF;

    RAISE NOTICE 'PASS [3/6]: Reused idempotency_key rejected with SQLSTATE 23505.';
END $$;

-- Check 4: invalid status value is rejected
DO $$
DECLARE
    v_caught BOOLEAN := FALSE;
BEGIN
    BEGIN
        INSERT INTO applications (student_id, job_id, status)
        VALUES (
            '00000000-0000-4000-8000-000000000026'::uuid,
            '11111111-1111-4111-8111-000000000002'::uuid,
            'invalid_status'
        );
    EXCEPTION WHEN check_violation THEN
        v_caught := TRUE;
    END;

    IF NOT v_caught THEN
        RAISE EXCEPTION 'FAIL: invalid status was allowed';
    END IF;

    RAISE NOTICE 'PASS [4/6]: Invalid status rejected with SQLSTATE 23514.';
END $$;

-- Check 5: two-statement retry pattern matches queries.sql (Step A then Step B)
DO $$
DECLARE
    v_app_id   UUID;
    v_created  BOOLEAN := TRUE;
    v_idem_key VARCHAR(128);
BEGIN
    -- Step A: try insert
    INSERT INTO applications (student_id, job_id, status, idempotency_key)
    VALUES (
        '00000000-0000-4000-8000-000000000001'::uuid,
        '11111111-1111-4111-8111-000000000001'::uuid,
        'submitted',
        'idem-job1-1'
    )
    ON CONFLICT (student_id, job_id) DO NOTHING
    RETURNING application_id, idempotency_key
      INTO v_app_id, v_idem_key;

    -- Step B: separate SELECT when Step A inserted nothing
    IF NOT FOUND THEN
        v_created := FALSE;
        SELECT a.application_id, a.idempotency_key
          INTO v_app_id, v_idem_key
        FROM applications a
        WHERE a.student_id = '00000000-0000-4000-8000-000000000001'::uuid
          AND a.job_id     = '11111111-1111-4111-8111-000000000001'::uuid;
    END IF;

    IF v_created IS DISTINCT FROM FALSE
       OR v_app_id IS DISTINCT FROM '22222222-2222-4222-8222-000000000001'::uuid
       OR v_idem_key IS DISTINCT FROM 'idem-job1-1' THEN
        RAISE EXCEPTION 'FAIL: retry returned unexpected row (id=%, key=%, created=%)',
            v_app_id, v_idem_key, v_created;
    END IF;

    RAISE NOTICE 'PASS [5/6]: Idempotent retry returned original application_id.';
END $$;

-- Check 6: latest 20 rows for Job 1, with row 25 ordered before row 24
DO $$
DECLARE
    v_count    INT;
    v_first_id TEXT;
    v_sec_id   TEXT;
    v_last_id  TEXT;
BEGIN
    WITH latest20 AS (
        SELECT
            application_id,
            submitted_at,
            row_number() OVER (ORDER BY submitted_at DESC, application_id DESC) AS rn
        FROM applications
        WHERE job_id = '11111111-1111-4111-8111-000000000001'::uuid
        ORDER BY submitted_at DESC, application_id DESC
        LIMIT 20
    )
    SELECT
        count(*),
        max(CASE WHEN rn = 1  THEN application_id::text END),
        max(CASE WHEN rn = 2  THEN application_id::text END),
        max(CASE WHEN rn = 20 THEN application_id::text END)
      INTO v_count, v_first_id, v_sec_id, v_last_id
    FROM latest20;

    IF v_count <> 20 THEN
        RAISE EXCEPTION 'FAIL: expected 20 rows, got %', v_count;
    END IF;

    IF v_first_id <> '22222222-2222-4222-8222-000000000025'
       OR v_sec_id <> '22222222-2222-4222-8222-000000000024'
       OR v_last_id <> '22222222-2222-4222-8222-000000000006' THEN
        RAISE EXCEPTION 'FAIL: unexpected order (first=%, second=%, last=%)',
            v_first_id, v_sec_id, v_last_id;
    END IF;

    RAISE NOTICE 'PASS [6/6]: Latest 20 query returned 20 rows in DESC order.';
END $$;

EXPLAIN (COSTS, VERBOSE)
SELECT application_id, student_id, job_id, status, submitted_at
FROM applications
WHERE job_id = '11111111-1111-4111-8111-000000000001'::uuid
ORDER BY submitted_at DESC, application_id DESC
LIMIT 20;

ROLLBACK;
