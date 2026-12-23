-- Read only the registered schema names. No rows or invitation material.
SELECT json_build_object(
    'eligible',coordinator=node_id AND owner_id IS NULL AND retired_id IS DISTINCT FROM node_id
        AND EXISTS (SELECT FROM pgmms.members WHERE member_id=node_id AND state='active')
        AND NOT pg_is_in_recovery() AND NOT current_setting('default_transaction_read_only')::boolean
        AND has_database_privilege(current_database(),'TEMP')
        AND current_setting('server_version_num')::int BETWEEN 180007 AND 189999
        AND current_setting('server_encoding')='UTF8'
        AND NOT EXISTS (SELECT FROM pg_extension WHERE extname='pgactive')
        AND NOT EXISTS (SELECT FROM pgmms.tables t JOIN pg_subscription_rel s ON s.srrelid=t.relid),
    'schemas',coalesce((SELECT json_agg(DISTINCT schema_name ORDER BY schema_name) FROM pgmms.tables),'[]'::json))
FROM pgmms.node,pgmms.mesh,pgmms.controller;
