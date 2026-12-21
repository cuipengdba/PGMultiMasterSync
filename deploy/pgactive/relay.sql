-- Run only on an empty, dedicated transport database, before creating the
-- pgactive group. Bootstrap copies this table to the other transport nodes.
\set ON_ERROR_STOP on
BEGIN;
DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM pg_extension WHERE extname='pgactive' AND extversion='2.1.10')
       OR to_regnamespace('pgmms') IS NOT NULL THEN
        RAISE EXCEPTION 'require dedicated pgactive 2.1.10 database';
    END IF;
END $$;
CREATE SCHEMA pgmms_relay;
REVOKE ALL ON SCHEMA pgmms_relay FROM PUBLIC;
CREATE TABLE pgmms_relay.packets (
    group_id uuid NOT NULL,
    origin uuid NOT NULL,
    batch bigint NOT NULL,
    digest text NOT NULL,
    body jsonb NOT NULL,
    PRIMARY KEY(group_id,origin,batch)
);
REVOKE ALL ON TABLE pgmms_relay.packets FROM PUBLIC;
COMMIT;
