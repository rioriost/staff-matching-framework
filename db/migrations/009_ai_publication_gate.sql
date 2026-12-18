CREATE OR REPLACE VIEW matching_core.v_published_job_order_ai
WITH (security_invoker = true) AS
SELECT s.tenant_id,
       s.order_id,
       s.source_revision,
       s.extracted_json->'inferred_skills' AS inferred_skills,
       s.extracted_json->'workplace_env_tags' AS workplace_env_tags,
       s.extracted_json->>'ojt_support_level' AS ojt_support_level,
       s.embedding_vec AS job_embedding,
       s.confidence_score,
       s.validated_at
  FROM matching_core.job_order_ai_staging s
  JOIN matching_core.job_orders o
    ON o.tenant_id = s.tenant_id
   AND o.order_id = s.order_id
 WHERE s.source_revision = o.revision
   AND s.schema_valid = TRUE
   AND s.extracted_json->'contains_discriminatory_terms' = 'false'::jsonb
   AND s.confidence_score BETWEEN 0.85 AND 1.0
   AND s.gate_status IN ('auto_approved', 'human_approved');

CREATE OR REPLACE VIEW matching_core.v_published_staff_ai
WITH (security_invoker = true) AS
SELECT s.tenant_id,
       s.staff_id,
       s.source_revision,
       s.extracted_json->'verified_skills' AS verified_skills,
       s.embedding_vec AS skill_embedding,
       s.confidence_score,
       s.validated_at
  FROM matching_core.staff_ai_staging s
  JOIN matching_core.staff_profiles sp
    ON sp.tenant_id = s.tenant_id
   AND sp.staff_id = s.staff_id
 WHERE s.source_revision = sp.revision
   AND s.schema_valid = TRUE
   AND s.confidence_score BETWEEN 0.85 AND 1.0
   AND s.gate_status IN ('auto_approved', 'human_approved');
