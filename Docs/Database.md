# Database and transaction model

DailyDisk stores its inventory in SQLite under:

```text
~/Library/Application Support/DailyDisk/DailyDisk.sqlite
```

The parent directory is mode `0700`; the database and writer lock are mode `0600`. A nonblocking `flock` on `DailyDisk.sqlite.lock` permits only one inventory writer process. Readers use separate SQLite connections. Strict verification also holds a shared database lease and immutable view. Every reader/writer holds a shared stable reset lease outside the replaceable DailyDisk root, so safe reset can acquire exclusive quiescence without a lock-inode rename race.

## SQLite configuration

- Foreign keys enabled on every connection
- WAL journal mode
- `synchronous = FULL` for acknowledged checkpoint durability
- Extended result codes
- Writer page-cache target: 64 MiB; file-backed temporary cache: 8 MiB
- 5-second busy timeout
- One Swift actor owns the writer connection

The app may replay already delivered FSEvents after a power loss, so inventory operations remain idempotent even with durable commits.

## Schema migration

The first writer invocation prepares the local database and applies bundled migrations automatically. Opening the GUI alone never migrates a database. The system SQLite library is linked through `CSQLite`.

`schema_metadata` records every applied migration version and stable name. `PRAGMA user_version` must exactly match the latest contiguous metadata row before any migration runs. DailyDisk rejects:

- a newer database version
- a missing metadata table with nonzero `user_version`
- gaps or duplicate history
- changed migration names
- disagreement between metadata and `user_version`

Migration resources are listed explicitly in `DatabaseMigrator`; filenames are not inferred from a generic pattern. Each schema migration and both version markers commit in one transaction.

## Schema 9 and historical device changes

Migration 009 creates a small repair queue for existing successful full runs and a singleton with the removed pair count and pending compaction flag. No inventory rebuild, historical re-encoding or large index build occurs during migration. A new database has no repair jobs. Older writers reject the newer schema.

At the next idle helper invocation, pending report recovery takes priority. For a published full run, the repair requires an internal Data volume identified by its filesystem UUID in the report domain. Exactly one ordinary snapshot addition and one removal of the root must show the same inode on different devices. The repair then merges the two original device streams in signed SQLite inode order using the existing run/sequence index. Each deletion requires matching raw path, inode, logical and allocated size, verified kind and source, and agreement between the original validated JSON record and the row. Other devices, changed sizes, renames, ambiguous roots, malformed rows, transfers, increments and reconciliation entries are retained. A changed root size does not invalidate device evidence, but keeps that root pair.

Each transaction advances through up to 2,048 comparisons and saves both cursors, volume and device pair with any balanced deletions. A restarted writer can continue after the root pair has gone. Sequence gaps are valid. Historical report payloads, rankings, samples, active inventory and checkpoints remain unchanged. This repair is separate from the schema 10 age policy.

Before starting upgrade cleanup and between batches the writer checks for 1 GB of working space. Deleted pages become reusable immediately. If any pairs were removed, verified native compaction runs once without the usual free-page thresholds or the cooldown for a previous successful maintenance. The normal free-space preflight still applies. Low space leaves work pending until a later natural helper invocation. Interrupted compaction is verified and respects the seven-day cooldown. Verified completion clears the pending flag atomically with the maintenance result.

New object transitions store a JSON array in `change_ledger.payload_json` containing format version 1, unsigned device and inode, then logical and allocated sizes for each present path in before/after order. The existing columns supply run, volume, paths, kind, source and classification. Both recovery and report paging reconstruct a validated change and compare signed deltas. They also accept the original full JSON objects used by existing rows, transfers and path-only effects. External reports retain their original encoding.

## Schema 10 and report detail expiry

Migration 010 adds one small table, `report_detail_state`, keyed by the published run and storage domain. The migration neither reads the full ledger nor rewrites old reports. Install a matching helper, app and CLI. Older writers, including 0.2.12 build 27, cannot write a schema 10 database.

During idle maintenance the helper completes any device repair first. It checks the immutable report identity, generated time and signed accounting against indexed columns. For reports with a native ranking it records a verification marker. For older reports it streams the run once in sequence order through the same ranking builder used for new reports. It validates both ledger encodings, raw path bytes, volume membership, transfers and ordinary sums by source. Memory scales with paths, ancestors and transfers in one legacy report. It stores only the missing bounded ranking, plus a SHA-256 digest over the original payload and any supplement. The digest detects inconsistent data, including a supplement copied between runs. Verification checks these markers and compaction covers them in its before/after digest.

A finite lifetime concerns the run's change rows. The helper leaves the original report, storage and overhead samples, scan diagnostics, active inventory, recovery data and checkpoints in place. It requires a successful published run with a sample, a single unambiguous domain, a later successful report in that domain by both generation time and publication time, and no pinned reuse history or pending device repair. Age starts at the latest of generation, publication and run completion. Equality with the cutoff counts as expired. The lifetime uses elapsed 24-hour periods. Future timestamps and reversed ordering defer expiry. Pending publication, active inventory work, low working space or a failed summary check prevent new deletion of affected data.

The helper re-reads the committed summary, verifies its digest and checks volume membership before deleting. It removes at most 2,048 ledger rows per SQLite transaction using the existing run and sequence index. The first nonempty batch commits the lifetime in the same transaction. Readers check the marker and fetch a page in a single short read snapshot. Empty filters and genuinely empty histories have no expiry marker. On interruption, a marked run with residual rows resumes on a later idle invocation. Choosing a longer lifetime or permanent retention protects all unstarted reports but cannot reconstruct an already expired report. Space checks run between batches. No historical ledger re-encoding, automatic full rebuild or additional forced compaction is required.

## Inventory generations

Each monitored volume has at most one active generation. Initial baselines and legacy reconciliation write to a staging generation without changing the current checkpoint. Daily full checks with an existing baseline reuse that generation through the delta persistence protocol below. On successful reconciliation, one transaction:

1. verifies the previous checkpoint
2. verifies the run owns the staging generation
3. validates the sealed inventory and semantic change ledger
4. applies scan-time overlay mutations
5. installs canonical hard-link attribution
6. retires the prior generation and activates the staging generation
7. inserts changes, storage samples, and snapshot samples
8. updates the exact fenced FSEvent checkpoint
9. marks the run successful

A failure rolls back every item above. The previous active generation and checkpoint remain paired.

Replacing an active generation records its retirement time. After the replacement generation has a persisted report, idle helper maintenance retains at most the newest retired generation for 24 hours. Older retired generations can then be removed; the newest can be removed after expiry. Running scans, overlays, staging inventories, pending reports, checkpoint references, and recovery-history references block unsafe cleanup. Failed or interrupted scans still remove only their own staging state.

Retired cleanup no longer runs inside the activation transaction. It runs before new work and after successful report publication. If the helper does not run, expiry alone does not wake it. In particular, daily scans started less than 24 hours after retirement may still temporarily hold three generations. Ledger expiry runs independently of generation cleanup and preserves all reports and samples.

## Run-scoped overlays

Incremental mutations are not written directly into active inventory. `run_targets` pins each run to a specific base generation and carries a monotonically increasing revision:

- staging or appending data increments the revision and clears its seal
- canonicalization operates on one revision and seals it
- commit accepts only the exact sealed revision
- staging after canonicalization makes the old result unusable

Object metadata is staged by `(run, target, device, inode)`, independently of paths. Updating one hard-linked path therefore updates the object visible through every link in the overlay. Paths and canonical attribution remain separate.

Streaming canonical and diff callbacks verify the sealed revision after every suspension. Reentrant mutation, failure, recovery, or commit causes the stream to fail instead of returning a partial result as successful.

Canonical output pages use a composite `(device_id, inode)` seek against the primary key. An equivalent disjunction can make SQLite rescan the beginning of the run for every page; the composite bound avoids quadratic work on full inventories. Pagination retains the database's signed identity ordering, including stored UInt64 boundary values.

## Semantic ledger validation

Before advancing a checkpoint, the store derives the expected ledger from the sealed before/after inventory views. It compares a multiset containing:

- object identity
- exact change kind and source
- classification
- before/after paths
- object-transition footprints
- path-only link/move effects
- canonical attribution debit/credit effects

A fabricated creation with the same net bytes as a real modification is rejected. Balanced but unrelated records are also rejected. This is stricter than comparing aggregate byte totals.

The first generation is an opening balance and intentionally has an empty change ledger: no earlier inventory or physical sample exists, so existing files are not reported as new growth. Later validation inserts the supplied semantic multiset into a file-backed SQLite temporary table and consumes it with ordered before/after canonical-object cursors. Reconciliation memory therefore scales with the bounded cursor and actual change set, not with multiple copies of the complete inventory.

## Hard-link integrity

The schema enforces one canonical row per `(generation, device, inode)`. Composite foreign keys tie:

- generations to their volume
- objects and paths to the same generation/volume/identity
- canonical attribution to the same path and identity
- checkpoints to an active generation on the same volume
- run targets and every overlay row to the same volume

This prevents a valid-looking row from referencing another volume's object or generation.

## Reports

Reports are committed idempotently after the scan transaction. `ReportCommit` recomputes accounting from its domain scope, exact ledger, DailyDisk overhead, and physical samples. The store additionally verifies:

- the referenced run succeeded
- the supplied ledger equals the persisted run ledger
- the current sample was persisted by that run
- the previous sample is the latest strictly earlier sample for the domain

An existing byte-different but semantically equal JSON encoding is accepted after decoding. A genuinely different report for the same run/domain is rejected. After expiry, a repeat of the identical publication checks the stored report and sample basis without requiring deleted change rows. New publications always check the complete ledger.

## Recovery and cancellation

After the helper obtains the exclusive writer lease, startup recovery marks abandoned `running` scans as interrupted and removes their run targets, path/object/canonical overlays, and unreferenced staging generations. Cooperative GUI cancellation performs the same cleanup transaction for the specific run. Active generations and committed checkpoints are never changed.

Once the progress control plane atomically publishes `committing`, cancellation is closed. Commit-time ledger validation, generation activation, samples, and checkpoint advancement run to completion or roll back as one SQLite transaction. If report publication is interrupted afterward, the request-to-run binding and `latestUnreportedBasis` recover that exact report without launching a duplicate scan.

### Generation cleanup

A composite path/object lookup index and a generation-delete trigger remove canonical rows and paths in sets before removing objects. SQLite can otherwise prefer a generation-only lookup even when a more selective index exists; deleting a large failed/staging generation then repeatedly scans its entire path set. The trigger keeps foreign keys and transaction rollback intact, including protection of the active checkpoint. Regression coverage tests migration and cancels a 10,000-record staging generation while preserving the active baseline.

Before full-generation orphan cleanup, the writer refreshes inventory-path statistics with `ANALYZE inventory_paths` and a 1,000-row-per-index analysis limit. Without statistics, SQLite can choose a generation-only scan for foreign-key cascades despite the composite identity index. A populated synthetic regression verifies identity-bounded child lookups. Statistics are SQLite-managed metadata; their refresh does not require a schema migration.

Overlay path queries keep the path table first with `CROSS JOIN` before looking up object metadata. This preserves path-range seeks even when only inventory paths have refreshed statistics. The million-row test also performs 32 narrow incremental subtree removals after activation, with a 10-second lookup budget to detect whole-object rescans.

Incremental commit limits orphan cleanup to the sealed run’s candidate identities (both previous path identities and object mutations). Full-generation cleanup remains available for full scans. The million-row regression commits 32 incremental removals with a 10-second commit budget and verifies remaining object/canonical counts and checkpoint activation.

Incremental orphan cleanup reuses full-scan path statistics. It does not rerun ANALYZE: on the system SQLite, counting a WITHOUT ROWID table can still read its pages despite a bounded index sample.

### Bounded overlay paging and opaque preservation

Full reconciliation pages the base inventory and run overlay independently by raw path bytes before merging at most two bounded candidate pages. Keep subtree bounds, tombstone exclusion, and object-overlay resolution inside the appropriate branch; an outer LIMIT over an unbounded UNION can repeatedly scan/sort the entire remaining inventory. Both opaque preservation and full inventory diff depend on this pager. Mutation paths drive object lookups with CROSS JOIN.

Opaque roots are deduplicated and reduced to disjoint subtrees before reading. Only those path ranges are copied, in transactions of at most 1,024 records. Each transaction invalidates the destination seal before publishing progress; cancellation between batches leaves the active baseline/checkpoint unchanged. Do not skip unreadable history or advance an untrusted FSEvents cursor to avoid a recovery scan.

The cancellable `preservingOpaqueInventory` phase separates history preservation from file traversal. `preservedPaths` and `processedOpaqueRoots` are cumulative, path-free progress counters; missing fields from old progress files decode as zero. Update GUI and helper together and restart the GUI on upgrade because old binaries do not understand the new phase/fields. Temporary identity counters finalize their statements and close SQLite before deleting their private files.

## Space maintenance

The GUI requests `reclaimSpace` through the fixed private Control schema; `DailyDiskAgent` executes it without starting inventory traversal. Normal helper runs also evaluate maintenance before scanning. Both paths hold the existing exclusive writer lease; the stable data lease excludes reset, and native SQLite locking coordinates WAL-aware readers. There is no file replacement or second writer.

Idle maintenance first prunes eligible retired inventory. Routine automatic compaction requires more than 1,000,000,000 free bytes, a free-page fraction above 25%, and at least seven days since the last attempt. Recording unsuccessful attempts prevents repeated automatic compression attempts on every launch. Manual requests bypass these thresholds, but never the recovery or space checks. Pending reports are recovered by the normal scan workflow before manual maintenance is retried.

Before native `VACUUM`, available filesystem space must cover twice the database logical size plus 1 GB reserve. This is a conservative preflight, not a guarantee against concurrent external disk usage; SQLite failures still roll back. Expired inventory deletion may already have completed when compaction is declined. The maintenance marker records the attempt before compression. Full integrity and foreign-key checks, checkpoint identity comparisons, inventory/ledger/sample counts, and report payload digests bracket compaction. Allocation samples and the last successful reduction are stored separately from report accounting. Native SQLite handles crash rollback; on restart a running/failed maintenance is verified before further work. A resumed manual request reports interruption and requires explicit retry, rather than automatically repeating compression.

Cleanup, compression and verification are non-cancellable once their Control boundary is atomically published. Before that boundary a cancellation is honored. Automatic maintenance returns to normal cancellable scan preparation afterward. Maintenance publishes phases, not fabricated file counters or a percentage. GUI and helper must be upgraded together because old binaries cannot decode the new action, phases, error categories and `maintenanceCompleted` terminal state.

`spaceUsage` is an explicit lightweight settings read: page/freelist pragmas plus allocated blocks of managed files; it does not run `dbstat` or full verification. The normal overview poll does not request these statistics. History and report sampling boundaries remain unchanged. Shrinkage is measured on completion and is not substituted into earlier physical or overhead samples.

## Production hybrid inventory

Production inventory uses `hybrid_objects`, `hybrid_paths`, `hybrid_canonical`, immutable `hybrid_nodes`, and `hybrid_order`. Integer volume/generation mappings retain external UUIDs. The old inventory names are read-only views, preserving raw BLOB path and identity semantics for accounting, overlays, reports and inspection. Production writes use reused prepared statements directly against compact tables. The generation-local ordering table preserves bounded raw-path seeks without reconstructing the complete tree for each page.

Full generation sealing validates ordering completeness and exact node/path equivalence; incremental sealing checks affected baseline identities only. Explicit verification and maintenance audit all retained generations. SQLite foreign keys alone cannot detect a missing ordering row. Nodes and mappings reject updates; rename creates new nodes. Idle cleanup uses a leaf queue in batches of 1,024, rechecks references and queues only removed nodes' parents. Run overlays retain raw paths and do not hold node IDs. Full scans retain bounded path statistics; incremental orphan removal remains candidate-scoped.

The transactional scan, revision seal, ledger, report recovery and checkpoint protocols remain in place. This reduces persistent inventory duplication; WAL, staging generations, overlays, retained recovery generations and native VACUUM still need temporary disk space. See Testing.md for reproducible production-chain workloads.

## Daily-full write management

Daily full scanning compares baseline canonical objects with the sealed authoritative view (daily inventory reuse difference overlay or initial/legacy staging), without duplicating an expected-active event inventory. Commit rederives the snapshot ledger and atomically activates inventory with its trusted E1 checkpoint. Reports store snapshot-compared deltas and publication time; runs store inventory completion time. Completion is recorded only after inventory COMMIT; if this follow-up marker cannot be written, a published report alone does not satisfy daily work. New publication times are recorded after artifacts are written; retries retain the original persisted timestamp.

SQLite WAL policy and measurement limits are documented in [DailyFullScan.md](DailyFullScan.md). FULL durability, writer leases, crash recovery and strict CLI refusal of nonempty WAL remain mandatory. A single atomic transaction can exceed an inter-transaction WAL threshold; do not describe that threshold as a hard cap on transaction size. The 24-hour retired recovery window and seven-day automatic compaction cooldown remain unchanged. No daily unconditional VACUUM is introduced.

## Daily inventory reuse

Recovery tables retain version metadata and changed object/path old values. The compact current tables and raw-byte ordering stay in place. The initial baseline and legacy full/recovery generation path remain supported.

`beginFullComparison` pins the previous checkpoint. Each scanner batch (at most 1,024 records) is prefetched in groups of 256 indexed path lookups, including pending object/path overlays. Comparison preserves observation order across aliases and batches. Exact unchanged records write no object/path/order/canonical rows. Metadata-only changes stage/apply an object value without rewriting path membership/order or unchanged canonical rows. Existing node IDs enter a sparse, exact in-memory bitmap: 4,096 IDs per 512-byte chunk, at most 131,072 chunks (64 MiB payload, plus dictionary overhead). It is never sized from maximum inode or node ID. Exhaustion aborts safely; it is not a lossy deletion filter.

After traversal, a `(generation_id, path_id)` seek pages 1,024 baseline paths at a time. Unseen paths outside opaque roots become tombstones. New paths were already staged; opaque historical rows remain inherited rather than copied. A failed batch or interrupted comparison cannot be sealed or resumed from a partial bitmap. Recovery discards the overlay and restarts traversal. The GUI shows `comparingInventory` during deletion detection.

E0–E1 compensation applies to the same overlay. Full ordering completeness/equivalence is audited by reads; canonical attribution is rebuilt only for affected identities. The canonical overlay query explicitly bounds the mutation branch by device/inode using its existing partial object index: a target-only lookup per identity becomes quadratic on high-change runs.

One FULL-durability transaction verifies the previous checkpoint and sealed semantic ledger, saves changed old object/path values, applies mutations and affected canonical rows, writes ledger/samples, advances E1 and marks success. `ScanCommit.reusesActiveInventory` requires snapshot comparison and the same generation ID. The run remains a full scan with snapshot-comparison accounting. Commit/report cancellation boundaries are unchanged.

Every in-place commit, including subsequent incremental commits, saves its prior checkpoint and changed old values so it cannot break an earlier retained baseline. A null old value means that key did not previously exist. Monotonic history versions, not wall-clock order, define the chain. `retainedRecord(before:path:)` resolves an old path/object lazily without copying a historical inventory or pinning WAL readers. This is an internal recovery-read API, not a GUI rollback feature.

Idle maintenance keeps a contiguous history suffix covering the 24-hour window and unpublished reports; even a backwards clock cannot remove a needed intermediate version. Only expired published prefixes are removed, under the non-cancellable cleanup progress boundary. Referenced generations remain pinned until their history expires. Old path bytes are stored directly, so node garbage collection cannot destroy historical path reconstruction. This recovery cleanup preserves reports, change rows and samples. The one-time schema 9 repair is independent of the recovery history window.

Inventory deletion checks index opaque roots once per comparison. Exact roots and merged raw-byte descendant intervals preserve unreadable coverage, including non-UTF-8 names and adjacent directory names. Per-path range lookup is logarithmic in the number of merged intervals; the index is memory-only and does not require a migration.

## Report detail reads

Report JSON optionally includes `pathRanking` with separate bounded direct/ancestor rankings and net path counts. Read-only clients merge verified schema 10 supplements into legacy reports. Before preparation, the GUI can reconstruct missing rankings from unexpired ordinary, non-baseline change records. Historical files and stored payloads remain unchanged.

Complete detail pages seek by `change_ledger_run_idx (run_id, sequence)`, validate the report/domain association, and fetch at most the page size plus one lookahead record. Fixed filters operate on signed allocation/logical deltas. Connections are short-lived, read-only and WAL-aware; no detail copy, persistent pagination state or OFFSET-based scan is introduced.
