-- Deliberately omit row keys, images, raw server errors and credentials.
WITH cases AS MATERIALIZED (
    SELECT p.origin,p.batch,m.label,p.state,p.digest,
        CASE WHEN p.reason IN ('schema','conversion','predecessor','concurrent row change','overlapping edit','row boundary changed',
                    'row image mismatch','stale revision','value conversion changed data',
                    'decision no longer matches branches','decision row changed','invalid decision')
             THEN p.reason ELSE 'requires investigation' END AS reason,
        jsonb_array_length(p.body->'events') AS events,pgmms.case_for(p) AS spec
    FROM pgmms.packets p JOIN pgmms.members m ON p.origin=m.member_id WHERE p.state<>'applied'
)
SELECT jsonb_build_object(
    'node',node_name,'coordinator',(SELECT label FROM pgmms.members WHERE member_id=coordinator),
    'can_decide',node_id=coordinator,
    'pending',coalesce((SELECT jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
        'hold_id',CASE WHEN reason IN ('schema','conversion') THEN digest END,
        'id',CASE WHEN spec IS NOT NULL THEN pgmms.digest(spec) END,
        'source',label,'batch',batch,'state',state,'reason',reason,'events',events,
        'table',spec->'table','first',spec->'first','second',spec->'second'))
        ORDER BY origin,batch) FROM cases),'[]'::jsonb))
FROM pgmms.node,pgmms.mesh;
