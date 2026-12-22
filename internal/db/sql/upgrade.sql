-- The whole suffix succeeds or rolls back, including sealing legacy writes.
DO $upgrade$
DECLARE
    req jsonb:=pg_temp.input();
    item pgmms.migrations;
    applied pgmms.migrations;
BEGIN
    PERFORM pgmms.lock_schema();
    IF NOT EXISTS(SELECT FROM pgmms.mesh,pgmms.node WHERE node_id<>coordinator
          AND coordinator::text=req->>'node' AND group_id::text=req->>'group'
          AND node_id::text=req->>'peer' AND ddl_revision=(req->>'from')::int
          AND EXISTS(SELECT FROM pgmms.members WHERE member_id=coordinator AND state='active'))
       OR req->>'base' IS DISTINCT FROM pgmms.sync_digest() THEN
        RAISE EXCEPTION 'wrong migration destination or base';
    END IF;
    -- include check_history.sql
    PERFORM pgmms.seal();
    FOR item IN SELECT * FROM jsonb_populate_recordset(NULL::pgmms.migrations,req->'changes') LOOP
        IF item.before_layout IS DISTINCT FROM pgmms.manifest() THEN
            RAISE EXCEPTION 'incompatible schema branch';
        END IF;
        applied:=pgmms.advance(item.filename,item.steps,item.added);
        IF applied IS DISTINCT FROM item THEN RAISE EXCEPTION 'migration result mismatch'; END IF;
    END LOOP;
    IF pgmms.sync_digest() IS DISTINCT FROM req->>'target' THEN
        RAISE EXCEPTION 'migration target mismatch';
    END IF;
END $upgrade$;
SELECT jsonb_build_object('revision',ddl_revision) FROM pgmms.mesh;
