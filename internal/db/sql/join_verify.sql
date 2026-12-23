-- Work only with local membership metadata owned by the deployment role.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '5s';
SET LOCAL row_security = off;
SELECT to_regnamespace('pgmms') IS NOT NULL AS present,
    EXISTS (SELECT FROM pg_namespace WHERE nspname='pgmms'
        AND pg_get_userbyid(nspowner)=current_user
        AND obj_description(oid,'pg_namespace')='PGMultiMasterSync/v1') AS installed \gset
\if :installed
SELECT json_build_object(
    'ok',true,
    'kind',CASE WHEN c.owner_id IS NOT NULL OR c.retired_id IS NOT NULL
        OR pg_is_in_recovery() OR EXISTS (SELECT FROM pg_extension WHERE extname='pgactive')
        OR EXISTS (SELECT FROM pgmms.tables t JOIN pg_subscription_rel s ON s.srrelid=t.relid)
        THEN 'unsupported' ELSE 'installed' END,
    'group',m.group_id,'local',n.node_id,'founder',m.coordinator,'founder_name',f.label,
    'assigned',chosen.member_id,
    'active',self.state='active' AND self.label=n.node_name AND f.state='active'
        AND (chosen.member_id IS NULL OR chosen.state='active'),
    'redeemed',(SELECT count(*)=1 FROM pgmms.invites WHERE redeemed_by=chosen.member_id))
FROM pgmms.node n CROSS JOIN pgmms.mesh m CROSS JOIN pgmms.controller c
JOIN pgmms.members self ON self.member_id=n.node_id
JOIN pgmms.members f ON f.member_id=m.coordinator
LEFT JOIN pgmms.members chosen ON chosen.label=:'node';
\elif :present
SELECT json_build_object('ok',false);
\else
SELECT json_build_object('ok',true,'kind','absent');
\endif
COMMIT;
