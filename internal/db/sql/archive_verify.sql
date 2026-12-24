-- The status result and every receipt come from one repeatable-read
-- snapshot. Never seal a pending transaction or load a missing body.
SELECT json_build_object(
    'group',group_id,'receipts',(SELECT count(*) FROM pgmms.receipts),
    'unsealed',EXISTS(SELECT FROM pgmms.outbox e WHERE e.entity_id IS NOT NULL
        AND NOT EXISTS (SELECT FROM pgmms.packets p WHERE p.origin=node_id AND p.tx=e.txid::text)
        AND NOT EXISTS (SELECT FROM pgmms.receipts r WHERE r.origin=node_id AND r.tx=e.txid::text)))
FROM pgmms.node,pgmms.mesh;

-- Bound the psql result buffer independently of the length of the history.
\set FETCH_COUNT 32
SELECT json_build_object('origin',origin,'batch',batch,'tx',tx,'digest',digest,'events',event_ids)
FROM pgmms.receipts ORDER BY origin,batch;
\unset FETCH_COUNT
COMMIT;
