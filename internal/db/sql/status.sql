BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = pg_catalog, pg_temp;
SELECT EXISTS (SELECT FROM pg_namespace WHERE nspname='pgmms'
    AND obj_description(oid,'pg_namespace')='PGMultiMasterSync/v1'
    AND pg_get_userbyid(nspowner)=current_user) AS installed,
    NOT EXISTS (SELECT FROM pg_extension WHERE extname='pgactive') AS no_direct_pgactive \gset
\if :installed
SELECT to_regclass('pgmms.receipts') IS NOT NULL AS has_receipts,
       EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('pgmms.receipts')
              AND attname='event_ids' AND NOT attisdropped) AS has_positions \gset
\if :has_positions
-- Compare actual packets in this same read-only snapshot. Matching digest
-- columns alone cannot detect a damaged body or a reordered receipt.
WITH spans AS (
    SELECT origin,count(*) AS n,max(batch) AS last FROM pgmms.packets GROUP BY origin
), inventory AS (
    SELECT count(*) FILTER (WHERE p.origin IS NULL) AS missing_packets,
           count(*) FILTER (WHERE p.origin IS NOT NULL AND (
               (p.tx,p.digest,p.state,p.reason) IS NOT DISTINCT FROM (r.tx,r.digest,r.state,r.reason)
               AND p.digest=pgmms.digest(p.body)
               AND p.body @> jsonb_build_object('group',(SELECT group_id FROM pgmms.mesh),
                       'origin',p.origin,'batch',p.batch,'tx',p.tx)
               AND CASE
                   WHEN jsonb_typeof(p.body->'events') IS DISTINCT FROM 'array' THEN false
                   WHEN p.body ? 'decision' THEN p.body->'events'='[]'::jsonb AND r.event_ids='{}'
                       AND jsonb_typeof(p.body->'decision'->'case')='object'
                       AND p.tx='decision/'||pgmms.digest(p.body->'decision'->'case')
                   ELSE p.tx ~ '^[0-9]+$' AND array_ndims(r.event_ids)=1 AND array_lower(r.event_ids,1)=1
                       AND cardinality(r.event_ids)>0
                       -- Walk each list once. ROWS FROM pads the shorter one
                       -- with NULL. Avoid casting malformed JSON into errors.
                       AND NOT EXISTS (
                           SELECT FROM ROWS FROM (jsonb_array_elements(p.body->'events'),
                                                  unnest(r.event_ids)) AS x(e,id)
                           WHERE id IS NULL OR id<=0 OR e->'id' IS DISTINCT FROM to_jsonb(id))
               END
           ) IS NOT TRUE) AS invalid_packets
    FROM pgmms.packets p FULL JOIN pgmms.receipts r USING(origin,batch)
)
SELECT pgmms.receipts_match() AND NOT EXISTS(SELECT FROM spans WHERE n<>last)
       AND coalesce((SELECT last FROM spans WHERE origin=node_id),0)=next_batch-1
       AND invalid_packets=0 AND missing_packets=0 AS history_ok,missing_packets,invalid_packets
FROM pgmms.node,pgmms.mesh,inventory \gset
\else
\set history_ok false
\set missing_packets NULL
\set invalid_packets NULL
\endif
SELECT to_regclass('pgmms.migrations') IS NOT NULL AS has_migrations \gset
\if :has_migrations
SELECT pgmms.ledger_ok() AS migrations_ok,ddl_revision FROM pgmms.mesh \gset
\else
\set migrations_ok false
\set ddl_revision NULL
\endif
SELECT to_regclass('pgmms.shadow_values') IS NOT NULL AS has_shadow \gset
\if :has_shadow
SELECT pgmms.shadow_issues() AS invalid_values,
       coalesce((SELECT json_agg(json_build_object('name',p.plan,'kind',p.kind,
           'unrepresentable',(SELECT count(*) FROM pgmms.shadow_values v
               WHERE v.plan=p.plan AND v.issue IS NOT NULL)) ORDER BY p.plan)
           FROM pgmms.proposals p),'[]') AS proposals \gset
\else
\set invalid_values 0
\set proposals '[]'
\endif
SELECT to_regclass('pgmms.mesh') IS NOT NULL AS has_mesh \gset
SELECT to_regclass('pgmms.controller') IS NOT NULL AS has_controller \gset
\if :has_controller
SELECT coalesce((SELECT state FROM pgmms.members,pgmms.node WHERE member_id=node_id),'unknown') AS local_state,
       coalesce((SELECT CASE WHEN owner_id IS NULL THEN true ELSE
           member_id=node_id AND cluster_id=group_id AND endpoint=pgmms.endpoint()
           AND retired_id IS DISTINCT FROM node_id AND NOT pg_is_in_recovery() END
           FROM pgmms.controller,pgmms.node,pgmms.mesh),false) AS identity_ok,
       -- The managed controller binds three writers and can retire one
       -- non-founder. A valid local endpoint alone does not establish that
       -- the membership rows still agree with the retirement record.
       coalesce((SELECT EXISTS(SELECT FROM pgmms.members WHERE member_id=node_id AND state='active')
           AND EXISTS(SELECT FROM pgmms.members WHERE member_id=coordinator AND state='active')
           AND (c.owner_id IS NULL OR (SELECT count(*) FROM pgmms.members)=3)
           AND (c.retired_id IS NULL OR (c.owner_id IS NOT NULL AND c.generation>1
               AND EXISTS(SELECT FROM pgmms.members WHERE member_id=c.retired_id)))
           AND NOT EXISTS(SELECT FROM pgmms.members m WHERE m.state<>
               CASE WHEN m.member_id=c.retired_id THEN 'retired' ELSE 'active' END)
           FROM pgmms.controller c,pgmms.node,pgmms.mesh),false) AS membership_ok,
       coalesce((SELECT generation FROM pgmms.controller),0) AS generation \gset
\else
\set local_state unknown
\set identity_ok false
\set membership_ok false
\set generation 0
\endif
\if :has_mesh
SELECT count(*) FILTER (WHERE state='conflict') AS conflicts,
       count(*) FILTER (WHERE state='waiting' AND reason='schema') AS held,
       count(*) FILTER (WHERE state='waiting' AND reason='conversion') AS conversions,
       count(*) FILTER (WHERE state='waiting') AS waiting FROM pgmms.packets \gset
SELECT count(*) AS members FROM pgmms.members WHERE state='active' \gset
\else
\set conflicts 0
\set waiting 0
\set held 0
\set conversions 0
\set members 1
\endif
-- layout_of includes attnum, type modifiers and nullability. Use the
-- same comparison as manifest(), including a same-name drop/recreate.
\if :has_mesh
WITH registered AS (
    SELECT t.*,pgmms.layout_of(t.relid) IS NOT DISTINCT FROM t.physical AS layout_ok
    FROM pgmms.tables t
),
\else
WITH registered AS (
    SELECT t.*,false AS layout_ok FROM pgmms.tables t
),
\endif
tracked AS (
    SELECT t.schema_name || '.' || t.table_name AS name,
      t.layout_ok, sub.srrelid IS NOT NULL AS inbound_subscription,
      coalesce(sub.srrelid IS NULL AND t.layout_ok AND c.relname=t.table_name AND n.nspname=t.schema_name AND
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
    FROM registered t LEFT JOIN pg_class c ON c.oid=t.relid
    LEFT JOIN pg_namespace n ON n.oid=c.relnamespace
    LEFT JOIN (SELECT DISTINCT srrelid FROM pg_subscription_rel) sub ON sub.srrelid=t.relid
)
SELECT json_build_object(
    'ok',:'no_direct_pgactive'::boolean AND coalesce((SELECT bool_and(healthy) FROM tracked),false) AND :conflicts=0 AND :waiting=0 AND :invalid_values=0 AND :'history_ok'::boolean
        AND :'identity_ok'::boolean AND :'membership_ok'::boolean AND :'migrations_ok'::boolean AND :'local_state'='active',
    'no_direct_pgactive',:'no_direct_pgactive'::boolean,
    'inbound_subscription',coalesce((SELECT bool_or(inbound_subscription) FROM tracked),false),
    'local_state',:'local_state','identity_ok',:'identity_ok'::boolean,'membership_ok',:'membership_ok'::boolean,
    'generation',:generation,
    'ddl_revision',:ddl_revision,'migrations_ok',:'migrations_ok'::boolean,
    'unrepresentable',:invalid_values,'staged',:'proposals'::json,'conversion_holds',:conversions,
    'layout_ok',coalesce((SELECT bool_and(layout_ok) FROM tracked),false),
    'receipts_installed',:'has_receipts'::boolean,'history_ok',:'history_ok'::boolean,'missing_packets',:missing_packets,
    'invalid_packets',:invalid_packets,
    'mode',CASE WHEN :generation>0 THEN 'managed' WHEN :members>1 THEN 'direct' ELSE 'local_capture' END,
    'members',:members,'conflicts',:conflicts,'waiting',:waiting,'schema_holds',:held,
    'node',node_name,'node_id',node_id,'database',current_database(),
    'schema_version',schema_version,
    'tables',(SELECT json_agg(tracked ORDER BY name) FROM tracked),
    'events',(SELECT count(*) FROM pgmms.outbox)
) FROM pgmms.node WHERE singleton;
\else
SELECT json_build_object('ok',false,'database',current_database(),'no_direct_pgactive',:'no_direct_pgactive'::boolean,
    'message','No installation for this role. Check the database and owner, or run pgmms init.');
\endif
COMMIT;
