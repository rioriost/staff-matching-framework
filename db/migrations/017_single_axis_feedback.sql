BEGIN;

CREATE OR REPLACE FUNCTION matching_core.evaluate_single_axis_feedback(
    p_weights_bp INTEGER[],
    p_features_bp INTEGER[],
    p_axis INTEGER,
    p_verdict TEXT,
    p_step_bp BIGINT
)
RETURNS TABLE (
    proposed_weights_bp INTEGER[],
    applied_weights_bp INTEGER[],
    previous_score_bp_ratio INTEGER[],
    proposed_score_bp_ratio INTEGER[],
    applied_score_bp_ratio INTEGER[],
    score_direction TEXT,
    score_changed_in_verdict_direction BOOLEAN,
    weight_update_blocked_by_score_direction BOOLEAN
)
LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE
SET search_path = pg_catalog
AS $$
DECLARE
    target_index INTEGER;
    before_num INTEGER := 0;
    before_den INTEGER := 0;
    proposed_num INTEGER := 0;
    proposed_den INTEGER := 0;
    before_score DOUBLE PRECISION := 0;
    proposed_score DOUBLE PRECISION := 0;
    cross_delta BIGINT;
    tolerance CONSTANT DOUBLE PRECISION := 1e-12;
BEGIN
    IF array_dims(p_weights_bp) IS DISTINCT FROM '[1:5]' OR array_dims(p_features_bp) IS DISTINCT FROM '[1:5]'
        OR (p_axis BETWEEN 0 AND 4 AND p_verdict IN ('ACCEPT', 'MODIFY', 'REJECT')
            AND p_step_bp BETWEEN 0 AND 4294967295) IS NOT TRUE
    THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Invalid single-axis feedback inputs';
    END IF;

    FOR i IN 1..5 LOOP
        IF (p_weights_bp[i] BETWEEN 500 AND 3000 AND p_features_bp[i] BETWEEN 0 AND 10000) IS NOT TRUE THEN
            RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Invalid single-axis feedback inputs';
        END IF;
    END LOOP;

    target_index := p_axis + 1;
    proposed_weights_bp := p_weights_bp;
    proposed_weights_bp[target_index] := CASE p_verdict
        WHEN 'ACCEPT' THEN LEAST(3000, p_weights_bp[target_index] + p_step_bp)
        WHEN 'MODIFY' THEN GREATEST(500, p_weights_bp[target_index] - p_step_bp / 2)
        WHEN 'REJECT' THEN GREATEST(500, p_weights_bp[target_index] - p_step_bp)
    END;

    FOR i IN 1..5 LOOP
        before_num := before_num + p_weights_bp[i] * p_features_bp[i];
        before_den := before_den + p_weights_bp[i];
        proposed_num := proposed_num + proposed_weights_bp[i] * p_features_bp[i];
        proposed_den := proposed_den + proposed_weights_bp[i];
    END LOOP;

    -- Keep exact fractions for the Lean comparison; apply the Rust guard in its f64 operation order.
    previous_score_bp_ratio := ARRAY[before_num, before_den];
    proposed_score_bp_ratio := ARRAY[proposed_num, proposed_den];
    cross_delta := proposed_num::BIGINT * before_den - before_num::BIGINT * proposed_den;
    score_direction := CASE WHEN cross_delta > 0 THEN 'higher'
                            WHEN cross_delta < 0 THEN 'lower' ELSE 'equal' END;
    FOR i IN 1..5 LOOP
        before_score := before_score + (p_weights_bp[i]::DOUBLE PRECISION / before_den)
            * (p_features_bp[i]::DOUBLE PRECISION / 10000);
        proposed_score := proposed_score + (proposed_weights_bp[i]::DOUBLE PRECISION / proposed_den)
            * (p_features_bp[i]::DOUBLE PRECISION / 10000);
    END LOOP;
    before_score := LEAST(1.0, GREATEST(0.0, before_score));
    proposed_score := LEAST(1.0, GREATEST(0.0, proposed_score));
    score_changed_in_verdict_direction := CASE WHEN p_verdict = 'ACCEPT'
        THEN proposed_score - before_score > tolerance
        ELSE before_score - proposed_score > tolerance
    END;
    weight_update_blocked_by_score_direction := proposed_weights_bp <> p_weights_bp
        AND NOT score_changed_in_verdict_direction;
    IF score_changed_in_verdict_direction THEN
        applied_weights_bp := proposed_weights_bp;
        applied_score_bp_ratio := proposed_score_bp_ratio;
    ELSE
        applied_weights_bp := p_weights_bp;
        applied_score_bp_ratio := previous_score_bp_ratio;
    END IF;
    RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION matching_core.evaluate_single_axis_feedback(INTEGER[], INTEGER[], INTEGER, TEXT, BIGINT) FROM PUBLIC;
COMMENT ON FUNCTION matching_core.evaluate_single_axis_feedback(INTEGER[], INTEGER[], INTEGER, TEXT, BIGINT) IS
    'Single-axis basis-point learning calculation only. Does not read or write evaluations or weights; not granted to the production runtime.';

COMMIT;
