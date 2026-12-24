-- Appended inside status.sql's REPEATABLE READ READ ONLY transaction.
-- Match seal() by transaction ID, never by a highest event number.
\if :installed
WITH pending AS (
    SELECT count(DISTINCT e.txid::text) AS n, min(e.captured_at) AS oldest
      FROM pgmms.outbox e, pgmms.node
     WHERE e.entity_id IS NOT NULL AND NOT EXISTS (
         SELECT FROM pgmms.packets p WHERE p.origin=node_id AND p.tx=e.txid::text)
), spans AS (
    SELECT origin, count(*) AS n,
           encode(sha256(convert_to(string_agg(digest,',' ORDER BY batch),'UTF8')),'hex') AS proof
      FROM pgmms.packets GROUP BY origin
)
SELECT json_build_object(
    'group',group_id,'coordinator',coordinator,'owner',coalesce(owner_id::text,''),
    'retired',retired_id,'retirement',retirement,
    -- transfer_digest() rejects a database containing pgactive. Preserve
    -- the status alert and counts without invoking the transfer guard.
    'manifest',CASE WHEN :'no_direct_pgactive'::boolean THEN pgmms.transfer_digest() END,
    'through',next_batch-1,
    'active',coalesce((SELECT json_object_agg(member_id::text,true)
                       FROM pgmms.members WHERE state='active'),'{}'::json),
    'spans',coalesce((SELECT json_object_agg(origin::text,json_build_object(
                       'count',n,'digest',proof)) FROM spans),'{}'::json),
    'unsealed',pending.n,
    'oldestseconds',greatest(0,floor(extract(epoch FROM statement_timestamp()-oldest)))::bigint,
    'storagebytes',(SELECT sum(pg_total_relation_size(oid)) FROM pg_class
                     WHERE relnamespace='pgmms'::regnamespace AND relkind='r'))
FROM pgmms.mesh,pgmms.controller,pending;
\endif
COMMIT;
