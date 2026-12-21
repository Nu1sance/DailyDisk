import CryptoKit
import DailyDiskCore
import Foundation

extension SQLiteInventoryStore {
    public func hasScanHistory() throws -> Bool {
        try database.scalarInt64("SELECT EXISTS(SELECT 1 FROM scan_runs)") == 1
    }
}

/// Shared by verification and maintenance. Never authorize deletion using
/// just the indexed date or an unverified report blob.
enum PublishedSummary {
    static let columns = """
        d.run_id, d.storage_domain_id, d.generated_at, d.event_attributed_delta,
        d.reconciliation_correction, d.reconciled_indexed_delta, d.dailydisk_overhead_delta,
        d.physical_used_delta, d.physical_unattributed_delta, d.payload_json, d.snapshot_compared_delta
        """

    static func verified(_ row: SQLiteStatement, decoder: JSONDecoder) -> DailyReport? {
        func optional(_ column: Int32) -> Int64? {
            row.columnIsNull(column) ? nil : row.columnInt64(column)
        }
        guard let payload = row.columnData(9),
            let report = try? decoder.decode(DailyReport.self, from: payload),
            report.runID.rawValue.uuidString == row.columnText(0),
            report.storageDomainID.rawValue == row.columnText(1),
            report.generatedAt.timeIntervalSince1970 == row.columnDouble(2)
        else { return nil }
        let a = report.accounting
        guard a.snapshotComparedDelta == row.columnInt64(10),
            a.eventAttributedDelta == row.columnInt64(3),
            a.reconciliationCorrection == row.columnInt64(4),
            a.reconciledIndexedDelta == row.columnInt64(5),
            a.dailyDiskOverheadDelta == row.columnInt64(6),
            a.physicalUsedDelta == optional(7), a.physicalUnattributedDelta == optional(8)
        else { return nil }
        return report
    }

    // Bind each supplement to the exact immutable report it was derived
    // from. A valid-looking but misplaced ranking must never allow expiry.
    static func digest(payload: Data, supplement: Data?) -> Data {
        var hash = SHA256()
        hash.update(data: payload)
        if let supplement { hash.update(data: supplement) }
        return Data(hash.finalize())
    }

    static func valid(_ ranking: ReportPathRanking, for report: DailyReport) -> Bool {
        func validList(_ list: [RankedPathChange], positive: Bool) -> Bool {
            list.count <= 10 && Set(list.map(\.path)).count == list.count
                && list.allSatisfy { positive ? $0.allocatedDelta > 0 : $0.allocatedDelta < 0 }
        }
        if report.pathRanking != nil,
            report.largestGrowth != ranking.growth || report.largestShrinkage != ranking.release
        {
            return false
        }
        guard report.accounting.reconciledIndexedDelta <= 0 || !ranking.growth.isEmpty,
            report.accounting.reconciledIndexedDelta >= 0 || !ranking.release.isEmpty,
            Set(ranking.growth.map(\.path)).isDisjoint(with: ranking.release.map(\.path))
        else { return false }
        return ranking.growth.count == min(10, ranking.growthPathCount)
            && ranking.release.count == min(10, ranking.releasePathCount)
            && ranking.logicalOnlyPathCount >= 0
            && validList(ranking.growth, positive: true) && validList(ranking.release, positive: false)
            && validList(ranking.directoryGrowth, positive: true)
            && validList(ranking.directoryRelease, positive: false)
    }
}

struct DetailCandidate {
    let run: String
    let domain: String
    let days: Int64?
    let started: Bool
}

extension SQLiteDatabase {
    /// Only collect keys. Do not keep a read cursor open across WAL checkpoints.
    func detailCandidates(at now: Date, retention: DetailRetention) throws -> [DetailCandidate] {
        let query = try prepare(
            """
            SELECT d.run_id, d.storage_domain_id, s.expired_after_days,
                (?1 IS NOT NULL AND MAX(d.generated_at,d.published_at,r.finished_at) <= ?2
                 AND EXISTS (SELECT 1 FROM storage_samples t WHERE t.run_id=d.run_id
                     AND t.storage_domain_id=d.storage_domain_id)
                 AND EXISTS (SELECT 1 FROM daily_reports newer JOIN scan_runs n ON n.id=newer.run_id
                     WHERE newer.storage_domain_id=d.storage_domain_id AND n.status='succeeded'
                     AND newer.generated_at>d.generated_at AND newer.generated_at<=?3
                     AND newer.published_at>d.published_at AND newer.published_at<=?3)) AS due
            FROM daily_reports d JOIN scan_runs r ON r.id=d.run_id
            LEFT JOIN report_detail_state s USING(run_id,storage_domain_id)
            WHERE r.status='succeeded' AND r.finished_at IS NOT NULL AND d.published_at IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM device_repair_queue q WHERE q.run_id=d.run_id)
              AND NOT EXISTS (SELECT 1 FROM inventory_reuse_history h WHERE h.run_id=d.run_id)
              AND NOT EXISTS (SELECT 1 FROM daily_reports other
                  WHERE other.run_id=d.run_id AND other.storage_domain_id<>d.storage_domain_id)
              AND (s.run_id IS NULL OR ((due OR s.expired_after_days IS NOT NULL)
                   AND EXISTS (SELECT 1 FROM change_ledger l WHERE l.run_id=d.run_id)))
            ORDER BY s.expired_after_days IS NULL, d.published_at
            """)
        let days = retention.days.map(Int64.init)
        try query.bind(days, at: 1)
        try query.bind(now.timeIntervalSince1970 - Double(retention.rawValue) * 86400, at: 2)
        try query.bind(now.timeIntervalSince1970, at: 3)
        var result: [DetailCandidate] = []
        while try query.step() {
            guard let run = query.columnText(0), let domain = query.columnText(1) else { continue }
            let started = !query.columnIsNull(2)
            result.append(
                DetailCandidate(
                    run: run, domain: domain,
                    days: started ? query.columnInt64(2) : (query.columnInt64(3) == 1 ? days : nil), started: started))
        }
        return result
    }

    func maintainReportDetails(_ candidates: [DetailCandidate], canContinue: () throws -> Bool) throws {
        for key in candidates {
            try Task.checkCancellation()
            guard try canContinue() else { return }
            guard try prepareSummary(key), let days = key.days,
                try hasVerifiedSummary(key), try ledgerBelongsToReport(key)
            else { continue }
            var started = key.started
            while try canContinue() {
                try Task.checkCancellation()
                let count = try transaction {
                    let delete = try prepare(
                        """
                        DELETE FROM change_ledger WHERE run_id=? AND sequence IN (
                            SELECT sequence FROM change_ledger INDEXED BY change_ledger_run_idx
                            WHERE run_id=? ORDER BY sequence LIMIT 2048)
                        """)
                    try delete.bind(key.run, at: 1)
                    try delete.bind(key.run, at: 2)
                    _ = try delete.step()
                    let removed = changes
                    if !started && removed > 0 {
                        // From this commit onward no reader can see a partial page.
                        let mark = try prepare(
                            """
                            UPDATE report_detail_state SET expired_after_days=?
                            WHERE run_id=? AND storage_domain_id=? AND expired_after_days IS NULL
                            """)
                        try mark.bind(days, at: 1)
                        try mark.bind(key.run, at: 2)
                        try mark.bind(key.domain, at: 3)
                        _ = try mark.step()
                        guard changes == 1 else { throw StoreInvariantError.ledgerMismatch }
                    }
                    return removed
                }
                if count < 2048 { break }
                started = true
            }
        }
    }

    private func ledgerBelongsToReport(_ key: DetailCandidate) throws -> Bool {
        let row = try prepare(
            """
            SELECT 1 FROM change_ledger l INDEXED BY change_ledger_run_idx
            WHERE l.run_id=? AND NOT EXISTS (
                SELECT 1 FROM volumes v WHERE v.id=l.volume_id AND v.storage_domain_id=?)
            LIMIT 1
            """)
        try row.bind(key.run, at: 1)
        try row.bind(key.domain, at: 2)
        return try !row.step()
    }

    private func summaryRow(_ key: DetailCandidate) throws -> SQLiteStatement {
        let row = try prepare(
            """
            SELECT \(PublishedSummary.columns),s.run_id,s.ranking_json,s.summary_digest FROM daily_reports d
            LEFT JOIN report_detail_state s USING(run_id,storage_domain_id)
            WHERE d.run_id=? AND d.storage_domain_id=?
            """)
        try row.bind(key.run, at: 1)
        try row.bind(key.domain, at: 2)
        return row
    }

    /// A duplicate publication of the identical original report remains
    /// idempotent after deliberate expiry. Never create a new report here.
    func isExpiredPublication(_ report: DailyReport) throws -> Bool {
        guard (try scalarInt64("PRAGMA user_version") ?? 0) >= 10 else { return false }
        let row = try prepare(
            """
            SELECT d.payload_json FROM daily_reports d JOIN report_detail_state s USING(run_id,storage_domain_id)
            WHERE d.run_id=? AND d.storage_domain_id=? AND s.expired_after_days IS NOT NULL
            """)
        try row.bind(report.runID.rawValue.uuidString, at: 1)
        try row.bind(report.storageDomainID.rawValue, at: 2)
        guard try row.step() else { return false }
        guard let original = row.columnData(0), try JSONDecoder().decode(DailyReport.self, from: original) == report
        else { throw StoreInvariantError.reportAlreadyExists }
        return true
    }

    private func hasVerifiedSummary(_ key: DetailCandidate) throws -> Bool {
        let row = try summaryRow(key)
        let decoder = JSONDecoder()
        guard try row.step(), !row.columnIsNull(11),
            let payload = row.columnData(9),
            row.columnData(13) == PublishedSummary.digest(payload: payload, supplement: row.columnData(12)),
            let report = PublishedSummary.verified(row, decoder: decoder)
        else { return false }
        if let native = report.pathRanking {
            return row.columnIsNull(12) && PublishedSummary.valid(native, for: report)
        }
        guard let data = row.columnData(12),
            let ranking = try? decoder.decode(ReportPathRanking.self, from: data)
        else { return false }
        return PublishedSummary.valid(ranking, for: report)
    }

    private func prepareSummary(_ key: DetailCandidate) throws -> Bool {
        let decoder = JSONDecoder()
        let report: DailyReport
        let payload: Data
        do {
            let row = try summaryRow(key)
            guard try row.step() else { return false }
            if !row.columnIsNull(11) { return true }
            guard let bytes = row.columnData(9),
                let original = PublishedSummary.verified(row, decoder: decoder)
            else { return false }
            payload = bytes
            report = original
        }
        var supplement: Data?
        if let ranking = report.pathRanking {
            guard PublishedSummary.valid(ranking, for: report) else { return false }
        } else {
            do {
                let ranking = try legacyRanking(report, decoder: decoder)
                guard PublishedSummary.valid(ranking, for: report) else { return false }
                supplement = try JSONEncoder().encode(ranking)
            } catch is DecodingError, is AccountingError, is StoreInvariantError, is ModelValidationError,
                is PathValidationError
            {
                // Unverifiable legacy data stays intact and cannot block later scans.
                return false
            }
        }
        try transaction {
            let insert = try prepare(
                "INSERT INTO report_detail_state(run_id,storage_domain_id,ranking_json,summary_digest) VALUES(?,?,?,?)")
            try insert.bind(key.run, at: 1)
            try insert.bind(key.domain, at: 2)
            try insert.bind(supplement, at: 3)
            try insert.bind(PublishedSummary.digest(payload: payload, supplement: supplement), at: 4)
            _ = try insert.step()
        }
        return true
    }

    /// Stream one immutable run, keeping only net path deltas and transfer
    /// records. Both pre-9 objects and compact arrays use the normal decoder.
    private func legacyRanking(_ report: DailyReport, decoder: JSONDecoder) throws -> ReportPathRanking {
        let rows = try prepare(
            """
            SELECT l.sequence, \(LedgerPayload.columns),v.storage_domain_id
            FROM change_ledger l INDEXED BY change_ledger_run_idx LEFT JOIN volumes v ON v.id=l.volume_id
            WHERE l.run_id=? ORDER BY l.sequence
            """)
        try rows.bind(report.runID.rawValue.uuidString, at: 1)
        var builder = ReportPathRankingBuilder()
        var totals: [ChangeSource: Int64] = [:]
        var transfers: [ChangeRecord] = []
        while try rows.step() {
            try Task.checkCancellation()
            let change = try LedgerPayload.decode(rows, runID: report.runID, decoder: decoder)
            guard rows.columnText(11) == report.storageDomainID.rawValue,
                change.kind.rawValue == rows.columnText(3), change.source.rawValue == rows.columnText(4),
                change.pathBefore?.bytes == rows.columnData(5), change.pathAfter?.bytes == rows.columnData(6),
                change.logicalDelta == rows.columnInt64(7), change.allocatedDelta == rows.columnInt64(8),
                change.classification.rawValue == rows.columnText(9),
                change.transferID?.uuidString == rows.columnText(10)
            else { throw StoreInvariantError.ledgerMismatch }
            if change.transferID != nil { transfers.append(change) }
            if change.classification == .ordinary {
                totals[change.source] = try AccountingMath.add(totals[change.source, default: 0], change.allocatedDelta)
            }
            try builder.append(change)
        }
        try ChangeSetValidator.validateAttributionTransfers(in: transfers)
        guard totals[.snapshotComparison, default: 0] == report.accounting.snapshotComparedDelta,
            totals[.fsevents, default: 0] == report.accounting.eventAttributedDelta,
            totals[.reconciliation, default: 0] == report.accounting.reconciliationCorrection
        else { throw StoreInvariantError.ledgerMismatch }
        let ranking = try builder.finish()
        guard report.largestGrowth.isEmpty || !ranking.growth.isEmpty,
            report.largestShrinkage.isEmpty || !ranking.release.isEmpty
        else { throw StoreInvariantError.ledgerMismatch }
        return ranking
    }
}
