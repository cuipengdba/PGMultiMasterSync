-- Inline in the caller's transaction. A missing local packet must never
-- make its original outbox entries look like a new transaction to seal().
-- The positive, unique (origin,batch) keys must cover 1..max(batch).
-- The sender's durable counter additionally detects a missing local tail.
IF (
    WITH spans AS MATERIALIZED (
        SELECT origin,count(*) AS n,max(batch) AS last FROM pgmms.packets GROUP BY origin
    )
    SELECT NOT EXISTS(SELECT FROM spans WHERE n<>last)
       AND coalesce((SELECT last FROM spans WHERE origin=node_id),0)=next_batch-1
       AND pgmms.receipts_match()
    FROM pgmms.node,pgmms.mesh
) IS NOT TRUE THEN
    RAISE EXCEPTION 'missing transaction history';
END IF;
