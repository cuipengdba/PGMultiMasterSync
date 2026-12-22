-- This first wire format intentionally supports only reproducible DDL.
CREATE FUNCTION pgmms.checked_manifest(isolate boolean) RETURNS jsonb LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp AS $$
DECLARE t record; cols jsonb; result jsonb := '[]';
BEGIN
    IF EXISTS (SELECT FROM pg_extension WHERE extname='pgactive') OR
       current_setting('server_encoding')<>'UTF8' THEN
        RAISE EXCEPTION 'require UTF8 business database without pgactive';
    END IF;
    FOR t IN SELECT * FROM pgmms.tables ORDER BY schema_name,table_name LOOP
        IF to_regclass(format('%I.%I',t.schema_name,t.table_name))::oid IS DISTINCT FROM t.relid
          OR NOT EXISTS (SELECT FROM pg_class WHERE oid=t.relid AND relkind='r' AND relpersistence='p' AND NOT relrowsecurity)
          OR EXISTS (SELECT FROM pg_inherits WHERE inhrelid=t.relid OR inhparent=t.relid)
          OR EXISTS (SELECT FROM pg_constraint WHERE (conrelid=t.relid AND contype NOT IN ('p','n')) OR confrelid=t.relid)
          OR EXISTS (SELECT FROM pg_index WHERE indrelid=t.relid AND indisunique AND NOT indisprimary)
          OR EXISTS (SELECT FROM pg_trigger WHERE tgrelid=t.relid AND NOT tgisinternal
                AND (tgfoid<>'pgmms.capture()'::regprocedure OR tgenabled<>'O'))
          OR EXISTS (SELECT FROM pg_rewrite WHERE ev_class=t.relid)
          OR EXISTS (SELECT FROM pg_attribute WHERE attrelid=t.relid AND attnum>0 AND NOT attisdropped
             AND (atthasdef OR attidentity<>'' OR attgenerated<>'' OR attcollation NOT IN (0, 'pg_catalog."default"'::regcollation)))
          OR t.pk_columns IS DISTINCT FROM (SELECT array_agg(a.attname::text ORDER BY k.ord)
                FROM pg_index i CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY k(num,ord)
                JOIN pg_attribute a ON a.attrelid=i.indrelid AND a.attnum=k.num
                WHERE i.indrelid=t.relid AND i.indisprimary AND i.indisvalid AND k.ord<=i.indnkeyatts)
          OR (SELECT count(*) FROM pg_trigger WHERE tgrelid=t.relid AND NOT tgisinternal AND tgqual IS NULL
                AND tgattr=''::int2vector AND tgnargs=0 AND ((tgname='pgmms_capture' AND tgtype=29)
                OR (tgname='pgmms_block_truncate' AND tgtype=34)))<>2 THEN
            RAISE EXCEPTION 'table % outside supported replication scope or triggers unhealthy', t.table_name;
        END IF;
        IF NOT isolate AND pgmms.layout_of(t.relid) IS DISTINCT FROM t.physical THEN
            RAISE EXCEPTION 'unmanaged layout change on %',t.table_name;
        END IF;
        cols:=t.wire;
        result := result || jsonb_build_object('schema',t.schema_name,'table',t.table_name,'id',t.table_id,'pk',t.pk_columns,'columns',cols);
    END LOOP;
    RETURN result;
END $$;

-- Strict for migration, bootstrap and promotion. Transfer may use the
-- registered layout only when all other invariants above still hold.
CREATE OR REPLACE FUNCTION pgmms.manifest() RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT pgmms.checked_manifest(false)
$$;

CREATE FUNCTION pgmms.transfer_digest() RETURNS text
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NOT pgmms.ledger_ok() THEN RAISE EXCEPTION 'migration history mismatch'; END IF;
    RETURN pgmms.digest(jsonb_build_array(pgmms.checked_manifest(true),(SELECT ddl_tip FROM pgmms.mesh)));
END $$;

-- These are local observations. Never install another member's physical
-- column numbers or accept its actual layout as a new registered schema.
CREATE TABLE pgmms.schema_holds (
    origin uuid NOT NULL,
    batch bigint NOT NULL,
    digest text NOT NULL UNIQUE,
    layouts jsonb NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY(origin,batch)
);
CREATE FUNCTION pgmms.layout_blocks() RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    WITH observed AS MATERIALIZED (
        SELECT t.*,pgmms.layout_of(t.relid) AS actual FROM pgmms.tables t
    )
    SELECT coalesce(jsonb_object_agg(table_id::text,jsonb_build_object(
        'table',schema_name||'.'||table_name,'registered',physical,'observed',actual,'columns',wire)),'{}')
    FROM observed WHERE physical IS DISTINCT FROM actual
$$;

CREATE FUNCTION pgmms.affected(body jsonb, blocks jsonb) RETURNS jsonb
LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog,pg_temp AS $$
    SELECT coalesce(jsonb_object_agg(k,v),'{}') FROM jsonb_each(blocks) b(k,v)
     WHERE v->>'table'=body#>>'{decision,case,table}'
        OR EXISTS(SELECT FROM jsonb_array_elements(body->'events') e WHERE (e->>'entity')::uuid=k::uuid)
$$;
REVOKE ALL ON pgmms.schema_holds FROM PUBLIC;
REVOKE ALL ON FUNCTION pgmms.checked_manifest(boolean),pgmms.manifest(),pgmms.transfer_digest(),
    pgmms.layout_blocks(),pgmms.affected(jsonb,jsonb) FROM PUBLIC;
