-- A single repeatable-read observation per member. Never seal a pending
-- transaction or repair history as a side effect of measuring it.
SET LOCAL IntervalStyle='iso_8601';
SET LOCAL extra_float_digits=3;
CREATE TEMP TABLE pgmms_keys (
    token text PRIMARY KEY, stamp text NOT NULL, kind text NOT NULL, clock jsonb NOT NULL
) ON COMMIT DROP;
DO $scan$
DECLARE t record;
BEGIN
    IF NOT EXISTS(SELECT FROM pgmms.tables) OR pgmms.shadow_issues()<>0
       OR EXISTS(SELECT FROM pgmms.versions v WHERE NOT EXISTS(
                  SELECT FROM pgmms.tables t1 WHERE t1.table_id=v.entity_id))
       OR EXISTS(SELECT FROM pgmms.receipts OFFSET 16384)
       OR EXISTS(SELECT FROM pgmms.packets OFFSET 16384) THEN
        RAISE EXCEPTION 'baseline outside supported scope';
    END IF;
    -- Pin registered relations for this observation while allowing DML.
    FOR t IN SELECT * FROM pgmms.tables ORDER BY table_id LOOP
        EXECUTE format('LOCK TABLE %I.%I IN ACCESS SHARE MODE',t.schema_name,t.table_name);
    END LOOP;
    PERFORM pgmms.sync_digest();
    FOR t IN SELECT * FROM pgmms.tables ORDER BY table_id LOOP
        EXECUTE format($query$
            INSERT INTO pg_temp.pgmms_keys
            WITH live AS (
                SELECT pgmms.key_of($1,to_jsonb(i)) AS k,to_jsonb(i) AS img FROM %I.%I i
            ), revisions AS (
                SELECT row_key AS k,clock,barrier,edits,deleted FROM pgmms.versions WHERE entity_id=$2
            )
            SELECT $2::text||'/'||pgmms.digest(k),
                   pgmms.digest(jsonb_build_array(img,clock,barrier,edits,deleted)),
                   CASE WHEN img IS NULL AND deleted AND clock<>'{}' AND barrier=clock AND edits='{}'
                            THEN 'deleted'
                        WHEN img IS NOT NULL AND NOT coalesce(deleted,false) THEN 'live'
                        ELSE 'invalid' END,
                   coalesce(clock,'{}')
            FROM live FULL JOIN revisions USING(k)
            LIMIT 16385
        $query$,t.schema_name,t.table_name) USING t.pk_columns,t.table_id;
        IF EXISTS(SELECT FROM pg_temp.pgmms_keys OFFSET 16384) THEN
            RAISE EXCEPTION 'baseline key limit exceeded';
        END IF;
    END LOOP;
END $scan$;

-- Receipts, rather than packet bodies, distinguish an already acknowledged
-- but lost packet from newly committed work. Include every visible event
-- in each pending transaction, even if a later event committed first.
WITH waiting AS (
    SELECT e.txid::text AS tx,pgmms.digest(jsonb_agg(pgmms.digest(jsonb_build_array(
        e.event_id,e.entity_id,e.op,e.parent_clock,e.old_row,e.new_row)) ORDER BY e.event_id)) AS events
    FROM pgmms.outbox e CROSS JOIN pgmms.node n
    WHERE e.entity_id IS NOT NULL AND NOT EXISTS(
        SELECT FROM pgmms.receipts r WHERE r.origin=n.node_id AND r.tx=e.txid::text)
    GROUP BY e.txid LIMIT 16385
), receipt_sets AS (
    SELECT origin,jsonb_agg(pgmms.digest(jsonb_build_array(batch,tx,digest)) ORDER BY batch) AS stamps,
        count(*) AS n,max(batch) AS last FROM pgmms.receipts GROUP BY origin
)
SELECT jsonb_build_object(
    'node',node_id,'endpoint',pgmms.endpoint(),
    'scope',jsonb_build_object('group',group_id,'coordinator',coordinator,'schema',pgmms.sync_digest(),
        'members',pgmms.digest((SELECT jsonb_agg(to_jsonb(m) ORDER BY member_id) FROM pgmms.members m)),
        'active',(SELECT jsonb_agg(member_id ORDER BY member_id) FROM pgmms.members WHERE state='active'),
        'fence',pgmms.digest(jsonb_build_array(c.owner_id,c.generation,c.retired_id,c.retirement))),
    'history',pgmms.receipts_match()
        AND NOT EXISTS(SELECT FROM receipt_sets WHERE n<>last)
        AND coalesce((SELECT last FROM receipt_sets WHERE origin=node_id),0)=next_batch-1
        AND NOT EXISTS(SELECT FROM pgmms.packets p WHERE p.digest<>pgmms.digest(p.body)
            OR p.body->>'origin' IS DISTINCT FROM p.origin::text OR p.body->>'group' IS DISTINCT FROM group_id::text
            OR p.body->>'batch' IS DISTINCT FROM p.batch::text OR p.body->>'tx' IS DISTINCT FROM p.tx
            OR NOT EXISTS(SELECT FROM pgmms.members m WHERE m.member_id=p.origin)),
    'unresolved',(SELECT count(*) FROM pgmms.receipts WHERE state<>'applied'),
    'missing',coalesce((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.origin,t.batch) FROM (
        SELECT a.origin,a.batch,a.tx,a.digest FROM pgmms.receipts a
        WHERE NOT EXISTS(SELECT FROM pgmms.packets p WHERE p.origin=a.origin AND p.batch=a.batch)
        ORDER BY a.origin,a.batch LIMIT 257
    ) t),'[]'),
    'pending',coalesce((SELECT jsonb_object_agg(tx,events) FROM waiting),'{}'),
    'receipts',coalesce((SELECT jsonb_object_agg(origin::text,stamps) FROM receipt_sets),'{}'),
    'rows',coalesce((SELECT jsonb_object_agg(token,jsonb_build_object('stamp',stamp,'kind',kind,'clock',clock))
                    FROM pg_temp.pgmms_keys),'{}'))
FROM pgmms.node,pgmms.mesh,pgmms.controller c;
