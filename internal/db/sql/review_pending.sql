-- Both the summary and explicit export derive this ID from the receiving
-- member and the immutable packet. A binary case takes priority over it.
    SELECT p.origin,p.batch,m.label,p.state,p.digest,
        CASE WHEN p.reason IN ('schema','conversion','predecessor','concurrent row change','overlapping edit','row boundary changed',
                    'row image mismatch','stale revision','value conversion changed data',
                    'decision no longer matches branches','decision row changed','invalid decision')
             THEN p.reason ELSE 'requires investigation' END AS reason,
        jsonb_array_length(p.body->'events') AS events,pgmms.case_for(p) AS spec,
        CASE WHEN p.state='conflict' AND NOT (p.body ? 'decision')
                  AND jsonb_array_length(p.body->'events')>0
                  AND p.reason NOT IN ('schema','conversion')
             THEN pgmms.digest(jsonb_build_array('pending',(SELECT node_id FROM pgmms.node),p.digest))
        END AS packet_id
    FROM pgmms.packets p JOIN pgmms.members m ON p.origin=m.member_id WHERE p.state<>'applied'
