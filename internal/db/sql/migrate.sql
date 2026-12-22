CREATE FUNCTION pg_temp.migrate() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    req jsonb:=pg_temp.input();
    plan text:=req->>'name';
    operations jsonb:=req->'steps';
    m pgmms.migrations;
    fresh boolean;
BEGIN
    PERFORM pgmms.lock_schema();
    IF NOT EXISTS(SELECT FROM pgmms.node,pgmms.mesh WHERE node_id=coordinator) THEN
        RAISE EXCEPTION 'migrate on the coordinator';
    END IF;
    -- include check_history.sql
    SELECT * INTO m FROM pgmms.migrations WHERE filename=plan;
    fresh:=NOT FOUND;
    IF fresh THEN
        -- All earlier writers have committed or rolled back. No new writer
        -- can enter until both the DDL and its ledger entry are durable.
        PERFORM pgmms.seal();
        m:=pgmms.advance(plan,operations,ARRAY(SELECT gen_random_uuid()
            FROM jsonb_array_elements(operations) c WHERE c->>'op'='add'));
    ELSIF m.steps IS DISTINCT FROM operations THEN
        RAISE EXCEPTION 'migration name reused';
    END IF;
    PERFORM pgmms.sync_digest();
    RETURN jsonb_build_object('name',m.filename,'revision',m.revision,'applied',fresh,
        'mode',CASE m.steps->0->>'op' WHEN 'stage' THEN 'staged' WHEN 'withdraw' THEN 'withdrawn' ELSE 'ddl' END,
        'unrepresentable',pgmms.shadow_issues(),
        'operations',jsonb_array_length(m.steps),'tip',m.tip);
END $$;
SELECT pg_temp.migrate();
