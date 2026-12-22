-- An active peer may return exact packet bytes, even if unrelated
-- packets are missing locally. No sealing or replay on the donor.
WITH req AS MATERIALIZED (SELECT pg_temp.input() AS r),
eligible AS MATERIALIZED (
    SELECT node_id,r FROM req,pgmms.mesh,pgmms.node
    WHERE group_id=(r->>'group')::uuid AND node_id<>(r->>'target')::uuid
      AND coordinator=(r->>'coordinator')::uuid AND pgmms.transfer_digest()=r->>'manifest'
      AND EXISTS(SELECT FROM pgmms.members WHERE member_id=(r->>'target')::uuid AND state='active')
      AND jsonb_array_length(r->'digests') BETWEEN 1 AND 256
), matches AS MATERIALIZED (
    SELECT ord,p.body FROM eligible,
        jsonb_array_elements_text(r->'digests') WITH ORDINALITY AS needed(wanted,ord)
        JOIN pgmms.packets p ON p.digest=wanted
        JOIN pgmms.receipts a ON (a.origin,a.batch,a.digest,a.tx)=(p.origin,p.batch,p.digest,p.tx)
    WHERE p.body->>'origin'=p.origin::text AND p.body->>'batch'=p.batch::text
      AND p.body->>'tx'=p.tx AND p.body->>'group'=r->>'group'
      AND pgmms.digest(p.body)=p.digest
)
SELECT coalesce((SELECT jsonb_build_object('node',node_id,'bodies',
    (SELECT jsonb_agg(body ORDER BY ord) FROM matches))
    FROM eligible WHERE (SELECT count(*) FROM matches)=jsonb_array_length(r->'digests')
    AND (SELECT sum(octet_length(convert_to(body::text,'UTF8'))) FROM matches)
        <=least((r->>'budget')::bigint,67108864)), '{}'::jsonb);
