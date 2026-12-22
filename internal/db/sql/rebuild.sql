-- Read-only reconstruction from this writer's retained change events.
-- No calls to seal(), no new positions and no inferred event values.
WITH req AS MATERIALIZED (SELECT pg_temp.input() AS r),
eligible AS MATERIALIZED (
    SELECT node_id,group_id,ddl_revision,r FROM req,pgmms.mesh,pgmms.node
    WHERE group_id=(r->>'group')::uuid AND node_id=(r->>'source')::uuid
      AND coordinator=(r->>'coordinator')::uuid AND pgmms.transfer_digest()=r->>'manifest'
      AND EXISTS(SELECT FROM pgmms.members WHERE member_id=(r->>'target')::uuid AND state='active')
      AND pgmms.ledger_ok() AND jsonb_array_length(r->'needed') BETWEEN 1 AND 256
), originals AS MATERIALIZED (
    SELECT ord,a.*,group_id,ddl_revision
    FROM eligible CROSS JOIN LATERAL jsonb_array_elements(r->'needed') WITH ORDINALITY AS needed(t,ord)
    JOIN pgmms.receipts a ON a.origin=(t->>'origin')::uuid AND a.batch=(t->>'batch')::bigint
    WHERE a.origin=node_id AND a.tx=t->>'tx' AND a.digest=t->>'digest'
      AND a.state='applied' AND a.tx ~ '^[0-9]+$'
      AND NOT EXISTS(SELECT FROM pgmms.packets p WHERE p.origin=a.origin AND p.batch=a.batch)
), matches AS MATERIALIZED (
    SELECT ord,found.body FROM originals o CROSS JOIN LATERAL (
        -- Prefer current layout, then a bounded window of prior revisions,
        -- revision zero and the legacy encoding without a revision field.
        SELECT candidate.body FROM (
            SELECT generate_series(o.ddl_revision,greatest(1,o.ddl_revision-7),-1) AS rev
            UNION ALL VALUES (0),(-1)
        ) epochs CROSS JOIN LATERAL (
            SELECT jsonb_build_object('origin',o.origin,'batch',o.batch,'tx',o.tx,'group',o.group_id,
                'events',jsonb_agg(jsonb_build_object('id',event_id,'entity',entity_id,'op',op,
                    'old',old_row,'new',new_row,'parents',parent_clock) ||
                    CASE WHEN rev<0 THEN '{}'::jsonb ELSE jsonb_build_object('revision',rev) END
                    ORDER BY event_id)) AS body
            FROM pgmms.outbox e WHERE e.entity_id IS NOT NULL AND e.txid=o.tx::xid8
            HAVING count(*)>0
        ) candidate WHERE pgmms.digest(candidate.body)=o.digest LIMIT 1
    ) found
)
SELECT coalesce((SELECT jsonb_build_object('node',node_id,'bodies',
    (SELECT jsonb_agg(body ORDER BY ord) FROM matches))
    FROM eligible WHERE (SELECT count(*) FROM matches)=jsonb_array_length(r->'needed')
    AND (SELECT sum(octet_length(convert_to(body::text,'UTF8'))) FROM matches)
        <=least((r->>'budget')::bigint,67108864)), '{}'::jsonb);
