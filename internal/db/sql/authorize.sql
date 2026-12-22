CREATE OR REPLACE FUNCTION pgmms.authorize(operation text, controller text) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE c pgmms.controller%ROWTYPE; self uuid; cluster uuid;
BEGIN
    -- The lock covers the entire export or receive transaction. A retirement
    -- or generation advance must wait for in-flight operations to finish.
    IF operation IN ('hello','archive_info','archive','missing') THEN
        SELECT * INTO STRICT c FROM pgmms.controller;
    ELSE
        SELECT * INTO STRICT c FROM pgmms.controller FOR SHARE;
    END IF;
    SELECT node_id,group_id INTO STRICT self,cluster FROM pgmms.node,pgmms.mesh;
    IF NOT EXISTS (SELECT FROM pgmms.members WHERE member_id=self AND state='active')
       OR c.retired_id=self THEN
        RAISE EXCEPTION 'inactive local member';
    END IF;
    IF (SELECT ddl_revision FROM pgmms.mesh)>0 AND current_setting('pgmms.client',true) IS DISTINCT FROM '7' THEN
        RAISE EXCEPTION 'schema migration requires a compatible client';
    END IF;
    IF c.owner_id IS NULL THEN
        IF controller<>'' THEN RAISE EXCEPTION 'unbound member'; END IF;
        RETURN;
    END IF;
    IF c.member_id<>self OR c.cluster_id<>cluster OR c.endpoint<>pgmms.endpoint()
       OR pg_is_in_recovery() OR operation IN ('invite','snapshot')
       OR (operation NOT IN ('resolve','migrate','archive_info','archive') AND
           controller IS DISTINCT FROM c.owner_id::text||'/'||c.generation::text)
       OR (c.retired_id IS NOT NULL AND NOT EXISTS (
           SELECT FROM pgmms.members WHERE member_id=c.retired_id AND state='retired')) THEN
        RAISE EXCEPTION 'managed identity or generation mismatch';
    END IF;
END $$;
REVOKE ALL ON FUNCTION pgmms.endpoint(),pgmms.authorize(text,text) FROM PUBLIC;
