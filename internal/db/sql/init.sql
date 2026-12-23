-- Invoked by pgmms via psql with node and table supplied as quoted literals.
-- All persistent objects, including both triggers, are installed atomically.
\set ON_ERROR_STOP on
\set QUIET on
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '5s';
\if :{?joining}
-- The manifest arrives over COPY after the target session has started.
SELECT (entry->>'schema') || '.' || (entry->>'table') AS "table"
FROM (SELECT pg_temp.input()->'manifest'->0 AS entry) AS first_table \gset
\endif
SET LOCAL pgmms.init_node = :'node';
SET LOCAL pgmms.init_table = :'table';

DO $preflight$
DECLARE
    target text := current_setting('pgmms.init_table');
    label  text := current_setting('pgmms.init_node');
BEGIN
    IF current_setting('server_version_num')::int NOT BETWEEN 180007 AND 189999 THEN
        RAISE EXCEPTION 'PGMultiMasterSync requires PostgreSQL 18.7 or later in the 18.x series';
    END IF;
    IF label = '' OR label <> btrim(label) OR octet_length(label) > 63
       OR label ~ '[[:cntrl:]]' THEN
        RAISE EXCEPTION 'invalid node name';
    END IF;
    IF target COLLATE "C" !~ '^[a-z_][a-z0-9_]{0,62}[.][a-z_][a-z0-9_]{0,62}$'
       OR left(target, 3) = 'pg_'
       OR split_part(target, '.', 1) IN ('information_schema', 'pgactive', 'pgmms') THEN
        RAISE EXCEPTION 'expected a lowercase schema.table outside reserved schemas';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pgactive') THEN
        RAISE EXCEPTION 'refusing to capture in a database with pgactive installed';
    END IF;

    -- Serialize concurrent installs in this database without locking other databases.
    PERFORM pg_advisory_xact_lock(hashtextextended('PGMultiMasterSync/init', 0));
    IF EXISTS (
        SELECT 1 FROM pg_namespace n
        WHERE n.nspname = 'pgmms'
          AND (pg_get_userbyid(n.nspowner) <> current_user
               OR obj_description(n.oid, 'pg_namespace') IS DISTINCT FROM 'PGMultiMasterSync/v1')
    ) THEN
        RAISE EXCEPTION 'schema pgmms already exists and does not belong to this installation';
    END IF;
END
$preflight$;

SELECT to_regnamespace('pgmms') IS NULL AS fresh_install \gset
\if :fresh_install
CREATE SCHEMA pgmms;
COMMENT ON SCHEMA pgmms IS 'PGMultiMasterSync/v1';
REVOKE ALL ON SCHEMA pgmms FROM PUBLIC;

CREATE TABLE pgmms.node (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    node_id uuid NOT NULL DEFAULT gen_random_uuid(),
    node_name text NOT NULL,
    schema_version integer NOT NULL DEFAULT 1 CHECK (schema_version = 1)
);
INSERT INTO pgmms.node (node_name) VALUES (:'node');

CREATE TABLE pgmms.tables (
    relid oid PRIMARY KEY,
    schema_name text NOT NULL,
    table_name text NOT NULL,
    pk_columns text[] NOT NULL CHECK (cardinality(pk_columns) > 0),
    UNIQUE (schema_name, table_name)
);

-- event_id identifies an event, not a commit position. Concurrent transactions
-- can commit out of sequence, and aborted transactions leave gaps.
CREATE TABLE pgmms.outbox (
    event_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    txid xid8 NOT NULL DEFAULT pg_current_xact_id(),
    relid oid NOT NULL,
    schema_name text NOT NULL,
    table_name text NOT NULL,
    op text NOT NULL CHECK (op IN ('INSERT', 'UPDATE', 'DELETE')),
    old_row jsonb,
    new_row jsonb,
    captured_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((old_row IS NULL) = (op = 'INSERT')),
    CHECK ((new_row IS NULL) = (op = 'DELETE'))
);
REVOKE ALL ON ALL TABLES IN SCHEMA pgmms FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA pgmms FROM PUBLIC;

-- The application needs DML privileges on the source table only.
\endif
SELECT to_regclass('pgmms.mesh') IS NULL AS setup_mesh \gset
\if :setup_mesh
-- include mesh.sql
\endif
SELECT NOT EXISTS (SELECT FROM pg_attribute WHERE attrelid='pgmms.versions'::regclass
    AND attname='barrier' AND NOT attisdropped) AS setup_history \gset
\if :setup_history
-- include version.sql
\endif
SELECT NOT EXISTS (SELECT FROM pg_attribute WHERE attrelid=to_regclass('pgmms.receipts')
    AND attname='event_ids' AND NOT attisdropped) AS setup_receipts \gset
\if :setup_receipts
-- include receipts.sql
\endif
SELECT to_regclass('pgmms.controller') IS NULL AS setup_controller \gset
\if :setup_controller
-- include controller.sql
\endif
SELECT to_regclass('pgmms.migrations') IS NULL AS setup_migration \gset
\if :setup_migration
-- include migration.sql
-- include seal.sql
-- include authorize.sql
\endif
SELECT to_regclass('pgmms.schema_holds') IS NULL AS setup_isolation \gset
\if :setup_isolation
-- include isolation.sql
\endif
SELECT to_regclass('pgmms.shadow_values') IS NULL AS setup_shadow \gset
\if :setup_shadow
-- include shadow.sql
-- include advance.sql
CREATE OR REPLACE FUNCTION pgmms.capture() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
SET TimeZone = 'UTC'
SET DateStyle = 'ISO, YMD'
SET IntervalStyle = 'iso_8601'
SET bytea_output = 'hex'
SET extra_float_digits = 3
AS $capture$
DECLARE
    keys text[];
    before_row jsonb;
    after_row jsonb;
    k text;
    event bigint;
    key_data jsonb;
    prior pgmms.versions%ROWTYPE;
    columns_wire jsonb;
    actor text;
    entity uuid;
BEGIN
    IF TG_OP = 'TRUNCATE' THEN
        RAISE EXCEPTION 'TRUNCATE is not supported on captured tables';
    END IF;

    -- Only the installer can create a guard, and only this transaction can see it.
    IF EXISTS (SELECT FROM pgmms.replaying WHERE xid = pg_current_xact_id()) THEN
        RETURN NULL;
    END IF;
    SELECT pk_columns, table_id, wire INTO keys, entity, columns_wire
    FROM pgmms.tables
    WHERE relid = TG_RELID AND schema_name = TG_TABLE_SCHEMA AND table_name = TG_TABLE_NAME
        AND physical=pgmms.layout_of(TG_RELID) FOR SHARE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unregistered or renamed source table %.%', TG_TABLE_SCHEMA, TG_TABLE_NAME;
    END IF;

    IF TG_OP <> 'INSERT' THEN
        before_row := to_jsonb(OLD);
    END IF;
    IF TG_OP <> 'DELETE' THEN
        after_row := to_jsonb(NEW);
    END IF;
    IF TG_OP = 'UPDATE' THEN
        FOREACH k IN ARRAY keys LOOP
            IF NOT (before_row ? k) OR NOT (after_row ? k)
               OR (before_row -> k) IS DISTINCT FROM (after_row -> k) THEN
                RAISE EXCEPTION 'primary key changes are not supported on captured tables';
            END IF;
        END LOOP;
    END IF;

    SELECT node_id::text INTO STRICT actor FROM pgmms.node;
    key_data := pgmms.key_of(keys, coalesce(after_row, before_row));
    SELECT * INTO prior FROM pgmms.versions WHERE entity_id=entity AND row_key=key_data FOR UPDATE;
    INSERT INTO pgmms.outbox (relid, schema_name, table_name, op, old_row, new_row, entity_id, parent_clock)
    VALUES (TG_RELID, TG_TABLE_SCHEMA, TG_TABLE_NAME, TG_OP, before_row, after_row, entity, coalesce(prior.clock,'{}'::jsonb))
    RETURNING event_id INTO event;
    IF EXISTS(SELECT FROM pgmms.migrations WHERE steps->0->>'op'='stage') THEN
        PERFORM pgmms.update_shadow(entity,key_data,after_row);
    END IF;
    PERFORM pgmms.record_version(entity,key_data,columns_wire,prior,actor,event,before_row,after_row);
    RETURN NULL;  -- AFTER ROW triggers ignore the return value.
END
$capture$;
REVOKE ALL ON FUNCTION pgmms.capture() FROM PUBLIC;

-- Replace the old replay handlers atomically with capture. Retain prior audits.
-- include apply.sql
\endif

CREATE OR REPLACE FUNCTION pgmms.register(target text) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $register$
DECLARE
    ns text := split_part(target, '.', 1);
    tbl text := split_part(target, '.', 2);
    source_oid oid;
    keys text[];
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pgmms.node
        WHERE singleton AND schema_version = 1 AND node_name = current_setting('pgmms.init_node')
    ) THEN
        RAISE EXCEPTION 'database is already initialized with a different node name or schema version';
    END IF;

    SELECT c.oid INTO source_oid
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = ns AND c.relname = tbl AND c.relkind = 'r'
      AND c.relpersistence = 'p' AND NOT c.relispartition;
    IF NOT FOUND THEN
        RAISE EXCEPTION '% must be an existing, permanent, non-partitioned ordinary table', target;
    END IF;

    EXECUTE format('LOCK TABLE ONLY %I.%I IN SHARE ROW EXCLUSIVE MODE', ns, tbl);
    IF to_regclass(format('%I.%I', ns, tbl))::oid IS DISTINCT FROM source_oid THEN
        RAISE EXCEPTION 'table % changed during initialization, retry', target;
    END IF;
    IF EXISTS (SELECT FROM pg_subscription_rel WHERE srrelid=source_oid) THEN
        RAISE EXCEPTION 'refusing to capture a logical subscription target';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_inherits WHERE inhrelid = source_oid OR inhparent = source_oid) THEN
        RAISE EXCEPTION 'inheritance is not supported for %', target;
    END IF;

    IF EXISTS (
        SELECT FROM pg_attribute a JOIN pg_type t ON t.oid=a.atttypid
        WHERE a.attrelid=source_oid AND a.attnum>0 AND NOT a.attisdropped
          AND (a.attgenerated<>'' OR t.typnamespace <> 'pg_catalog'::regnamespace
               OR t.typname NOT IN ('bool','int2','int4','int8','numeric','text','varchar','bpchar','uuid','bytea','date','time','timestamp','timestamptz'))
    ) THEN
        RAISE EXCEPTION 'table % contains unsupported column types or generated columns', target;
    END IF;

    -- INCLUDE columns are stored in the index but are not part of the key.
    SELECT array_agg(a.attname::text ORDER BY col.ord) INTO keys
    FROM pg_index i
    CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS col(attnum, ord)
    JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = col.attnum
    WHERE i.indrelid = source_oid AND i.indisprimary AND i.indisvalid
      AND col.ord <= i.indnkeyatts;
    IF keys IS NULL THEN
        RAISE EXCEPTION 'table % must have a valid primary key', target;
    END IF;

    IF EXISTS (SELECT 1 FROM pgmms.tables WHERE relid = source_oid) THEN
        -- A repeat registration cannot decide whether a new column with
        -- the same name is the old field. Never replace the recorded IDs.
        IF pgmms.layout_of(source_oid) IS DISTINCT FROM
            (SELECT physical FROM pgmms.tables WHERE relid=source_oid) THEN
            RAISE EXCEPTION 'registered columns changed on %, check the schema before syncing', target;
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM pgmms.tables
            WHERE relid = source_oid AND schema_name = ns AND table_name = tbl AND pk_columns = keys
        ) THEN
            RAISE EXCEPTION 'registered table % or primary key has changed', target;
        END IF;
        -- pg_trigger.tgtype: 29 = AFTER ROW INSERT/UPDATE/DELETE,
        -- 34 = BEFORE STATEMENT TRUNCATE. Never replace a foreign trigger.
        IF (SELECT count(*) FROM pg_trigger
            WHERE tgrelid = source_oid AND tgfoid = 'pgmms.capture()'::regprocedure
              AND NOT tgisinternal AND tgenabled = 'O' AND tgnargs = 0
              AND tgqual IS NULL AND tgattr = ''::int2vector
              AND ((tgname = 'pgmms_capture' AND tgtype = 29)
                OR (tgname = 'pgmms_block_truncate' AND tgtype = 34))) <> 2 THEN
            RAISE EXCEPTION 'capture triggers changed or disabled on %', target;
        END IF;
        PERFORM set_config('pgmms.init_added', 'false', true);
    ELSE
        IF (SELECT ddl_revision FROM pgmms.mesh)>0 OR
           EXISTS (SELECT FROM pgmms.members WHERE member_id <> (SELECT node_id FROM pgmms.node)) THEN
            RAISE EXCEPTION 'cannot change replication scope after join';
        END IF;
        INSERT INTO pgmms.tables (relid, schema_name, table_name, pk_columns,physical,wire)
        VALUES (source_oid, ns, tbl, keys,pgmms.layout_of(source_oid),pgmms.assign_columns(pgmms.layout_of(source_oid)));
        EXECUTE format(
            'CREATE TRIGGER pgmms_capture AFTER INSERT OR UPDATE OR DELETE ON %I.%I
             FOR EACH ROW EXECUTE FUNCTION pgmms.capture()', ns, tbl);
        EXECUTE format(
            'CREATE TRIGGER pgmms_block_truncate BEFORE TRUNCATE ON %I.%I
             FOR EACH STATEMENT EXECUTE FUNCTION pgmms.capture()', ns, tbl);
        PERFORM set_config('pgmms.init_added', 'true', true);
    END IF;
END
$register$;


REVOKE ALL ON FUNCTION pgmms.register(text) FROM PUBLIC;
\if :{?joining}
-- include bootstrap.sql
\else
DO $$ BEGIN PERFORM pgmms.register(current_setting('pgmms.init_table')); END $$;
\endif
SELECT json_build_object(
    'node', node_name, 'node_id', node_id, 'table', :'table',
    'initialized', current_setting('pgmms.init_added')::boolean,
    'schema_version', schema_version
) AS init_result FROM pgmms.node WHERE singleton \gset
COMMIT;
\echo :init_result
