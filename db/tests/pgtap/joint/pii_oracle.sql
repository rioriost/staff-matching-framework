\set ON_ERROR_STOP on
\if :{?joint_pii_cases_file}
\else
DO $$ BEGIN RAISE EXCEPTION 'Pass -v joint_pii_cases_file=PATH for the generated Lean joint PII JSON'; END $$;
\endif
\setenv STAFFMATCH_JOINT_PII_CASES_FILE :joint_pii_cases_file
\set joint_oracle `jq -cse 'if length == 1 then .[0] else error("expected one JSON document") end' -- "$STAFFMATCH_JOINT_PII_CASES_FILE"`
\setenv STAFFMATCH_JOINT_PII_CASES_FILE

BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT plan(7 + 3 * 5440);

CREATE TEMP TABLE joint_oracle_manifest AS SELECT :'joint_oracle'::jsonb AS doc;
\unset joint_oracle
SELECT ok(
    doc -> 'schema_version' = '1'::jsonb AND doc -> 'case_count' = '5440'::jsonb
    AND jsonb_array_length(doc -> 'cases') = 5440,
    'Joint PII oracle has schema version 1 and exactly 5440 cases'
)
FROM joint_oracle_manifest;

SELECT is(count(*), 0::bigint, 'Every case has typed inputs and explicit boolean/nullable quota expectations')
FROM joint_oracle_manifest
CROSS JOIN LATERAL jsonb_array_elements(doc -> 'cases') AS j(row)
WHERE (
    jsonb_typeof(row -> 'case_id') = 'number' AND jsonb_typeof(row -> 'role') = 'string'
    AND jsonb_typeof(row -> 'principal_tenant') = 'number' AND jsonb_typeof(row -> 'resource_tenant') = 'number'
    AND jsonb_typeof(row -> 'consent') = 'boolean' AND jsonb_typeof(row -> 'jit_ticket') = 'boolean'
    AND jsonb_typeof(row -> 'used_15m') = 'number' AND jsonb_typeof(row -> 'used_24h') = 'number'
    AND jsonb_typeof(row -> 'expected_isolation_ok') = 'boolean'
    AND jsonb_typeof(row -> 'expected_remaining_15m_quota') IN ('null', 'number')
) IS NOT TRUE;

CREATE TEMP TABLE oracle_inputs AS
SELECT v.*, true AS is_quota_case
FROM joint_oracle_manifest
CROSS JOIN LATERAL jsonb_to_recordset(doc -> 'cases') AS v(
    case_id integer, principal_tenant integer, resource_tenant integer, role text,
    consent boolean, jit_ticket boolean, used_15m integer, used_24h integer,
    expected_isolation_ok boolean, expected_remaining_15m_quota integer
);
SELECT results_eq(
    $$SELECT case_id FROM oracle_inputs ORDER BY case_id$$,
    $$SELECT generate_series(1, 5440)$$,
    'Joint PII case IDs are unique and contiguous'
);
SELECT results_eq(
    $$SELECT principal_tenant, resource_tenant, role, consent, jit_ticket, used_15m, used_24h
      FROM oracle_inputs ORDER BY 1, 2, 3, 4, 5, 6, 7$$,
    $$SELECT p.tenant, r.tenant, roles.name, c.present, j.present, u.used_15m, d.used_24h
      FROM generate_series(1, 2) AS p(tenant)
      CROSS JOIN generate_series(1, 2) AS r(tenant)
      CROSS JOIN (VALUES ('Operator'), ('BranchManager'), ('ComplianceOfficer'), ('SecurityAdmin'), ('Viewer')) AS roles(name)
      CROSS JOIN (VALUES (false), (true)) AS c(present)
      CROSS JOIN (VALUES (false), (true)) AS j(present)
      CROSS JOIN generate_series(0, 16) AS u(used_15m)
      CROSS JOIN LATERAL (VALUES (u.used_15m), (59), (60), (61)) AS d(used_24h)
      ORDER BY 1, 2, 3, 4, 5, 6, 7$$,
    'Every ordered tenant pair, role, authorization pair and joint quota input occurs exactly once'
);

\ir ../support/pii_oracle_cases.sql
\ir ../support/pii_oracle_fixtures.sql

SELECT coalesce(max(audit_id), 0) AS audit_start FROM pii_vault.pii_access_audit_ledger \gset

CREATE FUNCTION pg_temp.probe_joint_oracle()
RETURNS SETOF text LANGUAGE plpgsql AS $$
DECLARE
    c oracle_cases%ROWTYPE;
    quota integer;
BEGIN
    FOR c IN SELECT * FROM oracle_cases ORDER BY case_id LOOP
        PERFORM set_config('app.current_tenant_id', c.principal_id::text, true);
        PERFORM set_config('app.user_id', c.actor_id::text, true);
        PERFORM set_config('app.current_role', c.role, true);
        RETURN NEXT is(EXISTS (SELECT 1 FROM matching_core.staff_profiles WHERE staff_id = c.staff_id),
                       c.expected_isolation_ok, format('Joint PII case %s: masked profile visibility', c.case_id));

        BEGIN
            SELECT remaining_15m_quota INTO STRICT quota
            FROM pii_vault.reveal_staff_contact(c.staff_id, c.proposal_id, 'candidate_offer_call', c.jit_id);
            IF quota IS NULL THEN
                RAISE EXCEPTION 'Joint PII case % returned a contact without a quota balance', c.case_id;
            END IF;
        EXCEPTION WHEN SQLSTATE '42501' OR SQLSTATE '54000' THEN
            IF (SQLSTATE = '42501' AND (
                    SQLERRM IN ('PII_ACCESS_DENIED: Complete authorized principal and branch required',
                                'PII_ACCESS_DENIED: Current proposal-scoped consent or JIT approval required')
                    OR (c.principal_id <> c.resource_id
                        AND SQLERRM = 'PII_CONTEXT_INVALID: Shared tenant, active membership, branch, proposal and contact required')
                ))
                OR (SQLSTATE = '54000' AND SQLERRM = 'PII_RATE_LIMIT_EXCEEDED: Reveal quota exceeded') THEN
                quota := NULL;
            ELSE
                RAISE;
            END IF;
        END;
        RETURN NEXT is(quota, c.expected_remaining_15m_quota,
                       format('Joint PII case %s: contact denied or revealed with exact remaining quota', c.case_id));
    END LOOP;
END;
$$;

GRANT SELECT ON oracle_cases TO staffmatch_pgtap_pii_oracle;
SET LOCAL ROLE staffmatch_pgtap_pii_oracle;
SELECT * FROM pg_temp.probe_joint_oracle();
RESET ROLE;

CREATE TEMP TABLE oracle_joint_reveals AS
SELECT * FROM pii_vault.pii_access_audit_ledger WHERE audit_id > :audit_start;

SELECT is(
    ARRAY[count(l.audit_id), count(l.audit_id) FILTER (WHERE
        l.tenant_id = c.principal_id AND l.operator_role = c.role
        AND l.staff_id = c.staff_id AND l.proposal_id = c.proposal_id AND l.purpose_code = 'candidate_offer_call'
        AND a.staff_id = l.staff_id AND a.proposal_id = l.proposal_id AND a.purpose_code = l.purpose_code
        AND CASE WHEN c.role = 'Operator' THEN a.kind = 'candidate_consent'
                 ELSE a.kind = 'jit_approval' AND a.authorization_id = c.jit_id AND a.grantee_user_id = c.actor_id
            END
    )],
    array_fill((c.expected_remaining_15m_quota IS NOT NULL)::integer::bigint, ARRAY[2]),
    format('Joint PII case %s: one correctly authorized audit row on success, none on denial', c.case_id)
)
FROM oracle_cases c
LEFT JOIN oracle_joint_reveals l ON l.operator_id = c.actor_id
LEFT JOIN pii_vault.staff_reveal_authorizations a ON a.tenant_id = l.tenant_id AND a.authorization_id = l.authorization_id
GROUP BY c.case_id
ORDER BY c.case_id;

SELECT is(count(*), 0::bigint, 'No joint PII probe writes an audit row for an unrelated actor')
FROM oracle_joint_reveals l
WHERE NOT EXISTS (SELECT 1 FROM oracle_cases c WHERE c.actor_id = l.operator_id);

SELECT * FROM finish();
ROLLBACK;
