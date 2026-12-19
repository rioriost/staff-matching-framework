BEGIN;

ALTER TABLE matching_core.job_order_ai_staging
    ALTER COLUMN schema_valid SET DEFAULT FALSE,
    ALTER COLUMN confidence_score SET DEFAULT 0.0,
    ALTER COLUMN gate_status SET DEFAULT 'pending';

ALTER TABLE matching_core.staff_ai_staging
    ALTER COLUMN schema_valid SET DEFAULT FALSE,
    ALTER COLUMN confidence_score SET DEFAULT 0.0,
    ALTER COLUMN gate_status SET DEFAULT 'pending';

COMMIT;
