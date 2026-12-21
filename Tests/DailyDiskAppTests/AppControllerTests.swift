import AppKit
import DailyDiskCore
import Foundation
import SwiftUI
import Testing

@testable import DailyDiskApp
@testable import DailyDiskPlatform
@testable import DailyDiskStore

private struct AppAccessProbe: FullDiskAccessProbing {
    func probe() async -> FullDiskAccessProbeResult {
        FullDiskAccessProbeResult(
            status: .likelyGranted,
            accessiblePaths: [],
            deniedPaths: [],
            missingPaths: []
        )
    }
}

private struct AppNotificationManager: NotificationAuthorizationManaging {
    func authorizationState() async -> NotificationAuthorizationState { .authorized }
    func requestAuthorization() async throws -> Bool { true }
}

private struct AppVolumeDiscovery: VolumeDiscovering {
    func discoverInternalAPFSVolumes() async throws -> VolumeTopology {
        VolumeTopology(domains: [], volumes: [], discoveredAt: Date())
    }
}

private final class AppRegistrationService: LaunchAgentRegistrationServicing, @unchecked Sendable {
    private let lock = NSLock()
    private var value: LaunchAgentStatus
    init(_ value: LaunchAgentStatus) { self.value = value }
    func status() -> LaunchAgentStatus { lock.withLock { value } }
    func register() throws { lock.withLock { value = .enabled } }
    func unregister() throws { lock.withLock { value = .notRegistered } }
}

private actor AppLaunchctlProbe: ProcessRunning {
    private(set) var requests: [ProcessRequest] = []
    private var failRuntimeProbe = false
    func setProbeFailure(_ value: Bool) { failRuntimeProbe = value }
    private var simulatedRunning = false
    func setRunning(_ value: Bool) { simulatedRunning = value }
    private let pauseKickstart: Bool
    private var continuation: CheckedContinuation<Void, Never>?

    init(pauseKickstart: Bool = false) { self.pauseKickstart = pauseKickstart }
    var isPaused: Bool { continuation != nil }
    func resume() {
        continuation?.resume()
        continuation = nil
    }

    func run(_ request: ProcessRequest) async throws -> ProcessResult {
        requests.append(request)
        if failRuntimeProbe && request.arguments.first == "print" { throw URLError(.timedOut) }
        if pauseKickstart, request.arguments.first == "kickstart" {
            await withCheckedContinuation { continuation = $0 }
        }
        let output =
            request.arguments.first == "print"
            ? Data((simulatedRunning ? "state = running\npid = 12345\n" : "state = exited\nlast exit code = 0\n").utf8)
            : Data()
        return ProcessResult(
            terminationStatus: 0,
            standardOutput: output,
            standardError: Data()
        )
    }
}

private func appControlRoot() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("DailyDiskAppControllerTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
        .appendingPathComponent("Control", isDirectory: true)
}

@MainActor
private func makeController(
    control: RunControlStore,
    databaseURL: URL,
    process: AppLaunchctlProbe = AppLaunchctlProbe(),
    now: @escaping @Sendable () -> Date = Date.init
) -> AppController {
    AppController(
        accessProbe: AppAccessProbe(),
        notificationManager: AppNotificationManager(),
        volumeDiscovery: AppVolumeDiscovery(),
        launchAgentManager: LaunchAgentManager(
            service: AppRegistrationService(.enabled),
            bundleURL: URL(fileURLWithPath: "/Applications/DailyDisk.app"),
            processRunner: process,
            userID: 501
        ),
        controlStore: control,
        inspectionService: RuntimeInspectionService(databaseURL: databaseURL),
        dataResetter: DailyDiskDataResetter(testDataRootURL: databaseURL.deletingLastPathComponent()),
        pollingInterval: .seconds(60), now: now
    )
}

@Test("Report paths use reversible byte-safe display escaping")
func reportPathEscaping() throws {
    let path = try RelativePath(validating: Data([0x61, 0x25, 0x0A, 0xFF]))
    #expect(reversibleDisplayPath(path) == "a%25%0A%FF")
}

@Test("Manual button enqueues once and a new controller reconnects")
@MainActor
func appControllerEnqueueAndReconnect() async throws {
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let process = AppLaunchctlProbe()
    let databaseURL = root.deletingLastPathComponent().appendingPathComponent("missing.sqlite")
    let controller = makeController(
        control: control,
        databaseURL: databaseURL,
        process: process
    )
    await controller.scanNow()
    guard case .running(let queued) = controller.scanState else {
        Issue.record("Expected queued scan state")
        return
    }
    #expect(queued.phase == .queued)
    let request = try #require(try await control.pendingRequest())
    await controller.scanNow()
    #expect(try await control.pendingRequest()?.requestID == request.requestID)
    #expect(
        await process.requests.filter { $0.arguments.first == "kickstart" }.count == 1)

    let reconnected = makeController(control: control, databaseURL: databaseURL)
    await reconnected.refreshScanState()
    guard case .running(let restored) = reconnected.scanState else {
        Issue.record("Expected restored queued state")
        return
    }
    #expect(restored.requestID == request.requestID)
    await reconnected.cancelScan()
    guard case .cancelled(let summary) = reconnected.scanState else {
        Issue.record("Queued request should cancel without helper claim")
        return
    }
    #expect(summary?.requestID == request.requestID)
    #expect(try await control.pendingRequest() == nil)
}

@Test("Progress polling preserves immediate feedback while launch is pending")
@MainActor
func pollingDoesNotReplaceSubmissionFeedback() async throws {
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let process = AppLaunchctlProbe(pauseKickstart: true)
    let controller = makeController(
        control: control,
        databaseURL: root.deletingLastPathComponent().appendingPathComponent("missing.sqlite"),
        process: process
    )
    let submission = Task { await controller.scanNow() }
    while !(await process.isPaused) { await Task.yield() }
    await controller.refreshScanState()
    #expect(controller.scanState == .requesting)
    await controller.scanNow()
    #expect(await process.requests.filter { $0.arguments.first == "kickstart" }.count == 1)
    await process.resume()
    await submission.value
    #expect(try await control.pendingRequest() != nil)
}

@Test("Initial refresh discovers an external writer and clears it after release")
@MainActor
func appControllerExternalWriter() async throws {
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let databaseURL = root.deletingLastPathComponent().appendingPathComponent("DailyDisk.sqlite")
    var writer: SQLiteInventoryStore? = try SQLiteInventoryStore(databaseURL: databaseURL)
    try await writer?.prepare()
    let controller = makeController(control: control, databaseURL: databaseURL)
    await controller.refresh()
    guard case .externalWriter = controller.scanState else {
        Issue.record("Expected initial external writer state")
        return
    }
    #expect(controller.scanState.isActive)

    let request = try DailyDiskRunRequest(createdAt: Date(timeIntervalSince1970: 10))
    try await control.enqueue(request)
    _ = try await control.claimPendingRequest()
    var update = request.createdAt
    for phase in [
        ScanProgressPhase.preparing, .discoveringStorage, .replayingEvents,
        .catchingUpEvents, .sealingInventory, .collectingDiagnostics,
        .committing, .publishingReport,
    ] {
        update = update.addingTimeInterval(1)
        await control.publish(
            try ScanProgressSnapshot(
                requestID: request.requestID,
                trigger: .manual,
                mode: .incremental,
                phase: phase,
                startedAt: request.createdAt,
                updatedAt: update
            )
        )
    }
    let summary = try DailyDiskRunSummary(
        requestID: request.requestID,
        trigger: .manual,
        terminalState: .succeeded,
        startedAt: request.createdAt,
        finishedAt: update.addingTimeInterval(1),
        completedDomainCount: 1,
        failedDomainCount: 0,
        reportRunIDs: []
    )
    try await control.complete(summary)
    await controller.refreshScanState()
    guard case .succeeded = controller.scanState else {
        Issue.record("Terminal control state must outrank stale external-writer cache")
        return
    }

    writer = nil
}

@Test("Controller requests cancellation only before finishing")
@MainActor
func appControllerCancellationBoundary() async throws {
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let request = try DailyDiskRunRequest(createdAt: Date(timeIntervalSince1970: 10))
    try await control.enqueue(request)
    _ = try await control.claimPendingRequest()
    let controller = makeController(
        control: control,
        databaseURL: root.deletingLastPathComponent().appendingPathComponent("missing.sqlite")
    )
    let preparing = try ScanProgressSnapshot(
        requestID: request.requestID,
        trigger: .manual,
        mode: .incremental,
        phase: .preparing,
        startedAt: request.createdAt,
        updatedAt: request.createdAt.addingTimeInterval(1)
    )
    await control.publish(preparing)
    await controller.refreshScanState()
    await controller.cancelScan()
    guard case .cancellationRequested = controller.scanState else {
        Issue.record("Expected cancellation request state")
        return
    }
    var cancellationObserved = false
    do {
        try await control.checkCancellation(requestID: request.requestID)
    } catch ScanProgressError.cancelled {
        cancellationObserved = true
    }
    #expect(cancellationObserved)
    let cancellationReconnect = makeController(
        control: control,
        databaseURL: root.deletingLastPathComponent().appendingPathComponent("missing.sqlite")
    )
    await cancellationReconnect.refreshScanState()
    guard case .cancellationRequested = cancellationReconnect.scanState else {
        Issue.record("Persisted cancellation should survive controller recreation")
        return
    }

    // Use a fresh channel to exercise the non-cancellable commit boundary.
    let finishingRoot = appControlRoot()
    defer { try? FileManager.default.removeItem(at: finishingRoot.deletingLastPathComponent()) }
    let finishingControl = try RunControlStore(rootURL: finishingRoot)
    let finishingRequest = try DailyDiskRunRequest(createdAt: Date(timeIntervalSince1970: 20))
    try await finishingControl.enqueue(finishingRequest)
    _ = try await finishingControl.claimPendingRequest()
    var time = finishingRequest.createdAt
    for phase in [
        ScanProgressPhase.preparing, .discoveringStorage, .replayingEvents,
        .catchingUpEvents, .sealingInventory, .collectingDiagnostics, .committing,
    ] {
        time = time.addingTimeInterval(1)
        await finishingControl.publish(
            try ScanProgressSnapshot(
                requestID: finishingRequest.requestID,
                trigger: .manual,
                mode: .incremental,
                phase: phase,
                startedAt: finishingRequest.createdAt,
                updatedAt: time
            )
        )
    }
    let finishingProcess = AppLaunchctlProbe()
    let finishingController = makeController(
        control: finishingControl,
        databaseURL: finishingRoot.deletingLastPathComponent().appendingPathComponent("missing.sqlite"),
        process: finishingProcess
    )
    await finishingController.refreshScanState()
    guard case .finishing(let progress) = finishingController.scanState else {
        Issue.record("Expected finishing state")
        return
    }
    #expect(progress.phase == .committing)
    await finishingController.uninstallDailyRun()
    #expect(finishingController.actionMessage == nil)
    #expect(finishingController.errorMessage != nil)
    await finishingController.cancelScan()
    #expect(try await finishingControl.latestProgress()?.phase == .committing)
    await finishingController.stopCurrentHelper()
    #expect(await finishingProcess.requests.allSatisfy { $0.arguments.first == "print" })
}

private final class AppTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date()
    func now() -> Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
}

@Test("A stopped helper is shown as interrupted instead of spinning indefinitely; retry is explicit")
@MainActor
func appControllerStoppedHelper() async throws {
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let clock = AppTestClock()
    let request = try DailyDiskRunRequest(createdAt: clock.now())
    try await control.enqueue(request)
    _ = try await control.claimPendingRequest()
    let process = AppLaunchctlProbe()
    let controller = AppController(
        accessProbe: AppAccessProbe(), notificationManager: AppNotificationManager(),
        volumeDiscovery: AppVolumeDiscovery(),
        launchAgentManager: LaunchAgentManager(
            service: AppRegistrationService(.enabled), bundleURL: URL(fileURLWithPath: "/Applications/DailyDisk.app"),
            processRunner: process, userID: 501
        ),
        controlStore: control,
        inspectionService: RuntimeInspectionService(
            databaseURL: root.deletingLastPathComponent().appendingPathComponent("missing.sqlite")),
        pollingInterval: .seconds(60), now: { clock.now() }
    )
    await controller.refreshScanState()
    #expect(controller.scanState.isActive)
    clock.advance(16)
    await controller.refreshScanState()
    #expect(controller.scanState == .failed(.helperStopped))
    #expect(try await control.activeRequest()?.requestID == request.requestID)
    #expect(await process.requests.allSatisfy { $0.arguments.first == "print" })
}

@Test("An open idle window discovers a later scheduled run and can cancel it")
@MainActor
func appControllerDiscoversScheduledRun() async throws {
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let controller = makeController(
        control: control, databaseURL: root.deletingLastPathComponent().appendingPathComponent("missing.sqlite"))
    await controller.refreshScanState()
    #expect(controller.scanState == .idle)
    let scheduled = try DailyDiskRunRequest()
    try await control.beginScheduledRun(scheduled)
    await controller.refreshScanState()
    #expect(controller.scanState.progress?.trigger == .scheduled)
    #expect(controller.scanState.progress?.requestID == scheduled.requestID)
    await controller.cancelScan()
    #expect(try await control.cancellationRequest()?.requestID == scheduled.requestID)
}

@Test("Space maintenance enqueues the distinct action and reconnects to non-cancellable progress")
@MainActor
func appSpaceMaintenanceReconnect() async throws {
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let url = root.deletingLastPathComponent().appendingPathComponent("missing.sqlite")
    let controller = makeController(control: control, databaseURL: url)
    await controller.reclaimSpace()
    let pending = try #require(try await control.pendingRequest())
    #expect(pending.action == .reclaimSpace)
    let claimed = try #require(try await control.claimPendingRequest())
    let tracker = try ScanProgressTracker(
        context: ScanProgressContext(requestID: claimed.requestID, trigger: .manual, startedAt: claimed.createdAt),
        reporter: control, cancellationChecker: control, commitBoundary: control)
    try await tracker.transition(to: .preparing, mode: nil)
    try await tracker.transition(to: .reclaimingSpace, mode: nil)
    let restarted = makeController(control: control, databaseURL: url)
    await restarted.refreshScanState()
    guard case .finishing(let progress) = restarted.scanState else {
        Issue.record("Expected non-cancellable maintenance after reconnect")
        return
    }
    #expect(progress.phase == .reclaimingSpace)
    await restarted.cancelScan()
    #expect(try await control.cancellationRequest() == nil)
    try await tracker.transition(to: .verifyingMaintenance, mode: nil)
    try await control.complete(
        DailyDiskRunSummary(
            requestID: claimed.requestID, trigger: .manual, terminalState: .maintenanceCompleted,
            startedAt: claimed.createdAt, finishedAt: Date(), completedDomainCount: 0,
            failedDomainCount: 0, reportRunIDs: []))
    await restarted.refreshScanState()
    guard case .succeeded(let summary) = restarted.scanState else {
        Issue.record("Expected maintenance completion without an inventory report")
        return
    }
    #expect(summary.terminalState == .maintenanceCompleted)
    #expect(summary.completedDomainCount == 0)
}

@Test("Two scheduled runs can finish entirely between GUI polls, including while the Mac sleeps")
@MainActor
func terminalBetweenPolls() async throws {
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let controller = makeController(
        control: control, databaseURL: root.deletingLastPathComponent().appendingPathComponent("missing.sqlite"))
    for index in 0..<2 {
        let start = Date(timeIntervalSince1970: 500.75 + Double(index) * 86400)
        let scheduled = try DailyDiskRunRequest(createdAt: start)
        try await control.beginScheduledRun(scheduled)
        try await control.complete(
            DailyDiskRunSummary(
                requestID: scheduled.requestID, trigger: .scheduled, terminalState: .failed,
                startedAt: start, finishedAt: start.addingTimeInterval(3.5), completedDomainCount: 0,
                failedDomainCount: 1, reportRunIDs: [], errorCategory: index == 0 ? .database : .insufficientSpace))
        await controller.refreshScanState()
        #expect(controller.scanState == .failed(.scanFailed))
        #expect((controller.errorMessage != nil) == (index == 1))
    }
}

@Test("A stale busy terminal does not permanently disable checking and updates")
@MainActor
func writerBusyAfterRelease() async throws {
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let url = root.deletingLastPathComponent().appendingPathComponent("DailyDisk.sqlite")
    var writer: SQLiteInventoryStore? = try SQLiteInventoryStore(databaseURL: url)
    try await writer?.prepare()
    let controller = makeController(control: control, databaseURL: url)
    let request = try DailyDiskRunRequest()
    try await control.beginScheduledRun(request)
    try await control.complete(
        DailyDiskRunSummary(
            requestID: request.requestID, trigger: .scheduled, terminalState: .blockedByWriter,
            startedAt: request.createdAt, finishedAt: Date(), completedDomainCount: 0,
            failedDomainCount: 0, reportRunIDs: []))
    await controller.refreshScanState()
    #expect(controller.scanState == .externalWriter)
    writer = nil
    await controller.refresh()
    #expect(!controller.scanState.isActive)
    #expect(controller.softwareUpdateBlockReason == nil)
}

@Test("Reset rechecks the helper before removal and clears stale storage and disclosure on success")
@MainActor
func safeGUIReset() async throws {
    let parent = appControlRoot().deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: parent) }
    let data = parent.appendingPathComponent("DailyDisk")
    let url = data.appendingPathComponent("DailyDisk.sqlite")
    let control = try RunControlStore(rootURL: data.appendingPathComponent("Control"))
    var writer: SQLiteInventoryStore? = try SQLiteInventoryStore(databaseURL: url)
    try await writer?.prepare()
    writer = nil
    try await control.setDetailRetention(.ninetyDays)
    let process = AppLaunchctlProbe()
    let controller = makeController(control: control, databaseURL: url, process: process)
    await controller.refresh()
    await controller.refreshSpaceUsage()
    #expect(controller.spaceUsage != nil)
    controller.setReportPathDisclosure(true)
    await process.setRunning(true)
    await controller.stopCurrentHelper()
    await controller.resetHistory()
    #expect(controller.launchAgentStatus == .enabled)
    #expect(FileManager.default.fileExists(atPath: url.path))
    #expect(await process.requests.allSatisfy { $0.arguments.first == "print" })
    await process.setRunning(false)
    await controller.resetHistory()
    #expect(controller.launchAgentStatus == .notRegistered)
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(controller.spaceUsage == nil && !controller.discloseReportPaths)
    #expect(controller.detailRetention == .ninetyDays)
    #expect(controller.errorMessage == nil)
}

@Test("A reader blocks reset before task removal, and an unreadable report does not block an explicit reset")
@MainActor
func resetWithMalformedReport() async throws {
    let parent = appControlRoot().deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: parent) }
    let data = parent.appendingPathComponent("DailyDisk")
    let url = data.appendingPathComponent("DailyDisk.sqlite")
    let control = try RunControlStore(rootURL: data.appendingPathComponent("Control"))
    _ = try await expiredHistory(at: url)
    do {
        let lease = try ProcessLease(databaseURL: url)
        defer { withExtendedLifetime(lease) {} }
        try SQLiteDatabase(url: url).execute("UPDATE daily_reports SET payload_json=x'7b'")
    }
    let controller = makeController(control: control, databaseURL: url)
    await controller.refresh()
    #expect(controller.errorMessage != nil)
    do {
        let writer = try SQLiteInventoryStore(databaseURL: url)
        defer { withExtendedLifetime(writer) {} }
        await controller.resetHistory()
        #expect(controller.launchAgentStatus == .enabled)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(controller.errorMessage?.contains("数据库正在使用中") == true)
    }
    do {
        let reader = try SQLiteReportStore(databaseURL: url)
        defer { withExtendedLifetime(reader) {} }
        await controller.resetHistory()
        #expect(controller.launchAgentStatus == .enabled)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(controller.errorMessage?.contains("数据库正在使用中") == true)
    }
    await controller.resetHistory()
    #expect(controller.launchAgentStatus == .notRegistered)
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(controller.errorMessage == nil)
}

@Test("Control initialization failures retain a safe diagnostic across refresh")
@MainActor
func controlInitializationDiagnostic() async {
    let controller = AppController(
        accessProbe: AppAccessProbe(), notificationManager: AppNotificationManager(),
        volumeDiscovery: AppVolumeDiscovery(),
        controlStoreFactory: { throw RunControlStoreError.posix(code: 13) })
    #expect(controller.controlDiagnostic == "initialization: posix(code: 13)")
    await controller.refreshScanState()
    #expect(controller.scanState == .failed(.controlChannel))
    #expect(controller.controlDiagnostic == "initialization: posix(code: 13)")
    await controller.refreshDetailRetention()
    #expect(controller.detailPreferenceError != nil)
}

@Test("Control diagnostics never disclose arbitrary paths or error descriptions")
@MainActor
func sanitizedControlFailure() {
    let privatePath = "/private/fixture-sensitive-path"
    #expect(
        AppController.controlFailureDescription(
            LaunchAgentManagerError.unstableApplicationPath(privatePath), stage: "launch")
            == "launch: unstableApplicationPath")
    #expect(
        AppController.controlFailureDescription(
            NSError(domain: privatePath, code: 17, userInfo: [NSLocalizedDescriptionKey: privatePath]), stage: "request"
        )
            == "request: other(code: 17)")
    #expect(
        AppController.controlFailureDescription(
            LaunchAgentManagerError.launchctlFailed(113), stage: "launch") == "launch: launchctlFailed(113)")
}

@Test("Malformed persisted control data produces an observation diagnostic")
@MainActor
func controlObservationDiagnostic() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let control = try RunControlStore(rootURL: root.appendingPathComponent("Control"))
    let file = root.appendingPathComponent("Control/progress.json")
    try Data("{\"phase\": \"invalid-private-fixture\"}".utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    let controller = makeController(control: control, databaseURL: root.appendingPathComponent("fixture.sqlite"))
    await controller.refreshScanState()
    #expect(controller.scanState == .failed(.controlChannel))
    #expect(controller.controlDiagnostic == "observation: invalidControlJSON")
}

private actor AppBadgeProbe: NotificationAuthorizationManaging {
    private(set) var counts: [Int] = []
    private(set) var removed: [UUID] = []
    func authorizationState() -> NotificationAuthorizationState { .authorized }
    func requestAuthorization() -> Bool { true }
    func setBadgeCount(_ count: Int) { counts.append(count) }
    func removeReportNotification(_ id: UUID) { removed.append(id) }
}

@Test("GUI refresh preserves unread badges, viewing one report clears only that report")
@MainActor
func guiUnreadReportBadges() async throws {
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let probe = AppBadgeProbe()
    let controller = AppController(
        accessProbe: AppAccessProbe(), notificationManager: probe,
        volumeDiscovery: AppVolumeDiscovery(), controlStore: control,
        inspectionService: RuntimeInspectionService(databaseURL: root.appendingPathComponent("absent.sqlite")))
    let first = UUID()
    let second = UUID()
    try await control.enqueueCompletionNotifications(
        DailyDiskRunSummary(
            requestID: UUID(), trigger: .manual, terminalState: .succeeded,
            startedAt: Date(timeIntervalSince1970: 1), finishedAt: Date(timeIntervalSince1970: 2),
            completedDomainCount: 2, failedDomainCount: 0, reportRunIDs: [first, second]))
    await controller.refreshCompletionNotifications(force: true)
    #expect(await probe.counts.last == 2)
    #expect(try await control.notificationState().unread.count == 2)
    let report = try DailyReport(
        runID: ScanRun.ID(first), generatedAt: Date(), storageDomainID: StorageDomain.ID("fixture"),
        accounting: AccountingSummary(
            eventAttributedDelta: 1, reconciliationCorrection: 0,
            reconciledIndexedDelta: 1, dailyDiskOverheadDelta: 0, physicalUsedDelta: 1, physicalUnattributedDelta: 0),
        reconciliation: nil,
        coverage: ScanCoverage(
            visitedPathCount: 1, indexedObjectCount: 1, unreadablePathCount: 0, transientErrorCount: 0),
        largestGrowth: [], largestShrinkage: [], diagnostics: [])
    await controller.didViewReport(report)
    #expect(await probe.counts.last == 1)
    #expect(await probe.removed == [first])
    #expect(try await control.notificationState().unread == [second])
    await controller.setNotificationPreferences(badges: false)
    #expect(await probe.counts.last == 0)
    #expect(try await control.notificationState().unread == [second])
    await controller.setNotificationPreferences(badges: true)
    #expect(await probe.counts.last == 1)
    await controller.markAllReportsRead()
    #expect(await probe.counts.last == 0)
    #expect(try await control.notificationState().unread.isEmpty)
}

@Test("Terminal polling follows helper exit and then stops idle runtime probes")
@MainActor
func terminalPollingReleasesUpdateGate() async throws {
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let process = AppLaunchctlProbe()
    let clock = AppTestClock()
    let controller = makeController(
        control: control, databaseURL: root.deletingLastPathComponent().appendingPathComponent("missing.sqlite"),
        process: process, now: { clock.now() })
    let request = try DailyDiskRunRequest(createdAt: Date())
    try await control.enqueue(request)
    _ = try await control.claimPendingRequest()
    await process.setRunning(true)
    await controller.refreshScanState()
    #expect(controller.helperRuntimeStatus?.isRunning == true)
    for phase in [
        ScanProgressPhase.preparing, .discoveringStorage, .replayingEvents, .catchingUpEvents, .sealingInventory,
        .collectingDiagnostics, .committing, .publishingReport,
    ] {
        await control.publish(
            try ScanProgressSnapshot(
                requestID: request.requestID, trigger: .manual, mode: .incremental, phase: phase,
                startedAt: request.createdAt, updatedAt: Date()))
    }
    let summary = try DailyDiskRunSummary(
        requestID: request.requestID, trigger: .manual, terminalState: .succeeded, startedAt: request.createdAt,
        finishedAt: Date(), completedDomainCount: 1, failedDomainCount: 0, reportRunIDs: [])
    try await control.complete(summary)
    await controller.refreshScanState()
    #expect(!controller.scanState.isActive)
    #expect(controller.softwareUpdateBlockReason != nil)
    clock.advance(4)
    await controller.refreshScanState()
    #expect(controller.helperRuntimeStatus?.isRunning == true)
    let checksBeforeExit = await process.requests.count
    await process.setRunning(false)
    await controller.refreshScanState()
    #expect(await process.requests.count == checksBeforeExit)
    await process.setProbeFailure(true)
    clock.advance(4)
    await controller.refreshScanState()
    #expect(controller.helperRuntimeStatus?.isRunning == true)
    #expect(controller.softwareUpdateBlockReason != nil)
    await process.setProbeFailure(false)
    clock.advance(4)
    await controller.refreshScanState()
    #expect(controller.helperRuntimeStatus?.isRunning == false)
    let checksAfterExit = await process.requests.count
    for _ in 0..<5 {
        clock.advance(4)
        await controller.refreshScanState()
    }
    #expect(await process.requests.count == checksAfterExit)
    await controller.refresh()
    #expect(controller.softwareUpdateBlockReason == nil)
}

@Test("Detail lifetime changes require confirmation only for shorter or previously unset lifetimes")
@MainActor
func detailRetentionSettings() async throws {
    for old in [nil] + DetailRetention.allCases.map(Optional.some) {
        for policy in DetailRetention.allCases {
            let oldDays = old == nil || old == .forever ? Int.max : old?.rawValue ?? 0
            #expect(policy.shortens(old) == (policy != .forever && policy.rawValue < oldDays))
        }
    }
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let databaseURL = root.deletingLastPathComponent().appendingPathComponent("test.sqlite")
    let controller = makeController(control: control, databaseURL: databaseURL)
    await controller.refreshDetailRetention()
    #expect(controller.detailRetention == .thirtyDays)
    #expect(try await control.detailRetention() == nil)
    let store = try SQLiteInventoryStore(databaseURL: databaseURL)
    try await store.prepare()
    try await store.begin(run: ScanRun(kind: .full, reason: .manual, status: .running, startedAt: Date()))
    await controller.refreshDetailRetention()
    #expect(controller.detailRetention == nil)
    await controller.saveDetailRetention(.ninetyDays)
    #expect(controller.detailRetention == .ninetyDays)
    try await control.enqueue(DailyDiskRunRequest())
    await controller.saveDetailRetention(.sevenDays)
    #expect(controller.detailPreferenceError != nil)
    #expect(try await control.detailRetention() == .ninetyDays)
    await controller.refreshDetailRetention()
    #expect(controller.detailPreferenceError == nil)
    #expect(controller.detailRetention == .ninetyDays)
}

private func expiredHistory(at url: URL, multipleDays: Bool = false) async throws
    -> (ScanRun.ID, StorageDomain.ID, RelativePath)
{
    let store = try SQLiteInventoryStore(databaseURL: url)
    try await store.prepare()
    let db = try SQLiteDatabase(url: url)
    try db.execute(
        """
        INSERT INTO storage_domains VALUES('test','test','Test',1);
        INSERT INTO volumes(id,storage_domain_id,device_id,mount_path,display_name,role,is_internal,
          is_removable,is_read_only,supports_persistent_events,topology_fingerprint,inventory_mode)
        VALUES('v','test',1,'/test','Data','data',1,0,0,1,'test','full');
        """)
    let first = ScanRun.ID()
    let domain = StorageDomain.ID("test")
    let path = try RelativePath(validating: Data([0x61, 0x2f, 0xfe]))
    let volume = MonitoredVolume.ID("v")
    let encoder = JSONEncoder()
    let change = try ChangeRecord(
        runID: first, volumeID: volume,
        objectIdentity: FileIdentity(volumeID: volume, deviceID: 1, inode: UInt64.max),
        kind: .snapshotAddition, pathBefore: nil, pathAfter: path,
        effect: .objectTransition(before: nil, after: FileFootprint(logicalBytes: 200, allocatedBytes: 4096)))
    for index in 0...32 {
        let run = index == 0 ? first : ScanRun.ID()
        let id = run.rawValue.uuidString
        let time = 100 + index * (multipleDays ? 86400 : 1)
        let bytes: Int64 = index == 0 ? 4096 : 0
        let original = try DailyReport(
            runID: run, generatedAt: Date(timeIntervalSince1970: Double(time)),
            storageDomainID: domain,
            accounting: AccountingSummary(
                snapshotComparedDelta: bytes, eventAttributedDelta: 0, reconciliationCorrection: 0,
                reconciledIndexedDelta: bytes, dailyDiskOverheadDelta: 0, physicalUsedDelta: bytes,
                physicalUnattributedDelta: 0),
            reconciliation: nil,
            coverage: ScanCoverage(
                visitedPathCount: 1, indexedObjectCount: 1, unreadablePathCount: 0, transientErrorCount: 0),
            largestGrowth: [], largestShrinkage: [], diagnostics: [])
        try db.execute(
            """
            INSERT INTO scan_runs(id,kind,reason,status,started_at,finished_at)
            VALUES('\(id)','full','dailySchedule','succeeded',1,\(time));
            INSERT INTO storage_samples(run_id,storage_domain_id,sampled_at,capacity_bytes,used_bytes,available_bytes)
            VALUES('\(id)','test',\(time),8192,4096,4096);
            """)
        let report = try db.prepare(
            """
            INSERT INTO daily_reports VALUES('\(id)','test',\(time),0,0,\(bytes),0,\(bytes),0,?,\(bytes),\(time))
            """)
        try report.bind(encoder.encode(original), at: 1)
        _ = try report.step()
    }
    let ledger = try db.prepare(
        """
        INSERT INTO change_ledger(run_id,volume_id,kind,source,path_after,logical_delta,allocated_delta,classification,payload_json)
        VALUES(?,'v','snapshotAddition','snapshotComparison',?,200,4096,'ordinary',?)
        """)
    try ledger.bind(first.rawValue.uuidString, at: 1)
    try ledger.bind(path.bytes, at: 2)
    try ledger.bind(LedgerPayload.encode(change, encoder: encoder), at: 3)
    _ = try ledger.step()
    try await store.maintainSpace(detailRetention: .thirtyDays, availableBytes: { Int64.max })
    #expect(try db.scalarInt64("SELECT COUNT(*) FROM change_ledger") == 0)
    return (first, domain, path)
}

@Test("Older reports survive expiry in history, notification navigation and JSON export")
@MainActor
func detailRetentionHistoryExport() async throws {
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let url = root.deletingLastPathComponent().appendingPathComponent("DailyDisk.sqlite")
    let (first, domain, path) = try await expiredHistory(at: url)
    let service = RuntimeInspectionService(databaseURL: url)
    // Notification delivery can race the first foreground refresh. The target
    // is outside the first page and must not change the paging cursor.
    let cold = makeController(control: control, databaseURL: url)
    await cold.openNotificationReport(first.rawValue)
    #expect(cold.selectedReport?.runID == first)
    await cold.refresh()
    #expect(cold.selectedReport?.runID == first)
    #expect(cold.additionalHistoryReport?.runID == first)
    #expect(cold.reports.count == 30 && cold.canLoadOlderReports)
    await cold.loadOlderReports()
    #expect(cold.additionalHistoryReport == nil)
    #expect(cold.reports.count == 33 && cold.reports.last?.runID == first)
    cold.setReportPathDisclosure(true)
    #expect(await !cold.openNotificationReport(UUID()))
    #expect(!cold.discloseReportPaths)
    #expect(cold.selectedReport?.runID == first)
    #expect(cold.errorMessage != nil)
    let controller = makeController(control: control, databaseURL: url)
    await controller.refresh()
    #expect(controller.needsRetentionChoice)
    #expect(controller.reports.count == 30 && controller.canLoadOlderReports)
    await controller.loadOlderReports()
    #expect(controller.reports.count == 33 && !controller.canLoadOlderReports)
    let oldest = try #require(controller.reports.last)
    #expect(oldest.runID == first)
    #expect(oldest.pathRanking?.growth.first?.path == path)
    #expect(oldest.pathRanking?.directoryGrowth.contains { $0.path.bytes == Data([0x61]) } == true)
    controller.setReportPathDisclosure(true)
    await controller.openNotificationReport(first.rawValue)
    #expect(controller.selectedReport == oldest)
    #expect(!controller.discloseReportPaths)
    let latest = try #require(controller.latestReport)
    #expect(try await controller.expiredDetailDays(for: oldest) == 30)
    #expect(try await controller.expiredDetailDays(for: latest) == nil)
    controller.setReportPathDisclosure(true)
    controller.enterHistory(with: latest)
    #expect(controller.selectedReport?.reportIdentity == latest.reportIdentity)
    #expect(!controller.discloseReportPaths)
    controller.selectReport(oldest)
    let page = try await controller.reportChangePage(oldest, afterSequence: 0, filter: .all)
    #expect(page.expiredAfterDays == 30)
    let data = try #require(try await service.reportJSON(runID: first, storageDomainID: domain))
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    #expect(try decoder.decode(DailyReport.self, from: data) == oldest)
    await controller.saveDetailRetention(.forever)
    #expect(!controller.needsRetentionChoice)
}

/// Requires a graphical macOS session. Never orders a window on screen or
/// initializes the production app, LaunchAgent or notification manager.
@Test(
    "History reveals the selected notification, paged and trend rows in the native list",
    .enabled(if: ProcessInfo.processInfo.environment["DAILYDISK_RUN_GUI_TESTS"] == "1"))
@MainActor
func historyListVisibility() async throws {
    _ = NSApplication.shared
    let root = appControlRoot()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let control = try RunControlStore(rootURL: root)
    let url = root.deletingLastPathComponent().appendingPathComponent("DailyDisk.sqlite")
    let (first, _, _) = try await expiredHistory(at: url, multipleDays: true)
    let controller = makeController(control: control, databaseURL: url)
    await controller.refresh()
    try #require(await controller.openNotificationReport(first.rawValue))
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 700, height: 600), styleMask: [.borderless],
        backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer {
        window.contentView = nil
        window.close()
    }
    let host = NSHostingView(rootView: HistoryView(controller: controller).frame(width: 700, height: 600))
    window.contentView = host
    func table(in view: NSView) -> NSTableView? {
        if let list = view as? NSTableView { return list }
        for child in view.subviews {
            if let list = table(in: child) { return list }
        }
        return nil
    }
    func checkVisible(_ expectedRow: Int) async throws {
        for _ in 0..<60 {
            host.layoutSubtreeIfNeeded()
            if let list = table(in: host), list.selectedRow == expectedRow,
                list.visibleRect.contains(list.rect(ofRow: expectedRow))
            {
                return
            }
            try await Task.sleep(for: .milliseconds(35))
        }
        guard let list = table(in: host) else {
            Issue.record("Missing history list for row \(expectedRow)")
            return
        }
        let actual = list.selectedRow
        let count = list.numberOfRows
        let target = expectedRow < count ? list.rect(ofRow: expectedRow) : .zero
        Issue.record(
            "Expected row \(expectedRow) at \(target), selected \(actual) of \(count), visible \(list.visibleRect)")
    }
    try await checkVisible(0)
    await controller.loadOlderReports()
    try #require(controller.reports.count == 33)
    try await checkVisible(32)
    controller.enterHistory(with: controller.reports[13])
    try await checkVisible(13)
    controller.enterHistory(with: controller.reports[27])
    try await checkVisible(27)
    #expect(!controller.discloseReportPaths)
}
