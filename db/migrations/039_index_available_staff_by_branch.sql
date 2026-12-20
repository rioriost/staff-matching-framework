BEGIN;

CREATE INDEX staff_profiles_available_by_branch
    ON matching_core.staff_profiles (tenant_id, branch_id)
    WHERE availability_status = 'available';

COMMIT;
