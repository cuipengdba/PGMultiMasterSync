-- A lost packet must not erase the evidence that its business effects
-- were already committed (or that it was waiting for a decision).
LOCK TABLE pgmms.packets IN SHARE ROW EXCLUSIVE MODE;
SELECT to_regclass('pgmms.receipts') IS NULL AS new_receipts \gset
\if :new_receipts
CREATE TABLE pgmms.receipts (
    origin uuid NOT NULL, batch bigint NOT NULL CHECK(batch>0),
    tx text NOT NULL, digest text NOT NULL, state text NOT NULL, reason text,
    PRIMARY KEY(origin,batch), UNIQUE(origin,tx)
);
REVOKE ALL ON pgmms.receipts FROM PUBLIC;
\endif

-- Only event positions are retained. Never guess transaction boundaries
-- from a row's physical xmin, a sequence range or a commit timestamp.
ALTER TABLE pgmms.receipts ADD COLUMN event_ids bigint[];
CREATE FUNCTION pgmms.packet_event_ids(packet jsonb) RETURNS bigint[]
LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog,pg_temp AS $$
    SELECT ARRAY(SELECT (e->>'id')::bigint FROM jsonb_array_elements(packet->'events')
                         WITH ORDINALITY AS entries(e,ord) ORDER BY ord)
$$;
REVOKE ALL ON FUNCTION pgmms.packet_event_ids(jsonb) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pgmms.track_receipt() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF TG_OP='INSERT' THEN
        INSERT INTO pgmms.receipts(origin,batch,tx,digest,state,reason,event_ids)
        VALUES(NEW.origin,NEW.batch,NEW.tx,NEW.digest,NEW.state,NEW.reason,pgmms.packet_event_ids(NEW.body))
        ON CONFLICT(origin,batch) DO NOTHING;
        IF FOUND THEN RETURN NULL; END IF;
        -- A restored body must have exactly its original local receipt.
        IF EXISTS (SELECT FROM pgmms.receipts r WHERE r.origin=NEW.origin AND r.batch=NEW.batch
           AND r.tx=NEW.tx AND r.digest=NEW.digest AND r.state=NEW.state
           AND r.reason IS NOT DISTINCT FROM NEW.reason AND r.digest=pgmms.digest(NEW.body)
           AND r.event_ids=pgmms.packet_event_ids(NEW.body)) THEN
            RETURN NULL;
        END IF;
    ELSE
        UPDATE pgmms.receipts SET state=NEW.state,reason=NEW.reason
          WHERE origin=NEW.origin AND batch=NEW.batch AND tx=NEW.tx AND digest=NEW.digest
            AND state=OLD.state AND reason IS NOT DISTINCT FROM OLD.reason;
        IF FOUND THEN RETURN NULL; END IF;
    END IF;
    RAISE EXCEPTION 'transaction receipt mismatch';
END $$;
\if :new_receipts
CREATE TRIGGER pgmms_receipt AFTER INSERT OR UPDATE OF state,reason ON pgmms.packets
FOR EACH ROW EXECUTE FUNCTION pgmms.track_receipt();
\endif

-- Include remote tails: removing the last received packet leaves a
-- contiguous prefix and cannot be detected from max(batch) alone.
CREATE OR REPLACE FUNCTION pgmms.receipts_match() RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT EXISTS(SELECT FROM pg_trigger WHERE tgrelid='pgmms.packets'::regclass
                  AND tgname='pgmms_receipt' AND tgenabled='O' AND tgtype=21
                  AND tgfoid='pgmms.track_receipt()'::regprocedure)
       AND NOT EXISTS(
           SELECT FROM pgmms.packets p FULL JOIN pgmms.receipts r USING(origin,batch)
            WHERE (p.tx,p.digest,p.state,p.reason) IS DISTINCT FROM (r.tx,r.digest,r.state,r.reason)
       )
$$;
REVOKE ALL ON FUNCTION pgmms.track_receipt(),pgmms.receipts_match() FROM PUBLIC;

-- Only an initial install may create receipts from pre-receipt history.
-- An upgrade must prove coverage against the pre-existing local receipts.
\if :new_receipts
INSERT INTO pgmms.receipts(origin,batch,tx,digest,state,reason)
    SELECT origin,batch,tx,digest,state,reason FROM pgmms.packets;
\endif
DO $upgrade$
BEGIN
    IF EXISTS (SELECT FROM pgmms.packets p WHERE p.digest<>pgmms.digest(p.body)
        OR p.body->>'group' IS DISTINCT FROM (SELECT group_id::text FROM pgmms.mesh)
        OR p.body->>'origin' IS DISTINCT FROM p.origin::text OR p.body->>'batch' IS DISTINCT FROM p.batch::text
        OR p.body->>'tx' IS DISTINCT FROM p.tx) THEN
        RAISE EXCEPTION 'invalid existing packet';
    END IF;
    -- include check_history.sql
    UPDATE pgmms.receipts r SET event_ids=pgmms.packet_event_ids(p.body)
    FROM pgmms.packets p WHERE (r.origin,r.batch,r.digest)=(p.origin,p.batch,p.digest);
END $upgrade$;
ALTER TABLE pgmms.receipts ALTER COLUMN event_ids SET NOT NULL;
