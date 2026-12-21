import DailyDiskCore
import Foundation
import Testing

@testable import DailyDiskApp
@testable import DailyDiskStore

private func inspectionDatabaseURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("DailyDiskInspectionTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
        .appendingPathComponent("DailyDisk.sqlite")
}

@Test("Missing database is represented as first-use state")
func missingInspectionDatabase() async throws {
    let url = inspectionDatabaseURL()
    let snapshot = try await RuntimeInspectionService(databaseURL: url).loadSnapshot()
    #expect(snapshot.health == .notInitialized)
    #expect(snapshot.reports.isEmpty)
    #expect(snapshot.volumes.isEmpty)
}

@Test("Active writer defers immutable verification without hiding runtime data")
func activeWriterInspection() async throws {
    let url = inspectionDatabaseURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let store = try SQLiteInventoryStore(databaseURL: url)
    try await store.prepare()
    let run = ScanRun(
        kind: .incremental,
        reason: .manual,
        status: .running,
        startedAt: Date()
    )
    try await store.begin(run: run)

    let snapshot = try await RuntimeInspectionService(databaseURL: url).loadSnapshot()
    #expect(snapshot.health == .waitingForWriter)
    #expect(snapshot.writerState?.leaseIsHeld == true)
    #expect(snapshot.writerState?.activeRuns.map(\.id) == [run.id])
    #expect(snapshot.recentRuns.map(\.id) == [run.id])
    #expect(snapshot.diagnostics != nil)
}

@Test("Released database receives strict verification and diagnostics stay path-free")
func healthyInspectionAndSanitization() async throws {
    let url = inspectionDatabaseURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var store: SQLiteInventoryStore? = try SQLiteInventoryStore(databaseURL: url)
    try await store?.prepare()
    store = nil

    let service = RuntimeInspectionService(databaseURL: url)
    let snapshot = try await service.loadSnapshot()
    guard case .verified(let verification) = snapshot.health else {
        Issue.record("Expected strict verification")
        return
    }
    #expect(verification.isHealthy)
    let overview = try await service.loadSnapshot(verify: false)
    let lightweight = service.sanitizedDiagnostics(from: overview)
    #expect(lightweight.contains("database: not verified"))
    #expect(!lightweight.contains("database healthy") && !lightweight.contains("table "))
    let diagnostics = service.sanitizedDiagnostics(from: snapshot)
    #expect(!diagnostics.contains(url.deletingLastPathComponent().path))
    #expect(diagnostics.contains("database healthy: true"))
}

@Test("Mount paths require explicit disclosure")
func inspectionMountPathDisclosure() async throws {
    let url = inspectionDatabaseURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var store: SQLiteInventoryStore? = try SQLiteInventoryStore(databaseURL: url)
    try await store?.prepare()
    let domain = StorageDomain(
        id: StorageDomain.ID("inspection-domain"),
        containerIdentifier: "disk-test",
        displayName: "Inspection",
        isInternal: true
    )
    let volume = MonitoredVolume(
        id: MonitoredVolume.ID("inspection-volume"),
        storageDomainID: domain.id,
        filesystemUUID: UUID(),
        eventStoreUUID: UUID(),
        deviceID: 1,
        mountPath: "/private/example",
        displayName: "Data",
        role: .data,
        isInternal: true,
        isRemovable: false,
        isReadOnly: false,
        supportsPersistentEvents: true,
        topologyFingerprint: "inspection",
        inventoryMode: .full
    )
    try await store?.register(scope: StorageDomainScope(domain: domain, volumes: [volume]))
    store = nil

    let service = RuntimeInspectionService(databaseURL: url)
    let hidden = try await service.loadSnapshot(discloseMountPaths: false)
    #expect(hidden.volumes.first?.mountPath == nil)
    let disclosed = try await service.loadSnapshot(discloseMountPaths: true)
    #expect(disclosed.volumes.first?.mountPath == "/private/example")
}

@Test("Overview reads a live WAL without running whole-database verification")
func lightweightOverviewInspection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("DailyDisk.sqlite")
    var store: SQLiteInventoryStore? = try SQLiteInventoryStore(databaseURL: url)
    try await store?.prepare()
    let service = RuntimeInspectionService(databaseURL: url)
    let live = try await service.loadSnapshot(verify: false)
    #expect(live.health == .waitingForWriter)
    #expect(live.diagnostics == nil)
    store = nil
    let idle = try await service.loadSnapshot(verify: false)
    #expect(idle.health == .notChecked)
    #expect(idle.diagnostics == nil)
}

@Test(
    "Before the first upgraded helper run, distinguish pending migration from divergent schema metadata",
    arguments: [false, true])
func upgradeBeforeFirstHelper(divergent: Bool) async throws {
    let url = inspectionDatabaseURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    do {
        let lease = try ProcessLease(databaseURL: url)
        defer { withExtendedLifetime(lease) {} }
        let db = try SQLiteDatabase(url: url)
        try DatabaseMigrator.migrate(db, targetVersion: 9)
        try db.execute(
            """
            INSERT INTO scan_runs(id,kind,reason,status,started_at,finished_at)
            VALUES('\(UUID().uuidString)','full','dailySchedule','succeeded',1,2);
            """)
        if divergent {
            try db.execute("UPDATE schema_metadata SET name='unexpected' WHERE version=9")
        }
    }
    let service = RuntimeInspectionService(databaseURL: url)
    let before = try Data(contentsOf: url)
    let snapshot = try await service.loadSnapshot(verify: true)
    let text = service.sanitizedDiagnostics(from: snapshot)
    #expect(text.contains("schema: 9/\(DailyDiskSchema.currentVersion)"))
    #expect(snapshot.recentRuns.count == 1)
    #expect(text.contains("database: migration pending") == !divergent)
    #expect(text.contains("database healthy: false") == divergent)
    #expect(try Data(contentsOf: url) == before)
    guard !divergent else { return }
    var helper: SQLiteInventoryStore? = try SQLiteInventoryStore(databaseURL: url)
    try await helper?.prepare()
    helper = nil
    let after = try await service.loadSnapshot(verify: true)
    #expect(service.sanitizedDiagnostics(from: after).contains("database healthy: true"))
}

@Test("A damaged report cannot suppress its own explicit verification result")
func invalidPayloadInspection() async throws {
    let url = inspectionDatabaseURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    do {
        let lease = try ProcessLease(databaseURL: url)
        defer { withExtendedLifetime(lease) {} }
        let db = try SQLiteDatabase(url: url)
        try DatabaseMigrator.migrate(db)
        let id = UUID().uuidString
        try db.execute(
            """
            INSERT INTO storage_domains VALUES('test','test','Test',1);
            INSERT INTO scan_runs(id,kind,reason,status,started_at,finished_at)
            VALUES('\(id)','full','dailySchedule','succeeded',1,2);
            INSERT INTO daily_reports VALUES('\(id)','test',2,0,0,0,0,0,0,x'7b',0,2);
            """)
    }
    let service = RuntimeInspectionService(databaseURL: url)
    let snapshot = try await service.loadSnapshot(verify: true)
    guard case .verified(let verification) = snapshot.health else {
        Issue.record("The damaged report must be counted")
        return
    }
    #expect(!verification.isHealthy)
    #expect(verification.reportPayloadViolationCount == 1)
    #expect(service.sanitizedDiagnostics(from: snapshot).contains("report payload violations: 1"))
}
