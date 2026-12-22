-- Return only local evidence. Never infer an applied transaction by
-- scanning files, copying another member's state or inspecting row values.
SELECT coalesce(jsonb_agg(to_jsonb(missing) ORDER BY origin,batch),'[]') FROM (
    SELECT r.digest,r.origin,r.batch,r.tx FROM pgmms.receipts r
    WHERE NOT EXISTS (SELECT FROM pgmms.packets p WHERE p.origin=r.origin AND p.batch=r.batch)
    ORDER BY r.origin,r.batch LIMIT 257
) missing;
