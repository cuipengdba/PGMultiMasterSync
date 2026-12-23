CREATE FUNCTION pg_temp.snapshot() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    request jsonb:=pg_temp.input();
    peer uuid:=gen_random_uuid();
    t record;
    data jsonb:='{}';
    images jsonb;
BEGIN
    -- A new schema may have been registered after the target preflight.
    -- Require the same scope in this repeatable-read snapshot.
    IF request->'schemas' IS DISTINCT FROM (
        SELECT jsonb_agg(DISTINCT schema_name ORDER BY schema_name) FROM pgmms.tables
    ) THEN
        RAISE EXCEPTION 'registered schemas changed during join';
    END IF;
    UPDATE pgmms.invites SET redeemed_by=peer
      WHERE digest=sha256(convert_to(request->>'token','UTF8')) AND redeemed_by IS NULL AND expires_at>clock_timestamp();
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid or expired invitation'; END IF;
    -- The history may have changed since invitation. Roll back redemption
    -- here, before sealing, adding a member or sending an unusable snapshot.
    -- include check_history.sql
    IF EXISTS (SELECT FROM pgmms.packets p WHERE p.digest IS DISTINCT FROM pgmms.digest(p.body)
        OR p.body->>'group' IS DISTINCT FROM (SELECT group_id::text FROM pgmms.mesh)
        OR p.body->>'origin' IS DISTINCT FROM p.origin::text OR p.body->>'batch' IS DISTINCT FROM p.batch::text
        OR p.body->>'tx' IS DISTINCT FROM p.tx) THEN
        RAISE EXCEPTION 'invalid snapshot history';
    END IF;
    PERFORM pgmms.sync_digest();
    IF EXISTS (SELECT FROM pgmms.packets WHERE state='waiting' AND reason IN ('schema','conversion')) THEN
        RAISE EXCEPTION 'resume local schema holds before bootstrap';
    END IF;
    PERFORM pgmms.seal();
    INSERT INTO pgmms.members(member_id,label) VALUES(peer,request->>'label');
    FOR t IN SELECT * FROM pgmms.tables ORDER BY relid LOOP
        EXECUTE format('SELECT coalesce(jsonb_agg(to_jsonb(a)),''[]''::jsonb) FROM %I.%I a',t.schema_name,t.table_name)
          INTO images;
        data:=data||jsonb_build_object(t.table_id::text,images);
    END LOOP;
    RETURN jsonb_build_object(
        'member',peer,'coordinator',(SELECT coordinator FROM pgmms.mesh),'group',(SELECT group_id FROM pgmms.mesh),'manifest',pgmms.manifest(),'data',data,
        'members',(SELECT jsonb_agg(m) FROM pgmms.members m),
        'migrations',coalesce((SELECT jsonb_agg(m ORDER BY revision) FROM pgmms.migrations m),'[]'),
        'revision',(SELECT ddl_revision FROM pgmms.mesh),'tip',(SELECT ddl_tip FROM pgmms.mesh),
        'versions',coalesce((SELECT jsonb_agg(v) FROM pgmms.versions v),'[]'),
        'packets',coalesce((SELECT jsonb_agg(p) FROM pgmms.packets p),'[]'));
END $$;
SELECT pg_temp.snapshot();
