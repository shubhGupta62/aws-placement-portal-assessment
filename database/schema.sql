-- Placement portal PostgreSQL schema (PostgreSQL 14+ / RDS PostgreSQL 16)
-- Uses UUID primary keys to avoid exposing sequential application counts,
-- a UNIQUE (student_id, job_id) constraint to block duplicates under concurrent
-- requests, and an optional idempotency_key for safe client retries.

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE IF NOT EXISTS students (
    student_id   UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
    roll_number  VARCHAR(32)  NOT NULL,
    full_name    VARCHAR(120) NOT NULL,
    email        VARCHAR(254) NOT NULL,
    created_at   TIMESTAMPTZ  NOT NULL DEFAULT now(),

    CONSTRAINT uq_students_roll_number UNIQUE (roll_number),
    CONSTRAINT uq_students_email       UNIQUE (email)
);

CREATE TABLE IF NOT EXISTS jobs (
    job_id        UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
    company_name  VARCHAR(150) NOT NULL,
    title         VARCHAR(150) NOT NULL,
    opens_at      TIMESTAMPTZ  NOT NULL,
    closes_at     TIMESTAMPTZ  NOT NULL,
    is_active     BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at    TIMESTAMPTZ  NOT NULL DEFAULT now(),

    CONSTRAINT chk_jobs_window CHECK (closes_at > opens_at)
);

CREATE TABLE IF NOT EXISTS applications (
    application_id   UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
    student_id       UUID         NOT NULL,
    job_id           UUID         NOT NULL,
    status           VARCHAR(24)  NOT NULL DEFAULT 'submitted',
    submitted_at     TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at       TIMESTAMPTZ  NOT NULL DEFAULT now(),
    idempotency_key  VARCHAR(128) NULL,

    -- RESTRICT prevents accidental deletion of students or jobs that already have applications
    CONSTRAINT fk_applications_student
        FOREIGN KEY (student_id)
        REFERENCES students (student_id)
        ON DELETE RESTRICT,

    CONSTRAINT fk_applications_job
        FOREIGN KEY (job_id)
        REFERENCES jobs (job_id)
        ON DELETE RESTRICT,

    -- CHECK is used instead of ENUM so new statuses can be added with a simple constraint update
    CONSTRAINT chk_applications_status
        CHECK (status IN ('submitted', 'under_review', 'shortlisted', 'rejected', 'withdrawn')),

    -- Main duplicate check enforced atomically by PostgreSQL
    CONSTRAINT uq_applications_student_job
        UNIQUE (student_id, job_id),

    CONSTRAINT chk_applications_idempotency_key_nonempty
        CHECK (idempotency_key IS NULL OR btrim(idempotency_key) <> '')
);

-- Indexes are kept minimal to limit write overhead during the 09:00 peak

-- Matches ORDER BY submitted_at DESC, application_id DESC LIMIT 20 for a single job
CREATE INDEX IF NOT EXISTS idx_applications_job_submitted_desc
    ON applications (job_id, submitted_at DESC, application_id DESC);

-- Keeps retry keys unique per student while ignoring NULL values
CREATE UNIQUE INDEX IF NOT EXISTS uq_applications_student_idem_key
    ON applications (student_id, idempotency_key)
    WHERE idempotency_key IS NOT NULL;

-- Smaller index for active review queues (skips rejected and withdrawn rows)
CREATE INDEX IF NOT EXISTS idx_applications_active_by_job
    ON applications (job_id, status)
    WHERE status IN ('submitted', 'under_review', 'shortlisted');

CREATE OR REPLACE FUNCTION set_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_applications_set_updated_at ON applications;
CREATE TRIGGER trg_applications_set_updated_at
    BEFORE UPDATE ON applications
    FOR EACH ROW
    EXECUTE FUNCTION set_updated_at();
