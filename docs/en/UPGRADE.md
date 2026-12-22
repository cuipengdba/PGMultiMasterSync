# Managed upgrade and rollback from v0.8.0

[中文操作步骤](../UPGRADE.md) · [Test report](../acceptance/upgrade.md) · [Managed controller](README.md#transport-tests)

Use this procedure for the v0.8.0 to v0.9.0 preview upgrade. The rehearsal used a disposable three-writer group on PostgreSQL 18.7 with pgactive 2.1.10. The database schema, extension and controller state format stay unchanged across the tested v0.8.0 and v0.9 development builds.

1. Preserve both complete program directories, tested backups, the original archive, service settings and controller state. Record node and group IDs, pinned transport IDs, generation and any pending transactions. Keep credentials private.
2. Stop scheduling and confirm that only one process can run. Keep the same account, services, archive and state directory. The test switches between separate invocations of `managed.sh once` while the three transport instances remain up.
3. Select the new binary using `PGMMS`. Re-register each tracked table on its original node with `init`. Use the new controller scripts. Submit one test transaction per writer, check all six pgactive deliveries and require a subsequent idle round. Compare data, versions, packets, receipts and identity files.
4. On failure, preserve the reports and pending writes. Stop the candidate and restore access to the verified archive. Switch both the binary and scripts back to v0.8.0. Reuse the current databases and state directory. Confirm pending writes arrive, run an idle round, then test new writes from every node.
5. Only restart a single supervisor once the selected version has passed verification. If the schema, history or identities have changed unexpectedly, stop and reconcile the changes first. This exercise does not cover reversing DDL, changing extensions, restoring a backup or downgrading a new on-disk format.

The first VM run stopped during rollback. All three databases had the same ten rows and nine applied packets, but the route could not be verified. After saving each delivery report separately, a fresh VM run passed all four stages. All 24 deliveries used pgactive. Each following round was idle. The final 16 rows and 15 packets matched on all three nodes.

To repeat the isolated test, run `make managed-upgrade-test PGACTIVE_BUNDLE=/path/to/verified.tgz PREVIOUS_PACKAGE=/path/to/PGMultiMasterSync-0.8.0-linux-amd64.tar.gz`. The test checks the previous release against a pinned SHA-256 digest. It reports the number of pgactive deliveries and any direct fallback for each phase.
