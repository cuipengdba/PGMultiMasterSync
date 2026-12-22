-- Backfill a bounded page of already sealed packets, never seal pending
-- writes merely to archive them. The caller fixes a watermark per origin.
WITH req AS MATERIALIZED (SELECT pg_temp.input() AS r),
page AS (
    SELECT p.batch,p.body,p.digest FROM req,pgmms.node,pgmms.mesh,
        pgmms.packets p JOIN pgmms.receipts a USING(origin,batch)
    WHERE node_id=(r->>'node')::uuid AND group_id=(r->>'group')::uuid
      AND p.origin=(r->>'origin')::uuid AND p.batch>(r->>'after')::bigint
      AND p.batch<=(r->>'through')::bigint AND p.digest=a.digest AND p.tx=a.tx
      AND p.body->>'tx'=p.tx
    ORDER BY p.batch LIMIT 32
)
SELECT coalesce(jsonb_agg(jsonb_build_object('digest',digest,'body',body) ORDER BY batch),'[]') FROM page;
