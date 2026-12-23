\set joining on
SELECT pg_try_advisory_xact_lock(hashtextextended('PGMultiMasterSync/init', 0)) AS claimed \gset
\if :claimed
-- include empty.sql
\else
SELECT 'busy';
\endif
