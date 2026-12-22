-- Rebuild packet storage in one transaction. Do not replay business DML,
-- advance a cursor, change receipts or drain unresolved transactions.
DO $restore$
DECLARE
    req jsonb:=pg_temp.input();
    packet jsonb;
    rec pgmms.receipts%ROWTYPE;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('pgmms receive',0));
    PERFORM 1 FROM pgmms.mesh FOR UPDATE;
    LOCK TABLE pgmms.packets IN SHARE ROW EXCLUSIVE MODE;
    IF (req->>'node')::uuid IS DISTINCT FROM (SELECT node_id FROM pgmms.node)
       OR (req->>'group')::uuid IS DISTINCT FROM (SELECT group_id FROM pgmms.mesh)
       OR req->>'manifest' IS DISTINCT FROM pgmms.transfer_digest()
       OR NOT EXISTS(SELECT FROM pgmms.members WHERE member_id=(req->>'node')::uuid AND state='active')
       OR (coalesce(req->>'donor','')<>'' AND NOT EXISTS (
            SELECT FROM pgmms.members WHERE member_id=(req->>'donor')::uuid
            AND member_id<>(req->>'node')::uuid AND state='active'))
       OR jsonb_array_length(req->'bodies') NOT BETWEEN 1 AND 256 THEN
        RAISE EXCEPTION 'invalid archive recovery request';
    END IF;
    FOR packet IN SELECT value::jsonb FROM jsonb_array_elements_text(req->'bodies') LOOP
        SELECT * INTO STRICT rec FROM pgmms.receipts
          WHERE origin=(packet->>'origin')::uuid AND batch=(packet->>'batch')::bigint FOR UPDATE;
        IF rec.digest IS DISTINCT FROM pgmms.digest(packet) OR rec.tx IS DISTINCT FROM packet->>'tx'
           OR packet->>'group' IS DISTINCT FROM req->>'group'
           OR NOT EXISTS(SELECT FROM pgmms.members WHERE member_id=rec.origin AND
              (state='active' OR (state='retired' AND member_id=(SELECT retired_id FROM pgmms.controller)))) THEN
            RAISE EXCEPTION 'archive does not match local receipt';
        END IF;
        INSERT INTO pgmms.packets(origin,batch,tx,body,digest,state,reason)
        VALUES(rec.origin,rec.batch,rec.tx,packet,rec.digest,rec.state,rec.reason);
    END LOOP;
    -- include check_history.sql
END $restore$;
SELECT jsonb_build_object('restored',jsonb_array_length(pg_temp.input()->'bodies'));
