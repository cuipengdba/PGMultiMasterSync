-- Staging never changes an application column. Keep the first observed
-- value even when the current row changes or a proposal is withdrawn.
CREATE TABLE pgmms.shadow_values (
    plan text NOT NULL REFERENCES pgmms.migrations(filename),
    row_key jsonb NOT NULL,
    original jsonb NOT NULL,
    latest jsonb,
    candidate jsonb,
    issue text,
    PRIMARY KEY(plan,row_key)
);
CREATE INDEX invalid_shadow ON pgmms.shadow_values(plan) WHERE issue IS NOT NULL;
ALTER TABLE pgmms.schema_holds ADD COLUMN rules jsonb NOT NULL DEFAULT '{}';

-- Resolve the historical name to a stable UUID first. A new proposal for
-- the same field supersedes the old one. Withdrawal cannot revive it.
CREATE VIEW pgmms.proposals AS
WITH latest AS (
    SELECT DISTINCT ON (t->>'id',c->>'id')
        m.filename AS plan,(t->>'id')::uuid AS entity,c->>'id' AS field,
        s->>'kind' AS kind,(s->>'width')::int AS width
    FROM pgmms.migrations m
    CROSS JOIN LATERAL jsonb_array_elements(m.steps) s
    CROSS JOIN LATERAL jsonb_array_elements(m.before_layout) t
    CROSS JOIN LATERAL jsonb_array_elements(t->'columns') c
    WHERE s->>'op'='stage' AND (t->>'schema')||'.'||(t->>'table')=s->>'table'
        AND c->>'name'=s->>'column'
    ORDER BY t->>'id',c->>'id',m.revision DESC
)
SELECT p.*,col->>'name' AS column_name FROM latest p
JOIN pgmms.tables x ON x.table_id=p.entity
CROSS JOIN LATERAL jsonb_array_elements(x.wire) col
WHERE col->>'id'=p.field AND NOT EXISTS(
    SELECT FROM pgmms.migrations w WHERE w.filename='withdraw/'||p.plan);

CREATE FUNCTION pgmms.check_stage(s jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    t pgmms.tables; c jsonb; typ text; rule_kind text:=s->>'kind';
BEGIN
    SELECT * INTO STRICT t FROM pgmms.tables WHERE schema_name||'.'||table_name=s->>'table';
    SELECT v INTO STRICT c FROM jsonb_array_elements(t.wire) v WHERE v->>'name'=s->>'column';
    typ:=c->>'type';
    IF (c->>'name')=ANY(t.pk_columns) OR rule_kind IS NULL OR rule_kind NOT IN ('narrow','required','retire')
       OR (rule_kind='required' AND (c->>'required')::boolean)
       OR EXISTS (SELECT FROM pgmms.proposals p WHERE p.field=c->>'id'
                 AND (p.kind<>rule_kind OR rule_kind<>'narrow')) THEN
        RAISE EXCEPTION 'unsupported or overlapping stage';
    END IF;
    IF rule_kind='narrow' THEN
        IF coalesce(s->>'width','') COLLATE "C" !~ '^[1-9][0-9]{0,6}$'
           OR (typ NOT IN ('text','character varying') AND
               (typ COLLATE "C" !~ '^character varying\([0-9]+\)$'
                OR substring(typ FROM '[0-9]+')::int<=(s->>'width')::int)) THEN
            RAISE EXCEPTION 'expected a smaller varchar limit';
        END IF;
    ELSIF s ? 'width' THEN RAISE EXCEPTION 'unexpected width';
    END IF;
END $$;

-- SQL NULL means a deleted row. JSON null means a live nullable field.
-- Never cast an overlong string to varchar(n), even with an explicit cast.
CREATE FUNCTION pgmms.value_issue(kind text, width int, v jsonb) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT CASE WHEN kind='required' AND v='null'::jsonb THEN 'required'
                WHEN kind='narrow' AND v<>'null'::jsonb
                     AND (jsonb_typeof(v)<>'string' OR char_length(v#>>'{}')>width) THEN 'too_long' END
$$;

CREATE FUNCTION pgmms.update_shadow(entity_id uuid, k jsonb, image jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE p record; v jsonb; problem text;
BEGIN
    FOR p IN SELECT * FROM pgmms.proposals WHERE entity=entity_id LOOP
        IF image IS NULL THEN
            UPDATE pgmms.shadow_values SET latest=NULL,candidate=NULL,issue=NULL
                WHERE plan=p.plan AND row_key=k;
            CONTINUE;
        END IF;
        v:=image->p.column_name;
        problem:=pgmms.value_issue(p.kind,p.width,v);
        INSERT INTO pgmms.shadow_values(plan,row_key,original,latest,candidate,issue)
          VALUES(p.plan,k,v,v,CASE WHEN p.kind<>'retire' AND problem IS NULL THEN v END,problem)
        ON CONFLICT(plan,row_key) DO UPDATE SET latest=excluded.latest,
            candidate=excluded.candidate,issue=excluded.issue;
    END LOOP;
END $$;

CREATE FUNCTION pgmms.populate_shadow(selected text) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE p record;
BEGIN
    FOR p IN SELECT r.*,t.schema_name,t.table_name,t.pk_columns
             FROM pgmms.proposals r JOIN pgmms.tables t ON t.table_id=r.entity
             WHERE selected IS NULL OR r.plan=selected LOOP
        EXECUTE format('INSERT INTO pgmms.shadow_values(plan,row_key,original,latest,candidate,issue)
             SELECT $1,k,v,v,CASE WHEN $2<>''retire'' AND problem IS NULL THEN v END,problem
             FROM (SELECT pgmms.key_of($3,to_jsonb(x)) k,to_jsonb(x)->$4 v,
                    pgmms.value_issue($2,$5,to_jsonb(x)->$4) problem FROM %I.%I x) s',
            p.schema_name,p.table_name)
          USING p.plan,p.kind,p.pk_columns,p.column_name,p.width;
    END LOOP;
END $$;

-- Check only incoming edits, never a missing field on an unrelated update.
-- Store rule names and reasons in the hold, not another copy of the row.
CREATE FUNCTION pgmms.rule_blocks(body jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE e jsonb; p record; v jsonb; problem text; failures jsonb:='{}';
BEGIN
    IF NOT EXISTS(SELECT FROM pgmms.proposals) THEN RETURN failures; END IF;
    FOR e IN SELECT pgmms.translate_event(value) FROM jsonb_array_elements(body->'events') LOOP
        IF e->>'op'='DELETE' THEN CONTINUE; END IF;
        FOR p IN SELECT * FROM pgmms.proposals WHERE entity=(e->>'entity')::uuid LOOP
            v:=e->'new'->p.column_name;
            IF v IS NOT DISTINCT FROM e->'old'->p.column_name THEN CONTINUE; END IF;
            problem:=CASE WHEN p.kind='retire' AND v<>'null'::jsonb THEN 'retiring'
                     ELSE pgmms.value_issue(p.kind,p.width,v) END;
            IF problem IS NOT NULL THEN
                failures:=failures||jsonb_build_object(p.plan,problem);
            END IF;
        END LOOP;
    END LOOP;
    RETURN failures;
END $$;

CREATE FUNCTION pgmms.shadow_issues() RETURNS bigint
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT count(*) FROM pgmms.shadow_values v JOIN pgmms.proposals p USING(plan)
        WHERE v.issue IS NOT NULL
$$;
REVOKE ALL ON pgmms.shadow_values,pgmms.proposals FROM PUBLIC;
REVOKE ALL ON FUNCTION pgmms.check_stage(jsonb),pgmms.value_issue(text,int,jsonb),
    pgmms.update_shadow(uuid,jsonb,jsonb),pgmms.populate_shadow(text),
    pgmms.rule_blocks(jsonb),pgmms.shadow_issues() FROM PUBLIC;
