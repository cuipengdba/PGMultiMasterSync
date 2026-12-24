-- Verify both the shared prefix and the original longer snapshot. Ignore
-- newly appended batches without trusting a replacement of earlier history.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = pg_catalog, pg_temp;
WITH requested AS (
    SELECT * FROM jsonb_to_recordset(convert_from(decode(:'cuts','hex'),'UTF8')::jsonb)
        AS q(idx integer, origin uuid, cutoff bigint, through bigint)
), proofs AS (
    SELECT q.idx,
        encode(sha256(convert_to(string_agg(p.digest,',' ORDER BY p.batch)
            FILTER (WHERE p.batch<=q.cutoff),'UTF8')),'hex') AS shared,
        encode(sha256(convert_to(string_agg(p.digest,',' ORDER BY p.batch),'UTF8')),'hex') AS original
    FROM requested q
    JOIN pgmms.packets p ON p.origin=q.origin AND p.batch<=q.through
    GROUP BY q.idx,q.through
    HAVING count(*)=q.through
)
SELECT json_build_object(
    'node',node_id,'group',group_id,'coordinator',coordinator,
    'owner',coalesce(owner_id::text,''),'generation',generation,
    'retired',retired_id,'retirement',retirement,
    'active',coalesce((SELECT json_object_agg(member_id::text,true)
                       FROM pgmms.members WHERE state='active'),'{}'::json),
    'manifest',pgmms.transfer_digest(),
    'proofs',(SELECT json_object_agg(idx,json_build_object('shared',shared,'original',original)) FROM proofs))
FROM pgmms.node,pgmms.mesh,pgmms.controller;
COMMIT;
