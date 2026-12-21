-- The source is the only publisher for a given (group, origin, batch).
-- Re-sending the same original packet is safe across multiple receivers.
DO $relay$
DECLARE input jsonb:=pg_temp.input(); item jsonb; existing text;
BEGIN
    IF NOT EXISTS (SELECT FROM pg_extension WHERE extname='pgactive' AND extversion='2.1.10') OR
       to_regnamespace('pgmms') IS NOT NULL THEN
        RAISE EXCEPTION 'unexpected transport database';
    END IF;
    FOR item IN SELECT value FROM jsonb_array_elements(input->'packets') LOOP
        IF item->>'digest' IS DISTINCT FROM encode(sha256(convert_to((item->'body')::text,'UTF8')),'hex')
          OR item->'body'->>'origin' IS DISTINCT FROM input->>'node'
          OR item->'body'->>'group' IS DISTINCT FROM input->>'group' THEN
            RAISE EXCEPTION 'invalid source packet';
        END IF;
        INSERT INTO pgmms_relay.packets(group_id,origin,batch,digest,body)
        VALUES((input->>'group')::uuid,(input->>'node')::uuid,(item->'body'->>'batch')::bigint,item->>'digest',item->'body')
        ON CONFLICT DO NOTHING;
        IF NOT FOUND THEN
            SELECT digest INTO STRICT existing FROM pgmms_relay.packets WHERE group_id=(input->>'group')::uuid
              AND origin=(input->>'node')::uuid AND batch=(item->'body'->>'batch')::bigint
              AND body=item->'body';
            IF existing<>item->>'digest' THEN RAISE EXCEPTION 'packet identity collision'; END IF;
        END IF;
    END LOOP;
END $relay$;
SELECT jsonb_build_object('published',true,
    'lost',EXISTS(SELECT FROM pg_replication_slots WHERE database=current_database() AND plugin='pgactive'
      AND (wal_status='lost' OR invalidation_reason IS NOT NULL)));
