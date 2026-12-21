#!/usr/bin/env bash
set -euo pipefail
createdb pgmms_demo
psql -X -v ON_ERROR_STOP=1 -d pgmms_demo -c 'CREATE TABLE public.items(id bigint PRIMARY KEY,name text,stock integer)'
pgmms doctor --db pgmms_demo --table public.items
pgmms init --db pgmms_demo --node A --table public.items
psql -X -v ON_ERROR_STOP=1 -d pgmms_demo <<'SQL'
BEGIN;
INSERT INTO public.items VALUES(1, 'tea', 100);
UPDATE public.items SET stock=90 WHERE id=1;
COMMIT;
BEGIN;
DELETE FROM public.items WHERE id=1;
ROLLBACK;
SQL
pgmms status --db pgmms_demo
[[ $(psql -XAt -d pgmms_demo -c "SELECT count(*)=2 AND count(DISTINCT txid)=1 FROM pgmms.outbox") == t ]]
[[ $(psql -XAt -d pgmms_demo -c "SELECT stock FROM public.items WHERE id=1") == 90 ]]
