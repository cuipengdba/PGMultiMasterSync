-- include witness.sql
-- PostgreSQL's own JSONB text keeps numeric precision and escaping intact.
SELECT CASE WHEN coalesce(sum(octet_length(convert_to(image::text,'UTF8'))),0)<=67108864
            THEN coalesce(jsonb_object_agg(token,image::text),'{}') ELSE '{}'::jsonb END
FROM pg_temp.pgmms_witness WHERE image IS NOT NULL;
