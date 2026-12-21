# AGENTS.md

This file applies to the entire `DailyDisk` repository. It is written primarily for coding agents, but it is also a concise operational guide for users asking an agent to build, install, inspect, or troubleshoot DailyDisk.

## 1. Product summary

DailyDisk is a GUI-first, open-source macOS 15+ disk-growth monitor. Users start and observe scans, cancel safely, browse reports, inspect health, manage the helper, and reset data in the app. A user-domain LaunchAgent starts the same windowless helper for manual requests and once-per-day work; the helper scans, writes a report, optionally sends a completion notification, and exits.

DailyDisk is intended to answer:

- How much did the internal APFS container grow since the previous successful report?
- Which files and directory ancestors explain that growth?
- How much correction was required when a full scan disagreed with FSEvents maintenance?
- How much physical APFS growth remains unattributed to ordinary files?
- Are snapshots, inaccessible paths, deleted-but-open files, or DailyDisk's own database plausible contributors?

The first full scan is an opening balance. It does **not** report every existing file as new growth. Useful growth reports begin with the next successful run.

## 2. Supported scope

- Minimum OS: macOS 15 Sequoia
- Language/toolchain: Swift 6 / Swift Package Manager
- Supported storage: internal APFS startup container
- Full inventory root: `/System/Volumes/Data`
- Sealed System and special APFS roles: metrics-only
- Excluded by default: external disks, removable disks, network volumes, optical media, and disk images
- Privilege model: Full Disk Access only; no root helper, `sudo`, setuid executable, or LaunchDaemon
- Distribution model: MIT-licensed source and signed, notarized, stapled Apple Silicon archives. Check the [latest GitHub Release](https://github.com/Nu1sance/DailyDisk/releases/latest) for the published build. The source version may be ahead of distribution. Installed source builds require a stable Apple signing identity.

Full Disk Access does not bypass POSIX permissions, ACLs, SIP, or Signed System Volume restrictions. DailyDisk preserves previously indexed opaque subtrees when they become unreadable rather than reporting them as deleted.

## 3. Repository map

```text
Package.swift
App/
  DailyDisk/                 SwiftUI foreground application
  DailyDiskAgent/            Windowless scheduled executable
Sources/
  DailyDiskCore/             Models, accounting, policies, coordinators
  DailyDiskStore/            SQLite schema, migrations, generations, reports
  DailyDiskPlatform/         APFS, FSEvents, scanner, launchd, notifications
  dailydiskctl/              Strict read-only CLI
Tests/
  DailyDiskCoreTests/
  DailyDiskStoreTests/
  DailyDiskPlatformTests/
  DailyDiskAppTests/
  DailyDiskIntegrationTests/
  DailyDiskPerformanceTests/
  DailyDiskCLITests/
Config/                      Info.plist, entitlements, privacy manifest
Scripts/                     Build and LaunchAgent lint scripts
Docs/                        Architecture, accounting, DB, operations, testing
```

Important documentation:

- `README.md` — user overview and quick start
- `Docs/Installation.md` — fresh-Mac dependencies, source installation, signing, and distribution limits
- `Docs/Architecture.md` — subsystem and scan-boundary design
- `Docs/Accounting.md` — signed accounting formulas
- `Docs/Database.md` — SQLite generations, overlays, sealing, and recovery
- `Docs/Operations.md` — scheduled pipeline and troubleshooting
- `Docs/Testing.md` — automated/manual release gates
- `SECURITY.md` — security and sensitive-artifact policy

## 4. Executables inside the app bundle

A built app contains three independently signed executables:

```text
DailyDisk.app/Contents/MacOS/DailyDisk
DailyDisk.app/Contents/Helpers/DailyDiskAgent
DailyDisk.app/Contents/Helpers/dailydiskctl
```

- `DailyDisk` is the interactive SwiftUI app.
- `DailyDiskAgent` is the genuinely windowless scheduled worker used by SMAppService.
- `dailydiskctl` performs strict read-only inspection.

The embedded LaunchAgent is:

```text
App/DailyDisk/LaunchAgents/io.github.xiuyuwu.DailyDisk.agent.plist
```

Its label is:

```text
io.github.xiuyuwu.DailyDisk.agent
```

Source runs at 05:00 local time and at login for due/catch-up evaluation. Upgrade the installed GUI/helper and registered job together and verify the registered schedule. `KeepAlive` is false, so persistent failures do not create a retry storm.

## 5. Core architecture

### APFS discovery

`APFSVolumeProvider` combines:

- `diskutil apfs list -plist`
- `diskutil apfs listVolumeGroups -plist`
- Disk Arbitration
- the kernel mount table via `getfsstat`

It pairs System/Data volume groups, rejects untrusted backing devices, and selects only the active startup Data volume as `full` inventory mode. Other internal APFS volumes remain available as metrics-only topology.

### Full scan

`FileInventoryScanner` uses descriptor-relative POSIX APIs:

- `fstatat(..., AT_SYMLINK_NOFOLLOW)`
- `openat(..., O_NOFOLLOW)`
- `fstat`

It does not follow symlinks and does not cross nested mount boundaries. It records logical bytes (`st_size`) and allocated bytes (`st_blocks × 512`) in bounded batches.

DailyDisk's own Application Support subtree is excluded from ordinary inventory because its SQLite/WAL/log/report files change during scanning. Their allocation is sampled separately as DailyDisk overhead.

### Incremental scan

Daily full scanning runs at 05:00; only subsequent manual checks after a published same-local-day full scan attempt incremental scanning. This replaces incremental-first daily checks and the rolling seven-day full-scan design. Incremental and scan-time catch-up sessions use per-device FSEvents and persist both:

- Event Store UUID
- last fully applied Event ID

Inventory mutations, semantic change ledger, samples, and checkpoint advance commit atomically. Event loss, wrapping, root replacement, mount changes, journal replacement, or unresolved inode ambiguity trigger recovery rather than advancing an unsafe checkpoint.

### Full reconciliation

A full scan uses two event sessions:

1. Daily-full path: establish a trusted current-journal pre-scan cursor `E0`, without replaying yesterday’s committed history. Legacy scheduled reconciliation retains its original behavior, but is not selected by the daily policy.
2. Stop the first session.
3. Traverse all file metadata. With a daily baseline, compare against current inventory and stage differences; initial/legacy full scans build a staging generation.
4. Open a second historical session from `E0`.
5. Replay scan-time events into the same target overlay.
6. Flush a final trusted cursor `E1` and revalidate topology and journal identity.
7. Seal and atomically commit inventory changes, accounting and `E1`; daily inventory reuse retains the active generation ID and changed old values.

This avoids buffering the entire full-scan interval in memory.

### SQLite

The database uses:

- WAL mode
- `synchronous = FULL`
- foreign keys
- one exclusive writer process lease
- inactive staging generations
- run-scoped mutation overlays and revision seals
- atomic generation/checkpoint activation
- a short retained retired-generation recovery window

Never edit an existing migration that may have been applied. Add a new numbered migration and update `DailyDiskSchema.expectedMigrations`.

## 6. Accounting invariants

All deltas are signed `Int64` byte values:

```text
snapshotComparedDelta
eventAttributedDelta
reconciliationCorrection
reconciledIndexedDelta
dailyDiskOverheadDelta
physicalUsedDelta
physicalUnattributedDelta
```

The central formula is:

```text
reconciledIndexedDelta = snapshotComparedDelta + eventAttributedDelta + reconciliationCorrection

physicalUnattributedDelta = physicalUsedDelta
                          - reconciledIndexedDelta
                          - dailyDiskOverheadDelta
```

Positive correction means a full scan discovered allocation missing from the event-maintained index. Negative correction means the event-maintained index retained allocation that is no longer present.

Never force `physicalUnattributedDelta` into a fabricated path. APFS clones, shared extents, snapshots, metadata, purgeable space, inaccessible content, and deleted-open files prevent exact per-file physical allocation.

Hard links are keyed by volume/device/inode and receive one canonical attribution path. Secondary links do not duplicate object allocation. Cross-classification canonical changes use a balanced debit/credit pair.

## 7. Build and test

For another user's checkout, follow `Docs/Installation.md`. A stock Mac may require `xcode-select --install`; check Swift 6+ and a matching macOS 15+ SDK. SwiftPM downloads the dependencies pinned in `Package.resolved`. No Homebrew/Python/Node/database-server dependency is required. Full Xcode is optional for a compatible Command Line Tools build. Persistent signing identities are per-user and are not supplied by the repo; do not imply that permissions or the author's certificate transfer via GitHub.

Current packaging builds the host architecture. Intel/fresh-Mac installation and history-page visual acceptance require separate acceptance. CI configuration is not evidence of all-machine compatibility. Sparkle 2 is embedded for explicitly configured updates, with daily informational probes and user-initiated downloads/installations. Public feed/key, signed end-to-end acceptance, notarization, release publication and Homebrew distribution are separate release gates; current packaging is not a universal build.

Basic verification:

```bash
swift format lint --recursive Sources App Tests
swift build
swift test
Scripts/lint-launch-agent.sh
```

The normal suite contains Core, Store, Platform, App, CLI, and integration coverage; the million-row stress tests are opt-in and appear as skipped in an ordinary run. Storage-layout and hybrid-adapter commands are documented in Docs/Testing.md.

Run the stress test with:

```bash
DAILYDISK_RUN_STRESS=1 swift test --filter millionRecordInventory
```

Build a development-only ad-hoc app explicitly:

```bash
ALLOW_ADHOC_SIGNING=1 Scripts/build-app.sh
```

The build script intentionally rejects implicit ad-hoc signing. Do not remove that guard: unstable designated requirements can invalidate Full Disk Access and notification grants.

Verify the packaged helper without scanning:

```bash
DAILYDISK_DRY_RUN=1 \
  build/DailyDisk.app/Contents/Helpers/DailyDiskAgent

echo $?
```

Expected exit status is `0`.

## 8. Quick one-time trial

For a local trial without a persistent certificate:

```bash
ALLOW_ADHOC_SIGNING=1 Scripts/build-app.sh --install
open "/Applications/DailyDisk.app"
```

This installs to:

```text
/Applications/DailyDisk.app
```

Then:

1. Open **设置 → 磁盘权限**.
2. Open System Settings → Privacy & Security → Full Disk Access.
3. Add the actual installed bundle, normally `/Applications/DailyDisk.app`.
4. Quit and reopen DailyDisk after granting access.
5. Open **设置 → 通知** and request notification permission.
6. Select **设置 → 通用 → 安装每日任务**.
7. If status is “等待系统批准”, enable DailyDisk in Login Items & Extensions.

An ad-hoc build is appropriate for a one-time trial only. Rebuilding may require granting permissions again.

## 9. Recommended persistent installation

The script uses an existing valid Code Signing certificate/private key; it does not create one. Persistent builds require an Apple-issued identity with a Team ID to load the embedded Sparkle framework; local self-signed identities are not supported by this packaging path. See `Docs/Installation.md` for setup and `CODE_SIGN_TIMESTAMP=none` for a local identity. Never distribute a contributor's private signing key.

List available signing identities:

```bash
security find-identity -v -p codesigning
```

Build and install with the same identity on every update:

```bash
CODE_SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" \
  Scripts/build-app.sh --install

open "/Applications/DailyDisk.app"
```

A stable custom bundle ID may be selected before first authorization:

```bash
BUNDLE_IDENTIFIER="com.example.DailyDisk" \
CODE_SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" \
  Scripts/build-app.sh --install
```

Changing `BUNDLE_IDENTIFIER` does not create an independent installation: the helper label and runtime data root remain fixed. Prefer the default.

Keep these stable:

- signing identity
- bundle identifier
- installation path

The app must remain under `/Applications` or `~/Applications` for LaunchAgent registration.

## 10. Running now instead of waiting for the daily schedule

Open **概览** and select **开始首次检查** or **立即检查**. The app writes a private fixed-schema request, starts or attaches to `DailyDiskAgent` without `kickstart -k`, and shows phase/count/elapsed progress. Closing the GUI does not stop the helper; reopening attaches to persistent progress.

Use **取消检查** before atomic commit. Cancellation is cooperative and marks the SQLite run interrupted while preserving the prior active generation/checkpoint. During commit/report publication the UI says the run is finishing and no longer offers cancellation.

Raw `launchctl`, Unified Logging, and local JSONL logs remain developer/expert diagnostics only.

## 11. Inspecting results

Installed CLI:

```bash
CLI="/Applications/DailyDisk.app/Contents/Helpers/dailydiskctl"
```

Useful commands:

```bash
"$CLI" status
"$CLI" history --limit 14
"$CLI" report
"$CLI" verify
"$CLI" diagnostics
```

Paths are hidden by default. Explicit path output:

```bash
"$CLI" status --include-paths
"$CLI" report --include-paths
"$CLI" report --include-paths --json
"$CLI" report --run <run-uuid> --domain <container-uuid>
```

`report --json` requires `--include-paths` because report JSON contains reversible path bytes.

Reports are automatically written with detailed paths to the private directory:

```text
~/Library/Application Support/DailyDisk/Reports/<run-uuid>/
├── report.json
└── report.md
```

Strict CLI inspection may refuse access while the writer is active or while a WAL file is nonempty. Wait for the scheduled worker to finish and retry.

CLI exit status:

- `0` success / healthy verification
- `2` verification found an unhealthy database
- `64` usage error
- `65` corrupt or invalid data
- `66` missing database or report

## 12. Quick behavior test

After the opening baseline completes:

```bash
mkdir -p "$HOME/Downloads/DailyDisk-Test"
mkfile 2g "$HOME/Downloads/DailyDisk-Test/growth-test.bin"
```

Select **立即检查** in the app. After completion, inspect **历史**. For CLI regression only:

```bash
"$CLI" history --limit 5
"$CLI" report --include-paths
```

The report should attribute approximately 2 GB to the test path and its directory ancestors. Remove the test data afterward:

```bash
rm -rf "$HOME/Downloads/DailyDisk-Test"
```

A subsequent run should show the corresponding negative change.

## 13. Runtime data

```text
~/Library/Application Support/DailyDisk/DailyDisk.sqlite
~/Library/Application Support/DailyDisk/DailyDisk.sqlite.lock
~/Library/Application Support/DailyDisk/Reports/
~/Library/Application Support/DailyDisk/Logs/
~/Library/Application Support/DailyDisk/AlertState.json
~/Library/Application Support/DailyDisk/Control/
```

`Control/` is mode 0700 with atomic 0600 request/progress/cancel/summary files. Progress contains only fixed IDs, phases, timestamps, counters, and closed error categories—never paths or commands.

Operational logs and notifications do not expose full paths. Scheduled JSON/Markdown reports do contain detailed paths and are private user-only files.

## 14. Uninstall and reset

1. In DailyDisk → **设置 → 通用**, select **移除每日任务** (including pending-approval registrations).
2. If history should also be removed, use **设置 → 诊断 → 重置历史与基线** while the app is still installed; this performs lease-protected fixed-root cleanup.
3. Quit the app.
4. Remove the installed app (normally `/Applications/DailyDisk.app`; older/user installs may be in `~/Applications`).
5. Remove stale DailyDisk entries from Full Disk Access and Notifications in System Settings.

Deleting history removes the baseline and therefore the ability to explain changes relative to the previous run.

## 15. Troubleshooting

### The app says no report exists

- Reopen **概览** to reconnect to persistent scan progress.
- Open **设置 → 诊断 → 验证数据库** for explicit verification; verification waits while a writer is active.
- A committed scan with a missing report is recovered before a new scan.
- Use `launchctl print` or `dailydiskctl verify` only for expert troubleshooting.

### CLI says the database is being written or WAL is nonempty

The strict CLI refuses potentially stale inspection. Wait for `DailyDiskAgent` to exit and retry.

### Full Disk Access looks enabled but scanning reports opaque paths

FDA does not override POSIX/SIP restrictions. Review the report's unreadable count. DailyDisk preserves prior opaque inventory instead of treating it as deletion.

### The LaunchAgent is waiting for approval

Open DailyDisk → **设置 → 通用 → 打开登录项设置**, approve DailyDisk, then return to the app and refresh.

### Permissions disappear after rebuilding

The signing identity, bundle ID, or app path changed. Rebuild with the original persistent identity and reinstall to the same path, then authorize again if necessary.

## 16. Agent modification rules

When changing this repository, preserve these invariants:

1. Never advance an FSEvents checkpoint without a fully applied trusted fence.
2. Keep generation activation and checkpoint update in one atomic transaction.
3. Preserve the sign of reconciliation corrections.
4. Never map physical unattributed bytes to a fabricated path.
5. Do not scan both sealed System and Data namespaces.
6. Do not follow symlinks or unverified nested mounts.
7. Do not interpret opaque permission subtrees as deletions.
8. Do not put full paths in notifications, Unified Logging event names, default CLI output, or public log metadata.
9. Do not make the scheduled job resident or add a persistent failure retry loop.
10. Keep manual scans in `DailyDiskAgent`; the GUI may request/observe/cancel but must not become an inventory writer.
11. Keep Control files path-free, fixed-schema, owner-only, atomically replaced, and resistant to symlink/hard-link substitution.
12. Do not allow cancellation once atomic commit begins.
13. Do not weaken the persistent-signing requirement for installed use.
14. Do not edit an already published migration; add a new migration and migration test.
15. Keep tests synthetic: never commit a real inventory DB, report, username, certificate, or local path dump.

Before declaring work complete, run the commands in section 7 and update this file plus the relevant documents when installation, runtime behavior, schema, or user-facing commands change.

## 17. Simple UI and observable execution

The main window uses a sidebar with **概览 / 历史**, a daily-check status card, and a **设置** button that opens the settings sheet (**通用 / 通知 / 数据与存储 / 磁盘权限 / 诊断**). The visual style is "Graphite": neutral system surfaces with one indigo accent (`App/DailyDisk/Views/Theme.swift`), supporting light and dark appearance. The app icon (`Config/AppIcon.png`) is unchanged. Overview has one primary setup-aware action, placed in the window toolbar: permission guidance, enable daily checks, approval guidance, first check, check now, or explicit retry. Below the headline and composition card, the overview shows a bar chart of the last (up to 14) non-baseline physical deltas for the same storage domain, with the latest run highlighted and the cumulative sum; it is derived in the GUI from already loaded reports and is hidden with fewer than two such reports. History is a report list beside the selected report; path disclosure and JSON export are toolbar actions. Show feedback above results, never below a topology list. Full reconciliation is under **诊断 → 高级操作**. History reset has its own confirmation under **诊断**.

Both manual and scheduled work publish real progress and share cooperative cancellation. Show phase, counters, elapsed time, and last-update age; never invent a percent complete. Detect a stopped helper with stale progress and no writer after an observation grace period, without a persistent kickstart retry loop. Keep detailed paths hidden until session disclosure. The legacy GUI `--scheduled` writer is removed.

Control JSON uses whole-second ISO8601 timestamps; comparisons against in-memory dates must use that wire precision. Regression tests must include fractional timestamps and actual persisted progress, not only no-op trackers or integer epoch fixtures.

### Generation cleanup

A composite path/object lookup index and a generation-delete trigger remove canonical rows and paths in sets before removing objects. SQLite can otherwise prefer a generation-only lookup even when a more selective index exists; deleting a large failed/staging generation then repeatedly scans its entire path set. The trigger keeps foreign keys and transaction rollback intact, including protection of the active checkpoint. Regression coverage tests migration and cancels a 10,000-record staging generation while preserving the active baseline.

Overview refresh uses lightweight WAL-aware read-only queries. Complete database verification and table-size diagnostics run only via **设置 → 诊断 → 验证数据库** (or the strict CLI); opening the app must not trigger a full integrity scan or prevent recovery of a nonempty WAL. An unverified overview is never labeled healthy.

Copying sanitized diagnostics reuses the displayed snapshot or a lightweight read. Only explicit verification supplies integrity, report payload and table counts. A persisted writer-busy result must stop blocking manual scans and updates once the actual writer releases its lease. Accept a new terminal request even if a whole scheduled run happened between two GUI polls. Refresh the expiry marker, open ledger and storage usage when inspection results change.

On explicit verification before the first upgraded helper run, show **数据库待升级** for an older supported schema with matching migration metadata and successful SQLite integrity and foreign-key checks. Keep mismatched migration names visible as errors. Only the helper migrates. A failed payload verification must remain visible even when a recent report is undecodable.

Before removing the scheduled task or resetting history, recheck launchd and exclude pending requests, active requests, updates and live helpers under the Control lock and exclusive helper work lease. Stop requests require a specific cancellable request. For a confirmed reset, acquire the stable exclusive database lease before changing registration. Keep the final idle check, Control cleanup and root replacement together even when the task was already unregistered. Reset must work with undecodable reports. A successful reset clears the GUI's selection, disclosure and cached space usage.

Failed full scans publish `cleaningUpFailedRun` before deleting staging data. The UI must show safe cleanup, not stale file traversal or report publication, while that transaction completes.

Metadata operations retry `EINTR` with a bounded retry budget. Dataless directories are not materialized for inventory. Provider `EDEADLK` failures are recorded as `contentUnavailable`, included in unreadable coverage, and preserve prior opaque inventory just like permission-denied paths. Other I/O failures remain fatal rather than silently removing indexed content.

FSEvents callbacks are accepted as whole batches under one mailbox lock. Historical file-event IDs can arrive unsorted: consume every callback through HistoryDone and a synchronous native flush before sealing a cursor, rather than treating callback arrival order as journal loss. Flush work runs off the main/cooperative executor. HistoryDone is a control sentinel, not a filesystem event ID. UUID changes, dropped/wrapped events, buffer overflow, and IDs below the committed cursor still require recovery. Coalesced create/remove flags reconcile missing endpoints, distinct observed identities, and single-link replacements from current metadata; ambiguous shared inode aliases still require recovery. Regression coverage includes unsorted batches, a burst of real FSEvents, and single-link versus hard-link replacement.

Observed inode reuse may proceed only when the run overlay contains no surviving paths for the old identity; surviving aliases still force recovery. Subtree paging uses explicit lower/upper path bounds plus an exact descendant predicate so SQLite seeks into the path index rather than rescanning an entire generation for every changed directory. Tests retain adjacent names such as `cache-neighbor`, `cache.more`, and `cache0`.

Canonical attribution pagination uses a composite `(device_id, inode)` seek. Preserve this index range bound: an equivalent OR predicate can rescan the complete run prefix for every page. Multi-page coverage includes UInt64 inode boundary values stored as signed SQLite integers.

Cancellation cleanup can take several minutes for a large staging inventory. The GUI explicitly displays that it is waiting for temporary-index cleanup, including after reconnecting, instead of treating the absence of per-file updates as a stale scan. The stopped-helper watchdog remains active.

During atomic commit and report publication, the GUI shows that it is waiting for saving to finish. These phases do not produce per-file progress updates; a large first inventory may take several minutes to save, and cancellation remains unavailable.

Before full-generation orphan cleanup, the writer refreshes inventory-path statistics with `ANALYZE inventory_paths` and a 1,000-row-per-index analysis limit. Without statistics, SQLite can choose a generation-only scan for foreign-key cascades despite the composite identity index. A populated synthetic regression verifies identity-bounded child lookups. Statistics are SQLite-managed metadata; their refresh does not require a schema migration.

The opt-in million-row regression includes 128 staged deletions and an actual opening-generation commit, not just insertion and canonicalization. This exercises foreign-key cleanup and activation at realistic scale.

On restart, a persisted committing phase with a still-running SQLite scan is treated as an interrupted transaction, not committed-report recovery. The helper publishes non-cancellable failure cleanup, removes abandoned staging, and only then resumes inventory work for that request. Progress counters remain cumulative across recovery attempts. Ordinary cancellation remains forbidden during commit; cleanup is entered only after rollback or after the new helper owns the writer lease.

Overlay path queries keep the path table first with `CROSS JOIN` before looking up object metadata. This preserves path-range seeks even when only inventory paths have refreshed statistics. The million-row test also performs 32 narrow incremental subtree removals after activation, with a 10-second lookup budget to detect whole-object rescans.

Incremental accounting treats an object created and removed during the same replay as no net transition. A synthetic regression covers candidates with neither a baseline nor a final attribution, avoiding an optional-unwrapping crash. GUI polling preserves the immediate requesting state while a manual launch is still being submitted.

Incremental commit limits orphan cleanup to the sealed run’s candidate identities (both previous path identities and object mutations). Full-generation cleanup remains available for full scans. The million-row regression commits 32 incremental removals with a 10-second commit budget and verifies remaining object/canonical counts and checkpoint activation.

Incremental orphan cleanup reuses full-scan path statistics. It does not rerun ANALYZE: on the system SQLite, counting a WITHOUT ROWID table can still read its pages despite a bounded index sample.

### Notification process isolation

Manual and scheduled completion notification delivery runs in a short-lived process of the enclosing signed `Contents/MacOS/DailyDisk` executable. The internal `--deliver-notification` mode accepts a bounded encoded aggregate-only message, uses a prohibited activation policy, creates no SwiftUI scene or inventory writer, never requests authorization, and exits after delivery. The scan helper waits at most 15 seconds; denial, launch failure, timeout, or a child framework crash is caught as notification-unavailable and cannot prevent report/task completion. Production completion notices do not use alert cooldown; threshold conditions are merged into the single completion summary. The internal `--notification-status` mode reads authorization without sending or requesting permission. The GUI bundle identifier/signature/install path remain unchanged.

Do not instantiate the system notification center from the bare `DailyDiskAgent` helper: macOS can raise an Objective-C assertion that Swift `catch` cannot handle. `NotificationManager` lazily checks for an app bundle before accessing the center; unsupported processes return an error.

### Growth chart interpretation

Opening a notification revokes disclosure before lookup. Only a successful lookup navigates to history. A selection beyond the loaded page appears separately above recent reports until pagination reaches it. Never use that extra row as the paging cursor or as an adjacent trend point. Reveal the row immediately in an inactive window, where AppKit can suspend animations. Check the actual macOS list selection and scrolling with `DAILYDISK_RUN_GUI_TESTS=1 swift test --filter historyListVisibility` in a graphical session.

**查看完整报告** and the trend chart select a specific run and storage domain before entering history. The sidebar retains the previous selection. Keep the first and last date ticks visible in narrow windows and preserve every hit region. Group multiple reports on the same local day without merging their identity. The report header reads only the expiry marker before the user opens the paginated ledger. Never infer expiry from the current preference or report age.

Double-clicking a trend column (including its date label and plot whitespace) opens the exact report by run/domain identity in history, not merely a matching date. History reveals the selected row with a short scroll animation and a brief entrance transition; Reduce Motion disables these animations. Single clicks retain their existing behavior, and entering history hides paths. Each chart report also exposes an accessible open action.

Disclosed path summaries use PathDisclosureView: non-selectable two-line buttons open a bounded native popover with selectable full text and a copy action. Preserve Graphite styling, brief Reduce Motion-aware animation, and scroll long content within the popover. Revoke popovers when paths are hidden or reports change; do not expose paths through hidden-state accessibility or tooltips.

The overview trend supports pointer inspection by scan column: highlight the selected bar in adaptive soft lemon yellow (resting positive bars blue, negative bars gray) and show a compact report time and signed physical delta in a compact pointer-adjacent overlay with edge avoidance and no reserved layout space. Respect Reduce Motion and retain per-bar accessibility values. History path disclosure uses a text-and-icon status button: eye.slash means currently hidden, eye means currently visible; disclosure confirmation remains required. History path visibility is shared across report selections only while browsing history; switching between history and overview resets it to hidden. Notification-linked reports also start hidden. Do not persist disclosure across app launches.

Overview and report details list up to five direct growth entries and five direct release entries. Direct net path deltas and synthetic ancestor rollups have separate top-ten rankings: ancestors must never consume direct-path slots. Direct paths include directory metadata and may legitimately overlap. Rows are scaled only to the largest displayed entry; neither the top five nor the top ten is the complete change list. Report details show net growth/release path counts, separate overlapping directory-descendant summaries, and an on-demand, 100-record seek-paginated ledger view with growth/release/logical-only filters. Pages contain ordinary non-baseline records, may include repeated paths, and are not an I/O audit log. Reset paging state across report changes and keep every path hidden until session disclosure, including move endpoints and accessibility text.

New report JSON has optional `pathRanking`; absent means legacy mixed ranking. Read the durable schema 10 ranking supplement first. Until the helper has prepared it, the GUI can rebuild from a complete published ledger and cache at most 32 legacy reports in memory. Never derive an empty or partial ranking from expired details. GUI reads never migrate the database or rewrite historical reports. GUI JSON exports include the corrected bounded summary, not the entire ledger. Paginated reads seek through `(run_id, sequence)` with short-lived WAL-aware connections; no persistent detail table or offset scan. Preserve directory-growth notification thresholds using the separate rollups.

Unattributed APFS space never becomes a source row. The space composition card shows `physical delta = net file delta + unattributed delta + DailyDisk overhead`; its proportional bar appears only when all non-zero parts share one sign. Fixed system-directory descriptions appear only after session path disclosure.

Darwin `dev_t` is a signed 32-bit bit pattern. Persist device identities by zero-extending `UInt32(bitPattern: st_dev)` and reconstruct native FSEvents device IDs using the same bit pattern. Direct `UInt64(st_dev)` conversion can trap on mounted volumes with negative device IDs, including hosted macOS runners. Positive stored identities are unchanged; regression coverage includes both signed boundaries and rejects values wider than 32 bits.

### Bounded overlay paging and opaque preservation

Full reconciliation pages the base inventory and run overlay independently by raw path bytes before merging at most two bounded candidate pages. Keep subtree bounds, tombstone exclusion, and object-overlay resolution inside the appropriate branch; an outer LIMIT over an unbounded UNION can repeatedly scan/sort the entire remaining inventory. Both opaque preservation and full inventory diff depend on this pager. Mutation paths drive object lookups with CROSS JOIN.

Opaque roots are deduplicated and reduced to disjoint subtrees before reading. Only those path ranges are copied, in transactions of at most 1,024 records. Each transaction invalidates the destination seal before publishing progress; cancellation between batches leaves the active baseline/checkpoint unchanged. Do not skip unreadable history or advance an untrusted FSEvents cursor to avoid a recovery scan.

The cancellable `preservingOpaqueInventory` phase separates history preservation from file traversal. `preservedPaths` and `processedOpaqueRoots` are cumulative, path-free progress counters; missing fields from old progress files decode as zero. Update GUI and helper together and restart the GUI on upgrade because old binaries do not understand the new phase/fields. Temporary identity counters finalize their statements and close SQLite before deleting their private files.

### Space maintenance

Retirement timestamps and a maintenance record track cleanup eligibility. Retirements are stamped at activation; idle cleanup waits for replacement report publication and absence of running/staging/overlay or pending-report recovery work. Keep the latest retired generation for 24 hours; older ones may be pruned after replacement publication. Generation cleanup preserves active/checkpoint references, historical reports, ledger and samples. Cleanup runs before new work and after report publication, outside activation; expiry does not wake a resident process.

The `reclaimSpace` Control action runs only in DailyDiskAgent. Routine automatic evaluation uses >1 GB freelist, >25% free pages, and seven days since the last attempt. Manual requests bypass thresholds only. Native VACUUM preflights two database sizes plus 1 GB reserve, uses the existing writer/stable leases, and never swaps database files. Persist a maintenance marker, bracket compaction with integrity/FK/basis checks, and verify interrupted maintenance before further work. A resumed manual request requires explicit retry after verification. Do not alter past overhead/physical sample boundaries.

Cleanup, compression and verification use non-cancellable Control boundaries and truthful phase-only UI; automatic maintenance returns to cancellable scan preparation afterward. `maintenanceCompleted` has zero completed domains and no report IDs. Upgrade GUI/helper together and restart the GUI for the new action, phases and categories. Settings reads allocation/freelist explicitly; normal GUI polling must not run dbstat, table counts or integrity scans.

### Schema 9 upgrade and remounts

Use the current mount device for native operations. For unchanged internal Data volume UUID and topology, resolve the committed root's inventory device with an indexed lookup, even after a no-op registration. Normalize validated observations before full comparison, staging, incremental updates, subtree reconciliation and surviving hard-link refresh. Never weaken mount, journal, inode or topology checks.

Migration 009 queues pre-upgrade successful full runs. Automatic helper maintenance precedes the daily due gate. The remount repair may remove only an exact, zero-net pair of ordinary snapshot additions and removals from a published run with a verified root device change. Require the same volume, raw path, inode and both sizes. Never erase pending report inputs, recovery corrections, unrelated details, reports, samples or checkpoints. Commit deletes and both sequence cursors together. Keep the one-time compaction request through low space or interruption until verified success. See Docs/Database.md for scope and retry rules.

New object transitions use versioned compact JSON arrays in `change_ledger.payload_json`. Both readers must also support full legacy change objects. Preserve report JSON, raw byte paths, unsigned identity values and signed delta validation. Package the new SQL resource with the GUI, helper and CLI.

### Schema 10 and report detail retention

Migration 010 adds only per-report metadata. The helper preserves the published payload and creates missing direct/ancestor rankings from trusted ledger data after remount repair. Validate report identity, dates, signed accounting, summary digest, domain and publication before expiry. Respect pending publication and inventory recovery pins. Only the helper may delete expired change rows, in batches of at most 2,048. Commit the original lifetime with the first deletion and hide all partial pages from that commit onward. A later invocation must finish an already started report even if the user has since chosen permanent retention. Do not alter historical accounting, samples, checkpoint, notices, or the active inventory.

In **设置 → 数据与存储**, offer 7, 14, 30, 90, 180 days and permanent retention. Only a new database defaults to 30 days. Missing preferences with existing runs and invalid preferences authorize no new expiry. Store preferences in private, versioned Control/detail-retention.json. Confirm shorter lifetimes and reject changes during pending/active requests. Keep the newest report per domain, permit access beyond the first 30 reports, and distinguish expired pages from empty filters. SQLite free pages remain reusable until normal compaction. See Docs/Database.md and Docs/Testing.md for the full contract and stress tests.

### Compact inventory

Production inventory now uses integer generation/volume keys, immutable parent/name nodes and a generation-local full raw-path ordering table. The three legacy inventory names are read-only compatibility views; write compact tables directly with batch-scoped prepared statements. Preserve statement reset on error and discard cached IDs across rollback. Full sealing audits ordering completeness/equivalence; incremental sealing audits candidate identities only. Explicit verification and maintenance audit retained inventory. Idle node collection uses a bounded leaf queue, not repeated full-tree sweeps. See Docs/Database.md.

Incremental attribution must join `hybrid_generations` and `hybrid_objects` directly using the integer generation key plus `(device_id, inode)`. A LEFT JOIN against the `inventory_objects` compatibility view can materialize the complete generation for every surviving candidate. Preserve outer-join behavior for newly created objects. Both per-identity and streamed overlay attribution use this rule. Path-mutation accounting likewise joins compact ordering/path/volume tables by the candidate path, avoiding a generation-wide materialization of `inventory_paths`. The million-row workload must include surviving modifications, new objects, renames and hard links; deletion-only increments bypass the expensive branch and cannot validate its performance.

### Daily full persistence

Changed old values are retained in recovery tables without copying the complete inventory. Subsequent daily full scans compare 1,024-record batches with 256-path prefetches against the current baseline plus run overlay; unchanged objects/paths/order/canonical are reused. Metadata-only changes stage/apply object values without path mutations or live canonical rewrites. Preserve hard-link observation order across batches. Exact sparse seen bits mark existing node IDs, never every row's last_seen; payload is capped at 64 MiB plus map overhead. Incomplete/failed comparisons cannot seal and must restart.

Deletion detection pages by generation/path ID and excludes opaque raw-byte subtrees. `comparingInventory` is a new cancellable Control phase, requiring GUI/helper upgrades together. E0–E1 compensation updates the same difference overlay. Full ordering auditing reads the base; canonical/ledger work is identity-bounded. Preserve the explicit mutation object index/range in canonicalOverlayPath: high-churn testing found target-prefix scans became quadratic.

Commit atomically stores changed old values, applies candidate mutations/canonical rows, writes signed ledger/samples and advances the checkpoint while retaining the generation ID. All in-place incremental commits also preserve old values so retained history stays reconstructable. Retention removes only expired published version prefixes and pins referenced generations; version order must remain safe across clock reversal. Do not delete historical reports, reset inventory, weaken durability or retain long-lived WAL readers as a write optimization. See Docs/Database.md and Docs/Testing.md for design and regression gates.

## Repository hygiene

Keep current architecture, operational instructions and reproducible synthetic tests in Git. Keep machine-specific measurements, investigation timelines, installation transcripts and optimization working plans under ignored `.local-notes/`. That directory is optional local context, never a required build/test dependency. Do not publish private runtime data. Keep reusable production probes and regression fixtures even when their names include “probe” or “prototype”.

## Remaining validation

- Observe natural cross-day history expiry and cleanup; synthetic timing is not a device-wear guarantee.
- Preserve high-churn, opaque-subtree, hard-link, interruption and disk-full recovery coverage when optimizing writes.
- Keep fresh-Mac/Intel and signed permission/notification acceptance separate from automated test results.

Inventory deletion detection uses an in-memory opaque path index: exact raw-byte roots plus merged descendant intervals, queried by binary search. Preserve slash boundaries and non-UTF-8 bytes; a neighboring name may sort between a root and its descendants, so a predecessor search over root names alone is incorrect. This index changes no persistence or opaque-preservation semantics.

For configured release builds, use Check for Updates; scan blocking and prior task preference restoration are automatic. For manual/source replacement, finish scans, select Settings → Diagnostics → Advanced → 暂停运行以手动替换应用, quit the GUI and close CLI inspections. Rebuild with the original signing identity, then reopen and select 恢复运行. The installer validates signatures, refuses active/registered workers and restores the previous app on replacement failure. See Docs/Installation.md for interruption recovery and database rollback limits.

### Version metadata and update preparation

Product.json in DailyDiskCore/Resources is the shared version, source build number and minimum OS source. Packaging replaces Info.plist placeholders; embedded CLI build-number reads the enclosing app's build number. RELEASE_BUILD=1 requires explicit BUILD_NUMBER greater than explicit PREVIOUS_BUILD_NUMBER (0 for first release); this local validation does not yet verify remote release history or perform notarization.

Software Update offers Check for Updates and shows recovery/Resume when paused. Manual preparation (暂停运行以手动替换应用) lives under Diagnostics → Advanced; it is not a necessary step for Sparkle updates. Preparation refuses active helpers/writers or queued/active requests, durably saves the original enabled state, blocks new requests and unregisters the task. Helpers hold a shared update-work lease for their entire invocation; marker publication requires exclusive admission under the Control lock. Update state is fixed-schema, private and atomic. Never expire it on a timer. Restart presents explicit recovery; only restore a task that was previously enabled, and surface required system approval. Restoration and preparation share the source installer's private Control/.installation.lock flock; the source installer also holds the helper's .update-work.lock exclusively. Never unlink these files while held. A legacy application-directory lock still requires inspection, not automatic removal. Upgrade GUI/helper together; older binaries do not enforce this gate.


### Sparkle integration

Explicit ad-hoc development bundles use development-only disable-library-validation entitlements; persistent/distribution bundles keep validation enabled and require an Apple signing identity with a Team ID. Only the foreground app links pinned Sparkle 2.10.0. Packaging embeds the framework, preserves symlinks and signs its nested code inside out. No helper/CLI dependency, automatic downloads/installations or system profiling. Builds leave updates disabled unless DAILYDISK_UPDATES_ENABLED=1 supplies an HTTPS SPARKLE_FEED_URL and 32-byte base64 SPARKLE_PUBLIC_ED_KEY. Never embed private keys. Only application archives are accepted, with pre-extraction signature verification enabled.

Daily automatic checking ships in 0.2.6 build 21; published 0.2.5 build 20 and older archives remain manual-only. It uses Sparkle's information-only probe, not its automatic UI/download scheduler. Default on, it attempts once per local calendar day while the GUI process is running; startup/activation/wake and a 15-minute in-process timer evaluate eligibility. A quit app catches up on next launch. Persist the attempt before networking so offline restarts do not retry continuously. Skip checks while an update cycle or update preparation is active. Failures remain silent and retain a previously discovered version; a successful no-update result clears it. Store only a bounded version/build hint in UserDefaults, scoped to the installed build/feed/key/OS; it is never authority to install. No scan database, helper schedule, system notification or unread-report badge changes.

Overview scan and Download Update labels use a resizable aspect-fitted Image in the same 16-point square to prevent native toolbar symbol scaling differences; keep text/control sizing independent. Overview places a secondary Download Update button before the scan action only when an applicable update is known; General settings exposes the same action and the daily-check preference. Keep the Overview toolbar update button visible but disabled during scans (including startup, cancellation and saving) or helper activity; explain the reason through help and accessibility. Restore availability after the helper exits. Settings uses the same disabled reason. Unresolved installation state also disables the action. Its explicit consent applies once to the displayed build: revalidate through Sparkle and pass through the existing preparation gate before downloading. A changed target or resumed installation uses standard confirmation. Probe completion must never dismiss settings, invoke manual presentation restoration or cancel/restore an installation gate. Keep manual Check for Updates available independently of daily throttling.

The standard user driver gates the Install response before download/extraction: pause scans, unregister the daily task, persist source/target builds, then let Sparkle proceed. Download cancellation before extraction restores the previous task setting. Once extraction starts, or after resuming a persisted installation, retain the gate across errors and exit because the external installer can survive the GUI. Only the expected target build may restore scheduling; old-build manual restoration is disabled. Failed post-extraction installs require retrying the pending update or expert recovery after proving the installer is gone; never infer safety from sessionInProgress, an elapsed timer, or app restart. Source installation rejects a pending Sparkle marker. Keep signed two-version update, permission continuity and install-on-quit acceptance as explicit release gates.


### Installed identity acceptance

Keep rollback/test copies archived rather than leaving multiple runnable bundles with the production identifier registered in Launch Services. Preserve the canonical install path and designated requirements, not merely Team ID. A separate development build also requires separate task identity and runtime data. When investigating permission loss, distinguish a disabled macOS FDA switch from a heuristic probe failure; validate access across actual app restarts. Use per-app permission recovery only with the user's explicit regrant. Verify helper launch and progress after registration; enabled status alone does not prove a usable job. Never globally reset TCC/BTM or weaken signing enforcement to recover one application.

### Update presentation and installation locations

Before starting a manual Sparkle check, dismiss the settings sheet and continue only after SwiftUI's onDismiss callback and AppKit detachment of the captured sheets (observe didEndSheet; no fixed delay). If the check reports no update, restore settings only if it was open before checking, and only after Sparkle's acknowledgement/cycle completion. Menu checks from a closed settings window must not open one. Both initial/resumed Install and the final Install and Relaunch response pass through settings dismissal; prevent reopening settings once final installation is proceeding. Do not force-terminate the GUI or use a fixed delay as proof of sheet dismissal. Test callbacks for exactly-once behavior and settings reopened during download. Signed build 13 → 14 acceptance covered both standard installation locations under the same administrator account, including automatic relaunch, prior task restoration, permission continuity and history retention; this does not prove fresh-Mac or standard-user authorization behavior.

Source installation defaults to /Applications. --debug selects Debug compilation and ~/Applications; --user selects ~/Applications without changing compilation. Explicit INSTALL_DIR is supported but must not conflict with --debug/--user. Sparkle updates the running bundle in place. Preparation/restoration use private Control locks rather than requiring write access beside the app. Sparkle handles authorization for protected application replacement; source installation fails with actionable guidance if the destination is not writable and rejects sudo. Duplicate production apps in the two standard directories are rejected. Runtime data/tasks remain per-user. Update preparation and final install check other user launchd domains conservatively; shared-app updates with other logged-in users are unsupported, and users must not start another login session during installation. Permission authorization/cancellation on a standard-user Mac remains a separate real-machine acceptance gate.


### Public distribution and update maintenance

The canonical source and release repository is `Nu1sance/DailyDisk` (MIT). GitHub Pages serves `https://nu1sance.github.io/DailyDisk/appcast.xml` and `https://nu1sance.github.io/DailyDisk/testing/appcast.xml` from the isolated `gh-pages` branch. Enclosures download from this repository's Releases. Keep existing feed URLs and the Ed25519 key stable so installed clients continue to update. Stable 0.2.1 build 16 is notarized and stapled. Both feed URLs currently publish the same stable-only inventory: released builds through 16 embed the original testing URL, so retain that URL as a compatibility feed and update both atomically in one gh-pages commit. Do not publish experimental releases to this legacy testing feed. Future stable packaging should embed the canonical /appcast.xml URL; a future opt-in preview channel requires a distinct URL. Do not equate a public repository, Developer ID signature, or Sparkle signature with Apple notarization. Homebrew Cask is available from Nu1sance/homebrew-tap starting at 0.2.2 build 17; universal/Intel releases are not yet provided.

When relocating release assets, preserve archive bytes, verify SHA-256 and Sparkle signatures, and test unauthenticated downloads before removing the old hosting repository. Never overwrite an existing build with different bytes. Source commits may be newer than the latest packaged release; document this distinction. Release archives carry public signing information; private signing keys remain outside Git. Local acceptance records, databases, rollback archives and investigation plans belong only in ignored `.local-notes`.

Update coordination explicitly releases the installation lease in each operation's defer block. Do not rely solely on ARC/deinit: async frames may retain the wrapper past the operation and cause the next operation to report installationInProgress. Release is idempotent and regression-tested while retaining the wrapper. The source installer's launchd-domain parser coerces UID strings to numbers before comparing against the human-user threshold; system service users must not be mistaken for concurrent human logins.

Runtime data stays under each user's Application Support directory in either installation location; changing the app location within one account does not require a database migration. Keep backup/rollback work separate from normal updates, and never delete a user's backup merely because installation succeeded. Notarization and local Gatekeeper/stapler validation passed for build 16. Standard-user authorization/cancellation and clean-machine installation acceptance remain separate distribution gates.


Stable release 0.2.1 uses the existing v0.2.1 source tag with packaging BUILD_NUMBER=16 (source commit fb6add0). Keep the previously published build 15 archive immutable; release notes must clearly identify build 16 as the notarized download. Upload and verify final stapled ZIP/DMG bytes before publishing their appcast. Use the ZIP enclosure for Sparkle, retain the established Ed25519 public key, and verify unauthenticated downloads against SHA-256 and the feed signature. Promote the GitHub Release out of prerelease and mark it latest. Never patch the embedded feed URL or any signed bundle contents after notarization; doing so requires a new signed build and notarization.

### Homebrew installation coordination

Native-command integration uses an installer-only Cask generated by Scripts/Homebrew/render-cask.py. Check the [published Cask](https://github.com/Nu1sance/homebrew-tap/blob/main/Casks/dailydisk.rb) for the build and ZIP digest available through Homebrew. Preserve standard brew commands. No app artifact may mutate the app outside ExternalAppTransaction. Omit auto_updates; receipt-based downloads can be redundant after Sparkle updates, but signed actual-build checks must prevent downgrade. Never write Homebrew receipts manually.

Hold installation and exclusive work leases across all synchronous in-process mutation and recovery. Never delegate copying/removal to children. Durable v2 externalInstalling/externalRecoveryRequired blocks scans, ordinary Resume, Sparkle and source installation. Only validated filesystem recovery under both leases may resolve it; postflight, elapsed time and GUI restart cannot. Restore a signed previous app if replacement did not finish, or retain the verified target and finish cleanup. Preserve original task preference and explicit Resume after replacement; initial installation has no task to restore. Unknown signatures and missing upgrade copies stay blocked.

Homebrew uninstall callbacks during upgrade/reinstall are no-ops; only explicit removal deletes the app. Classify same-user native process ancestry with known standard brew.rb paths/commands, not environment or skip flags. Headless Caskroom modes must not instantiate NSApplication or register a staged GUI. Keep both supported app destinations, duplicate/user-session guards, no sudo runtime, and history-preserving uninstall.

Retain synthetic admission/Resume races, real native Brew lifecycle tests and SIGKILL transaction recovery tests. See Docs/Homebrew.md. Local probes are not notarized releases: do not put them into quarantined downloads or ask users to override Gatekeeper. Separate lifecycle tests from signed/publication acceptance. Never adopt a production receipt, app or database in synthetic tests.

Stable 0.2.3 build 18 introduced direct-path rankings and ledger paging. Its historical publication was signed, notarized and stapled, with the canonical stable feed embedded. At that release, stable and compatibility feeds published build 18 while retaining builds 17 and 16. This release separates direct-path rankings from ancestor summaries and adds read-only ledger paging and legacy GUI ranking reconstruction; database schema and accounting remain unchanged. The Tap downloads the same immutable ZIP as Sparkle. Public archive SHA-256, Developer ID integrity, stapled ticket and Gatekeeper assessment are separate from automated tests. No production installation or database is replaced by release validation.

### Packaged resource lookup and control diagnostics

Packaged GUI/helper/CLI resolve SwiftPM resource bundles from the enclosing app's Contents/Resources. Never evaluate Bundle.module's absolute development fallback inside a packaged app, even when resources are missing. Source SwiftPM execution retains that fallback. Installed product display uses Info.plist; missing metadata must not crash Settings. Missing packaged migration resources throw a store error without silently using developer files. Keep synthetic GUI/helper resource-layout and missing-resource regressions.

Control initialization failures retain their closed category/numeric error code instead of being discarded by try?. Diagnostics displays the most recent initialization/request/launch/observation/update-state/registration failure and copies it even when database inspection fails. Never include arbitrary error descriptions, paths, NSError domains or decoding context. These diagnostics do not prove the cause of an unobserved remote helper failure. Cross-machine DMG/Homebrew installation remains the release acceptance route; no additional isolated-installation acceptance workflow is required for this repair.


Stable 0.2.4 build 19 publishes the packaged-resource and control-diagnostics repair as Developer ID signed, notarized and stapled ZIP/DMG archives. At that release, both stable and compatibility feeds published build 19 while retaining 18/17/16; Homebrew uses the identical final ZIP. Users whose old Settings crashes should initiate Check for Updates from the application menu. No schema reset or scan is required by the update. Public artifact validation is separate from the outstanding affected-machine runtime acceptance.

### Completion notifications and badges (0.2.5 build 20)

Manual and scheduled successful terminal summaries feed CompletionNotificationCoordinator after report publication and task cleanup. The next natural helper start recovers the saved-summary/enqueue window; GUI polling never sends completion banners. Cancelled/failed/skipped/maintenance-only work does not enqueue. Production no longer invokes the separate scheduled AlertCoordinator; existing threshold evaluation contributes aggregate warnings to the completion summary, with no 24-hour suppression. First baseline notices never claim existing data is growth. Numbers come from the published report and exact run's storage sample.

Control/notifications.json uses the existing owner-only atomic file and cross-process control lock. Its versioned closed schema holds preferences and bounded UUID sets: at most 1,024 recent known/read/unread reports, and only the newest pending notice (no historical notification storm). Defaults: completion banners on, sound off, badges on, subject to system authorization including .badge. Viewing a history report marks only that report read, even if viewing raced enqueue. Overview polling alone does not mark read. All-read and badge-only modes are explicit settings. Reset clears inbox/receipts and retains preferences. No inventory DB migration or repeated filesystem scan is involved.

Delivery claims a pending ID before the external OS call, uses a stable report notification ID, and never retries failed/claimed delivery in a resident loop. A crash after claim may lose a banner; this is at-most-once attempt semantics, not an exactly-once delivery guarantee. The unread inbox remains authoritative. Badge counts are re-read by the child before/after submission to reconcile GUI acknowledgements. OS submission is not proof of visible presentation: badge, alert and sound permissions and Focus are independent system decisions. Notification failure does not invalidate scan success.

The interactive GUI installs a notification delegate before launch completes, supports foreground presentation and routes validated report UUIDs on click, including cold launch/closed-window reopening. It never trusts a path or arbitrary command in userInfo. Reading a notification-linked report still hides paths. Bare SwiftPM executables must not instantiate the system notification center. Keep native permission, banner/badge and cold-launch acceptance separate from synthetic tests; test the signed app at its canonical installed path without running a real scan just to test notification display.

Stable 0.2.5 build 20 packages completion notifications and unread-report badges with the existing Developer ID, canonical stable feed and Sparkle public key. Publish the same final stapled ZIP to both stable/compatibility feeds and Homebrew; retain older enclosures. Native notification presentation and click/permission acceptance remain distinct from package notarization and synthetic tests.


At build 20 publication, v0.2.5 provided notarized/stapled ZIP and DMG plus SHA-256 checksums; both feeds published build 20 and the Homebrew Tap used the same final ZIP. Public downloads are hash/signature/ticket checked separately from CI. Notification presentation, permission prompts and click routing on affected user machines remain runtime acceptance work; publication does not imply a local production installation or a new scan.


### Silent update discovery release (0.2.6 build 21)

Stable v0.2.6 packages daily informational update checks and the approved 16-point toolbar symbols. ZIP and DMG are Developer ID signed, notarized and stapled; both compatible appcasts and the Homebrew Tap use the same final ZIP while retaining old releases. Local 359-test results, release configuration/installer checks, source CI and public archive hash/signature/ticket checks passed. Real two-version acceptance of the new direct-download route, permission continuity and cross-midnight behavior remains separate from those results. Publication does not replace the local production app or start a scan.


### Path disclosure release (0.2.7 build 22)

Stable v0.2.7 packages bounded full-path selection/copy popovers for disclosed overview and history rankings. App and DMG are Developer ID signed, notarized and stapled. Stable/compatibility feeds and Homebrew use the same immutable final ZIP. No schema or scan-policy change is included. Local serial tests passed (359); the first parallel run had a real FSEvents burst-delivery assertion failure, retained in local release evidence. Package validation does not establish fresh-machine visual/accessibility or permission acceptance. Publication does not replace the local installed application.


### Update availability while tasks finish

A discovered update stays visible in the overview toolbar. During scans, saving, helper shutdown or installation preparation, its button is disabled and an enabled outer hover target supplies a native help tooltip explaining the wait; the same reason is available to accessibility. Sparkle cycles also disable the button with an explanation. The installer retains its existing final safety checks.

GUI progress polling continues rate-limited helper status checks after the Control request disappears, until the helper is confirmed stopped. A failed status probe preserves the previous running state and retries on a later ordinary GUI poll. Once stopped, idle polling does not repeatedly invoke launchctl. This only observes the helper; it never launches or retries scans. Regression coverage includes terminal progress before actual process exit, throttled checks, and stopping probes after exit.

### Opaque directories during event catch-up

Full-scan catch-up and manual incremental subtree rescans tolerate `EACCES`/`EPERM` and provider `EDEADLK` as explicit opaque coverage, including failure to open the requested subtree. Never pre-delete a subtree before scanning it. Reconcile observed records into the existing run overlay, then remove only unseen records outside recorded opaque roots. Preserve this run's latest known records, not merely the previous committed baseline. New unreadable directories may contribute stat-readable metadata, but never invented descendants. Changed directory identities with unreadable descendants remain fatal; do not graft old children onto a replacement directory.

Subtree reconciliation skips unchanged inventory writes. Seen path keys remain in memory up to 4,096 keys/1 MiB, then spill to a private disposable SQLite file; the file is closed before removal. Inventory paging and mutations remain bounded. A small subtree's unreadable percentage is not a full-volume coverage failure; the absolute unreadable limit, complete opaque diagnostics, hard I/O errors, mount/symlink rules, cancellation, journal identity and trusted event-fence checks still apply. Full-volume coverage limits are unchanged.

Full-scan commit/report coverage includes opaque paths discovered during catch-up. Preserved values are last-known observations, not proof of current allocation; changes inside unreadable regions remain unknown until a later successful scan. Advancing a trusted event cursor does not make these regions readable, so the next daily full scan remains the backstop even without another event. No schema change is needed. Regression coverage includes real permission loss after traversal, partial subtree denial, permission restoration, same-run overlay preservation, replacement ambiguity, failure/cancellation rollback, adjacent path names, and bounded spill with zero unchanged inventory mutations.


Stable 0.2.10 build 25 packages opaque catch-up reconciliation with unchanged schema and daily scan policy. App and DMG are Developer ID signed, notarized and stapled. Stable/compatibility appcasts and Homebrew use the same immutable ZIP while retaining older feed entries. Local automated tests and installer/configuration checks passed; real next-day scan timing and fresh-machine permissions remain separate runtime acceptance. Publication does not replace the local production app or start a scan.
