-- Older installations know the latest row clock but not which fields
-- changed. Treat that point as a boundary, never infer edits from values.
DO $history$
DECLARE t record;
BEGIN
    FOR t IN SELECT * FROM pgmms.tables ORDER BY relid LOOP
        EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE',t.schema_name,t.table_name);
    END LOOP;
END $history$;
ALTER TABLE pgmms.versions
    ADD COLUMN barrier jsonb NOT NULL DEFAULT '{}',
    ADD COLUMN edits jsonb NOT NULL DEFAULT '{}';
UPDATE pgmms.versions SET barrier=clock;

-- Both capture and replay already serialize writes to the key. Record the
-- original writer's delta, even when replay retained an equal local value.
-- Per field and writer, only the latest event number needs to survive.
CREATE FUNCTION pgmms.record_version(entity uuid, key_data jsonb, wire jsonb,
    prior pgmms.versions, actor text, event_no bigint, before_row jsonb, after_row jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    step jsonb:=jsonb_build_object(actor,event_no);
    advanced jsonb:=coalesce(prior.clock,'{}'::jsonb)||step;
    boundary jsonb;
    changes jsonb:='{}';
    field text;
BEGIN
    IF before_row IS NULL OR after_row IS NULL THEN
        boundary:=advanced;
    ELSE
        boundary:=coalesce(prior.barrier,'{}'::jsonb);
        changes:=coalesce(prior.edits,'{}'::jsonb);
        FOR field IN SELECT c->>'id' FROM jsonb_array_elements(wire) c
                       WHERE before_row->(c->>'name') IS DISTINCT FROM after_row->(c->>'name') LOOP
            changes:=jsonb_set(changes,ARRAY[field],coalesce(changes->field,'{}'::jsonb)||step);
        END LOOP;
    END IF;
    INSERT INTO pgmms.versions(entity_id,row_key,clock,deleted,barrier,edits)
    VALUES(entity,key_data,advanced,after_row IS NULL,boundary,changes)
    ON CONFLICT(entity_id,row_key) DO UPDATE SET clock=excluded.clock,deleted=excluded.deleted,
        barrier=excluded.barrier,edits=excluded.edits;
END $$;
REVOKE ALL ON FUNCTION pgmms.record_version(uuid,jsonb,jsonb,pgmms.versions,text,bigint,jsonb,jsonb) FROM PUBLIC;
