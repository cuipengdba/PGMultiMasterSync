-- Upgrade under table locks. v0.1 records have no entity_id and belong to
-- the initial snapshot. Retain their original row images for the operator.
DO $upgrade$
DECLARE r record;
BEGIN
    FOR r IN SELECT * FROM pgmms.tables ORDER BY relid LOOP
        EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE',r.schema_name,r.table_name);
    END LOOP;
END $upgrade$;
CREATE TABLE pgmms.mesh (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    group_id uuid NOT NULL DEFAULT gen_random_uuid(),
    coordinator uuid NOT NULL,
    next_batch bigint NOT NULL DEFAULT 1,
    protocol int NOT NULL DEFAULT 1 CHECK(protocol = 1)
);
INSERT INTO pgmms.mesh(coordinator) SELECT node_id FROM pgmms.node;
CREATE TABLE pgmms.members (
    member_id uuid PRIMARY KEY,
    label text UNIQUE NOT NULL,
    state text NOT NULL DEFAULT 'active' CHECK (state IN ('active','retired','isolated'))
);
INSERT INTO pgmms.members(member_id,label) SELECT node_id,node_name FROM pgmms.node;
CREATE TABLE pgmms.invites (
    digest bytea PRIMARY KEY, expires_at timestamptz NOT NULL, redeemed_by uuid
);
ALTER TABLE pgmms.tables ADD COLUMN table_id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid();
-- Local attnums detect a drop/recreate even if the new column has the same
-- name. Wire IDs are generated once and copied to every new member.
CREATE FUNCTION pgmms.layout_of(relation oid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT jsonb_agg(jsonb_build_object('attnum',attnum,'name',attname,'type',format_type(atttypid,atttypmod),
        'required',attnotnull) ORDER BY attnum)
    FROM pg_attribute WHERE attrelid=relation AND attnum>0 AND NOT attisdropped
$$;
CREATE FUNCTION pgmms.assign_columns(layout jsonb) RETURNS jsonb
LANGUAGE sql VOLATILE AS $$
    SELECT jsonb_agg((v-'attnum')||jsonb_build_object('id',gen_random_uuid()) ORDER BY n)
    FROM jsonb_array_elements(layout) WITH ORDINALITY c(v,n)
$$;
ALTER TABLE pgmms.tables ADD COLUMN physical jsonb, ADD COLUMN wire jsonb;
UPDATE pgmms.tables SET physical=pgmms.layout_of(relid);
UPDATE pgmms.tables SET wire=pgmms.assign_columns(physical);
ALTER TABLE pgmms.tables ALTER COLUMN physical SET NOT NULL,ALTER COLUMN wire SET NOT NULL;
ALTER TABLE pgmms.outbox ADD COLUMN entity_id uuid, ADD COLUMN parent_clock jsonb;
CREATE INDEX outbox_txid ON pgmms.outbox(txid,event_id);
CREATE TABLE pgmms.versions (
    entity_id uuid NOT NULL, row_key jsonb NOT NULL, clock jsonb NOT NULL,
    deleted boolean NOT NULL, PRIMARY KEY(entity_id,row_key)
);
CREATE TABLE pgmms.replaying (xid xid8 PRIMARY KEY);
CREATE TABLE pgmms.packets (
    origin uuid NOT NULL, batch bigint NOT NULL CHECK(batch>0), tx text NOT NULL,
    body jsonb NOT NULL, digest text NOT NULL,
    state text NOT NULL CHECK(state IN ('applied','waiting','conflict')),
    reason text, PRIMARY KEY(origin,batch), UNIQUE(origin,tx)
);
CREATE INDEX unresolved ON pgmms.packets(state) WHERE state <> 'applied';
CREATE FUNCTION pgmms.key_of(keys text[], image jsonb) RETURNS jsonb
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT jsonb_object_agg(k,image->k) FROM unnest(keys) k
$$;
CREATE FUNCTION pgmms.digest(packet jsonb) RETURNS text
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT encode(sha256(convert_to(packet::text,'UTF8')),'hex')
$$;

-- This first wire format intentionally supports only reproducible DDL.
CREATE FUNCTION pgmms.manifest() RETURNS jsonb LANGUAGE plpgsql STABLE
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
        IF pgmms.layout_of(t.relid) IS DISTINCT FROM t.physical THEN
            RAISE EXCEPTION 'unmanaged layout change on %',t.table_name;
        END IF;
        cols:=t.wire;
        result := result || jsonb_build_object('schema',t.schema_name,'table',t.table_name,'id',t.table_id,'pk',t.pk_columns,'columns',cols);
    END LOOP;
    RETURN result;
END $$;

-- Seal only complete visible transactions. Position is assigned after commit.
CREATE FUNCTION pgmms.seal() RETURNS void LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp AS $$
DECLARE actor uuid; first_batch bigint; total bigint;
BEGIN
    SELECT node_id INTO STRICT actor FROM pgmms.node;
    SELECT next_batch INTO STRICT first_batch FROM pgmms.mesh FOR UPDATE;
    WITH grouped AS (
        SELECT e.txid::text AS tx, min(event_id) AS first_event,
            jsonb_agg(jsonb_build_object('id',event_id,'entity',entity_id,'op',op,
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
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA pgmms FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA pgmms FROM PUBLIC;
-- include apply.sql
