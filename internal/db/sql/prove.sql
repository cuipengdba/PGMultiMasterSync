-- include witness.sql
-- This is a proof of an original, ordinary transaction. No statement
-- here changes the business data, capture log, receipts or cursor.
WITH req AS MATERIALIZED (SELECT pg_temp.input() AS r),
expected AS MATERIALIZED (
    SELECT a.*,m.group_id,m.ddl_revision
    FROM req CROSS JOIN pgmms.node n CROSS JOIN pgmms.mesh m
    CROSS JOIN LATERAL jsonb_array_elements(r->'missing') q
    JOIN pgmms.receipts a ON a.origin=(q->>'origin')::uuid AND a.batch=(q->>'batch')::bigint
    WHERE a.origin=n.node_id AND a.tx=q->>'tx' AND a.digest=q->>'digest'
      AND a.state='applied' AND a.tx ~ '^[0-9]+$' AND a.batch<m.next_batch
      AND NOT EXISTS(SELECT FROM pgmms.packets p WHERE p.origin=a.origin AND p.batch=a.batch)
      AND NOT EXISTS(SELECT FROM pgmms.outbox e WHERE e.txid::text=a.tx)
), changes AS (
    -- Every original event must still be observable at its exact position.
    -- A later version cannot substitute for an overwritten intermediate edit.
    SELECT a.origin,a.batch,a.tx,a.digest,a.group_id,
        jsonb_agg(jsonb_build_object(
            'id',(w.clock->>a.origin::text)::bigint,'entity',w.entity,
            'op',q->>'op','revision',a.ddl_revision,
            'old',(q->>'before')::jsonb,'new',w.image,'parents',q->'parents')
            ORDER BY (w.clock->>a.origin::text)::bigint) AS events
    FROM expected a CROSS JOIN LATERAL unnest(a.event_ids) AS ids(event_id)
        CROSS JOIN pg_temp.pgmms_witness w
        CROSS JOIN req CROSS JOIN LATERAL (SELECT r->'wanted'->w.token AS q) pick
    WHERE (w.clock->>a.origin::text)::bigint=ids.event_id
      AND (w.clock-a.origin::text)=((q->'parents')-a.origin::text)
      AND (w.clock->>a.origin::text)::bigint>coalesce((q->'parents'->>a.origin::text)::bigint,0)
      AND ((q->>'op'='INSERT' AND w.image IS NOT NULL AND q->>'before' IS NULL)
        OR (q->>'op'='UPDATE' AND w.image IS NOT NULL AND q->>'before' IS NOT NULL)
        OR (q->>'op'='DELETE' AND w.image IS NULL AND q->>'before' IS NOT NULL))
    GROUP BY a.origin,a.batch,a.tx,a.digest,a.group_id
), candidate AS MATERIALIZED (
    SELECT batch,digest,jsonb_build_object('origin',origin,'batch',batch,'tx',tx,
        'group',group_id,'events',events) AS body FROM changes
), proven AS MATERIALIZED (
    SELECT d.* FROM candidate d JOIN expected a USING(batch,digest)
    WHERE pgmms.digest(d.body)=d.digest AND pgmms.packet_event_ids(d.body)=a.event_ids
)
SELECT CASE WHEN coalesce(sum(octet_length(convert_to(body::text,'UTF8'))),0)<=67108864
            THEN coalesce(jsonb_agg(body ORDER BY batch),'[]') ELSE '[]'::jsonb END FROM proven;
