BEGIN;

ALTER TABLE matching_core.match_proposals
    ADD CONSTRAINT match_proposals_order_fk
        FOREIGN KEY (tenant_id, order_id) REFERENCES matching_core.job_orders (tenant_id, order_id),
    ADD CONSTRAINT match_proposals_staff_fk
        FOREIGN KEY (tenant_id, staff_id) REFERENCES matching_core.staff_profiles (tenant_id, staff_id);

CREATE INDEX match_proposals_order_idx ON matching_core.match_proposals (tenant_id, order_id);
CREATE INDEX match_proposals_staff_idx ON matching_core.match_proposals (tenant_id, staff_id);

COMMIT;
