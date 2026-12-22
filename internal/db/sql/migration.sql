-- Freeze the scope while replacing the capture, sealing and replay handlers.
DO $upgrade$
DECLARE t record;
BEGIN
    FOR t IN SELECT * FROM pgmms.tables ORDER BY relid LOOP
        EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE',t.schema_name,t.table_name);
    END LOOP;
END $upgrade$;
ALTER TABLE pgmms.mesh ADD COLUMN ddl_revision int NOT NULL DEFAULT 0 CHECK(ddl_revision>=0),
    ADD COLUMN ddl_tip text NOT NULL DEFAULT '';
CREATE TABLE pgmms.migrations (
    revision int PRIMARY KEY CHECK(revision>0),
    filename text NOT NULL UNIQUE,
    steps jsonb NOT NULL,
    added uuid[] NOT NULL,
    before_layout jsonb NOT NULL,
    after_layout jsonb NOT NULL,
    tip text NOT NULL
);

-- The counter and tip survive a deleted tail. Equal final column names do
-- not imply equal histories (for example, a rename followed by its inverse).
CREATE FUNCTION pgmms.ledger_ok() RETURNS boolean
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE r pgmms.migrations; expected int:=0; previous text:=''; layout jsonb;
BEGIN
    FOR r IN SELECT * FROM pgmms.migrations ORDER BY revision LOOP
        expected:=expected+1;
        IF r.revision<>expected OR (expected>1 AND layout IS DISTINCT FROM r.before_layout)
           OR r.tip<>pgmms.digest(jsonb_build_array(previous,to_jsonb(r)-'tip')) THEN
            RETURN false;
        END IF;
        layout:=r.after_layout;
        previous:=r.tip;
    END LOOP;
    RETURN EXISTS(SELECT FROM pgmms.mesh WHERE ddl_revision=expected AND ddl_tip=previous)
        AND (expected=0 OR layout IS NOT DISTINCT FROM (
            SELECT jsonb_agg(jsonb_build_object('schema',schema_name,'table',table_name,'id',table_id,
                'pk',pk_columns,'columns',wire) ORDER BY schema_name,table_name) FROM pgmms.tables));
END $$;

CREATE FUNCTION pgmms.sync_digest() RETURNS text
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NOT pgmms.ledger_ok() THEN RAISE EXCEPTION 'migration history mismatch'; END IF;
    RETURN pgmms.digest(jsonb_build_array(pgmms.manifest(),(SELECT ddl_tip FROM pgmms.mesh)));
END $$;

-- Project immutable historical events through stable column IDs. A new
-- nullable column is absent from both images, so it contributes no edit.
CREATE FUNCTION pgmms.translate_event(e jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    source_rev int:=coalesce((e->>'revision')::int,0);
    current_rev int:=(SELECT ddl_revision FROM pgmms.mesh);
    old_wire jsonb; new_wire jsonb; image jsonb; side text; projected jsonb;
BEGIN
    IF source_rev=current_rev THEN RETURN e; END IF;
    IF source_rev<0 OR source_rev>current_rev THEN
        RAISE SQLSTATE 'P1002' USING MESSAGE='unknown schema revision';
    END IF;
    SELECT m->'columns' INTO STRICT old_wire FROM pgmms.migrations r,
        LATERAL jsonb_array_elements(r.before_layout) m
        WHERE r.revision=source_rev+1 AND m->>'id'=e->>'entity';
    SELECT wire INTO STRICT new_wire FROM pgmms.tables WHERE table_id=(e->>'entity')::uuid;
    FOREACH side IN ARRAY ARRAY['old','new'] LOOP
        image:=nullif(e->side,'null'::jsonb);
        IF image IS NULL THEN CONTINUE; END IF;
        IF (SELECT count(*) FROM jsonb_object_keys(image))<>jsonb_array_length(old_wire)
            OR EXISTS(SELECT FROM jsonb_array_elements(old_wire) c WHERE NOT (image ? (c->>'name'))) THEN
            RAISE SQLSTATE 'P1002' USING MESSAGE='unknown source columns';
        END IF;
        SELECT jsonb_object_agg(dst->>'name',image->(src->>'name')) INTO projected
            FROM jsonb_array_elements(new_wire) dst
            LEFT JOIN jsonb_array_elements(old_wire) src ON src->>'id'=dst->>'id';
        e:=jsonb_set(e,ARRAY[side],projected);
    END LOOP;
    RETURN e||jsonb_build_object('revision',current_rev);
END $$;

-- Only this fixed grammar can issue DDL. Recheck every field on the
-- receiving database, quote identifiers, and never use a remote expression.
CREATE FUNCTION pgmms.alter_column(step jsonb, new_id uuid) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    t pgmms.tables;
    target text;
    col text:=step->>'column';
    op text:=step->>'op';
    dest text:=step->>'target';
    typ text:=step->>'type';
    old_type text;
    actual jsonb;
    updated jsonb;
BEGIN
    SELECT * INTO STRICT t FROM pgmms.tables WHERE schema_name||'.'||table_name=step->>'table';
    target:=format('%I.%I',t.schema_name,t.table_name);
    IF col IS NULL OR col COLLATE "C" !~ '^[a-z_][a-z0-9_]{0,62}$' OR col=ANY(t.pk_columns) THEN
        RAISE EXCEPTION 'invalid or key column';
    END IF;
    SELECT c->>'type' INTO old_type FROM jsonb_array_elements(t.wire) c WHERE c->>'name'=col;
    IF op='rename' AND old_type IS NOT NULL AND dest COLLATE "C" ~ '^[a-z_][a-z0-9_]{0,62}$' THEN
        EXECUTE format('ALTER TABLE %s RENAME COLUMN %I TO %I',target,col,dest);
    ELSIF op='add' AND new_id IS NOT NULL AND old_type IS NULL AND
        typ COLLATE "C" ~ '^(smallint|integer|bigint|text|boolean|uuid|date|varchar\([1-9][0-9]{0,6}\))$' THEN
        IF EXISTS (SELECT FROM pgmms.tables x,LATERAL jsonb_array_elements(x.wire) c
                   WHERE c->>'id'=new_id::text) THEN RAISE EXCEPTION 'reused column identity'; END IF;
        EXECUTE format('ALTER TABLE %s ADD COLUMN %I %s',target,col,typ);
    ELSIF op='alter' AND (
           (old_type='smallint' AND typ IN ('integer','bigint'))
        OR (old_type='integer' AND typ='bigint')
        OR (old_type COLLATE "C" ~ '^character varying\([0-9]+\)$' AND
            (typ='text' OR (typ COLLATE "C" ~ '^varchar\([1-9][0-9]{0,6}\)$'
                AND substring(typ FROM '[0-9]+')::int>substring(old_type FROM '[0-9]+')::int)))) THEN
        EXECUTE format('ALTER TABLE %s ALTER COLUMN %I TYPE %s',target,col,typ);
    ELSE
        RAISE EXCEPTION 'unsupported column migration';
    END IF;
    -- Existing attnums are unchanged. New attnums receive the coordinator's
    -- UUID, even when the old name was just reused by a different column.
    actual:=pgmms.layout_of(t.relid);
    SELECT jsonb_agg((a-'attnum')||jsonb_build_object('id',
        coalesce(t.wire->(i::int-1)->>'id',new_id::text)) ORDER BY i) INTO updated
        FROM jsonb_array_elements(actual) WITH ORDINALITY x(a,i);
    IF jsonb_array_length(actual)<>jsonb_array_length(t.physical)+(op='add')::int
        OR EXISTS(SELECT FROM jsonb_array_elements(t.physical) WITH ORDINALITY x(c,i)
                  WHERE c->'attnum' IS DISTINCT FROM actual->(i::int-1)->'attnum') THEN
        RAISE EXCEPTION 'unexpected physical mapping';
    END IF;
    UPDATE pgmms.tables SET physical=actual,wire=updated WHERE relid=t.relid;
END $$;

CREATE FUNCTION pgmms.advance(plan text, operations jsonb, additions uuid[]) RETURNS pgmms.migrations
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    m pgmms.migrations; previous text; step jsonb; used int:=0;
BEGIN
    IF plan IS NULL OR plan COLLATE "C" !~ '^[A-Za-z0-9][A-Za-z0-9_-]{0,62}\.sql$'
        OR jsonb_array_length(operations) NOT BETWEEN 1 AND 32 THEN
        RAISE EXCEPTION 'invalid migration plan';
    END IF;
    SELECT ddl_revision+1,ddl_tip INTO STRICT m.revision,previous FROM pgmms.mesh FOR UPDATE;
    m.filename:=plan;
    m.steps:=operations;
    m.added:=additions;
    m.before_layout:=pgmms.manifest();
    FOR step IN SELECT value FROM jsonb_array_elements(operations) LOOP
        IF step->>'op'='add' THEN used:=used+1; END IF;
        PERFORM pgmms.alter_column(step,CASE WHEN step->>'op'='add' THEN additions[used] END);
    END LOOP;
    IF used<>cardinality(additions) THEN RAISE EXCEPTION 'invalid column identity count'; END IF;
    m.after_layout:=pgmms.manifest();
    m.tip:=pgmms.digest(jsonb_build_array(previous,to_jsonb(m)-'tip'));
    INSERT INTO pgmms.migrations SELECT m.*;
    UPDATE pgmms.mesh SET ddl_revision=m.revision,ddl_tip=m.tip;
    RETURN m;
END $$;

CREATE FUNCTION pgmms.lock_schema() RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE t record;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('PGMultiMasterSync/init',0));
    PERFORM pg_advisory_xact_lock(hashtextextended('pgmms receive',0));
    FOR t IN SELECT * FROM pgmms.tables ORDER BY relid LOOP
        EXECUTE format('LOCK TABLE %I.%I IN ACCESS EXCLUSIVE MODE',t.schema_name,t.table_name);
    END LOOP;
    PERFORM 1 FROM pgmms.mesh FOR UPDATE;
    PERFORM pgmms.sync_digest();
END $$;
REVOKE ALL ON pgmms.migrations FROM PUBLIC;
REVOKE ALL ON FUNCTION pgmms.ledger_ok(),pgmms.sync_digest(),pgmms.translate_event(jsonb),
    pgmms.alter_column(jsonb,uuid),pgmms.advance(text,jsonb,uuid[]),pgmms.lock_schema() FROM PUBLIC;
