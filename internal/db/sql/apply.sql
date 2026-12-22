-- Row versions are sparse maps of node UUID to the last event observed on
-- this particular key. A delete keeps the map as a tombstone.
CREATE OR REPLACE FUNCTION pgmms.apply_event(origin_id uuid, e jsonb) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    t pgmms.tables%ROWTYPE;
    before_image jsonb := nullif(e->'old','null'::jsonb);
    after_image jsonb := nullif(e->'new','null'::jsonb);
    base jsonb := e->'parents';
    prior pgmms.versions%ROWTYPE;
    current_clock jsonb;
    id_key jsonb;
    target text;
    predicate text;
    assignments text;
    current_image jsonb;
    merged jsonb;
    stored jsonb;
    k text;
    field text;
    op text := e->>'op';
BEGIN
    SELECT * INTO STRICT t FROM pgmms.tables WHERE table_id=(e->>'entity')::uuid;
    target := format('%I.%I',t.schema_name,t.table_name);
    id_key := pgmms.key_of(t.pk_columns,coalesce(after_image,before_image));
    IF op NOT IN ('INSERT','UPDATE','DELETE') OR op IS NULL OR
       (before_image IS NULL)<>(op='INSERT') OR (after_image IS NULL)<>(op='DELETE') OR
       (op='UPDATE' AND pgmms.key_of(t.pk_columns,before_image)<>id_key)
       OR jsonb_typeof(base) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'malformed event';
    END IF;
    SELECT * INTO prior FROM pgmms.versions WHERE entity_id=t.table_id AND row_key=id_key;
    current_clock := coalesce(prior.clock,'{}'::jsonb);
    IF EXISTS (SELECT FROM jsonb_each_text(base) b WHERE coalesce((current_clock->>b.key)::bigint,0)<b.value::bigint) THEN
        RAISE SQLSTATE 'P1001' USING MESSAGE='missing predecessor';
    END IF;
    IF coalesce((current_clock->>origin_id::text)::bigint,0)>=(e->>'id')::bigint THEN
        RAISE SQLSTATE 'P1002' USING MESSAGE='stale revision';
    END IF;
    SELECT string_agg(format('a.%I = (jsonb_populate_record(NULL::%s,$1)).%I',col,target,col),' AND ')
      INTO predicate FROM unnest(t.pk_columns) col;
    EXECUTE format('SELECT to_jsonb(a) FROM %s a WHERE %s FOR UPDATE',target,predicate)
      INTO current_image USING id_key;
    merged := after_image;
    IF current_clock=base THEN
        IF current_image IS DISTINCT FROM before_image THEN
            RAISE SQLSTATE 'P1002' USING MESSAGE='row image mismatch';
        END IF;
    ELSE
        IF op<>'UPDATE' OR current_image IS NULL THEN
            RAISE SQLSTATE 'P1002' USING MESSAGE='concurrent row change';
        END IF;
        IF EXISTS (SELECT FROM jsonb_each_text(prior.barrier) b
                    WHERE coalesce((base->>b.key)::bigint,0)<b.value::bigint) THEN
            RAISE SQLSTATE 'P1002' USING MESSAGE='row boundary changed';
        END IF;
        -- A field may have changed and then returned to its original value.
        -- Coalesce equal outcomes, otherwise check all writers since base.
        merged := current_image;
        FOR k IN SELECT jsonb_object_keys(after_image) LOOP
            IF after_image->k IS DISTINCT FROM before_image->k THEN
                SELECT c->>'id' INTO STRICT field FROM jsonb_array_elements(t.wire) c WHERE c->>'name'=k;
                IF current_image->k IS DISTINCT FROM after_image->k AND (
                    current_image->k IS DISTINCT FROM before_image->k OR
                    EXISTS (SELECT FROM jsonb_each_text(prior.edits->field) b
                        WHERE coalesce((base->>b.key)::bigint,0)<b.value::bigint)) THEN
                    RAISE SQLSTATE 'P1002' USING MESSAGE='overlapping edit';
                END IF;
                merged := jsonb_set(merged,ARRAY[k],after_image->k);
            END IF;
        END LOOP;
    END IF;

    IF op='INSERT' THEN
        EXECUTE format('INSERT INTO %s AS a SELECT * FROM jsonb_populate_record(NULL::%s,$1) RETURNING to_jsonb(a)',target,target)
          INTO STRICT stored USING merged;
    ELSIF op='DELETE' THEN
        EXECUTE format('DELETE FROM %s a WHERE %s RETURNING to_jsonb(a)',target,predicate)
          INTO STRICT stored USING id_key;
    ELSE
        SELECT string_agg(format('%I = v.%I',c,c),',') INTO assignments FROM jsonb_object_keys(merged) c;
        EXECUTE format('UPDATE %s a SET %s FROM jsonb_populate_record(NULL::%s,$2) v WHERE %s RETURNING to_jsonb(a)',
            target,assignments,target,predicate) INTO STRICT stored USING id_key,merged;
    END IF;
    IF op<>'DELETE' AND stored IS DISTINCT FROM merged THEN
        RAISE SQLSTATE 'P1002' USING MESSAGE='value conversion changed data';
    END IF;
    IF EXISTS(SELECT FROM pgmms.migrations WHERE steps->0->>'op'='stage') THEN
        PERFORM pgmms.update_shadow(t.table_id,id_key,CASE WHEN op<>'DELETE' THEN stored END);
    END IF;
    PERFORM pgmms.record_version(t.table_id,id_key,t.wire,prior,origin_id::text,
        (e->>'id')::bigint,before_image,after_image);
END $$;

-- include decision.sql

CREATE OR REPLACE FUNCTION pgmms.drain() RETURNS int LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp AS $$
DECLARE packet record; e jsonb; applied int:=0; progress boolean; failure text;
    blocks jsonb:=pgmms.layout_blocks();
    affected jsonb; issues jsonb;
    staged boolean:=EXISTS(SELECT FROM pgmms.proposals);
BEGIN
    INSERT INTO pgmms.replaying VALUES (pg_current_xact_id());
    LOOP
        progress:=false;
        FOR packet IN SELECT origin,batch,body,digest,reason FROM pgmms.packets WHERE state='waiting' ORDER BY batch,origin FOR UPDATE LOOP
            -- Never apply a prefix of a transaction that touches an unknown
            -- local shape. Unrelated keys can still progress in this pass.
            IF packet.reason IN ('schema','conversion') AND (pgmms.digest(packet.body)<>packet.digest OR
               NOT EXISTS(SELECT FROM pgmms.schema_holds h JOIN pgmms.receipts r USING(origin,batch,digest)
                 WHERE h.origin=packet.origin AND h.batch=packet.batch AND h.digest=packet.digest
                   AND r.state='waiting' AND r.reason=packet.reason)) THEN
                RAISE EXCEPTION 'missing or changed schema hold';
            END IF;
            IF blocks<>'{}' OR staged THEN
                affected:=pgmms.affected(packet.body,blocks);
                issues:=CASE WHEN affected='{}' AND staged THEN pgmms.rule_blocks(packet.body) ELSE '{}'::jsonb END;
                IF affected<>'{}' OR issues<>'{}' THEN
                    failure:=CASE WHEN affected<>'{}' THEN 'schema' ELSE 'conversion' END;
                    INSERT INTO pgmms.schema_holds AS h(origin,batch,digest,layouts,rules)
                        VALUES(packet.origin,packet.batch,packet.digest,affected,issues)
                        ON CONFLICT(origin,batch) DO UPDATE SET
                          layouts=excluded.layouts||h.layouts,rules=h.rules||excluded.rules
                          WHERE NOT (h.layouts @> excluded.layouts AND h.rules @> excluded.rules);
                    UPDATE pgmms.packets SET reason=failure WHERE origin=packet.origin
                        AND batch=packet.batch AND reason IS DISTINCT FROM failure;
                    CONTINUE;
                END IF;
            END IF;
            -- A subtransaction rolls back the entire source transaction,
            -- including earlier tables, if even its last change is blocked.
            BEGIN
                IF packet.body ? 'decision' THEN
                    PERFORM pgmms.apply_decision(packet.origin,packet.body);
                ELSE
                    FOR e IN SELECT value FROM jsonb_array_elements(packet.body->'events') LOOP
                        PERFORM pgmms.apply_event(packet.origin,pgmms.translate_event(e));
                    END LOOP;
                END IF;
                UPDATE pgmms.packets SET state='applied',reason=NULL WHERE origin=packet.origin AND batch=packet.batch;
                progress:=true;
                applied:=applied+1;
            EXCEPTION
                WHEN SQLSTATE 'P1001' THEN
                    UPDATE pgmms.packets SET reason='predecessor' WHERE origin=packet.origin AND batch=packet.batch;
                WHEN SQLSTATE 'P1002' OR integrity_constraint_violation OR data_exception THEN
                    failure:=CASE WHEN SQLSTATE='P1002' THEN SQLERRM ELSE SQLSTATE END;
                    UPDATE pgmms.packets SET state='conflict',reason=failure WHERE origin=packet.origin AND batch=packet.batch;
                    -- A decision earlier in this pass may now have both branches.
                    progress:=true;
            END;
        END LOOP;
        EXIT WHEN NOT progress;
    END LOOP;
    DELETE FROM pgmms.replaying WHERE xid=pg_current_xact_id();
    RETURN applied;
END $$;
REVOKE ALL ON FUNCTION pgmms.apply_event(uuid,jsonb),pgmms.drain() FROM PUBLIC;
