-- Seal only complete visible transactions. Position is assigned after commit.
CREATE OR REPLACE FUNCTION pgmms.seal() RETURNS void LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp AS $$
DECLARE actor uuid; first_batch bigint; total bigint; epoch int;
BEGIN
    SELECT node_id INTO STRICT actor FROM pgmms.node;
    SELECT next_batch,ddl_revision INTO STRICT first_batch,epoch FROM pgmms.mesh FOR UPDATE;
    WITH grouped AS (
        SELECT e.txid::text AS tx, min(event_id) AS first_event,
            jsonb_agg(jsonb_build_object('id',event_id,'entity',entity_id,'op',op,'revision',epoch,
                'old',old_row,'new',new_row,'parents',parent_clock) ORDER BY event_id) AS changes
        FROM pgmms.outbox e WHERE e.entity_id IS NOT NULL
            AND NOT EXISTS(SELECT FROM pgmms.packets p WHERE p.origin=actor AND p.tx=e.txid::text)
        GROUP BY e.txid
    ), bodies AS (
        SELECT tx, first_batch-1+row_number() OVER (ORDER BY first_event) seq,changes FROM grouped
    ), packets AS (
        SELECT tx,seq,jsonb_build_object('origin',actor,'batch',seq,'tx',tx,'events',changes,
            'group',(SELECT group_id FROM pgmms.mesh)) AS body FROM bodies
    )
    INSERT INTO pgmms.packets(origin,batch,tx,body,digest,state)
    SELECT actor,seq,tx,body,pgmms.digest(body),'applied' FROM packets;
    GET DIAGNOSTICS total = ROW_COUNT;
    UPDATE pgmms.mesh SET next_batch=first_batch+total;
END $$;
REVOKE ALL ON FUNCTION pgmms.seal() FROM PUBLIC;
