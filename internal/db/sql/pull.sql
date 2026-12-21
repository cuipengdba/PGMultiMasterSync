-- The caller supplies a single bind parameter and terminates the query.
-- Row images and digests must come from the receiving transport instance.
WITH req AS MATERIALIZED (SELECT convert_from(decode($1::text,'base64'),'UTF8')::jsonb AS h),
valid AS (SELECT EXISTS(SELECT FROM pg_extension WHERE extname='pgactive' AND extversion='2.1.10')
           AND to_regnamespace('pgmms') IS NULL AS healthy)
SELECT jsonb_build_object('transport',healthy,'packets',coalesce((
    SELECT jsonb_agg(jsonb_build_object('body',body,'digest',
        CASE WHEN digest=encode(sha256(convert_to(body::text,'UTF8')),'hex') THEN digest END) ORDER BY batch)
    FROM pgmms_relay.packets,req
    WHERE group_id=(h->>'group')::uuid AND origin=(h->>'origin')::uuid
       AND batch BETWEEN (h->>'first')::bigint AND (h->>'last')::bigint),'[]'::jsonb))
FROM valid
