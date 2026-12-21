-- This request carries identifiers and expected digests only. Read the row
-- images from the receiving transport instance, never from the request.
WITH req AS MATERIALIZED (SELECT pg_temp.input() AS h),
valid AS (SELECT EXISTS(SELECT FROM pg_extension WHERE extname='pgactive' AND extversion='2.1.10')
           AND to_regnamespace('pgmms') IS NULL AS healthy)
SELECT jsonb_build_object('transport',healthy,'packets',coalesce((
    SELECT jsonb_agg(jsonb_build_object('body',body,'digest',digest) ORDER BY batch)
    FROM pgmms_relay.packets,req
    WHERE group_id=(h->>'group')::uuid AND origin=(h->>'origin')::uuid
       AND batch BETWEEN (h->>'first')::bigint AND (h->>'last')::bigint),'[]'::jsonb))
FROM valid;
