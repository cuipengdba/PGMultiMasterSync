#!/usr/bin/env bash
# Sourced by power and managed upgrade rehearsals.
# Six counts alone can hide a missing pair and a duplicate. Compare the
# actual directed links against this group's three active writers.
routes(){
    psql -XqAtw -v ON_ERROR_STOP=1 -d service=a -v report="$1" -v sent="$2" <<'SQL'
WITH members AS (
    SELECT member_id::text AS id, '@'||lower(label) AS service FROM pgmms.members WHERE state='active'
), pairs AS (
    SELECT value AS pair FROM jsonb_array_elements(:'report'::jsonb)
)
SELECT jsonb_array_length(:'report'::jsonb)=3 AND (SELECT count(*) FROM members)=3
   AND count(*)=6 AND count(DISTINCT (s.id,t.id))=6
FROM pairs CROSS JOIN LATERAL jsonb_array_elements(pair#>'{result,links}') AS links(link)
JOIN members s ON s.id=link->>'source'
JOIN members t ON t.id=link->>'target'
WHERE s.id<>t.id AND pair->>'left'=least(s.service,t.service)
  AND pair->>'right'=greatest(s.service,t.service)
  AND pair @> '{"state":"ok","result":{"ok":true,"unresolved":0}}'
  AND jsonb_array_length(pair#>'{result,links}')=2
  AND link->'transactions'=to_jsonb(:'sent'::int)
  AND (:'sent'='0' OR link->>'path'='pgactive');
SQL
}
