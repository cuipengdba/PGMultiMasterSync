-- Only the coordinator can supply a migration suffix to an active member.
CREATE FUNCTION pg_temp.changes() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE req jsonb:=pg_temp.input(); start_at int:=(req->>'from')::int;
BEGIN
    PERFORM 1 FROM pgmms.mesh FOR SHARE;
    IF NOT EXISTS(SELECT FROM pgmms.mesh,pgmms.node
        WHERE node_id=coordinator AND coordinator::text=req->>'node'
          AND group_id::text=req->>'group' AND start_at>=0 AND start_at<ddl_revision
          AND EXISTS(SELECT FROM pgmms.members WHERE member_id::text=req->>'peer'
                     AND member_id<>coordinator AND state='active'))
       OR req->>'target' IS DISTINCT FROM pgmms.sync_digest() THEN
        RAISE EXCEPTION 'wrong migration source or target';
    END IF;
    RETURN req||jsonb_build_object('changes',(SELECT jsonb_agg(m ORDER BY revision)
        FROM pgmms.migrations m WHERE revision>start_at));
END $$;
SELECT pg_temp.changes();
