import DailyDiskCore
import Foundation
import Testing

@testable import DailyDiskStore

private let publication: Double = 100.375
private let weekLater = Date(timeIntervalSince1970: publication + 7 * 86400)

private func publishedHistory(
    _ fixture: StoreFixture, count: Int = 4, native: Bool = false
) async throws -> (BaselineResult, ReportCommit, ReportCommit) {
    let baseline = try await establishBaseline(in: fixture)
    try await publishBaseline(baseline, in: fixture)
    var old = try legacySnapshot(fixture, baseline: baseline, count: count, includeRealChanges: true)
    if native {
        var builder = ReportPathRankingBuilder()
        for change in old.changes { try builder.append(change) }
        old = try ReportCommit(
            runID: old.runID, scope: fixture.scope, changes: old.changes, previousStorageSample: baseline.sample,
            currentStorageSample: old.currentStorageSample, previousOverheadSample: nil, currentOverheadSample: nil,
            report: old.report.replacingPathRanking(builder.finish()))
    }
    try await fixture.store.commitReport(old)
    let newer = try legacySnapshot(fixture, baseline: baseline, count: 3, generatedAt: 120)
    try await fixture.store.commitReport(newer)
    let db = try SQLiteDatabase(url: fixture.databaseURL)
    try db.execute(
        """
        UPDATE daily_reports SET published_at=CASE run_id
            WHEN '\(old.runID.rawValue.uuidString)' THEN \(publication)
            WHEN '\(newer.runID.rawValue.uuidString)' THEN 200 ELSE 22 END;
        """)
    return (baseline, old, newer)
}

private func reportBytes(_ db: SQLiteDatabase, _ commit: ReportCommit) throws -> Data {
    let row = try db.prepare("SELECT payload_json FROM daily_reports WHERE run_id=?")
    try row.bind(commit.runID.rawValue.uuidString, at: 1)
    try #require(try row.step())
    return try #require(row.columnData(0))
}

@Test(
    "Schema 9 upgrade keeps immutable reports, checkpoint and summary across detail expiry and VACUUM",
    arguments: [true, false])
func detailRetentionUpgrade(native: Bool) async throws {
    let fixture = try await StoreFixture(schemaVersion: 9)
    defer { fixture.removeFiles() }
    let (baseline, old, newer) = try await publishedHistory(fixture, native: native)
    let domain = fixture.scope.domain.id
    let db = try SQLiteDatabase(url: fixture.databaseURL)
    let bytes = try reportBytes(db, old)
    let reader = try SQLiteReportStore(databaseURL: fixture.databaseURL)
    let ranking = try await reader.rebuiltPathRanking(runID: old.runID, storageDomainID: domain)
    #expect(ranking.growthPathCount > 0 && ranking.releasePathCount > 0 && ranking.logicalOnlyPathCount > 0)
    #expect(try await reader.report(runID: old.runID) == old.report)
    try await fixture.store.prepare()
    try await fixture.store.prepare()
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM report_detail_state") == 0)
    try await fixture.store.maintainSpace(at: weekLater, detailRetention: .forever)
    let expected = try old.report.replacingPathRanking(ranking)
    #expect(try await reader.report(runID: old.runID) == expected)
    #expect(
        try db.scalarInt64("SELECT COUNT(*) FROM report_detail_state WHERE ranking_json IS NOT NULL")
            == (native ? 2 : 3))
    #expect(
        try await reader.reportChangePage(runID: old.runID, storageDomainID: domain).entries.map(\.change)
            == old.changes)
    try await fixture.store.maintainSpace(at: weekLater.addingTimeInterval(-0.001), detailRetention: .sevenDays)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 22)
    try await fixture.store.maintainSpace(
        at: weekLater, force: true, detailRetention: .sevenDays, availableBytes: { Int64.max })
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 6)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM storage_samples") == 3)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM daily_reports") == 3)
    try await fixture.store.commitReport(old)
    #expect(try reportBytes(db, old) == bytes)
    #expect(try await fixture.store.state(for: fixture.volume.id)?.checkpoint == baseline.checkpoint)
    let reopened = try SQLiteReportStore(databaseURL: fixture.databaseURL)
    for filter in ReportChangeFilter.allCases {
        let page = try await reopened.reportChangePage(
            runID: old.runID, storageDomainID: domain, afterSequence: 2, filter: filter)
        #expect(page.expiredAfterDays == 7 && page.nextSequence == nil && page.entries.isEmpty)
    }
    #expect(
        try await reopened.reportChangePage(runID: old.runID, storageDomainID: .init("other")).expiredAfterDays == nil)
    #expect(
        try await reopened.reportChangePage(runID: baseline.run.id, storageDomainID: domain).expiredAfterDays == nil)
    #expect(try await reopened.rebuiltPathRanking(runID: old.runID, storageDomainID: domain) == ranking)
    #expect(try await reopened.recentReports().contains(expected))
    #expect(try await reopened.report(runID: old.runID, storageDomainID: domain) == expected)
    #expect(
        try await reopened.reportChangePage(runID: newer.runID, storageDomainID: domain).entries.map(\.change)
            == newer.changes)
    try await fixture.store.maintainSpace(at: weekLater.addingTimeInterval(1_000_000), detailRetention: .thirtyDays)
    #expect(try await reopened.reportChangePage(runID: old.runID, storageDomainID: domain).expiredAfterDays == 7)
    #expect(try await reopened.verify().isHealthy)
}

@Test(
    "Policy choices use elapsed days, preserve the latest publication and never purge on rollback",
    arguments: DetailRetention.allCases)
func detailRetentionBoundaries(policy: DetailRetention) async throws {
    let fixture = try await StoreFixture()
    defer { fixture.removeFiles() }
    let (_, old, newer) = try await publishedHistory(fixture)
    let reader = try SQLiteReportStore(databaseURL: fixture.databaseURL)
    let domain = fixture.scope.domain.id
    let cutoff = Date(timeIntervalSince1970: publication + Double(policy.days ?? 3650) * 86400)
    for date in [Date(timeIntervalSince1970: 0), cutoff.addingTimeInterval(-0.125)] {
        try await fixture.store.maintainSpace(at: date, detailRetention: policy)
        #expect(try await reader.reportChangePage(runID: old.runID, storageDomainID: domain).entries.count == 16)
    }
    try await fixture.store.maintainSpace(at: cutoff.addingTimeInterval(1000), detailRetention: policy)
    #expect(
        try await reader.reportChangePage(runID: old.runID, storageDomainID: domain).expiredAfterDays == policy.days)
    #expect(try await reader.reportChangePage(runID: newer.runID, storageDomainID: domain).entries.count == 6)
}

@Test("Atomic first deletion, interrupted later batch, invisible partial rows and restart", arguments: [1, 2049])
func detailRetentionInterrupted(sequence: Int) async throws {
    let fixture = try await StoreFixture()
    defer { fixture.removeFiles() }
    let (_, old, _) = try await publishedHistory(fixture, count: 2200)
    let db = try SQLiteDatabase(url: fixture.databaseURL)
    let domain = fixture.scope.domain.id
    let reader = try SQLiteReportStore(databaseURL: fixture.databaseURL)
    let expected = try await reader.rebuiltPathRanking(runID: old.runID, storageDomainID: domain)
    try db.execute(
        """
        CREATE TRIGGER interrupt_expiry BEFORE DELETE ON change_ledger WHEN OLD.sequence=\(sequence)
        BEGIN SELECT RAISE(ABORT,'synthetic interruption'); END;
        """)
    await #expect(throws: SQLiteStoreError.self) {
        try await fixture.store.maintainSpace(at: weekLater, detailRetention: .sevenDays)
    }
    let page = try await reader.reportChangePage(runID: old.runID, storageDomainID: domain)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == (sequence == 1 ? 4414 : 2366))
    #expect(page.expiredAfterDays == (sequence == 1 ? nil : 7))
    #expect(page.entries.count == (sequence == 1 ? 100 : 0))
    #expect(try await reader.report(runID: old.runID)?.pathRanking == expected)
    try db.execute("DROP TRIGGER interrupt_expiry")
    try await fixture.store.maintainSpace(at: weekLater, detailRetention: .forever)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == (sequence == 1 ? 4414 : 6))
    try await fixture.store.maintainSpace(at: weekLater, detailRetention: .sevenDays)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 6)
    #expect(try await reader.verify().isHealthy)
}

@Test(
    "Do not purge if the summary, raw path, accounting, publication or available space is uncertain",
    arguments: [
        "payload", "date", "row", "path", "sum", "space", "unpublished", "ranking", "running", "pending", "foreign",
        "pin", "clock", "digest", "missingSample",
    ])
func detailRetentionProtection(reason: String) async throws {
    let fixture = try await StoreFixture()
    defer { fixture.removeFiles() }
    let (baseline, old, _) = try await publishedHistory(fixture)
    let db = try SQLiteDatabase(url: fixture.databaseURL)
    let key = " WHERE run_id='\(old.runID.rawValue.uuidString)'"
    switch reason {
    case "payload": try db.execute("UPDATE daily_reports SET payload_json=x'7b'" + key)
    case "date": try db.execute("UPDATE daily_reports SET generated_at=1" + key)
    case "row": try db.execute("UPDATE change_ledger SET payload_json=x'7b' WHERE sequence=1")
    case "path": try db.execute("UPDATE change_ledger SET path_before=x'ff' WHERE sequence=2")
    case "sum": try db.execute("UPDATE daily_reports SET snapshot_compared_delta=0" + key)
    case "unpublished": try db.execute("UPDATE daily_reports SET published_at=NULL" + key)
    case "ranking":
        try await fixture.store.maintainSpace(at: weekLater)
        try db.execute("UPDATE report_detail_state SET ranking_json=x'7b'" + key)
        let reader = try SQLiteReportStore(databaseURL: fixture.databaseURL)
        #expect(try await reader.verify().reportPayloadViolationCount == 1)
    case "running":
        try await fixture.store.begin(
            run: ScanRun(kind: .full, reason: .manual, status: .running, startedAt: weekLater))
    case "pending": try db.execute("DELETE FROM daily_reports WHERE run_id='\(baseline.run.id.rawValue.uuidString)'")
    case "foreign":
        try await fixture.store.maintainSpace(at: weekLater)
        try db.execute(
            """
            INSERT INTO storage_domains VALUES('other','other','Other',1);
            UPDATE volumes SET storage_domain_id='other';
            """)
    case "digest":
        try await fixture.store.maintainSpace(at: weekLater)
        try db.execute("UPDATE report_detail_state SET summary_digest=zeroblob(32)" + key)
    case "missingSample": try db.execute("DELETE FROM storage_samples" + key)
    case "clock": try db.execute("UPDATE daily_reports SET published_at=10 WHERE published_at=200")
    case "pin":
        try db.execute(
            """
            INSERT INTO inventory_reuse_history(run_id,generation_id,retired_at,checkpoint)
            SELECT '\(old.runID.rawValue.uuidString)',id,\(weekLater.timeIntervalSince1970),x'00'
            FROM inventory_generations WHERE state='active';
            """)
    default: break
    }
    try await fixture.store.maintainSpace(
        at: weekLater, detailRetention: .sevenDays, availableBytes: { reason == "space" ? 0 : Int64.max })
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 22)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM report_detail_state WHERE expired_after_days IS NOT NULL") == 0)
}

@Test("Readers see complete change pages or explicit expiration, even when low space pauses the writer")
func detailRetentionConcurrentRead() async throws {
    let fixture = try await StoreFixture()
    defer { fixture.removeFiles() }
    let (_, old, _) = try await publishedHistory(fixture, count: 2500, native: true)
    let url = fixture.databaseURL
    let domain = fixture.scope.domain.id
    let reader = try SQLiteReportStore(databaseURL: url)
    let before = try await reader.reportChangePage(runID: old.runID, storageDomainID: domain)
    let runID = old.runID
    let writer = fixture.store
    try await writer.maintainSpace(at: weekLater, detailRetention: .forever)
    let cleaner = Task {
        try await writer.maintainSpace(
            at: weekLater, detailRetention: .sevenDays,
            availableBytes: {
                let db = try SQLiteDatabase(url: url, readOnly: true)
                return try db.scalarInt64(
                    "SELECT COUNT(*) FROM report_detail_state WHERE expired_after_days IS NOT NULL") == 0
                    ? Int64.max : 0
            })
    }
    for _ in 0..<25 {
        let page = try await reader.reportChangePage(runID: runID, storageDomainID: domain)
        if page.expiredAfterDays != nil {
            #expect(page.expiredAfterDays == 7 && page.entries.isEmpty && page.nextSequence == nil)
        } else {
            #expect(page.entries.map(\.id) == before.entries.map(\.id))
        }
    }
    try await cleaner.value
    let db = try SQLiteDatabase(url: url)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 2966)
    #expect(try await reader.reportChangePage(runID: runID, storageDomainID: domain).expiredAfterDays == 7)
    #expect(try await reader.rebuiltPathRanking(runID: runID, storageDomainID: domain) == old.report.pathRanking)
    try await writer.maintainSpace(at: weekLater, detailRetention: .forever)
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 6)
}

@Test(
    "One million ledger changes expire in bounded WAL batches with retained rankings",
    .enabled(if: ProcessInfo.processInfo.environment["DAILYDISK_RUN_STRESS"] == "1"))
func millionRecordDetailRetention() async throws {
    let fixture = try await StoreFixture()
    defer { fixture.removeFiles() }
    let (_, old, _) = try await publishedHistory(fixture, native: true)
    let db = try SQLiteDatabase(url: fixture.databaseURL)
    // Add equal and opposite compact changes to the same path. No accounting or net path change.
    let pair = [old.changes[1], old.changes[9]]
    let compact = try db.prepare("UPDATE change_ledger SET payload_json=? WHERE sequence=?")
    for (index, change) in pair.enumerated() {
        try compact.reset()
        try compact.bind(LedgerPayload.encode(change, encoder: JSONEncoder()), at: 1)
        try compact.bind(Int64(index == 0 ? 2 : 10), at: 2)
        _ = try compact.step()
    }
    for _ in 0..<10 {
        try db.transaction {
            try db.execute(
                """
                WITH RECURSIVE copies(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM copies WHERE i<50000)
                INSERT INTO change_ledger(run_id,volume_id,kind,source,path_before,path_after,
                    logical_delta,allocated_delta,classification,payload_json)
                SELECT run_id,volume_id,kind,source,path_before,path_after,logical_delta,allocated_delta,
                    classification,payload_json FROM copies CROSS JOIN change_ledger WHERE sequence IN (2,10)
                """)
        }
    }
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 1_000_022)
    let start = ContinuousClock.now
    try await fixture.store.maintainSpace(at: weekLater, detailRetention: .sevenDays, availableBytes: { Int64.max })
    let elapsed = start.duration(to: .now)
    let usage = try db.spaceUsage()
    print(
        "detailRetention records=1000016 elapsed=\(elapsed) reusableBytes=\(usage.reusableBytes) walBytes=\(db.walBytes)"
    )
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 6)
    #expect(db.walBytes < 128 * 1024 * 1024)
    let reader = try SQLiteReportStore(databaseURL: fixture.databaseURL)
    #expect(try await reader.report(runID: old.runID) == old.report)
    #expect(try await reader.verify().isHealthy)
}
