BEGIN READ ONLY;
SET LOCAL search_path = pg_catalog, pg_temp;
WITH target AS (
    SELECT c.oid, c.relkind, c.relpersistence, c.relispartition
    FROM pg_class c JOIN pg_namespace n ON c.relnamespace = n.oid
    WHERE n.nspname = split_part(:'table','.',1)
      AND c.relname = split_part(:'table','.',2)
), checks AS (
    SELECT
        current_setting('server_version_num')::int BETWEEN 180007 AND 189999 AS version_ok,
        NOT pg_is_in_recovery() AND NOT current_setting('default_transaction_read_only')::boolean AS writable,
        NOT EXISTS (SELECT FROM pg_extension WHERE extname = 'pgactive') AS no_direct_pgactive,
        NOT EXISTS (SELECT FROM pg_namespace WHERE nspname='pgmms'
                    AND (pg_get_userbyid(nspowner) <> current_user OR
                         obj_description(oid,'pg_namespace') IS DISTINCT FROM 'PGMultiMasterSync/v1')) AS schema_available,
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
    'ok',version_ok AND writable AND no_direct_pgactive AND schema_available
        AND (:'table'='' OR (ordinary_table AND primary_key AND supported_columns)),
    'database',current_database(),'postgres',current_setting('server_version'),
    'version_ok',version_ok,'writable',writable,'no_direct_pgactive',no_direct_pgactive,
    'schema_available',schema_available,
    'table',nullif(:'table',''),
    'ordinary_table',CASE WHEN :'table'<>'' THEN ordinary_table END,
    'primary_key',CASE WHEN :'table'<>'' THEN primary_key END,
    'supported_columns',CASE WHEN :'table'<>'' THEN supported_columns END
) FROM checks;
COMMIT;
