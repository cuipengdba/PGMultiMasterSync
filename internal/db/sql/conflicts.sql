-- Deliberately omit row keys, images, raw server errors and credentials.
WITH cases AS MATERIALIZED (
    -- include review_pending.sql
)
SELECT jsonb_build_object(
    'node',node_name,'coordinator',(SELECT label FROM pgmms.members WHERE member_id=coordinator),
    'can_decide',node_id=coordinator,
    'pending',coalesce((SELECT jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
        'hold_id',CASE WHEN reason IN ('schema','conversion') THEN digest END,
        'id',CASE WHEN spec IS NOT NULL THEN pgmms.digest(spec) END,
        'packet_id',CASE WHEN spec IS NULL THEN packet_id END,
        'source',label,'batch',batch,'state',state,'reason',reason,'events',events,
        'table',spec->'table','first',spec->'first','second',spec->'second'))
        ORDER BY origin,batch) FROM cases),'[]'::jsonb))
FROM pgmms.node,pgmms.mesh;
