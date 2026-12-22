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

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA pgmms FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA pgmms FROM PUBLIC;
