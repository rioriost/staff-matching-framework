\set oracle `jq -ce '{pii_vectors_count, pii_vectors, pii_quota_vectors_count, pii_quota_vectors}' contracts/lean-oracle-vectors.json`

BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT plan(1363);

CREATE TEMP TABLE oracle_vectors AS
SELECT * FROM jsonb_to_recordset(:'oracle'::jsonb -> 'pii_vectors') AS v(
    case_id integer, mode text, principal_tenant integer, principal_stamp integer,
    resource_tenant integer, resource_stamp integer, role text, consent boolean, jit_ticket boolean,
    velocity_tokens integer, expected_isolation_ok boolean, expected_pii_reveal_ok boolean
);
SELECT is(count(*), (:'oracle'::jsonb ->> 'pii_vectors_count')::bigint, 'PII vector count matches the oracle manifest')
FROM oracle_vectors;
SELECT results_eq(
    $$SELECT mode, count(*) FROM oracle_vectors GROUP BY mode ORDER BY mode$$,
    $$VALUES ('DeploymentStamp', 1280::bigint), ('SharedPoolRls', 640::bigint)$$,
    'The oracle contains 640 SharedPoolRls vectors and 1280 DeploymentStamp vectors (no Stamp differential)'
);

CREATE TEMP TABLE oracle_quota_vectors AS
SELECT * FROM jsonb_to_recordset(:'oracle'::jsonb -> 'pii_quota_vectors') AS v(
    case_id integer, role text, used_15m integer, used_24h integer, expected_remaining_15m_quota integer
);
SELECT is(count(*), (:'oracle'::jsonb ->> 'pii_quota_vectors_count')::bigint, 'PII quota vector count matches the oracle manifest')
FROM oracle_quota_vectors;

CREATE TEMP VIEW oracle_inputs AS
SELECT case_id, principal_tenant, resource_tenant, role, consent, jit_ticket, velocity_tokens,
       15 - velocity_tokens AS used_15m, 15 - velocity_tokens AS used_24h, expected_isolation_ok,
       CASE WHEN expected_pii_reveal_ok THEN velocity_tokens - 1 END AS expected_remaining_15m_quota,
       false AS is_quota_case
FROM oracle_vectors WHERE mode = 'SharedPoolRls'
UNION ALL
SELECT case_id, 1, 1, role, role = 'Operator', role <> 'Operator', NULL, used_15m, used_24h,
       true, expected_remaining_15m_quota, true
FROM oracle_quota_vectors;

\ir support/pii_oracle_cases.sql

SELECT is(count(*), 640::bigint, 'All SharedPoolRls isolation vectors have runnable fixtures')
FROM oracle_cases WHERE NOT is_quota_case;
SELECT is(count(*), 72::bigint, 'All dual-window quota vectors have runnable fixtures')
FROM oracle_cases WHERE is_quota_case;
SELECT results_eq(
    $$SELECT velocity_tokens, count(DISTINCT (principal_tenant, resource_tenant, role, consent, jit_ticket))
      FROM oracle_cases WHERE NOT is_quota_case GROUP BY velocity_tokens ORDER BY velocity_tokens$$,
    $$SELECT balance, 40::bigint FROM generate_series(0, 15) AS s(balance)$$,
    'Each exact balance has 40 distinct SharedPoolRls inputs without counting stamps'
);

\ir support/pii_oracle_fixtures.sql

CREATE FUNCTION pg_temp.oracle_reveal(staff uuid, proposal uuid, jit uuid)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    quota integer;
BEGIN
    SELECT remaining_15m_quota INTO STRICT quota
    FROM pii_vault.reveal_staff_contact(staff, proposal, 'candidate_offer_call', jit);
    IF quota IS NULL THEN
        RAISE EXCEPTION 'Oracle reveal returned a contact without a quota balance';
    END IF;
    RETURN quota;
EXCEPTION WHEN SQLSTATE '42501' OR SQLSTATE '54000' THEN
    IF (SQLSTATE = '42501' AND (starts_with(SQLERRM, 'PII_ACCESS_DENIED:') OR starts_with(SQLERRM, 'PII_CONTEXT_INVALID:')))
       OR (SQLSTATE = '54000' AND starts_with(SQLERRM, 'PII_RATE_LIMIT_EXCEEDED:')) THEN
        RETURN NULL;
    END IF;
    RAISE;
END;
$$;

-- Reuse a shared fixture whose matching Stamp vector permits a reveal. Changing only
-- the placement verifies the shared RPC's deny boundary, not a deployed Stamp.
SELECT c.principal_id, c.actor_id, c.role, c.staff_id, c.proposal_id, v.case_id
FROM oracle_vectors v
JOIN oracle_cases c USING (principal_tenant, resource_tenant, role, consent, jit_ticket, velocity_tokens)
WHERE v.mode = 'DeploymentStamp' AND v.principal_stamp = v.resource_stamp
  AND v.expected_pii_reveal_ok AND v.role = 'Operator' AND v.consent AND NOT v.jit_ticket
  AND v.velocity_tokens = 15 AND NOT c.is_quota_case AND c.expected_remaining_15m_quota IS NOT NULL
\gset stamp_probe_

UPDATE saas_control.tenant_placements SET isolation_mode = 'deployment_stamp'
WHERE tenant_id = :'stamp_probe_principal_id';

SET LOCAL ROLE staffmatch_pgtap_pii_oracle;
SET LOCAL app.current_tenant_id = :'stamp_probe_principal_id';
SET LOCAL app.user_id = :'stamp_probe_actor_id';
SET LOCAL app."current_role" = :'stamp_probe_role';
SELECT throws_ok(
    format('SELECT * FROM pii_vault.reveal_staff_contact(%L, %L, %L)',
           :'stamp_probe_staff_id', :'stamp_probe_proposal_id', 'candidate_offer_call'),
    '42501', 'PII_CONTEXT_INVALID: Shared tenant, active membership, branch, proposal and contact required',
    format('Shared RPC denies Stamp placement for otherwise allowed Lean Stamp case %s', :'stamp_probe_case_id')
);
RESET ROLE;

SELECT is(count(*), 0::bigint, 'The denied Stamp reveal leaves no PII audit rows')
FROM pii_vault.pii_access_audit_ledger WHERE operator_id = :'stamp_probe_actor_id';

-- The shared vector loop is the positive control using the same actor and proposal.
UPDATE saas_control.tenant_placements SET isolation_mode = 'shared_rls'
WHERE tenant_id = :'stamp_probe_principal_id';

SELECT format($$
    SET LOCAL ROLE staffmatch_pgtap_pii_oracle;
    SET LOCAL app.current_tenant_id = %1$L;
    SET LOCAL app.user_id = %2$L;
    SET LOCAL app."current_role" = %3$L;
    SELECT is(EXISTS (SELECT 1 FROM matching_core.staff_profiles WHERE staff_id = %4$L),
              %7$L::boolean, 'SharedPoolRls case %9$s: masked profile visibility');
    SELECT is(pg_temp.oracle_reveal(%4$L, %5$L, %6$L),
              %8$L::integer, 'SharedPoolRls case %9$s: contact denied or revealed with exact remaining quota');
    RESET ROLE;
$$, principal_id, actor_id, role, staff_id, proposal_id, jit_id, expected_isolation_ok,
    expected_remaining_15m_quota, case_id)
FROM oracle_cases WHERE NOT is_quota_case ORDER BY case_id
\gexec

WITH probes AS (
    SELECT c.*,
           format('SELECT remaining_15m_quota FROM pii_vault.reveal_staff_contact(%L, %L, %L, %L)',
                  staff_id, proposal_id, 'candidate_offer_call', jit_id) AS rpc,
           format('Dual-window quota for %s (%s used in 15m, %s in 24h) matches Lean case %s',
                  role, used_15m, used_24h, case_id) AS label
    FROM oracle_cases c WHERE is_quota_case
)
SELECT format($$
    SET LOCAL ROLE staffmatch_pgtap_pii_oracle;
    SET LOCAL app.current_tenant_id = %1$L;
    SET LOCAL app.user_id = %2$L;
    SET LOCAL app."current_role" = %3$L;
    SELECT CASE WHEN %4$L::boolean
        THEN results_eq(%5$L, %6$L, %7$L)
        ELSE throws_ok(%5$L, '54000', 'PII_RATE_LIMIT_EXCEEDED: Reveal quota exceeded', %7$L)
    END;
    RESET ROLE;
$$, principal_id, actor_id, role, expected_remaining_15m_quota IS NOT NULL, rpc,
    format('VALUES (%L::integer)', expected_remaining_15m_quota), label)
FROM probes ORDER BY case_id
\gexec

SELECT is(count(*), 0::bigint, 'Each quota success writes one authorized audit row and each denial writes none')
FROM oracle_cases c
CROSS JOIN LATERAL (
    SELECT count(*) AS reveals, count(authorization_id) AS authorized
    FROM pii_vault.pii_access_audit_ledger
    WHERE tenant_id = c.principal_id AND operator_id = c.actor_id AND proposal_id = c.proposal_id
) AS audit
WHERE c.is_quota_case AND (
    audit.reveals <> (c.expected_remaining_15m_quota IS NOT NULL)::integer OR audit.authorized <> audit.reveals
);

SELECT * FROM finish();
ROLLBACK;
