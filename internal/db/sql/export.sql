DO $$
DECLARE h jsonb:=pg_temp.input();
BEGIN
    PERFORM 1 FROM pgmms.mesh FOR UPDATE;
    IF (h->>'group')::uuid IS DISTINCT FROM (SELECT group_id FROM pgmms.mesh)
       OR NOT EXISTS(SELECT FROM pgmms.members WHERE member_id=(h->>'node')::uuid AND state='active')
       OR (h->>'node')::uuid=(SELECT node_id FROM pgmms.node)
       OR h->>'manifest' IS DISTINCT FROM pgmms.transfer_digest() THEN
        RAISE EXCEPTION 'peer identity, group or schema mismatch';
    END IF;
    -- include check_history.sql
    PERFORM pgmms.seal();
END $$;
WITH local AS (SELECT node_id,coalesce((pg_temp.input()->'received'->>node_id::text)::bigint,0) last FROM pgmms.node),
part AS (
    SELECT batch,body,digest FROM pgmms.packets,local
    WHERE origin=node_id AND batch>last ORDER BY batch LIMIT 256
)
SELECT jsonb_build_object('node',node_id,'peer',pg_temp.input()->'node','group',group_id,
    'members',CASE WHEN node_id=coordinator THEN (SELECT jsonb_agg(m) FROM pgmms.members m) ELSE '[]'::jsonb END,
    'manifest',pgmms.transfer_digest(),'through',next_batch-1,
    -- Bind this page to the sender's prefix in the same snapshot as the
    -- packets. Receipt state and reason can legitimately differ by peer.
    -- Reduce each receipt to a fixed-size digest before aggregation.
    'base',last,'prefix',(SELECT encode(sha256(convert_to(coalesce(string_agg(
         pgmms.digest(jsonb_build_array(tx,digest,event_ids)),'' ORDER BY batch),''),'UTF8')),'hex')
         FROM pgmms.receipts WHERE origin=node_id AND batch<=last),
    'packets',coalesce((SELECT jsonb_agg(jsonb_build_object('body',body,'digest',digest) ORDER BY batch) FROM part),'[]'::jsonb))
FROM local,pgmms.mesh;
