-- Invoked inside init's transaction, before committing any local registration.
DO $bootstrap$
DECLARE
    request jsonb := pg_temp.input();
    m jsonb;
    col jsonb;
    ns text;
    rel text;
    typ text;
    ddl text;
    pk text;
    peer uuid := (request->>'member')::uuid;
    full_name text;
BEGIN
    IF EXISTS (SELECT FROM pgmms.tables) OR EXISTS (
        SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname !~ '^pg_' AND n.nspname NOT IN ('information_schema','pgmms')
            AND c.relkind IN ('r','p','m','f','v','S')) THEN
        RAISE EXCEPTION 'join requires an empty target database';
    END IF;
    UPDATE pgmms.mesh SET group_id=(request->>'group')::uuid,coordinator=(request->>'coordinator')::uuid;
    UPDATE pgmms.node SET node_id=peer;
    UPDATE pgmms.members SET member_id=peer;
    FOR m IN SELECT value FROM jsonb_array_elements(request->'manifest') LOOP
        ns:=m->>'schema';
        rel:=m->>'table';
        IF ns COLLATE "C" !~ '^[a-z_][a-z0-9_]{0,62}$' OR rel COLLATE "C" !~ '^[a-z_][a-z0-9_]{0,62}$'
           OR left(ns,3)='pg_' OR ns IN ('information_schema','pgmms','pgactive') THEN
            RAISE EXCEPTION 'invalid schema or table name';
        END IF;
        full_name:=format('%I.%I',ns,rel);
        ddl:='';
        FOR col IN SELECT value FROM jsonb_array_elements(m->'columns') LOOP
            typ:=col->>'type';
            IF typ IS NULL OR typ COLLATE "C" !~ '^(bigint|integer|smallint|boolean|uuid|bytea|text|date|numeric(\([0-9]+,-?[0-9]+\))?|character( varying)?(\([0-9]+\))?|time(stamp)?(\([0-9]+\))? with(out)? time zone)$' THEN
                RAISE EXCEPTION 'type outside bootstrap allow-list';
            END IF;
            ddl:=ddl || format('%I %s %s,',col->>'name',typ,
                CASE WHEN (col->>'required')::boolean THEN 'NOT NULL' ELSE '' END);
        END LOOP;
        SELECT string_agg(quote_ident(value),',' ORDER BY ord) INTO pk
            FROM jsonb_array_elements_text(m->'pk') WITH ORDINALITY a(value,ord);
        EXECUTE format('CREATE SCHEMA IF NOT EXISTS %I',ns);
        EXECUTE format('CREATE TABLE %s (%s PRIMARY KEY (%s))',full_name,ddl,pk);
        EXECUTE format('INSERT INTO %s SELECT * FROM jsonb_populate_recordset(NULL::%s,$1)',full_name,full_name)
          USING request->'data'->(m->>'id');
        PERFORM pgmms.register(ns||'.'||rel);
        IF (SELECT jsonb_agg(c-'id' ORDER BY i) FROM jsonb_array_elements(m->'columns') WITH ORDINALITY a(c,i))
          IS DISTINCT FROM (SELECT jsonb_agg(c-'attnum' ORDER BY i) FROM pgmms.tables t
              CROSS JOIN LATERAL jsonb_array_elements(t.physical) WITH ORDINALITY a(c,i)
              WHERE t.schema_name=ns AND t.table_name=rel) THEN
            RAISE EXCEPTION 'destination cannot reproduce layout';
        END IF;
        UPDATE pgmms.tables SET table_id=(m->>'id')::uuid,wire=m->'columns' WHERE schema_name=ns AND table_name=rel;
    END LOOP;
    IF pgmms.manifest() IS DISTINCT FROM request->'manifest' THEN
        RAISE EXCEPTION 'bootstrap layout mismatch';
    END IF;
    INSERT INTO pgmms.migrations SELECT * FROM jsonb_populate_recordset(NULL::pgmms.migrations,request->'migrations');
    UPDATE pgmms.mesh SET ddl_revision=(request->>'revision')::int,ddl_tip=request->>'tip';
    PERFORM pgmms.sync_digest();
    PERFORM pgmms.populate_shadow(NULL);
    INSERT INTO pgmms.versions SELECT * FROM jsonb_populate_recordset(NULL::pgmms.versions,request->'versions');
    INSERT INTO pgmms.packets SELECT * FROM jsonb_populate_recordset(NULL::pgmms.packets,request->'packets');
    INSERT INTO pgmms.members SELECT * FROM jsonb_populate_recordset(NULL::pgmms.members,request->'members') WHERE member_id<>peer;
    IF EXISTS (SELECT FROM pgmms.packets WHERE pgmms.digest(body)<>digest) THEN
        RAISE EXCEPTION 'invalid initial packet';
    END IF;
END $bootstrap$;
