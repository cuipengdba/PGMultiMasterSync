-- Recheck the received evidence in the review transaction. This also
-- protects groups installed by a previous binary without rewriting them.
CREATE FUNCTION pg_temp.review_matches(p pgmms.packets) RETURNS boolean
LANGUAGE sql STABLE STRICT AS $$
    SELECT p.digest=pgmms.digest(p.body)
       AND p.body->>'group'=(SELECT group_id::text FROM pgmms.mesh)
       AND p.body->>'origin'=p.origin::text AND p.body->>'batch'=p.batch::text
       AND p.body->>'tx'=p.tx AND jsonb_typeof(p.body->'events')='array'
       AND EXISTS (
           SELECT FROM pgmms.receipts r
           WHERE (r.origin,r.batch)=(p.origin,p.batch)
             AND (r.tx,r.digest,r.state,r.reason,r.event_ids) IS NOT DISTINCT FROM
                 (p.tx,p.digest,p.state,p.reason,pgmms.packet_event_ids(p.body))
       )
$$;

CREATE FUNCTION pg_temp.both_verified(spec jsonb) RETURNS boolean
LANGUAGE sql STABLE STRICT AS $$
    SELECT count(*)=2 AND count(DISTINCT p.digest)=2
    FROM pgmms.packets p
    WHERE p.digest IN (spec->'first'->>'digest',spec->'second'->>'digest')
      AND pg_temp.review_matches(p)
$$;

CREATE FUNCTION pg_temp.review_case() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    req jsonb:=pg_temp.input();
    case_id text:=req->>'id';
    keep text:=req->>'keep';
    self uuid;
    cluster_id uuid;
    t record;
    spec jsonb;
    seq bigint;
    tx_key text:='decision/'||case_id;
    packet jsonb;
    prior pgmms.packets%ROWTYPE;
    originals jsonb;
BEGIN
    IF case_id IS NULL OR case_id !~ '^[0-9a-f]{64}$' OR keep IS NULL THEN RAISE EXCEPTION 'invalid case'; END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('pgmms receive',0));
    -- The receiving member owns the observed layouts. A schema hold can
    -- be exported for recovery, but it can never be settled by --keep.
    IF keep='' THEN
        SELECT jsonb_build_object('hold_id',h.digest,'layouts',h.layouts,'rules',h.rules,'original',p.body,
            'recorded_at',h.recorded_at,'state',p.state) INTO originals
          FROM pgmms.schema_holds h JOIN pgmms.packets p USING(origin,batch,digest)
          WHERE h.digest=case_id AND pg_temp.review_matches(p);
        IF NOT FOUND THEN
            -- A receiver can recover one quarantined transaction even when
            -- there is no safe two-branch decision. Never call drain here.
            WITH pending AS (
                -- include review_pending.sql
            )
            SELECT jsonb_build_object('packet_id',q.packet_id,'source',q.label,
                'batch',q.batch,'state',q.state,'original',p.body) INTO originals
            FROM pending q JOIN pgmms.packets p USING(origin,batch,digest)
            WHERE q.packet_id=case_id AND q.spec IS NULL AND pg_temp.review_matches(p);
        END IF;
        IF FOUND THEN
            INSERT INTO pgmms.review_log(case_id,action) VALUES(case_id,'export');
            RETURN originals;
        END IF;
    END IF;
    SELECT node_id,group_id INTO STRICT self,cluster_id FROM pgmms.node,pgmms.mesh
      WHERE node_id=coordinator AND EXISTS(SELECT FROM pgmms.members WHERE member_id=node_id AND state='active');
    FOR t IN SELECT * FROM pgmms.tables ORDER BY relid LOOP
        EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE',t.schema_name,t.table_name);
    END LOOP;

    SELECT * INTO prior FROM pgmms.packets WHERE origin=self AND tx=tx_key;
    IF FOUND THEN
        IF keep='' OR prior.state<>'applied' OR pg_temp.review_matches(prior) IS NOT TRUE
           OR pg_temp.both_verified(prior.body->'decision'->'case') IS NOT TRUE
           OR prior.body->'decision'->>'keep' IS DISTINCT FROM keep
           OR pgmms.digest(prior.body->'decision'->'case') IS DISTINCT FROM case_id THEN
            RAISE EXCEPTION 'case already settled';
        END IF;
        RETURN jsonb_build_object('id',case_id,'keep',keep,'batch',prior.batch,'created',false);
    END IF;

    SELECT pgmms.case_for(p) INTO STRICT spec FROM pgmms.packets p
      WHERE p.state='conflict' AND pgmms.digest(pgmms.case_for(p))=case_id;
    IF pg_temp.both_verified(spec) IS NOT TRUE THEN RAISE EXCEPTION 'incomplete case evidence'; END IF;
    IF keep='' THEN
        SELECT jsonb_agg(p.body ORDER BY p.origin) INTO originals FROM pgmms.packets p
            WHERE p.digest IN (spec->'first'->>'digest',spec->'second'->>'digest');
        IF jsonb_array_length(originals) IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'incomplete case'; END IF;
        INSERT INTO pgmms.review_log(case_id,action) VALUES(case_id,'export');
        RETURN jsonb_build_object('id',case_id,'case',spec,'originals',originals);
    END IF;
    IF keep NOT IN (spec->'first'->>'node',spec->'second'->>'node') THEN RAISE EXCEPTION 'unknown branch'; END IF;
    -- include check_history.sql
    PERFORM pgmms.seal();
    UPDATE pgmms.mesh SET next_batch=next_batch+1 RETURNING next_batch-1 INTO STRICT seq;
    packet:=jsonb_build_object('origin',self,'batch',seq,'tx',tx_key,'group',cluster_id,'events','[]'::jsonb,
        'decision',jsonb_build_object('case',spec,'keep',keep));
    INSERT INTO pgmms.packets(origin,batch,tx,body,digest,state)
      VALUES(self,seq,tx_key,packet,pgmms.digest(packet),'waiting');
    PERFORM pgmms.drain();
    IF NOT EXISTS(SELECT FROM pgmms.packets WHERE origin=self AND batch=seq AND state='applied') THEN
        RAISE EXCEPTION 'stale or blocked decision';
    END IF;
    INSERT INTO pgmms.review_log(case_id,action) VALUES(case_id,'resolve');
    RETURN jsonb_build_object('id',case_id,'keep',keep,'batch',seq,'created',true);
END $$;
SELECT pg_temp.review_case();
