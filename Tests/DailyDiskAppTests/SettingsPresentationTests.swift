import DailyDiskCore
import Foundation
import Testing

@testable import DailyDiskApp

@Test("Storage separates missing or inconsistent samples from a measured zero")
@MainActor
func storagePresentation() {
    #expect(StorageSettings.reusableFraction(total: 0, reusable: 0) == nil)
    #expect(StorageSettings.reusableFraction(total: 2, reusable: 3) == nil)
    #expect(StorageSettings.reusableFraction(total: 4, reusable: -1) == nil)
    #expect(StorageSettings.reusableFraction(total: 4, reusable: 0) == 0)
    #expect(StorageSettings.reusableFraction(total: 4, reusable: 1) == 0.25)
    #expect(StorageSettings.reusableFraction(total: 4, reusable: 4) == 1)
    #expect(storageBytes(0) == "0 KB")
    #expect(signedBytes(0) == "0 KB")
}

@Test("Diagnostic rows use the actual kind, reason, status and completed interval")
func runPresentation() {
    let start = Date(timeIntervalSince1970: 1_000)
    let completed = ScanRun(
        kind: .full, reason: .dailySchedule, status: .succeeded, startedAt: start,
        finishedAt: start.addingTimeInterval(530.8))
    #expect(completed.displayKind == "定时全量检查")
    #expect(completed.displayStatus == "已完成")
    #expect(completed.displayDuration?.contains("8") == true)
    #expect(completed.displayDuration?.contains("50") == true)
    let current = ScanRun(kind: .incremental, reason: .manual, status: .running, startedAt: start)
    #expect(current.displayKind == "手动增量检查")
    #expect(current.displayDuration == nil)
    let failed = ScanRun(
        kind: .recovery, reason: .eventStoreChanged, status: .failed, startedAt: start,
        finishedAt: start.addingTimeInterval(-2))
    #expect(failed.displayStatus == "失败")
    #expect(failed.displayDuration == nil)
    let outOfRange = ScanRun(
        kind: .full, reason: .manual, status: .succeeded, startedAt: start,
        finishedAt: Date(timeIntervalSince1970: Double.greatestFiniteMagnitude))
    #expect(outOfRange.displayDuration == nil)
}

@Test("Disclosed filenames retain byte escapes and the exact parent without normalizing paths")
@MainActor
func pathSummaryPresentation() throws {
    let path = try RelativePath(validating: Data([0x61, 0x25, 0x2f, 0x62, 0x0a, 0xff]))
    let display = reversibleDisplayPath(path)
    let parts = PathDisclosureView.split(display)
    #expect(parts.name == "b%0A%FF")
    #expect(parts.parent == "a%25/")
    #expect((parts.parent ?? "") + parts.name == display)
    #expect(PathDisclosureView.split("单个文件").parent == nil)
    #expect(PathDisclosureView.split("A/一/二.txt").name == "二.txt")
    let combining = PathDisclosureView.split("A/B/\u{0301}abc")
    #expect(combining.name == "\u{0301}abc")
    #expect(combining.parent == "A/B/")
}
