BEGIN READ ONLY;
SET LOCAL search_path = pg_catalog, pg_temp;
WITH target AS (
    SELECT c.oid, c.relnamespace, c.relkind, c.relpersistence, c.relispartition
    FROM pg_class c JOIN pg_namespace n ON c.relnamespace = n.oid
    WHERE n.nspname = split_part(:'table','.',1)
      AND c.relname = split_part(:'table','.',2)
), checks AS (
    SELECT
        current_setting('server_version_num')::int BETWEEN 180007 AND 189999 AS version_ok,
        NOT pg_is_in_recovery() AND NOT current_setting('default_transaction_read_only')::boolean AS writable,
        NOT EXISTS (SELECT FROM pg_extension WHERE extname = 'pgactive') AS no_direct_pgactive,
        EXISTS (SELECT FROM pg_subscription_rel WHERE srrelid=(SELECT oid FROM target)) AS inbound_subscription,
        NOT EXISTS (SELECT FROM pg_namespace WHERE nspname='pgmms'
                    AND (pg_get_userbyid(nspowner) <> current_user OR
                         obj_description(oid,'pg_namespace') IS DISTINCT FROM 'PGMultiMasterSync/v1')) AS schema_available,
        -- A repeat init reuses the schema and both triggers. It need not
        -- retain database CREATE or table TRIGGER after the first install.
        coalesce((SELECT has_schema_privilege(oid,'USAGE') AND has_schema_privilege(oid,'CREATE')
                  FROM pg_namespace WHERE nspname='pgmms'),
                 has_database_privilege(current_database(),'CREATE')) AS schema_privileges,
        EXISTS (SELECT FROM target WHERE has_schema_privilege(relnamespace,'USAGE')) AS table_schema_usage,
        -- SHARE ROW EXCLUSIVE accepts any one of these table privileges.
        EXISTS (SELECT FROM target WHERE has_table_privilege(oid,'MAINTAIN,UPDATE,DELETE,TRUNCATE')) AS table_lock_privilege,
        EXISTS (SELECT FROM target t WHERE has_table_privilege(t.oid,'TRIGGER') OR (
            SELECT count(*)=2 FROM pg_trigger g JOIN pg_proc p ON p.oid=g.tgfoid
            JOIN pg_namespace n ON n.oid=p.pronamespace
            WHERE g.tgrelid=t.oid AND n.nspname='pgmms' AND p.proname='capture'
              AND g.tgname IN ('pgmms_capture','pgmms_block_truncate')
              AND NOT g.tgisinternal AND g.tgenabled='O'
        )) AS trigger_ready,
        EXISTS (SELECT FROM target t WHERE relkind='r' AND relpersistence='p' AND NOT relispartition
                AND NOT EXISTS (SELECT FROM pg_inherits WHERE inhrelid=t.oid OR inhparent=t.oid)) AS ordinary_table,
        EXISTS (SELECT FROM pg_index WHERE indrelid=(SELECT oid FROM target) AND indisprimary AND indisvalid) AS primary_key,
        NOT EXISTS (
            SELECT FROM pg_attribute a JOIN pg_type t ON t.oid=a.atttypid
            WHERE a.attrelid=(SELECT oid FROM target) AND a.attnum>0 AND NOT a.attisdropped
              AND (a.attgenerated<>'' OR t.typnamespace <> 'pg_catalog'::regnamespace
                   OR t.typname NOT IN ('bool','int2','int4','int8','numeric','text','varchar','bpchar','uuid','bytea','date','time','timestamp','timestamptz'))
        ) AS supported_columns
)
SELECT json_build_object(
    'ok',version_ok AND writable AND no_direct_pgactive AND schema_available AND schema_privileges
        AND (:'table'='' OR (ordinary_table AND primary_key AND supported_columns AND NOT inbound_subscription
            AND table_schema_usage AND table_lock_privilege AND trigger_ready)),
    'database',current_database(),'postgres',current_setting('server_version'),
    'version_ok',version_ok,'writable',writable,'no_direct_pgactive',no_direct_pgactive,
    'schema_available',schema_available,'schema_privileges',schema_privileges,
    'inbound_subscription',CASE WHEN :'table'<>'' THEN inbound_subscription END,
    'table_schema_usage',CASE WHEN :'table'<>'' THEN table_schema_usage END,
    'table_lock_privilege',CASE WHEN :'table'<>'' THEN table_lock_privilege END,
    'trigger_ready',CASE WHEN :'table'<>'' THEN trigger_ready END,
    'table',nullif(:'table',''),
    'ordinary_table',CASE WHEN :'table'<>'' THEN ordinary_table END,
    'primary_key',CASE WHEN :'table'<>'' THEN primary_key END,
    'supported_columns',CASE WHEN :'table'<>'' THEN supported_columns END
) FROM checks;
COMMIT;
