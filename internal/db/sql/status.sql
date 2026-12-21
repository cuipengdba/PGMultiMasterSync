BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = pg_catalog, pg_temp;
SELECT EXISTS (SELECT FROM pg_namespace WHERE nspname='pgmms'
    AND obj_description(oid,'pg_namespace')='PGMultiMasterSync/v1'
    AND pg_get_userbyid(nspowner)=current_user) AS installed \gset
\if :installed
WITH tracked AS (
    SELECT t.schema_name || '.' || t.table_name AS name,
      coalesce(c.relname=t.table_name AND n.nspname=t.schema_name AND
        t.pk_columns=(SELECT array_agg(a.attname::text ORDER BY k.ord)
            FROM pg_index i
            CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(num,ord)
            JOIN pg_attribute a ON a.attrelid=i.indrelid AND a.attnum=k.num
            WHERE i.indrelid=t.relid AND i.indisprimary AND i.indisvalid AND k.ord<=i.indnkeyatts) AND
        2=(SELECT count(*) FROM pg_trigger g
            WHERE g.tgrelid=t.relid AND g.tgfoid='pgmms.capture()'::regprocedure
              AND NOT g.tgisinternal AND g.tgenabled='O' AND g.tgnargs=0
              AND g.tgqual IS NULL AND g.tgattr=''::int2vector
              AND ((g.tgname='pgmms_capture' AND g.tgtype=29)
                OR (g.tgname='pgmms_block_truncate' AND g.tgtype=34))),false) AS healthy
    FROM pgmms.tables t LEFT JOIN pg_class c ON c.oid=t.relid
    LEFT JOIN pg_namespace n ON n.oid=c.relnamespace
)
SELECT json_build_object(
    'ok',coalesce((SELECT bool_and(healthy) FROM tracked),false),
    'mode','local_capture','node',node_name,'node_id',node_id,'database',current_database(),
    'schema_version',schema_version,
    'tables',(SELECT json_agg(tracked ORDER BY name) FROM tracked),
    'events',(SELECT count(*) FROM pgmms.outbox)
) FROM pgmms.node WHERE singleton;
\else
SELECT json_build_object('ok',false,'database',current_database(),
    'message','No installation for this role. Check the database and owner, or run pgmms init.');
\endif
COMMIT;
