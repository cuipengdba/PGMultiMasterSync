# Managed upgrade and rollback from v0.8.0 or v0.9.0

[中文操作步骤](../UPGRADE.md) · [Test report](../acceptance/upgrade.md) · [Managed controller](README.md#transport-tests)

The three-VM rehearsal covered v0.8.0 to a v0.9 development build. Separate container tests upgraded from each of v0.8.0 and v0.9.0 to `1.0.0-dev`, rolled back and upgraded again. All tests used PostgreSQL 18.7 and pgactive 2.1.10 with the original group schema. The candidate still needs its own cross-host test.

When using an archive, the development binary can [verify the existing files](ARCHIVE.md#verify-an-archive-without-writes) on each member before and after the switch. Run `pgmms archive --verify --db @a` for A. Review `missing_files`, `invalid_files` and `history_ok`. If only `unsealed` prevents a clean result, preserve the local commits and check again after delivery resumes.

Defer permanent retirement while you need the option to roll back. Older controllers cannot read new [`retire-v2` records](MEMBERSHIP.md#retired-writer-history). Preserve the original files unchanged. The development controller recognizes earlier retirements but cannot reconstruct an unrecorded digest.

1. Preserve both complete program directories, tested backups, the original archive, service settings and controller state. Record node and group IDs, pinned transport IDs, generation and any pending transactions. Keep credentials private.
2. Stop scheduling and confirm that only one process can run. Keep the same account, services, archive and state directory. The test switches between separate invocations of `managed.sh once` while the three transport instances remain up.
3. Select the new binary using `PGMMS`. Re-register each tracked table on its original node with `init`. Use the new controller scripts. Submit one test transaction per writer, check all six pgactive deliveries and require a subsequent idle round. Compare data, versions, packets, receipts and identity files.
4. On failure, preserve the reports and pending writes. Stop the candidate and restore access to the verified archive. Restore the binary and scripts from the exact version you started with. Reuse the current databases and state directory. Match pending transaction IDs and event order against the resulting receipts. Check delete tombstones, run an idle round, then test new writes from every node.
5. Only restart a single supervisor once the selected version has passed verification. If the schema, history or identities have changed unexpectedly, stop and reconcile the changes first. This exercise does not cover reversing DDL, changing extensions, restoring a backup or downgrading a new on-disk format.

The first VM run stopped during rollback. All three databases had the same ten rows and nine applied packets, but the route could not be verified. After saving each delivery report separately, a fresh VM run passed all four stages. All 24 deliveries used pgactive. Each following round was idle. The final 16 rows and 15 packets matched on all three nodes.

In the development tests, the third writer updated, deleted and inserted a row in one transaction while the archive was unavailable. Each rollback preserved all three writers' pending transactions. After the second upgrade, every writer held 15 rows, one tombstone, 15 packets and 15 receipts. The test checks all six distinct directions by member ID and rejects a report that repeats one pair in place of another.

Run `make managed-upgrade-test PGACTIVE_BUNDLE=/path/to/verified.tgz PREVIOUS_PACKAGE=/path/to/PGMultiMasterSync-0.9.0-linux-amd64.tar.gz`. Repeat with the v0.8.0 package. The test identifies the previous release by its pinned SHA-256 digest before extraction. Use disposable systems only.
