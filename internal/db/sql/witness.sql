-- Scan only for a baseline comparison that already bound every endpoint.
-- Recheck each row stamp in the same snapshot that supplies its image.
SET LOCAL IntervalStyle='iso_8601';
SET LOCAL extra_float_digits=3;
CREATE TEMP TABLE pgmms_witness(
    token text PRIMARY KEY, entity uuid, image jsonb, clock jsonb
) ON COMMIT DROP;
DO $witness$
DECLARE r jsonb:=pg_temp.input(); t record;
BEGIN
    IF NOT EXISTS(
        SELECT FROM pgmms.node,pgmms.mesh,pgmms.controller c
        WHERE node_id=(r->>'node')::uuid AND group_id=(r->>'group')::uuid
          AND coordinator=(r->>'coordinator')::uuid AND pgmms.endpoint()=r->>'endpoint'
          AND pgmms.digest(jsonb_build_array(c.owner_id,c.generation,c.retired_id,c.retirement))=r->>'fence'
          AND pgmms.digest((SELECT jsonb_agg(to_jsonb(m) ORDER BY member_id) FROM pgmms.members m))=r->>'members'
    ) THEN RAISE EXCEPTION 'baseline identity changed'; END IF;
    FOR t IN SELECT * FROM pgmms.tables ORDER BY table_id LOOP
        EXECUTE format('LOCK TABLE %I.%I IN ACCESS SHARE MODE',t.schema_name,t.table_name);
    END LOOP;
    IF pgmms.sync_digest() IS DISTINCT FROM r->>'schema' OR pgmms.shadow_issues()<>0 THEN
        RAISE EXCEPTION 'baseline schema changed';
    END IF;
    FOR t IN SELECT * FROM pgmms.tables ORDER BY table_id LOOP
        IF NOT EXISTS(SELECT FROM jsonb_object_keys(r->'wanted') k WHERE left(k,36)=t.table_id::text) THEN
            CONTINUE;
        END IF;
        EXECUTE format($query$
            INSERT INTO pg_temp.pgmms_witness
            WITH live AS (
                SELECT pgmms.key_of($1,to_jsonb(i)) AS k,to_jsonb(i) AS img FROM %I.%I i
            ), revisions AS (
                SELECT row_key AS k,clock,barrier,edits,deleted
                FROM pgmms.versions WHERE entity_id=$2
            ), observed AS (
                SELECT $2::text||'/'||pgmms.digest(k) AS token,img,clock,
                       pgmms.digest(jsonb_build_array(img,clock,barrier,edits,deleted)) AS stamp
                FROM live FULL JOIN revisions USING(k)
                WHERE (img IS NOT NULL AND NOT coalesce(deleted,false))
                   OR (img IS NULL AND deleted AND clock<>'{}' AND barrier=clock AND edits='{}')
            )
            SELECT token,$2,img,clock FROM observed
            WHERE $3->token->>'stamp'=stamp
        $query$,t.schema_name,t.table_name) USING t.pk_columns,t.table_id,r->'wanted';
    END LOOP;
END $witness$;
