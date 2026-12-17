import DailyDiskCore
import Foundation

/// The row already stores both raw paths, run, volume, kind and classification.
/// Only object transitions use a compact array. Other effects and existing rows
/// keep the original ChangeRecord object. Report JSON is independent of this format.
enum LedgerPayload {
    static let columns = """
        l.payload_json, l.volume_id, l.kind, l.source, l.path_before, l.path_after,
        l.logical_delta, l.allocated_delta, l.classification, l.transfer_id
        """

    static func encode(_ change: ChangeRecord, encoder: JSONEncoder) throws -> Data {
        guard case .objectTransition(let before, let after) = change.effect else {
            return try encoder.encode(change)
        }
        // ChangeRecord validates a 1:1 correspondence between paths and footprints.
        var values: [UInt64] = [1, change.objectIdentity.deviceID, change.objectIdentity.inode]
        for case let footprint? in [before, after] {
            values.append(UInt64(footprint.logicalBytes))
            values.append(UInt64(footprint.allocatedBytes))
        }
        return try encoder.encode(values)
    }

    static func decode(_ row: SQLiteStatement, runID: ScanRun.ID, decoder: JSONDecoder) throws -> ChangeRecord {
        // Both readers select sequence followed by columns.
        guard let payload = row.columnData(1), let volume = row.columnText(2) else {
            throw StoreInvariantError.corruptStoredValue("Missing change")
        }
        guard payload.first == UInt8(ascii: "[") else {
            let change = try decoder.decode(ChangeRecord.self, from: payload)
            guard change.runID == runID, change.volumeID.rawValue == volume else {
                throw StoreInvariantError.corruptStoredValue("Change identity mismatch")
            }
            return change
        }
        let values = try decoder.decode([UInt64].self, from: payload)
        guard values.count >= 3, values[0] == 1,
            let kind = row.columnText(3).flatMap(ChangeKind.init(rawValue:)),
            kind.source.rawValue == row.columnText(4),
            let classification = row.columnText(9).flatMap(InventoryClassification.init(rawValue:)),
            row.columnIsNull(10)
        else { throw StoreInvariantError.corruptStoredValue("Invalid change header") }
        let before = try row.columnData(5).map(RelativePath.init(validating:))
        let after = try row.columnData(6).map(RelativePath.init(validating:))
        var index = 3
        func footprint(for path: RelativePath?) throws -> FileFootprint? {
            guard path != nil else { return nil }
            guard index + 1 < values.count, let logical = Int64(exactly: values[index]),
                let allocated = Int64(exactly: values[index + 1])
            else { throw StoreInvariantError.corruptStoredValue("Invalid change footprint") }
            index += 2
            return try FileFootprint(logicalBytes: logical, allocatedBytes: allocated)
        }
        let volumeID = MonitoredVolume.ID(volume)
        let change = try ChangeRecord(
            runID: runID, volumeID: volumeID,
            objectIdentity: FileIdentity(volumeID: volumeID, deviceID: values[1], inode: values[2]),
            kind: kind, pathBefore: before, pathAfter: after,
            effect: .objectTransition(before: footprint(for: before), after: footprint(for: after)),
            classification: classification)
        guard index == values.count, change.logicalDelta == row.columnInt64(7),
            change.allocatedDelta == row.columnInt64(8)
        else { throw StoreInvariantError.ledgerMismatch }
        return change
    }
}
