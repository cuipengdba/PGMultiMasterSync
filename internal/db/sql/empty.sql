SELECT json_build_object('empty',to_regnamespace('pgmms') IS NULL AND NOT EXISTS (
    SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema' AND c.relkind IN ('r','p','m','f','v','S')),
    'no_direct_pgactive',NOT EXISTS (SELECT FROM pg_extension WHERE extname='pgactive'),
    'version_ok',current_setting('server_version_num')::int BETWEEN 180007 AND 189999,
    'utf8',current_setting('server_encoding')='UTF8',
    'writable',NOT pg_is_in_recovery() AND NOT current_setting('default_transaction_read_only')::boolean,
    'database_create',has_database_privilege(current_database(),'CREATE'),
    'temporary',has_database_privilege(current_database(),'TEMP'),
    'restricted',coalesce((SELECT json_object_agg(nspname,json_build_object(
        'usage',has_schema_privilege(oid,'USAGE'),'create',has_schema_privilege(oid,'CREATE')))
        FROM pg_namespace
        WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'
          AND NOT (has_schema_privilege(oid,'USAGE') AND has_schema_privilege(oid,'CREATE'))),'{}'::json));
