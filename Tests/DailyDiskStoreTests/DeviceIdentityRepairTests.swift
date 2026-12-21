import DailyDiskCore
import Foundation
import Testing

@testable import DailyDiskStore

/// Write the schema 8 ledger shape through a separate connection, including
/// duplicate fields that a current writer would no longer store in payload_json.
func legacySnapshot(
    _ fixture: StoreFixture, baseline: BaselineResult, newDevice: UInt64 = 41, count: Int = 4,
    includeRealChanges: Bool = false, generatedAt: Double = 42
) throws -> ReportCommit {
    let db = try SQLiteDatabase(url: fixture.databaseURL)
    let run = ScanRun.ID()
    let volume = fixture.volume.id
    let sample = try fixture.sample(usedBytes: 500_000, at: 40)
    let changes = try db.transaction {
        try db.execute(
            """
            INSERT INTO scan_runs(id,kind,reason,status,started_at,finished_at,inventory_completed_at)
            VALUES('\(run.rawValue.uuidString)','full','dailySchedule','succeeded',30,40,41);
            INSERT INTO storage_samples(run_id,storage_domain_id,sampled_at,capacity_bytes,used_bytes,available_bytes)
            VALUES('\(run.rawValue.uuidString)','\(sample.storageDomainID.rawValue)',40,1000000,500000,500000);
            """)
        let row = try db.prepare(
            """
            INSERT INTO change_ledger(run_id,volume_id,kind,source,path_before,path_after,
              logical_delta,allocated_delta,classification,payload_json)
            VALUES(?,?,?,?,?,?,?,?,'ordinary',?)
            """)
        let encoder = JSONEncoder()
        var changes: [ChangeRecord] = []
        for adding in newDevice < fixture.volume.deviceID ? [true, false] : [false, true] {
            let device = adding ? newDevice : fixture.volume.deviceID
            for index in 0..<(count + (includeRealChanges ? 4 : 0)) {
                let ordinal = index - count
                let path: RelativePath
                switch index {
                case 0: path = .root
                case 1: path = try RelativePath(validating: Data([0x61, 0xff]))
                default: path = try RelativePath(validating: ordinal == 2 && adding ? "moved" : "file-\(index)")
                }
                let size = try FileFootprint(
                    logicalBytes: ordinal == 0 && adding ? 101 : 100,
                    allocatedBytes: ordinal == 1 && adding ? 8192 : 4096)
                let change = try ChangeRecord(
                    runID: run, volumeID: volume,
                    objectIdentity: FileIdentity(
                        volumeID: volume, deviceID: device,
                        inode: UInt64(index + (ordinal == 3 && adding ? 3 : 2))),
                    kind: adding ? .snapshotAddition : .snapshotRemoval,
                    pathBefore: adding ? nil : path, pathAfter: adding ? path : nil,
                    effect: .objectTransition(before: adding ? nil : size, after: adding ? size : nil))
                changes.append(change)
                try row.reset()
                try row.bind(run.rawValue.uuidString, at: 1)
                try row.bind(volume.rawValue, at: 2)
                try row.bind(change.kind.rawValue, at: 3)
                try row.bind(change.source.rawValue, at: 4)
                try row.bind(change.pathBefore?.bytes, at: 5)
                try row.bind(change.pathAfter?.bytes, at: 6)
                try row.bind(change.logicalDelta, at: 7)
                try row.bind(change.allocatedDelta, at: 8)
                try row.bind(encoder.encode(change), at: 9)
                _ = try row.step()
            }
        }
        return changes
    }
    let report = try DailyReport(
        runID: run, generatedAt: Date(timeIntervalSince1970: generatedAt), storageDomainID: sample.storageDomainID,
        accounting: SpaceAccounting.summarize(
            changes: changes, scope: fixture.scope, previousSample: baseline.sample, currentSample: sample),
        reconciliation: nil,
        coverage: ScanCoverage(
            visitedPathCount: 10, indexedObjectCount: 10, unreadablePathCount: 0, transientErrorCount: 0),
        largestGrowth: [], largestShrinkage: [], diagnostics: [])
    return try ReportCommit(
        runID: run, scope: fixture.scope, changes: changes, previousStorageSample: baseline.sample,
        currentStorageSample: sample, previousOverheadSample: nil, currentOverheadSample: nil, report: report)
}

@Test(
    "Schema 8 upgrade waits for publication, preserves real changes and automatically reclaims empty pages",
    arguments: [UInt64(41), UInt64(43)])
func repairPublishedRemount(newDevice: UInt64) async throws {
    let fixture = try await StoreFixture(schemaVersion: 8)
    defer { fixture.removeFiles() }
    let baseline = try await establishBaseline(in: fixture)
    try await publishBaseline(baseline, in: fixture)
    let commit = try legacySnapshot(fixture, baseline: baseline, newDevice: newDevice, includeRealChanges: true)
    let db = try SQLiteDatabase(url: fixture.databaseURL)
    #expect(try db.scalarInt64("PRAGMA user_version") == 8)
    #expect(try db.spaceUsage().removedDevicePairs == 0)
    try await fixture.store.prepare()
    #expect(try db.scalarInt64("PRAGMA user_version") == Int64(DailyDiskSchema.currentVersion))
    try await fixture.store.maintainSpace(availableBytes: { Int64.max })
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 16)
    try await fixture.store.commitReport(commit)
    let reader = try SQLiteReportStore(databaseURL: fixture.databaseURL)
    let domain = fixture.scope.domain.id
    let ranking = try await reader.rebuiltPathRanking(runID: commit.runID, storageDomainID: domain)
    try await fixture.store.maintainSpace(availableBytes: { 0 })
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 16)
    #expect(try await reader.spaceUsage().deviceRepairPending)
    try await fixture.store.maintainSpace(availableBytes: { SpaceMaintenancePolicy().spaceReserve })
    #expect(try db.needsDeviceCompaction)
    #expect(try !db.hasDeviceRepairWork)
    #expect(try db.scalarInt64("SELECT removed_pairs FROM device_repair_state") == 4)
    #expect(try await reader.spaceUsage().maintenanceStatus == "insufficientSpace")
    let page = try await reader.reportChangePage(runID: commit.runID, storageDomainID: domain)
    #expect(page.entries.map(\.change) == commit.changes.filter { $0.objectIdentity.inode >= 6 })
    #expect(try await reader.rebuiltPathRanking(runID: commit.runID, storageDomainID: domain) == ranking)
    try await fixture.store.prepare()
    try await fixture.store.maintainSpace(availableBytes: { Int64.max })
    #expect(try !db.needsDeviceCompaction)
    let usage = try await reader.spaceUsage()
    #expect(usage.maintenanceStatus == "completed")
    #expect(usage.removedDevicePairs == 4)
    #expect(!usage.deviceRepairPending && !usage.deviceCompactionPending)
    try await fixture.store.maintainSpace(availableBytes: { 0 })
    #expect(try await reader.spaceUsage().lastMaintenanceAt == usage.lastMaintenanceAt)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 8)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM storage_samples") == 2)
    #expect(try await fixture.store.state(for: fixture.volume.id)?.checkpoint == baseline.checkpoint)
    #expect(try await reader.report(runID: commit.runID) == commit.report.replacingPathRanking(ranking))
    #expect(try await fixture.store.report(runID: commit.runID, storageDomainID: domain) == commit.report)
    #expect(try await reader.verify().isHealthy)
}

@Test("An aborted repair resumes beyond the already removed root pair and vacuums only once")
func repairBatchRestart() async throws {
    func interrupt() async throws -> URL {
        let fixture = try await StoreFixture(schemaVersion: 8)
        let baseline = try await establishBaseline(in: fixture)
        try await publishBaseline(baseline, in: fixture)
        let commit = try legacySnapshot(fixture, baseline: baseline, count: 2050)
        try await fixture.store.commitReport(commit)
        let db = try SQLiteDatabase(url: fixture.databaseURL)
        try db.execute(
            """
            CREATE TRIGGER abort_repair BEFORE DELETE ON change_ledger WHEN OLD.sequence = 4100
            BEGIN SELECT RAISE(ABORT, 'synthetic interruption'); END;
            """)
        try await fixture.store.prepare()
        await #expect(throws: (any Error).self) {
            try await fixture.store.maintainSpace(availableBytes: { Int64.max })
        }
        #expect(try db.scalarInt64("SELECT removed_pairs FROM device_repair_state") == 2048)
        #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 4)
        #expect(try db.hasDeviceRepairWork)
        #expect(try db.needsDeviceCompaction)
        try db.execute("DROP TRIGGER abort_repair")
        return fixture.databaseURL
    }
    let url = try await interrupt()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let store = try SQLiteInventoryStore(databaseURL: url)
    try await store.prepare()
    let reader = try SQLiteReportStore(databaseURL: url)
    let before = try await reader.spaceUsage()
    try await store.maintainSpace(availableBytes: { Int64.max })
    let db = try SQLiteDatabase(url: url)
    #expect(try db.scalarInt64("SELECT removed_pairs FROM device_repair_state") == 2050)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 0)
    #expect(try !db.hasDeviceRepairWork)
    #expect(try !db.needsDeviceCompaction)
    #expect(try await reader.spaceUsage().allocatedBytes < before.allocatedBytes)
    #expect(try await reader.verify().isHealthy)
}

@Test("Unproven remounts and runs created after upgrade are never cleaned", arguments: [true, false])
func noDeviceRepairWithoutEvidence(postUpgrade: Bool) async throws {
    let fixture = try await StoreFixture(schemaVersion: postUpgrade ? 9 : 8)
    defer { fixture.removeFiles() }
    let baseline = try await establishBaseline(in: fixture)
    try await publishBaseline(baseline, in: fixture)
    let commit = try legacySnapshot(fixture, baseline: baseline, newDevice: postUpgrade ? 40 : 42)
    try await fixture.store.commitReport(commit)
    try await fixture.store.prepare()
    try await fixture.store.maintainSpace(availableBytes: { Int64.max })
    let db = try SQLiteDatabase(url: fixture.databaseURL)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 8)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM space_maintenance") == 0)
    #expect(try !db.hasDeviceRepairWork)
}

@Test("Repair retains malformed rows, conflicting raw paths and entries outside the root's device pair")
func repairProtectsUnverifiedRows() async throws {
    let fixture = try await StoreFixture(schemaVersion: 8)
    defer { fixture.removeFiles() }
    let baseline = try await establishBaseline(in: fixture)
    try await publishBaseline(baseline, in: fixture)
    let commit = try legacySnapshot(fixture, baseline: baseline, count: 5)
    try await fixture.store.commitReport(commit)
    let db = try SQLiteDatabase(url: fixture.databaseURL)
    try db.execute(
        """
        UPDATE change_ledger SET path_after=x'61fe' WHERE sequence=2;
        UPDATE change_ledger SET payload_json=x'7b' WHERE sequence=3;
        UPDATE change_ledger SET allocated_delta=0 WHERE sequence=4;
        """)
    let original = commit.changes[4]
    let otherDevice = try ChangeRecord(
        runID: original.runID, volumeID: original.volumeID,
        objectIdentity: FileIdentity(volumeID: original.volumeID, deviceID: 40, inode: original.objectIdentity.inode),
        kind: original.kind, pathBefore: nil, pathAfter: original.pathAfter, effect: original.effect)
    let update = try db.prepare("UPDATE change_ledger SET payload_json=? WHERE sequence=5")
    try update.bind(JSONEncoder().encode(otherDevice), at: 1)
    _ = try update.step()
    try await fixture.store.prepare()
    try await fixture.store.maintainSpace(availableBytes: { SpaceMaintenancePolicy().spaceReserve })
    #expect(try db.scalarInt64("SELECT removed_pairs FROM device_repair_state") == 1)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger WHERE sequence NOT IN (1,6)") == 8)
}

@Test("Compact and legacy payloads round trip raw paths, unsigned identities and signed size changes")
func compactLedgerRoundTrip() async throws {
    let fixture = try await StoreFixture()
    defer { fixture.removeFiles() }
    let baseline = try await establishBaseline(in: fixture)
    try await publishBaseline(baseline, in: fixture)
    let commit = try legacySnapshot(fixture, baseline: baseline)
    try await fixture.store.commitReport(commit)
    let db = try SQLiteDatabase(url: fixture.databaseURL)
    let path = try RelativePath(validating: Data([0x62, 0xfe]))
    let identity = FileIdentity(volumeID: fixture.volume.id, deviceID: UInt64.max, inode: UInt64.max - 1)
    let change = try ChangeRecord(
        runID: commit.runID, volumeID: fixture.volume.id, objectIdentity: identity,
        kind: .snapshotModification, pathBefore: .root, pathAfter: path,
        effect: .objectTransition(
            before: FileFootprint(logicalBytes: Int64.max, allocatedBytes: 128),
            after: FileFootprint(logicalBytes: 1, allocatedBytes: 4096)))
    let encoder = JSONEncoder()
    let compact = try LedgerPayload.encode(change, encoder: encoder)
    let originalSize = try encoder.encode(change).count
    #expect(compact.count * 4 < originalSize)
    let insert = try db.prepare(
        """
        INSERT INTO change_ledger(run_id,volume_id,kind,source,path_before,path_after,
          logical_delta,allocated_delta,classification,payload_json)
        VALUES(?,?,'snapshotModification','snapshotComparison',x'',?,?,?,'ordinary',?)
        """)
    try insert.bind(commit.runID.rawValue.uuidString, at: 1)
    try insert.bind(fixture.volume.id.rawValue, at: 2)
    try insert.bind(path.bytes, at: 3)
    try insert.bind(change.logicalDelta, at: 4)
    try insert.bind(change.allocatedDelta, at: 5)
    try insert.bind(compact, at: 6)
    _ = try insert.step()
    let reader = try SQLiteReportStore(databaseURL: fixture.databaseURL)
    let page = try await reader.reportChangePage(runID: commit.runID, storageDomainID: fixture.scope.domain.id)
    #expect(page.entries.map(\.change) == commit.changes + [change])
    try db.execute("UPDATE change_ledger SET logical_delta=0 WHERE kind='snapshotModification'")
    await #expect(throws: StoreInvariantError.ledgerMismatch) {
        try await reader.reportChangePage(runID: commit.runID, storageDomainID: fixture.scope.domain.id)
    }
}

@Test("The active root anchors remounts only for the same verified Data volume and topology")
func stableInventoryVolumeBoundary() async throws {
    let fixture = try await StoreFixture()
    defer { fixture.removeFiles() }
    let root = try fixture.record(path: "", inode: 2, logicalBytes: 0, allocatedBytes: 0)
    _ = try await establishBaseline(in: fixture, records: [root])
    let data = fixture.volume
    let replacement = UUID()
    for (uuid, fingerprint, expected) in [
        (data.filesystemUUID!, data.topologyFingerprint, data.deviceID),
        (data.filesystemUUID!, "changed", 123),
        (replacement, data.topologyFingerprint, 123),
    ] {
        let observed = MonitoredVolume(
            id: data.id, storageDomainID: data.storageDomainID, filesystemUUID: uuid,
            eventStoreUUID: UUID(), deviceID: 123, mountPath: data.mountPath, displayName: data.displayName,
            role: .data, isInternal: true, isRemovable: false, isReadOnly: false, supportsPersistentEvents: true,
            topologyFingerprint: fingerprint)
        try await fixture.store.register(scope: StorageDomainScope(domain: fixture.scope.domain, volumes: [observed]))
        #expect(try await fixture.store.inventoryDeviceID(for: observed) == expected)
    }
}

@Test("Interrupted upgrade compaction retries after its cooldown without processing the ledger twice")
func repairCompactionCooldown() async throws {
    let fixture = try await StoreFixture(schemaVersion: 8)
    defer { fixture.removeFiles() }
    let baseline = try await establishBaseline(in: fixture)
    try await publishBaseline(baseline, in: fixture)
    let commit = try legacySnapshot(fixture, baseline: baseline)
    try await fixture.store.commitReport(commit)
    try await fixture.store.prepare()
    let db = try SQLiteDatabase(url: fixture.databaseURL)
    try db.execute("INSERT INTO space_maintenance(singleton,status,attempted_at) VALUES(1,'running',100)")
    try await fixture.store.maintainSpace(at: Date(timeIntervalSince1970: 101), availableBytes: { Int64.max })
    #expect(try db.needsDeviceCompaction)
    #expect(try db.scalarText("SELECT status FROM space_maintenance") == "interrupted")
    try await fixture.store.maintainSpace(
        at: Date(timeIntervalSince1970: 100 + SpaceMaintenancePolicy().cooldown), availableBytes: { Int64.max })
    #expect(try !db.needsDeviceCompaction)
    #expect(try db.scalarText("SELECT status FROM space_maintenance") == "completed")
    #expect(try db.scalarInt64("SELECT removed_pairs FROM device_repair_state") == 4)
}

@Test("Space falling during cleanup leaves a resumable job and defers compaction")
func repairPausesBetweenBatches() async throws {
    let fixture = try await StoreFixture(schemaVersion: 8)
    defer { fixture.removeFiles() }
    let baseline = try await establishBaseline(in: fixture)
    try await publishBaseline(baseline, in: fixture)
    let commit = try legacySnapshot(fixture, baseline: baseline, count: 2050)
    try await fixture.store.commitReport(commit)
    try await fixture.store.prepare()
    let url = fixture.databaseURL
    try await fixture.store.maintainSpace(availableBytes: {
        let reader = try SQLiteDatabase(url: url, readOnly: true)
        return try reader.needsDeviceCompaction ? 0 : Int64.max
    })
    let reader = try SQLiteReportStore(databaseURL: url)
    let paused = try await reader.spaceUsage()
    #expect(paused.deviceRepairPending && paused.deviceCompactionPending)
    #expect(paused.removedDevicePairs == 2048)
    #expect(paused.lastMaintenanceAt == nil)
    try await fixture.store.maintainSpace(availableBytes: { Int64.max })
    let finished = try await reader.spaceUsage()
    #expect(!finished.deviceRepairPending && !finished.deviceCompactionPending)
    #expect(finished.removedDevicePairs == 2050)
    #expect(finished.maintenanceStatus == "completed")
}
