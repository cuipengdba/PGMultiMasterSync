-- Local fence only. Never replicate this row or copy it into a join snapshot.
CREATE TABLE pgmms.controller (
    singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
    owner_id uuid, member_id uuid, cluster_id uuid, endpoint text, generation int,
    retired_id uuid, retirement uuid,
    CHECK (num_nonnulls(owner_id,member_id,cluster_id,endpoint,generation) IN (0,5)),
    CHECK (generation > 0 AND length(endpoint)=64),
    CHECK ((retired_id IS NULL)=(retirement IS NULL))
);
INSERT INTO pgmms.controller DEFAULT VALUES;
REVOKE ALL ON pgmms.controller FROM PUBLIC;

-- Detect a changed physical instance, a database clone, or remapping to
-- another endpoint even when all logical UUIDs were copied intact.
CREATE FUNCTION pgmms.endpoint() RETURNS text
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT encode(sha256(convert_to(jsonb_build_array(system_identifier,
        (SELECT oid FROM pg_database WHERE datname=current_database()),
        current_database(),coalesce(inet_server_addr()::text,
            current_setting('unix_socket_directories')),current_setting('port'))::text,'UTF8')),'hex')
    FROM pg_control_system()
$$;

CREATE FUNCTION pgmms.authorize(operation text, controller text) RETURNS void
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
    IF c.owner_id IS NULL THEN
        IF controller<>'' THEN RAISE EXCEPTION 'unbound member'; END IF;
        RETURN;
    END IF;
    IF c.member_id<>self OR c.cluster_id<>cluster OR c.endpoint<>pgmms.endpoint()
       OR pg_is_in_recovery() OR operation IN ('invite','snapshot')
       OR (operation NOT IN ('resolve','archive_info','archive') AND
           controller IS DISTINCT FROM c.owner_id::text||'/'||c.generation::text)
       OR (c.retired_id IS NOT NULL AND NOT EXISTS (
           SELECT FROM pgmms.members WHERE member_id=c.retired_id AND state='retired')) THEN
        RAISE EXCEPTION 'managed identity or generation mismatch';
    END IF;
END $$;
REVOKE ALL ON FUNCTION pgmms.endpoint(),pgmms.authorize(text,text) FROM PUBLIC;
