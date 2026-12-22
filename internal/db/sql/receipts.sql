-- A lost packet must not erase the evidence that its business effects
-- were already committed (or that it was waiting for a decision).
LOCK TABLE pgmms.packets IN SHARE ROW EXCLUSIVE MODE;
CREATE TABLE pgmms.receipts (
    origin uuid NOT NULL, batch bigint NOT NULL CHECK(batch>0),
    tx text NOT NULL, digest text NOT NULL, state text NOT NULL, reason text,
    PRIMARY KEY(origin,batch), UNIQUE(origin,tx)
);
REVOKE ALL ON pgmms.receipts FROM PUBLIC;

CREATE FUNCTION pgmms.track_receipt() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF TG_OP='INSERT' THEN
        INSERT INTO pgmms.receipts(origin,batch,tx,digest,state,reason)
        VALUES(NEW.origin,NEW.batch,NEW.tx,NEW.digest,NEW.state,NEW.reason)
        ON CONFLICT(origin,batch) DO NOTHING;
        IF FOUND THEN RETURN NULL; END IF;
        -- A restored body must have exactly its original local receipt.
        IF EXISTS (SELECT FROM pgmms.receipts r WHERE r.origin=NEW.origin AND r.batch=NEW.batch
           AND r.tx=NEW.tx AND r.digest=NEW.digest AND r.state=NEW.state
           AND r.reason IS NOT DISTINCT FROM NEW.reason AND r.digest=pgmms.digest(NEW.body)) THEN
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
CREATE TRIGGER pgmms_receipt AFTER INSERT OR UPDATE OF state,reason ON pgmms.packets
FOR EACH ROW EXECUTE FUNCTION pgmms.track_receipt();

-- Include remote tails: removing the last received packet leaves a
-- contiguous prefix and cannot be detected from max(batch) alone.
CREATE FUNCTION pgmms.receipts_match() RETURNS boolean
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

DO $upgrade$
BEGIN
    IF EXISTS (SELECT FROM pgmms.packets p WHERE p.digest<>pgmms.digest(p.body)
        OR p.body->>'group' IS DISTINCT FROM (SELECT group_id::text FROM pgmms.mesh)
        OR p.body->>'origin' IS DISTINCT FROM p.origin::text OR p.body->>'batch' IS DISTINCT FROM p.batch::text
        OR p.body->>'tx' IS DISTINCT FROM p.tx) THEN
        RAISE EXCEPTION 'invalid existing packet';
    END IF;
    INSERT INTO pgmms.receipts SELECT origin,batch,tx,digest,state,reason FROM pgmms.packets;
    -- include check_history.sql
END $upgrade$;
