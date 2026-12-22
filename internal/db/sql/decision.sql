-- Resolution is deliberately limited to two single-event siblings. A case
-- identifies both immutable packets, never "whatever is on this node now".
CREATE TABLE IF NOT EXISTS pgmms.review_log (
    case_id text NOT NULL,
    action text NOT NULL CHECK (action IN ('export','resolve')),
    actor name NOT NULL DEFAULT session_user,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
REVOKE ALL ON pgmms.review_log FROM PUBLIC;

CREATE OR REPLACE FUNCTION pgmms.branch(p pgmms.packets) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT jsonb_build_object('origin',p.origin,'node',label,'batch',p.batch,
             'op',p.body->'events'->0->>'op','digest',p.digest)
    FROM pgmms.members WHERE member_id=p.origin AND state='active'
      AND p.digest=pgmms.digest(p.body)
      AND p.body->>'tx'=p.tx AND p.body->>'origin'=p.origin::text
      AND p.body->>'batch'=p.batch::text
      AND p.body->>'group'=(SELECT group_id::text FROM pgmms.mesh)
$$;

CREATE OR REPLACE FUNCTION pgmms.case_for(p pgmms.packets) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    e jsonb:=p.body->'events'->0;
    base jsonb:=e->'parents';
    t pgmms.tables%ROWTYPE;
    k jsonb;
    v pgmms.versions%ROWTYPE;
    other pgmms.packets%ROWTYPE;
    other_event jsonb;
    other_id uuid;
    a jsonb;
    b jsonb;
BEGIN
    IF p.state<>'conflict' OR p.reason IS NULL OR p.reason NOT IN ('concurrent row change','overlapping edit')
       OR jsonb_array_length(p.body->'events')<>1 OR p.body ? 'decision' THEN
        RETURN NULL;
    END IF;
    SELECT * INTO STRICT t FROM pgmms.tables WHERE table_id=(e->>'entity')::uuid;
    IF pgmms.layout_of(t.relid) IS DISTINCT FROM t.physical THEN RETURN NULL; END IF;
    e:=pgmms.translate_event(e);
    k:=pgmms.key_of(t.pk_columns,coalesce(nullif(e->'new','null'::jsonb),e->'old'));
    SELECT * INTO v FROM pgmms.versions WHERE entity_id=t.table_id AND row_key=k;
    IF NOT FOUND THEN RETURN NULL; END IF;

    -- Exactly one node must have advanced from the proposed common base.
    SELECT key::uuid INTO other_id FROM jsonb_each(v.clock)
      WHERE base->key IS DISTINCT FROM value LIMIT 1;
    IF other_id IS NULL OR other_id=p.origin OR
       v.clock IS DISTINCT FROM base||jsonb_build_object(other_id::text,v.clock->other_id::text) OR
       coalesce((base->>other_id::text)::bigint,0)>=(v.clock->>other_id::text)::bigint THEN
        RETURN NULL;
    END IF;
    SELECT * INTO other FROM pgmms.packets q
      WHERE q.origin=other_id AND q.state='applied' AND q.reason IS NULL
        AND jsonb_array_length(q.body->'events')=1
        AND q.body->'events'->0->'id'=v.clock->other_id::text;
    IF NOT FOUND THEN RETURN NULL; END IF;
    other_event:=pgmms.translate_event(other.body->'events'->0);
    IF other_event->'parents' IS DISTINCT FROM base
       OR other_event->'entity' IS DISTINCT FROM e->'entity'
       OR other_event->'old' IS DISTINCT FROM e->'old'
       OR other_event->'new' IS NOT DISTINCT FROM e->'new'
       OR v.deleted IS DISTINCT FROM (other_event->>'op'='DELETE')
       OR pgmms.key_of(t.pk_columns,coalesce(nullif(other_event->'new','null'::jsonb),other_event->'old')) IS DISTINCT FROM k
       OR EXISTS (
           SELECT FROM pgmms.packets q CROSS JOIN LATERAL jsonb_array_elements(q.body->'events') x
            WHERE q.state='conflict' AND (q.origin,q.batch)<>(p.origin,p.batch)
              AND x->'entity'=e->'entity'
              AND pgmms.key_of(t.pk_columns,coalesce(nullif(x->'new','null'::jsonb),x->'old'))=k
       ) THEN
        RETURN NULL;
    END IF;
    a:=pgmms.branch(p);
    b:=pgmms.branch(other);
    IF a IS NULL OR b IS NULL THEN RETURN NULL; END IF;
    RETURN jsonb_build_object('version',1,'group',(SELECT group_id FROM pgmms.mesh),
        'manifest',pgmms.digest(pgmms.checked_manifest(true)),'table',t.schema_name||'.'||t.table_name,
        'first',CASE WHEN p.origin<other.origin THEN a ELSE b END,
        'second',CASE WHEN p.origin<other.origin THEN b ELSE a END);
END $$;

CREATE OR REPLACE FUNCTION pgmms.apply_decision(sender uuid, packet jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    decision jsonb:=packet->'decision';
    spec jsonb:=decision->'case';
    keep text:=decision->>'keep';
    first_packet pgmms.packets%ROWTYPE;
    second_packet pgmms.packets%ROWTYPE;
    incoming pgmms.packets%ROWTYPE;
    accepted pgmms.packets%ROWTYPE;
    e jsonb;
    live jsonb;
    target text;
    predicate text;
    k jsonb;
    t pgmms.tables%ROWTYPE;
    current_clock jsonb;
    current_image jsonb;
    op text;
BEGIN
    IF sender IS DISTINCT FROM (SELECT coordinator FROM pgmms.mesh)
       OR spec->>'version' IS DISTINCT FROM '1' OR keep IS NULL
       OR (keep IS DISTINCT FROM spec->'first'->>'node' AND keep IS DISTINCT FROM spec->'second'->>'node') THEN
        RAISE SQLSTATE 'P1002' USING MESSAGE='invalid decision';
    END IF;
    SELECT * INTO first_packet FROM pgmms.packets WHERE origin=(spec->'first'->>'origin')::uuid AND batch=(spec->'first'->>'batch')::bigint;
    SELECT * INTO second_packet FROM pgmms.packets WHERE origin=(spec->'second'->>'origin')::uuid AND batch=(spec->'second'->>'batch')::bigint;
    IF first_packet.origin IS NULL OR second_packet.origin IS NULL
       OR first_packet.state='waiting' OR second_packet.state='waiting' THEN
        RAISE SQLSTATE 'P1001' USING MESSAGE='missing branch';
    END IF;
    IF first_packet.state='conflict' THEN
        incoming:=first_packet; accepted:=second_packet;
    ELSE
        incoming:=second_packet; accepted:=first_packet;
    END IF;
    IF accepted.state<>'applied' OR incoming.state<>'conflict'
       OR (pgmms.case_for(incoming)-'manifest') IS DISTINCT FROM (spec-'manifest')
       OR (spec->>'manifest' IS DISTINCT FROM pgmms.digest(pgmms.checked_manifest(true))
           AND NOT EXISTS(SELECT FROM pgmms.migrations WHERE pgmms.digest(before_layout)=spec->>'manifest')) THEN
        RAISE SQLSTATE 'P1002' USING MESSAGE='decision no longer matches branches';
    END IF;

    e:=pgmms.translate_event(incoming.body->'events'->0);
    live:=pgmms.translate_event(accepted.body->'events'->0);
    SELECT * INTO STRICT t FROM pgmms.tables WHERE table_id=(e->>'entity')::uuid;
    k:=pgmms.key_of(t.pk_columns,coalesce(nullif(e->'new','null'::jsonb),e->'old'));
    target:=format('%I.%I',t.schema_name,t.table_name);
    SELECT string_agg(format('a.%I = (jsonb_populate_record(NULL::%s,$1)).%I',col,target,col),' AND ')
      INTO predicate FROM unnest(t.pk_columns) col;
    EXECUTE format('SELECT to_jsonb(a) FROM %s a WHERE %s FOR UPDATE',target,predicate)
      INTO current_image USING k;
    IF current_image IS DISTINCT FROM nullif(live->'new','null'::jsonb) THEN
        RAISE SQLSTATE 'P1002' USING MESSAGE='decision row changed';
    END IF;
    SELECT clock INTO STRICT current_clock FROM pgmms.versions WHERE entity_id=t.table_id AND row_key=k FOR UPDATE;
    IF keep=(pgmms.branch(incoming)->>'node') THEN
        -- The selected branch may restore a deleted row, or delete a row
        -- that another writer updated. Reuse the normal conversion checks.
        op:=CASE WHEN e->'new'='null'::jsonb THEN 'DELETE'
                 WHEN current_image IS NULL THEN 'INSERT' ELSE 'UPDATE' END;
        PERFORM pgmms.apply_event(incoming.origin,e||jsonb_build_object(
            'op',op,'parents',current_clock,'old',current_image));
    ELSE
        UPDATE pgmms.versions SET clock=current_clock||jsonb_build_object(incoming.origin::text,e->'id')
          WHERE entity_id=t.table_id AND row_key=k;
    END IF;
    -- The choice applies to the whole row. An edit based on only one
    -- sibling cannot be merged into this result, even on a different field.
    UPDATE pgmms.versions SET barrier=clock,edits='{}' WHERE entity_id=t.table_id AND row_key=k;
    -- Both siblings are accounted for. Keep the original bodies and digests.
    UPDATE pgmms.packets q SET state='applied',
        reason=CASE WHEN q.origin=(SELECT member_id FROM pgmms.members WHERE label=keep)
                    THEN 'resolved-selected' ELSE 'resolved-superseded' END
      WHERE (q.origin,q.batch) IN ((first_packet.origin,first_packet.batch),(second_packet.origin,second_packet.batch));
END $$;
REVOKE ALL ON FUNCTION pgmms.branch(pgmms.packets),pgmms.case_for(pgmms.packets),pgmms.apply_decision(uuid,jsonb) FROM PUBLIC;
