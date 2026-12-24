DO $$
DECLARE r jsonb:=pg_temp.input(); item jsonb; actor uuid:=(r->>'node')::uuid;
        packet jsonb; seq bigint; same_packet boolean; cursor_pos bigint; t record;
        prior bigint:=(r->>'base')::bigint; page_pos bigint:=prior;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('pgmms receive',0));
    FOR t IN SELECT * FROM pgmms.tables ORDER BY relid LOOP
        EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE',t.schema_name,t.table_name);
    END LOOP;
    IF (r->>'peer')::uuid IS DISTINCT FROM (SELECT node_id FROM pgmms.node)
        OR actor=(SELECT node_id FROM pgmms.node)
        OR (r->>'group')::uuid IS DISTINCT FROM (SELECT group_id FROM pgmms.mesh)
        OR r->>'manifest' IS DISTINCT FROM pgmms.transfer_digest()
        OR NOT EXISTS(SELECT FROM pgmms.members WHERE member_id=actor AND state='active') THEN
        RAISE EXCEPTION 'unexpected sender or schema';
    END IF;
    -- The earlier inventory can predate a restore or a concurrent delivery.
    -- Check the entire acknowledged prefix while holding the receive lock.
    -- A later valid suffix is allowed when replaying an old page.
    SELECT count(*) INTO cursor_pos FROM pgmms.packets WHERE origin=actor
        HAVING count(*)=coalesce(max(batch),0);
    IF prior IS NULL OR prior<0 OR cursor_pos IS NULL OR cursor_pos<prior OR (
        SELECT count(*)=prior AND encode(sha256(convert_to(coalesce(string_agg(
            pgmms.digest(jsonb_build_array(rec.tx,rec.digest,rec.event_ids)),'' ORDER BY rec.batch),
            ''),'UTF8')),'hex')=r->>'prefix'
        FROM pgmms.receipts rec JOIN pgmms.packets p USING(origin,batch)
        WHERE rec.origin=actor AND rec.batch<=prior
          AND (rec.tx,rec.digest,rec.state,rec.reason) IS NOT DISTINCT FROM
              (p.tx,p.digest,p.state,p.reason)
    ) IS NOT TRUE THEN
        RAISE EXCEPTION 'delivery prefix differs';
    END IF;
    IF actor=(SELECT coordinator FROM pgmms.mesh) THEN
        INSERT INTO pgmms.members(member_id,label,state)
        SELECT member_id,label,state FROM jsonb_populate_recordset(NULL::pgmms.members,r->'members')
        ON CONFLICT(member_id) DO NOTHING;
    END IF;
    FOR item IN SELECT value FROM jsonb_array_elements(r->'packets') LOOP
        packet:=item->'body';
        seq:=(packet->>'batch')::bigint;
        page_pos:=page_pos+1;
        IF seq IS DISTINCT FROM page_pos THEN RAISE EXCEPTION 'invalid page order'; END IF;
        IF (packet->>'origin')::uuid IS DISTINCT FROM actor
           OR packet->>'group' IS DISTINCT FROM r->>'group'
           OR pgmms.digest(packet) IS DISTINCT FROM item->>'digest'
           OR packet->>'tx' IS NULL
           OR jsonb_typeof(packet->'events') IS DISTINCT FROM 'array' THEN
            RAISE EXCEPTION 'invalid transaction packet';
        END IF;
        IF packet ? 'decision' THEN
            IF actor IS DISTINCT FROM (SELECT coordinator FROM pgmms.mesh)
               OR to_regclass('pgmms.review_log') IS NULL OR packet->'events'<>'[]'::jsonb
               OR jsonb_typeof(packet->'decision') IS DISTINCT FROM 'object'
               OR packet->>'tx' IS DISTINCT FROM ('decision/'||pgmms.digest(packet->'decision'->'case')) THEN
                RAISE EXCEPTION 'invalid decision envelope';
            END IF;
        ELSIF jsonb_array_length(packet->'events')=0 OR (packet->>'tx') !~ '^[0-9]+$' THEN
            RAISE EXCEPTION 'invalid event envelope';
        END IF;
        -- A duplicate must still match the stored body and its own local
        -- receipt. The receipt can have advanced since the original send.
        SELECT p.digest=item->>'digest' AND p.digest=pgmms.digest(p.body)
           AND p.tx=packet->>'tx' AND EXISTS (
               SELECT FROM pgmms.receipts rec
               WHERE (rec.origin,rec.batch)=(p.origin,p.batch)
                 AND (rec.tx,rec.digest,rec.state,rec.reason,rec.event_ids)
                     IS NOT DISTINCT FROM
                     (p.tx,p.digest,p.state,p.reason,pgmms.packet_event_ids(packet))
           ) INTO same_packet
        FROM pgmms.packets p WHERE p.origin=actor AND p.batch=seq;
        IF FOUND THEN
            IF same_packet IS NOT TRUE THEN RAISE EXCEPTION 'duplicate packet or receipt differs'; END IF;
            CONTINUE;
        END IF;
        IF seq<>cursor_pos+1 THEN RAISE EXCEPTION 'missing transaction history'; END IF;
        INSERT INTO pgmms.packets(origin,batch,tx,body,digest,state)
            VALUES(actor,seq,packet->>'tx',packet,item->>'digest','waiting');
        cursor_pos:=seq;
    END LOOP;
    PERFORM pgmms.drain();
END $$;
-- Decode a large envelope once, independent of the size of the inbox.
SELECT jsonb_build_object(
    'received',(SELECT count(*) FROM pgmms.packets WHERE origin=(SELECT (pg_temp.input()->>'node')::uuid)),
    'unresolved',(SELECT count(*) FROM pgmms.packets WHERE state<>'applied')
);
