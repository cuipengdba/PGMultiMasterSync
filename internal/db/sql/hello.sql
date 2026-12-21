SELECT jsonb_build_object(
    'node',node_id,'group',group_id,'manifest',pgmms.digest(pgmms.manifest()),
    'received',coalesce((SELECT jsonb_object_agg(origin::text,last) FROM (
        SELECT origin,CASE WHEN count(*)=max(batch) THEN max(batch) ELSE 0 END AS last
        FROM pgmms.packets WHERE origin<>node_id GROUP BY origin) s),'{}'::jsonb),
    'unresolved',(SELECT count(*) FROM pgmms.packets WHERE state<>'applied'))
FROM pgmms.node,pgmms.mesh;
