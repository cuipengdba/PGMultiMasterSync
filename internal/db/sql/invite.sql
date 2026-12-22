-- The token itself only travels on stdout and stdin.
DO $$ BEGIN
    IF (SELECT coordinator FROM pgmms.mesh)<>(SELECT node_id FROM pgmms.node) THEN
        RAISE EXCEPTION 'issue invitations on the founding node';
    END IF;
    PERFORM pgmms.sync_digest();
    -- include check_history.sql
END $$;
WITH seed AS MATERIALIZED (
    SELECT replace(gen_random_uuid()::text || gen_random_uuid()::text,'-','') token
), issued AS (
    INSERT INTO pgmms.invites(digest,expires_at)
    SELECT sha256(convert_to(token,'UTF8')),clock_timestamp()+interval '10 minutes' FROM seed
    RETURNING 1
)
SELECT to_json(token) FROM seed,issued;
