-- An active peer may return exact packet bytes, even if unrelated
-- packets are missing locally. No sealing or replay on the donor.
WITH req AS MATERIALIZED (SELECT pg_temp.input() AS r),
eligible AS MATERIALIZED (
    SELECT node_id,r FROM req,pgmms.mesh,pgmms.node
    WHERE group_id=(r->>'group')::uuid AND node_id<>(r->>'target')::uuid
      AND coordinator=(r->>'coordinator')::uuid AND pgmms.transfer_digest()=r->>'manifest'
      AND EXISTS(SELECT FROM pgmms.members WHERE member_id=(r->>'target')::uuid AND state='active')
      AND jsonb_array_length(r->'needed') BETWEEN 1 AND 256
), matches AS MATERIALIZED (
    -- A null body means absence. A conflicting receipt or a damaged
    -- existing packet invalidates the entire response, with no fallback.
    SELECT ord,p.body FROM eligible,
        jsonb_array_elements(r->'needed') WITH ORDINALITY AS needed(t,ord)
        LEFT JOIN pgmms.receipts a ON a.origin=(t->>'origin')::uuid AND a.batch=(t->>'batch')::bigint
        LEFT JOIN pgmms.packets p ON p.origin=(t->>'origin')::uuid AND p.batch=(t->>'batch')::bigint
    WHERE (a.origin IS NULL OR (a.tx=t->>'tx' AND a.digest=t->>'digest'))
      AND (p.origin IS NULL OR (p.digest=a.digest AND p.tx=a.tx
          AND p.body->>'origin'=p.origin::text AND p.body->>'batch'=p.batch::text
          AND p.body->>'tx'=p.tx AND p.body->>'group'=r->>'group'
          AND pgmms.digest(p.body)=p.digest))
)
SELECT coalesce((SELECT jsonb_build_object('node',node_id,'bodies',
    (SELECT jsonb_agg(body ORDER BY ord) FROM matches))
    FROM eligible WHERE (SELECT count(*) FROM matches)=jsonb_array_length(r->'needed')
    AND coalesce((SELECT sum(octet_length(convert_to(body::text,'UTF8'))) FROM matches),0)
        <=least((r->>'budget')::bigint,67108864)), '{}'::jsonb);
