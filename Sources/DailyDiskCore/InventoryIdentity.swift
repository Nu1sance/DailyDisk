/// The live device number is for mount validation and FSEvents. Within a verified
/// volume, keep the original inventory key across remounts, including for new paths.
struct InventoryIdentity: Sendable {
    let volume: MonitoredVolume
    let deviceID: UInt64

    func record(_ raw: InventoryRecord) throws -> InventoryRecord {
        guard deviceID != volume.deviceID else { return raw }
        let object = raw.object
        guard object.identity.volumeID == volume.id, object.identity.deviceID == volume.deviceID else {
            throw IncrementalMutationError.volumeMismatch
        }
        let path = InventoryPath(copying: raw.path, deviceID: deviceID)
        return try InventoryRecord(
            object: InventoryObject(
                identity: path.objectIdentity, kind: object.kind, footprint: object.footprint,
                linkCount: object.linkCount,
                modifiedAt: object.modifiedAt, metadataChangedAt: object.metadataChangedAt),
            path: path)
    }

    func batch(_ raw: InventoryRecordBatch) throws -> InventoryRecordBatch {
        guard deviceID != volume.deviceID else { return raw }
        return try InventoryRecordBatch(records: raw.records.map(record))
    }
}

extension InventoryPath {
    /// Reuse the already validated parent and raw bytes. Recomputing the parent
    /// here would parse every path a second time on every subsequent scan.
    fileprivate init(copying path: InventoryPath, deviceID: UInt64) {
        volumeID = path.volumeID
        relativePath = path.relativePath
        parentPath = path.parentPath
        classification = path.classification
        objectIdentity = FileIdentity(volumeID: path.volumeID, deviceID: deviceID, inode: path.objectIdentity.inode)
    }
}
