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
