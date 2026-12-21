SELECT json_build_object('empty',to_regnamespace('pgmms') IS NULL AND NOT EXISTS (
    SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema' AND c.relkind IN ('r','p','m','f','v','S'))
    AND NOT EXISTS (SELECT FROM pg_extension WHERE extname='pgactive')
    AND current_setting('server_version_num')::int BETWEEN 180007 AND 189999
    AND current_setting('server_encoding')='UTF8');
