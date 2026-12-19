CREATE OR REPLACE FUNCTION matching_core.cosine_similarity_vec(
    a DOUBLE PRECISION[],
    b DOUBLE PRECISION[]
)
RETURNS DOUBLE PRECISION
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    n INT := cardinality(a);
    dot DOUBLE PRECISION;
    norm_a DOUBLE PRECISION;
    norm_b DOUBLE PRECISION;
BEGIN
    IF n IS NULL OR n NOT BETWEEN 1 AND 4096 OR n IS DISTINCT FROM cardinality(b)
       OR array_ndims(a) IS DISTINCT FROM 1 OR array_ndims(b) IS DISTINCT FROM 1
       OR array_lower(a, 1) IS DISTINCT FROM 1 OR array_lower(b, 1) IS DISTINCT FROM 1 THEN
        RETURN 0.5;
    END IF;

    -- Filter before arithmetic; a filtered component invalidates the entire comparison.
    SELECT sum(x * y), sum(x * x), sum(y * y)
      INTO dot, norm_a, norm_b
      FROM unnest(a, b) AS components(x, y)
     WHERE (x = 0.0 OR abs(x) BETWEEN 1e-100::float8 AND 1.0::float8)
       AND (y = 0.0 OR abs(y) BETWEEN 1e-100::float8 AND 1.0::float8)
    HAVING count(*) = n;

    IF NOT FOUND OR norm_a = 0.0 OR norm_b = 0.0 THEN
        RETURN 0.5;
    END IF;
    RETURN GREATEST(0.0, LEAST(1.0, dot / (sqrt(norm_a) * sqrt(norm_b))));
END;
$$;
