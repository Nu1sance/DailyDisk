import DailyDiskCore
import Foundation

/// Only pre-schema-9, published full snapshots can enter this repair.
/// Keep the two original sequence cursors even if a previous batch removed the
/// root pair. Each delete and the corresponding cursor advance commit together.
extension SQLiteDatabase {
    var hasDeviceRepairWork: Bool {
        get throws { try scalarInt64("SELECT EXISTS(SELECT 1 FROM device_repair_queue)") == 1 }
    }

    var needsDeviceCompaction: Bool {
        get throws { try scalarInt64("SELECT needs_compaction FROM device_repair_state") == 1 }
    }

    /// A low-space pause leaves both cursors and the compaction marker intact.
    func repairDeviceHistory(canContinue: () throws -> Bool) throws -> Bool {
        while let job = try nextDeviceRepair() {
            guard try canContinue() else { return false }
            try transaction {
                try repairBatch(job)
            }
        }
        return true
    }

    private struct Job {
        let run: String
        let volume: String?
        var addedDevice: Int64?
        var removedDevice: Int64?
        var addedThrough: Int64
        var removedThrough: Int64
    }

    private func nextDeviceRepair() throws -> Job? {
        let row = try prepare(
            """
            SELECT q.run_id, q.added_device, q.removed_device, q.added_through, q.removed_through,
              COALESCE(q.volume_id,
                (SELECT l.volume_id FROM change_ledger l WHERE l.run_id=q.run_id ORDER BY l.sequence LIMIT 1))
            FROM device_repair_queue q
            JOIN scan_runs s ON s.id=q.run_id AND s.status='succeeded' AND s.kind='full'
            WHERE EXISTS(SELECT 1 FROM daily_reports d WHERE d.run_id=q.run_id AND d.published_at IS NOT NULL)
            LIMIT 1
            """)
        guard try row.step(), let run = row.columnText(0) else { return nil }
        return Job(
            run: run, volume: row.columnText(5),
            addedDevice: row.columnIsNull(1) ? nil : row.columnInt64(1),
            removedDevice: row.columnIsNull(2) ? nil : row.columnInt64(2),
            addedThrough: row.columnInt64(3), removedThrough: row.columnInt64(4))
    }

    private func finishRepair(_ job: Job) throws {
        let done = try prepare("DELETE FROM device_repair_queue WHERE run_id=?")
        try done.bind(job.run, at: 1)
        _ = try done.step()
    }

    private struct Endpoint {
        let sequence: Int64
        let device: Int64
        let inode: Int64
        let path: RelativePath
        let footprint: FileFootprint
    }

    // Cross-check every redundant column against the validated legacy Codable
    // payload. A malformed or unrelated entry is never a deletion candidate.
    private func endpoint(_ row: SQLiteStatement, job: Job, adding: Bool, decoder: JSONDecoder) -> Endpoint? {
        let kind: ChangeKind = adding ? .snapshotAddition : .snapshotRemoval
        guard let data = row.columnData(1),
            let change = try? decoder.decode(ChangeRecord.self, from: data),
            change.runID.rawValue.uuidString == job.run, change.volumeID.rawValue == job.volume,
            change.kind == kind, change.classification == .ordinary,
            let path = change.attributionPath, path.bytes == row.columnData(2),
            change.logicalDelta == row.columnInt64(3), change.allocatedDelta == row.columnInt64(4),
            case .objectTransition(let before, let after) = change.effect,
            let footprint = adding ? after : before,
            let device = UInt32(exactly: change.objectIdentity.deviceID), device != 0
        else { return nil }
        return Endpoint(
            sequence: row.columnInt64(0), device: Int64(device),
            inode: Int64(bitPattern: change.objectIdentity.inode), path: path, footprint: footprint)
    }

    private func stream(_ job: Job, adding: Bool) throws -> SQLiteStatement {
        let path = adding ? "path_after" : "path_before"
        let other = adding ? "path_before" : "path_after"
        let query = try prepare(
            """
            SELECT sequence, payload_json, \(path), logical_delta, allocated_delta
            FROM change_ledger INDEXED BY change_ledger_run_idx
            WHERE run_id=? AND sequence>? AND volume_id=? AND kind=?
              AND source='snapshotComparison' AND classification='ordinary' AND transfer_id IS NULL
              AND \(other) IS NULL AND \(path) IS NOT NULL
            ORDER BY sequence
            """)
        try query.bind(job.run, at: 1)
        try query.bind(adding ? job.addedThrough : job.removedThrough, at: 2)
        try query.bind(job.volume, at: 3)
        try query.bind(adding ? ChangeKind.snapshotAddition.rawValue : ChangeKind.snapshotRemoval.rawValue, at: 4)
        return query
    }
}

extension SQLiteDatabase {
    private func identifyRemount(_ job: inout Job, decoder: JSONDecoder) throws -> Bool {
        guard let volume = job.volume, UUID(uuidString: volume) != nil else { return false }
        let published = try prepare(
            """
            SELECT 1 FROM daily_reports d JOIN volumes v ON v.storage_domain_id=d.storage_domain_id
            WHERE d.run_id=? AND d.published_at IS NOT NULL AND v.id=? AND v.role='data'
              AND v.is_internal=1 AND v.is_removable=0 AND v.filesystem_uuid=v.id
            """)
        try published.bind(job.run, at: 1)
        try published.bind(volume, at: 2)
        guard try published.step() else { return false }
        // A single pass covers both roots. Reading only the first/last ledger
        // entry would miss old identities preserved under opaque directories.
        let roots = try prepare(
            """
            SELECT sequence, payload_json, COALESCE(path_after,path_before), logical_delta, allocated_delta, kind
            FROM change_ledger INDEXED BY change_ledger_run_idx
            WHERE run_id=? AND volume_id=? AND source='snapshotComparison' AND classification='ordinary'
              AND transfer_id IS NULL AND (
                (kind='snapshotAddition' AND path_before IS NULL AND path_after=x'') OR
                (kind='snapshotRemoval' AND path_after IS NULL AND path_before=x''))
            LIMIT 3
            """)
        try roots.bind(job.run, at: 1)
        try roots.bind(volume, at: 2)
        var newRoot: Endpoint?
        var oldRoot: Endpoint?
        while try roots.step() {
            let adding = roots.columnText(5) == ChangeKind.snapshotAddition.rawValue
            guard let root = endpoint(roots, job: job, adding: adding, decoder: decoder) else { return false }
            if adding {
                guard newRoot == nil else { return false }
                newRoot = root
            } else {
                guard oldRoot == nil else { return false }
                oldRoot = root
            }
        }
        guard let new = newRoot, let old = oldRoot, new.inode == old.inode, new.device != old.device
        else { return false }
        job.addedDevice = new.device
        job.removedDevice = old.device
        return true
    }

    // Snapshot transitions were emitted in signed (device, inode) order. Seek
    // through each device's subsequence independently. Never load a whole run,
    // build a temporary path index or delete under an open ledger cursor.
    private func pairs(_ job: inout Job, decoder: JSONDecoder) throws -> (ids: [Int64], finished: Bool) {
        let additions = try stream(job, adding: true)
        let removals = try stream(job, adding: false)
        func next(_ row: SQLiteStatement, adding: Bool, job: Job) throws -> Endpoint? {
            while try row.step() {
                if let entry = endpoint(row, job: job, adding: adding, decoder: decoder),
                    entry.device == (adding ? job.addedDevice : job.removedDevice)
                {
                    return entry
                }
            }
            return nil
        }
        var ids: [Int64] = []
        var a = try next(additions, adding: true, job: job)
        var b = try next(removals, adding: false, job: job)
        for _ in 0..<2048 {
            guard let new = a, let old = b else { return (ids, true) }
            if new.inode == old.inode, new.path == old.path, new.footprint == old.footprint {
                ids.append(new.sequence)
                ids.append(old.sequence)
            }
            if new.inode <= old.inode {
                a = try next(additions, adding: true, job: job)
            }
            if new.inode >= old.inode {
                b = try next(removals, adding: false, job: job)
            }
        }
        // Resume directly at both lookaheads. One stream may skip millions of
        // rows before its first match even if the other consumed the batch.
        guard let a, let b else { return (ids, true) }
        job.addedThrough = a.sequence - 1
        job.removedThrough = b.sequence - 1
        return (ids, false)
    }

    private func repairBatch(_ input: Job) throws {
        var job = input
        let decoder = JSONDecoder()
        if job.addedDevice == nil || job.removedDevice == nil {
            guard try identifyRemount(&job, decoder: decoder) else {
                return try finishRepair(job)
            }
        }
        let (ids, finished) = try pairs(&job, decoder: decoder)
        if !ids.isEmpty {
            let delete = try prepare("DELETE FROM change_ledger WHERE sequence=? AND run_id=?")
            for id in ids.sorted() {
                try delete.reset()
                try delete.bind(id, at: 1)
                try delete.bind(job.run, at: 2)
                _ = try delete.step()
                guard changes == 1 else { throw StoreInvariantError.ledgerMismatch }
            }
            let mark = try prepare(
                "UPDATE device_repair_state SET removed_pairs=removed_pairs+?, needs_compaction=1 WHERE singleton=1")
            try mark.bind(Int64(ids.count / 2), at: 1)
            _ = try mark.step()
            guard changes == 1 else { throw StoreInvariantError.ledgerMismatch }
        }
        if finished { return try finishRepair(job) }
        let progress = try prepare(
            """
            UPDATE device_repair_queue SET added_device=?, removed_device=?, added_through=?, removed_through=?, volume_id=?
            WHERE run_id=?
            """)
        try progress.bind(job.addedDevice, at: 1)
        try progress.bind(job.removedDevice, at: 2)
        try progress.bind(job.addedThrough, at: 3)
        try progress.bind(job.removedThrough, at: 4)
        try progress.bind(job.volume, at: 5)
        try progress.bind(job.run, at: 6)
        _ = try progress.step()
        guard changes == 1 else { throw StoreInvariantError.ledgerMismatch }
    }
}
