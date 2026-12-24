#!/usr/bin/env bash
# Shared by power, upgrade and catch-up rehearsals. Compare the directed
# links against the live member IDs, including every idle direction.
delivery_map(){
    psql -XqAtw -v ON_ERROR_STOP=1 -d service=a -v report="$1" -v route="$2" -v expected="$3" <<'SQL'
WITH members AS (
    SELECT member_id::text AS id, lower(label) AS name FROM pgmms.members WHERE state='active'
), pairs AS (
    SELECT value AS pair FROM jsonb_array_elements(:'report'::jsonb)
)
SELECT (SELECT count(*) FROM members)=3
   AND count(*)>0 AND count(*)=2*(SELECT count(*) FROM pairs)
   AND count(*)=count(DISTINCT (s.id,t.id))
   AND count(*)=count(*) FILTER (WHERE s.id<>t.id
       AND pair->>'left'='@'||least(s.name,t.name) AND pair->>'right'='@'||greatest(s.name,t.name)
       AND pair @> '{"state":"ok","result":{"ok":true,"unresolved":0}}'
       AND jsonb_array_length(pair#>'{result,links}')=2
       AND jsonb_typeof(link->'transactions')='number'
       AND (link->>'transactions'='0' OR link->>'path'=:'route'))
   AND string_agg(s.name||t.name||'='||(link->>'transactions'),',' ORDER BY s.name,t.name)=:'expected'
FROM pairs CROSS JOIN LATERAL jsonb_array_elements(pair#>'{result,links}') AS links(link)
LEFT JOIN members s ON s.id=link->>'source'
LEFT JOIN members t ON t.id=link->>'target';
SQL
}

routes(){
    delivery_map "$1" pgactive "ab=$2,ac=$2,ba=$2,bc=$2,ca=$2,cb=$2"
}
