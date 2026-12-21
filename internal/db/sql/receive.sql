DO $$
DECLARE r jsonb:=pg_temp.input(); item jsonb; actor uuid:=(r->>'node')::uuid;
        packet jsonb; seq bigint; prev text; cursor_pos bigint; t record;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('pgmms receive',0));
    FOR t IN SELECT * FROM pgmms.tables ORDER BY relid LOOP
        EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE',t.schema_name,t.table_name);
    END LOOP;
    IF (r->>'peer')::uuid IS DISTINCT FROM (SELECT node_id FROM pgmms.node)
        OR actor=(SELECT node_id FROM pgmms.node)
        OR (r->>'group')::uuid IS DISTINCT FROM (SELECT group_id FROM pgmms.mesh)
        OR r->>'manifest' IS DISTINCT FROM pgmms.digest(pgmms.manifest())
        OR NOT EXISTS(SELECT FROM pgmms.members WHERE member_id=actor AND state='active') THEN
        RAISE EXCEPTION 'unexpected sender or schema';
    END IF;
    IF actor=(SELECT coordinator FROM pgmms.mesh) THEN
        INSERT INTO pgmms.members(member_id,label,state)
        SELECT member_id,label,state FROM jsonb_populate_recordset(NULL::pgmms.members,r->'members')
        ON CONFLICT(member_id) DO NOTHING;
    END IF;
    SELECT count(*) INTO cursor_pos FROM pgmms.packets WHERE origin=actor;
    FOR item IN SELECT value FROM jsonb_array_elements(r->'packets') LOOP
        packet:=item->'body';
        seq:=(packet->>'batch')::bigint;
        IF (packet->>'origin')::uuid IS DISTINCT FROM actor
           OR packet->>'group' IS DISTINCT FROM r->>'group'
           OR pgmms.digest(packet) IS DISTINCT FROM item->>'digest'
           OR coalesce(jsonb_array_length(packet->'events'),0)=0 THEN
            RAISE EXCEPTION 'invalid transaction packet';
        END IF;
        SELECT digest INTO prev FROM pgmms.packets WHERE origin=actor AND batch=seq;
        IF FOUND THEN
            IF prev<>item->>'digest' THEN RAISE EXCEPTION 'duplicate packet differs'; END IF;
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
