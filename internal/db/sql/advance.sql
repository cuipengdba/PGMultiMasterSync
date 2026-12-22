CREATE OR REPLACE FUNCTION pgmms.advance(plan text, operations jsonb, additions uuid[]) RETURNS pgmms.migrations
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    m pgmms.migrations; previous text; step jsonb; used int:=0;
BEGIN
    IF plan IS NULL OR plan COLLATE "C" !~ '^(withdraw/)?[A-Za-z0-9][A-Za-z0-9_-]{0,62}\.sql$'
        OR (left(plan,9)='withdraw/') IS DISTINCT FROM (operations->0->>'op'='withdraw')
        OR jsonb_array_length(operations) NOT BETWEEN 1 AND 32 THEN
        RAISE EXCEPTION 'invalid migration plan';
    END IF;
    SELECT ddl_revision+1,ddl_tip INTO STRICT m.revision,previous FROM pgmms.mesh FOR UPDATE;
    m.filename:=plan;
    m.steps:=operations;
    m.added:=additions;
    m.before_layout:=pgmms.manifest();
    FOR step IN SELECT value FROM jsonb_array_elements(operations) LOOP
        IF step->>'op' IN ('stage','withdraw') THEN
            IF jsonb_array_length(operations)<>1 THEN RAISE EXCEPTION 'one proposal per plan'; END IF;
            IF step->>'op'='stage' THEN
                PERFORM pgmms.check_stage(step);
            ELSIF plan IS DISTINCT FROM 'withdraw/'||(step->>'plan')
                 OR NOT EXISTS(SELECT FROM pgmms.proposals p WHERE p.plan=step->>'plan') THEN
                RAISE EXCEPTION 'not an active proposal';
            END IF;
        ELSE
            IF step->>'op'='add' THEN used:=used+1; END IF;
            PERFORM pgmms.alter_column(step,CASE WHEN step->>'op'='add' THEN additions[used] END);
        END IF;
    END LOOP;
    IF used<>cardinality(additions) THEN RAISE EXCEPTION 'invalid column identity count'; END IF;
    m.after_layout:=pgmms.manifest();
    m.tip:=pgmms.digest(jsonb_build_array(previous,to_jsonb(m)-'tip'));
    INSERT INTO pgmms.migrations SELECT m.*;
    UPDATE pgmms.mesh SET ddl_revision=m.revision,ddl_tip=m.tip;
    IF operations->0->>'op'='stage' THEN PERFORM pgmms.populate_shadow(plan); END IF;
    RETURN m;
END $$;

REVOKE ALL ON FUNCTION pgmms.advance(text,jsonb,uuid[]) FROM PUBLIC;
