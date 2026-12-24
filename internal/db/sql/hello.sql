-- One statement, one snapshot. An event ID or transaction ID is never a
-- commit watermark. Check the whole visible unsealed set, including late
-- commits with smaller IDs. A count alone cannot prove a contiguous prefix.
WITH blocked AS MATERIALIZED (SELECT pgmms.layout_blocks() AS layouts),
-- Bind optional upper bounds for comparing a lagging peer. Only the
-- digest is bounded. Never truncate the contiguity or receipt checks.
limits AS MATERIALIZED (SELECT convert_from(decode($1::text,'base64'),'UTF8')::jsonb AS bounds),
spans AS MATERIALIZED (
    SELECT origin, count(*) AS n, max(batch) AS last,
        encode(sha256(convert_to(string_agg(digest,',' ORDER BY batch)
            FILTER (WHERE batch <= coalesce((bounds->>origin::text)::bigint,batch)), 'UTF8')), 'hex') AS proof
    FROM pgmms.packets,limits GROUP BY origin
)
SELECT jsonb_build_object(
    'node',node_id,'group',group_id,'manifest',pgmms.transfer_digest(),'revision',ddl_revision,
    'coordinator',coordinator,'retired',c.retired_id,'retirement',c.retirement,
    'invalid',pgmms.shadow_issues(),
    'blocked',(SELECT count(*) FROM jsonb_object_keys(layouts)),
    'resume',EXISTS(SELECT FROM pgmms.packets WHERE state='waiting'
        AND reason IN ('schema','conversion') AND pgmms.affected(body,layouts)='{}'
        AND pgmms.rule_blocks(body)='{}'),
    'active',coalesce((SELECT jsonb_object_agg(member_id::text,true)
                         FROM pgmms.members WHERE state='active'),'{}'::jsonb),
    'through',next_batch-1,
    'pending',EXISTS(SELECT FROM pgmms.outbox e WHERE e.entity_id IS NOT NULL
        AND NOT EXISTS (SELECT FROM pgmms.packets p WHERE p.origin=node_id AND p.tx=e.txid::text)),
    'contiguous',NOT EXISTS(SELECT FROM spans WHERE n<>last)
        AND pgmms.receipts_match()
        AND coalesce((SELECT last FROM spans WHERE origin=node_id),0)=next_batch-1,
    'history',coalesce((SELECT jsonb_object_agg(origin::text,proof) FROM spans),'{}'::jsonb),
    'received',coalesce((SELECT jsonb_object_agg(origin::text,last) FROM spans WHERE origin<>node_id),'{}'::jsonb),
    'unresolved',(SELECT count(*) FROM pgmms.packets WHERE state<>'applied'))
FROM pgmms.node,pgmms.mesh,pgmms.controller c,blocked
