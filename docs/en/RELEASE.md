# v1.0 release checklist

[中文](../RELEASE.md) · [Scenario definitions](../design.md#10-开发与验收) · [Past checks](../ACCEPTANCE.md)

The records below come from different development builds. Use containers for regression tests and three separate Linux guests for cross-host acceptance. The guests share physical hardware and storage. One guest runs the controller.

| Scenario | Evidence so far | Release check |
|---|---|---|
| T01 Original instance returns | [Managed shutdown](../acceptance/managed-t01.md) | A and B insert 5,000 rows each, update and delete. Restart C in place without registering again. Compare all three digests |
| T02 Lost WAL | [Combined outage](../acceptance/compound.md) | Confirm actual slot loss. Check C's identity and offline inserts, updates and deletes. Verify catch-up and all six relay directions |
| T03 Missing history | [Archive](../acceptance/archive.md), [baseline](../acceptance/baseline.md), [repair](../acceptance/repair.md) | Validate original receipts and fallback without an archive. Require evidence before applying deletes |
| T04 Interrupted maintenance | [Background recovery](../acceptance/daemon.md), [damaged candidate in a container](../acceptance/managed-damage.md) | Repeat with damaged relay storage and a returning old instance on three hosts. Verify only one generation can publish |
| T05 Retirement and unexplained removal | [Retirement, unknown removal and clone isolation in containers](MEMBERSHIP.md#t05-clone-and-reconnect-test) | Repeat retirement, unknown removal and cloned identity across guests. Reject old senders and preserve retirement |
| T06 Offline migration | [Three-guest migrations](../acceptance/migrations.md) | Check stable column IDs, old writes, new values and recreation under the same name |
| T07 Lossy changes | [Isolation](../acceptance/isolation.md), [shadow values](../acceptance/shadow.md) | Retrieve originals for drops, narrowing, missing values and unknown branches. Continue unrelated tables. Retry whole transactions after correction |
| T08 Duplicates and ordering | [Late duplicate replay](../acceptance/replay.md), [dependency order](../acceptance/conflicts.md) | Interrupt acknowledgments after receiver commit on separate guests. Redeliver and compare versions, receipts and queues |
| T09 Concurrent updates | [Conflict tests](../acceptance/conflicts.md) | Check external value digest and numeric changes. Hold dependent updates until predecessors arrive |
| T10 Combined outage | [Three faults](../acceptance/compound.md), [unattended recovery](../acceptance/daemon.md) | Check maintenance evidence, old-schema writes and actual WAL loss. Require unattended delivery and switchover |
| T11 Disk and power loss | [Archive, outbox and WAL pressure in a container](../acceptance/pressure.md), [guest power cut](../acceptance/power.md) | Use a dedicated test volume for space protection and archive failure. Cut power during recovery. Recheck commits and original packets after restart |
| T12 Dual writes | [Native replay, cutover and catch-up in a container](../acceptance/native.md) | Enable real bidirectional replay across guests. Reject registration until the conflict is removed |

## Release evidence

- Record candidate commit, binary and script digests, extension version and patches, machine settings and exit status. Keep build records separate and review changes to delivery and recovery.
- Run [continuous acceptance](SOAK.md) for at least 72 hours. Keep restart, network fault, recovery writes, six-direction delivery and idle checks. List interrupted attempts separately. Report sample count, load, peak backlog, catch-up time and throughput.
- Check [upgrade and rollback](UPGRADE.md), [physical recovery](BACKUP.md), archive integrity, permissions, credential revocation, sensitive output, conflict retrieval and fresh installation. Publish the [tested limits](CAPACITY.md).
- Compare independent, branch and tag builds. Sign the archive and checksums through the tag workflow. Verify both, download anonymously and check signatures, version and installation again.
