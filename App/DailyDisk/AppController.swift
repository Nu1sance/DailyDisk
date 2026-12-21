import AppKit
import Combine
import DailyDiskCore
import DailyDiskPlatform
import DailyDiskStore
import Foundation

@MainActor
final class AppController: ObservableObject {
    @Published private(set) var fullDiskAccess = FullDiskAccessProbeResult(
        status: .inconclusive,
        accessiblePaths: [],
        deniedPaths: [],
        missingPaths: []
    )
    @Published private(set) var completionNotifications = CompletionNotificationState()
    private var lastNotificationRead = Date.distantPast
    private var appliedBadge: Int?
    private var notificationRefreshSequence: UInt64 = 0

    func refreshCompletionNotifications(force: Bool = false) async {
        guard let controlStore, force || now().timeIntervalSince(lastNotificationRead) >= 2 else { return }
        lastNotificationRead = now()
        notificationRefreshSequence &+= 1
        let sequence = notificationRefreshSequence
        do {
            let state = try await controlStore.notificationState()
            guard sequence == notificationRefreshSequence else { return }
            completionNotifications = state
            if force || appliedBadge != state.badgeCount {
                try await notificationManager.setBadgeCount(state.badgeCount)
                appliedBadge = sequence == notificationRefreshSequence ? state.badgeCount : nil
            }
        } catch {
            // Notification availability must not overwrite scan diagnostics.
        }
    }

    func setNotificationPreferences(enabled: Bool? = nil, sound: Bool? = nil, badges: Bool? = nil) async {
        guard let controlStore else { return }
        do {
            try await controlStore.setNotificationPreferences(enabled: enabled, sound: sound, badges: badges)
            await refreshCompletionNotifications(force: true)
        } catch { errorMessage = "无法保存通知设置。" }
    }

    func sendTestNotification() async {
        do {
            try await notificationManager.sendTestNotification(sound: completionNotifications.sound)
            actionMessage = "测试通知已提交系统。显示方式由系统通知设置和专注模式决定。"
        } catch { errorMessage = "无法发送测试通知，请检查系统通知权限。" }
    }

    func didViewReport(_ report: DailyReport) async {
        guard let controlStore else { return }
        do {
            try await controlStore.markReportRead(report.runID.rawValue)
            try? await notificationManager.removeReportNotification(report.runID.rawValue)
            await refreshCompletionNotifications(force: true)
        } catch { errorMessage = "无法更新报告已读状态。" }
    }

    func markAllReportsRead() async {
        guard let controlStore else { return }
        do {
            let unread = try await controlStore.notificationState().unread
            try await controlStore.markAllReportsRead()
            for id in unread { try? await notificationManager.removeReportNotification(id) }
            await refreshCompletionNotifications(force: true)
        } catch { errorMessage = "无法更新报告已读状态。" }
    }

    @discardableResult
    func openNotificationReport(_ id: UUID) async -> Bool {
        guard !Task.isCancelled else { return false }
        setReportPathDisclosure(false)
        do {
            let report = try await inspectionService.report(runID: ScanRun.ID(id))
            guard !Task.isCancelled else { return false }
            guard let report else {
                errorMessage = "这份报告已不存在，可能已重置历史。"
                return false
            }
            enterHistory(with: report)
            return true
        } catch {
            if !Task.isCancelled { errorMessage = "暂时无法读取这份报告，请稍后在历史中查看。" }
            return false
        }
    }

    @Published private(set) var notificationState: NotificationAuthorizationState = .unknown
    @Published private(set) var launchAgentStatus: LaunchAgentStatus = .unknown
    @Published private(set) var helperRuntimeStatus: LaunchAgentRuntimeStatus?
    @Published private(set) var topology: VolumeTopology?
    @Published private(set) var latestReport: DailyReport?
    @Published private(set) var reports: [DailyReport] = []
    @Published private(set) var selectedReport: DailyReport?
    @Published private(set) var discloseReportPaths = false
    @Published private(set) var inspectionSnapshot: RuntimeInspectionSnapshot? {
        didSet { inspectionRevision &+= 1 }
    }
    private(set) var inspectionRevision = 0
    @Published private(set) var scanState: AppScanState = .idle
    @Published private(set) var isRefreshing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var actionMessage: String?

    @Published private(set) var updatePreparation: UpdatePreparation?
    @Published private(set) var isPreparingUpdate = false
    private let updateCoordinator: UpdateCoordinator?
    var softwareUpdateBlockReason: String? {
        if scanState.isActive { return "正在检查或保存结果，任务结束后可更新。" }
        if helperRuntimeStatus?.isRunning == true { return "后台任务正在收尾，退出后可更新。" }
        if updatePreparation != nil || isPreparingUpdate { return "正在准备安装或等待恢复运行，请先完成当前操作。" }
        if !hasRefreshed { return "正在读取应用状态，请稍候。" }
        return nil
    }

    lazy var softwareUpdater = SoftwareUpdater(coordinator: updateCoordinator) { [weak self] in
        guard let self else { return false }
        return self.hasRefreshed && self.updatePreparation == nil && !self.isPreparingUpdate
    }

    private let accessProbe: any FullDiskAccessProbing
    private let notificationManager: any NotificationAuthorizationManaging
    private let volumeDiscovery: any VolumeDiscovering
    private let launchAgentManager: LaunchAgentManager
    @Published private(set) var controlDiagnostic: String?
    private let controlStore: RunControlStore?
    private let inspectionService: RuntimeInspectionService
    private let dataResetter: DailyDiskDataResetter
    private let pollingInterval: Duration
    private var progressPollingTask: Task<Void, Never>?
    private var trackedRequestID: UUID?
    private var loadedTerminalRequestID: UUID?
    private var lastHelperCheck = Date.distantPast
    private var isReadingProgress = false
    private var isSubmittingScanRequest = false
    private var observedRequestID: UUID?
    private var observedRequestAt = Date()
    private let now: @Sendable () -> Date
    @Published private(set) var hasRefreshed = false

    init(
        accessProbe: any FullDiskAccessProbing = FullDiskAccessProbe(),
        notificationManager: (any NotificationAuthorizationManaging)? = nil,
        volumeDiscovery: any VolumeDiscovering = APFSVolumeProvider(),
        launchAgentManager: LaunchAgentManager = LaunchAgentManager(),
        controlStore: RunControlStore? = nil,
        controlStoreFactory: () throws -> RunControlStore = { try RunControlStore() },
        inspectionService: RuntimeInspectionService = RuntimeInspectionService(),
        dataResetter: DailyDiskDataResetter? = nil,
        pollingInterval: Duration = .milliseconds(500),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.accessProbe = accessProbe
        if let notificationManager {
            self.notificationManager = notificationManager
        } else {
            self.notificationManager = NotificationManager()
        }
        self.volumeDiscovery = volumeDiscovery
        self.launchAgentManager = launchAgentManager
        let resolvedControl: RunControlStore?
        do {
            resolvedControl = try controlStore ?? controlStoreFactory()
        } catch {
            resolvedControl = nil
            controlDiagnostic = Self.controlFailureDescription(error, stage: "initialization")
        }
        self.controlStore = resolvedControl
        self.updateCoordinator = resolvedControl.map { UpdateCoordinator(control: $0, manager: launchAgentManager) }
        self.inspectionService = inspectionService
        self.dataResetter = dataResetter ?? DailyDiskDataResetter()
        self.pollingInterval = pollingInterval
        self.now = now
    }

    deinit {
        progressPollingTask?.cancel()
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        errorMessage = nil
        await refreshCompletionNotifications(force: true)
        await refreshDetailRetention()
        await refreshUpdatePreparation()
        await refreshScanState()
        startProgressPolling()
        async let access = accessProbe.probe()
        async let notifications = notificationManager.authorizationState()
        do {
            topology = try await volumeDiscovery.discoverInternalAPFSVolumes()
            let inspection = try await inspectionService.loadSnapshot(historyLimit: historyLimit, verify: false)
            inspectionSnapshot = inspection
            applyReports(from: inspection)
        } catch {
            errorMessage = "无法刷新 DailyDisk 状态。"
        }
        fullDiskAccess = await access
        notificationState = await notifications
        launchAgentStatus = await launchAgentManager.status()
        helperRuntimeStatus = try? await launchAgentManager.runtimeStatus()
        await refreshScanState()
        if scanState.isActive {
            await ensureOutstandingRequestIsStarted()
        }
        startProgressPolling()
        hasRefreshed = true
        isRefreshing = false
    }

    @Published private(set) var detailRetention: DetailRetention?
    @Published private(set) var detailPreferenceError: String?
    @Published private(set) var savingDetailRetention = false
    @Published private(set) var detailPreferenceLoaded = false

    private var detailPreferenceRevision = 0

    var needsRetentionChoice: Bool {
        detailPreferenceLoaded && detailRetention == nil && detailPreferenceError == nil && latestReport != nil
    }

    func refreshDetailRetention() async {
        guard let controlStore else {
            detailPreferenceError = "无法连接后台任务，暂时无法读取或修改保留期限。请重新打开应用。"
            return
        }
        guard !savingDetailRetention else { return }
        detailPreferenceRevision &+= 1
        let revision = detailPreferenceRevision
        do {
            let value = try await controlStore.detailRetention()
            var selection = value
            if value == nil {
                let url = inspectionService.databaseURL
                if !FileManager.default.fileExists(atPath: url.path) {
                    selection = .newInstallation
                } else if let runs = try? await SQLiteReportStore(databaseURL: url).recentRuns(limit: 1), runs.isEmpty {
                    selection = .newInstallation
                }
            }
            guard revision == detailPreferenceRevision else { return }
            detailRetention = selection
            detailPreferenceError = nil
        } catch {
            guard revision == detailPreferenceRevision else { return }
            detailRetention = nil
            detailPreferenceError = "无法读取保留期限，暂停新的自动清理。请重新选择保留期限。"
        }
        detailPreferenceLoaded = true
    }

    func saveDetailRetention(_ value: DetailRetention) async {
        guard let controlStore, !savingDetailRetention else { return }
        detailPreferenceRevision &+= 1
        savingDetailRetention = true
        defer { savingDetailRetention = false }
        do {
            try await controlStore.setDetailRetention(value)
            detailRetention = value
            detailPreferenceError = nil
        } catch {
            detailPreferenceError = "未能确认保留期限已保存。请等待检查结束后重新打开设置核对。"
        }
    }

    @Published private(set) var loadingHistory = false
    @Published private(set) var canLoadOlderReports = false
    private var historyLimit = 30

    // A notification can target a report well past the loaded pages. Keep it
    // separate so the next page still starts at the last contiguous row.
    var additionalHistoryReport: DailyReport? {
        guard let selectedReport,
            !reports.contains(where: { $0.reportIdentity == selectedReport.reportIdentity })
        else { return nil }
        return selectedReport
    }

    func loadOlderReports() async {
        guard !loadingHistory, canLoadOlderReports, let cursor = reports.last else { return }
        loadingHistory = true
        defer { loadingHistory = false }
        let limit = 30
        do {
            let reader = try SQLiteReportStore(databaseURL: inspectionService.databaseURL)
            let result = try await reader.recentReports(limit: limit + 1, before: cursor)
            guard reports.last?.reportIdentity == cursor.reportIdentity else { return }
            reports.append(contentsOf: result.prefix(limit))
            historyLimit = max(historyLimit, reports.count)
            canLoadOlderReports = result.count > limit
        } catch {
            errorMessage = "无法加载更早的报告，请稍后重试。"
        }
    }

    @Published private(set) var spaceUsage: DatabaseSpaceUsage?
    @Published private(set) var loadingSpaceUsage = false
    @Published private(set) var spaceUsageFailed = false
    private var spaceUsageRevision = 0

    func refreshSpaceUsage() async {
        spaceUsageRevision &+= 1
        let revision = spaceUsageRevision
        loadingSpaceUsage = true
        do {
            let usage = try await inspectionService.spaceUsage()
            guard revision == spaceUsageRevision else { return }
            spaceUsage = usage
            spaceUsageFailed = false
        } catch {
            guard revision == spaceUsageRevision else { return }
            spaceUsage = nil
            spaceUsageFailed = true
        }
        loadingSpaceUsage = false
    }

    func reclaimSpace() async {
        await scanNow(action: .reclaimSpace)
    }

    func scanNow(
        requestedMode: DailyDiskRequestedScanMode = .automatic,
        action: DailyDiskRunRequestAction = .scanNow
    ) async {
        guard await allowNormalWork() else { return }
        guard !scanState.isActive, !isSubmittingScanRequest else { return }
        isSubmittingScanRequest = true
        defer { isSubmittingScanRequest = false }
        // Publish feedback before the first suspension; repeated clicks cannot enqueue twice.
        scanState = .requesting
        errorMessage = nil
        actionMessage = nil
        loadedTerminalRequestID = nil
        observedRequestID = nil
        lastHelperCheck = .distantPast
        guard let controlStore else {
            scanState = .failed(.controlChannel)
            return
        }
        launchAgentStatus = await launchAgentManager.status()
        guard launchAgentStatus == .enabled else {
            scanState = .failed(.launchAgentUnavailable)
            actionMessage =
                launchAgentStatus == .requiresApproval
                ? "请先在“登录项与扩展”中允许 DailyDisk。"
                : "请先安装 DailyDisk 每日任务。"
            return
        }

        do {
            if let active = try await controlStore.activeRequest() {
                trackedRequestID = active.requestID
                _ = try await launchAgentManager.startIfNeeded(controlStore: controlStore)
                await refreshScanState(allowDuringSubmission: true)
                startProgressPolling()
                return
            }
            if let pending = try await controlStore.pendingRequest() {
                trackedRequestID = pending.requestID
                scanState = .requesting
                _ = try await launchAgentManager.startIfNeeded(controlStore: controlStore)
                await refreshScanState(allowDuringSubmission: true)
                startProgressPolling()
                return
            }
            let inspection = try await inspectionService.loadSnapshot(historyLimit: 1, verify: false)
            if inspection.writerState?.leaseIsHeld == true {
                scanState = .externalWriter
                startProgressPolling()
                return
            }
            let request = try DailyDiskRunRequest(action: action, requestedMode: requestedMode)
            scanState = .requesting
            trackedRequestID = request.requestID
            try await controlStore.enqueue(request)
            _ = try await launchAgentManager.startIfNeeded(controlStore: controlStore)
            await refreshScanState(allowDuringSubmission: true)
            startProgressPolling()
        } catch let error as RunControlStoreError {
            switch error {
            case .runAlreadyActive, .requestAlreadyPending:
                await ensureOutstandingRequestIsStarted()
                await refreshScanState(allowDuringSubmission: true)
                startProgressPolling()
            default:
                recordControlFailure(error, stage: "request")
            }
        } catch let error as LaunchAgentManagerError {
            if case .serviceUnavailable = error {
                scanState = .failed(.launchAgentUnavailable)
            } else {
                recordControlFailure(error, stage: "launch")
            }
        } catch {
            recordControlFailure(error, stage: "request")
        }
    }

    func cancelScan() async {
        guard let controlStore,
            let progress = scanState.progress,
            progress.phase.allowsCancellation
        else { return }
        do {
            if progress.phase == .queued,
                try await controlStore.activeRequest() == nil
            {
                do {
                    let summary = try await controlStore.cancelPendingRequest(
                        requestID: progress.requestID
                    )
                    scanState = .cancelled(summary)
                    return
                } catch {
                    guard let active = try await controlStore.activeRequest(),
                        active.requestID == progress.requestID
                    else { throw error }
                }
            }
            try await controlStore.requestCancellation(
                DailyDiskCancelRequest(requestID: progress.requestID)
            )
            scanState = .cancellationRequested(progress)
            startProgressPolling()
        } catch {
            await refreshScanState()
        }
    }

    func refreshScanState(allowDuringSubmission: Bool = false) async {
        guard !isReadingProgress, allowDuringSubmission || !isSubmittingScanRequest else { return }
        isReadingProgress = true
        defer { isReadingProgress = false }
        await refreshCompletionNotifications()
        guard let controlStore else {
            scanState = .failed(.controlChannel)
            return
        }
        do {
            let active = try await controlStore.activeRequest()
            let pending = try await controlStore.pendingRequest()
            let progress = try await controlStore.latestProgress()
            let cancellation = try await controlStore.cancellationRequest()
            guard allowDuringSubmission || !isSubmittingScanRequest else { return }
            // Keep observing a finishing helper after its Control request disappears.
            // Retain the last state on probe failure so a transient error cannot unlock updates.
            if active != nil || pending != nil || helperRuntimeStatus?.isRunning != false,
                now().timeIntervalSince(lastHelperCheck) >= 3
            {
                if let runtime = try? await launchAgentManager.runtimeStatus() {
                    helperRuntimeStatus = runtime
                }
                launchAgentStatus = await launchAgentManager.status()
                lastHelperCheck = now()
            }
            guard allowDuringSubmission || !isSubmittingScanRequest else { return }
            if let request = active ?? pending {
                trackedRequestID = request.requestID
                if observedRequestID != request.requestID {
                    observedRequestID = request.requestID
                    observedRequestAt = now()
                }
                guard allowDuringSubmission || !isSubmittingScanRequest else { return }
                let updatedAt =
                    progress?.requestID == request.requestID
                    ? progress?.updatedAt ?? request.createdAt : request.createdAt
                if now().timeIntervalSince(updatedAt) > 15,
                    now().timeIntervalSince(observedRequestAt) > 15,
                    progress?.phase.isTerminal != true,
                    helperRuntimeStatus?.isRunning == false,
                    !SQLiteReportStore.writerIsActive(databaseURL: inspectionService.databaseURL)
                {
                    scanState = .failed(.helperStopped)
                    return
                }
                if progress?.requestID != request.requestID {
                    scanState = .requesting
                    return
                }
            } else if SQLiteReportStore.writerIsActive(databaseURL: inspectionService.databaseURL),
                progress?.phase.isTerminal != true
            {
                scanState = .externalWriter
                return
            }
            // A scheduled run can start and finish between polls. With no
            // outstanding work, its persisted terminal supersedes the old ID.
            if let progress,
                trackedRequestID == nil || progress.requestID == trackedRequestID
                    || (active == nil && pending == nil && progress.phase.isTerminal)
            {
                trackedRequestID = progress.requestID
                switch progress.phase {
                case .cleaningRetiredInventory, .reclaimingSpace, .verifyingMaintenance,
                    .committing, .publishingReport, .notifying, .applyingRetention, .cleaningUpFailedRun:
                    scanState = .finishing(progress)
                case .cancelling:
                    scanState = .cancellationRequested(progress)
                case .completed:
                    if active != nil {
                        scanState = .finishing(progress)
                    } else if let summary = try await controlStore.latestSummary(),
                        summary.requestID == progress.requestID
                    {
                        scanState = summary.terminalState == .skippedNotDue ? .idle : .succeeded(summary)
                        await reloadInspectionAfterTerminal()
                    } else {
                        scanState = .finishing(progress)
                    }
                case .cancelled:
                    if active != nil {
                        scanState = .finishing(progress)
                    } else {
                        let summary = try await controlStore.latestSummary()
                        scanState = .cancelled(summary)
                        await reloadInspectionAfterTerminal()
                    }
                case .failed:
                    if active != nil {
                        scanState = .finishing(progress)
                    } else {
                        scanState = progress.errorCategory == .writerBusy ? writerContentionState : .failed(.scanFailed)
                        applyMaintenanceError(progress.errorCategory)
                        await reloadInspectionAfterTerminal()
                    }
                case .queued, .waitingForWriter, .preparing, .discoveringStorage,
                    .recoveringInterruptedRun, .replayingEvents, .scanningFiles, .preservingOpaqueInventory,
                    .comparingInventory,
                    .catchingUpEvents, .sealingInventory, .reconciling,
                    .collectingDiagnostics:
                    if cancellation?.requestID == progress.requestID {
                        scanState = .cancellationRequested(progress)
                    } else if case .cancellationRequested(let previous) = scanState,
                        previous.requestID == progress.requestID
                    {
                        scanState = .cancellationRequested(progress)
                    } else {
                        scanState = .running(progress)
                    }
                }
            } else if active == nil, pending == nil,
                let summary = try await controlStore.latestSummary()
            {
                trackedRequestID = summary.requestID
                switch summary.terminalState {
                case .maintenanceCompleted, .succeeded: scanState = .succeeded(summary)
                case .cancelled: scanState = .cancelled(summary)
                case .failed:
                    scanState = .failed(.scanFailed)
                    applyMaintenanceError(summary.errorCategory)
                case .blockedByWriter: scanState = writerContentionState
                case .skippedNotDue: scanState = .idle
                }
                await reloadInspectionAfterTerminal()
            } else if case .externalWriter = scanState {
                let inspection = try await inspectionService.loadSnapshot(historyLimit: historyLimit, verify: false)
                inspectionSnapshot = inspection
                if inspection.writerState?.leaseIsHeld != true {
                    applyReports(inspection.reports, hasOlderReports: inspection.hasOlderReports)
                    scanState = .idle
                }
            }
        } catch {
            recordControlFailure(error, stage: "observation")
        }
    }

    private var writerContentionState: AppScanState {
        SQLiteReportStore.writerIsActive(databaseURL: inspectionService.databaseURL)
            ? .externalWriter : .failed(.writerBusy)
    }

    /// Entry from outside History always starts a new, private viewing session.
    func enterHistory(with report: DailyReport) {
        setReportPathDisclosure(false)
        selectReport(report)
    }

    func selectReport(_ report: DailyReport) {
        selectedReport = report
        if report.pathRanking == nil {
            Task {
                do {
                    let corrected = try await inspectionService.report(
                        runID: report.runID, storageDomainID: report.storageDomainID)
                    guard selectedReport?.reportIdentity == report.reportIdentity else { return }
                    if let corrected { selectedReport = corrected }
                } catch {
                    guard selectedReport?.reportIdentity == report.reportIdentity else { return }
                    errorMessage = "无法补全这份旧报告的排名，请稍后重新选择报告。"
                }
            }
        }
    }

    func expiredDetailDays(for report: DailyReport) async throws -> Int? {
        try await inspectionService.expiredDetailDays(for: report)
    }

    func reportChangePage(_ report: DailyReport, afterSequence: Int64, filter: ReportChangeFilter) async throws
        -> ReportChangePage
    {
        try await inspectionService.changePage(report: report, afterSequence: afterSequence, filter: filter)
    }

    func setReportPathDisclosure(_ disclosed: Bool) {
        discloseReportPaths = disclosed
    }

    func exportSelectedReport(to url: URL) async {
        guard let selectedReport else { return }
        await exportReport(
            runID: selectedReport.runID,
            storageDomainID: selectedReport.storageDomainID,
            to: url
        )
    }

    func exportReport(
        runID: ScanRun.ID,
        storageDomainID: StorageDomain.ID,
        to url: URL
    ) async {
        do {
            guard
                let data = try await inspectionService.reportJSON(
                    runID: runID,
                    storageDomainID: storageDomainID
                )
            else {
                errorMessage = "找不到所选报告。"
                return
            }
            try data.write(to: url, options: [.atomic])
            actionMessage = "报告 JSON 已导出。"
        } catch {
            errorMessage = "导出报告失败。"
        }
    }

    func openReportsDirectory() {
        NSWorkspace.shared.open(LocalReportWriter.defaultReportDirectory)
    }

    func requestNotifications() async {
        do {
            let granted = try await notificationManager.requestAuthorization()
            notificationState = await notificationManager.authorizationState()
            actionMessage = granted ? "通知已启用。" : "通知未启用，请在系统设置中允许 DailyDisk 通知。"
        } catch {
            errorMessage = "通知授权失败。"
        }
    }

    func openFullDiskAccessSettings() { FullDiskAccessProbe.openSystemSettings() }
    func openNotificationSettings() { NotificationManager.openSystemSettings() }

    private var attemptedSparkleRestoration = false

    private func refreshUpdatePreparation() async {
        do {
            updatePreparation = try await controlStore?.updatePreparation()
            if !attemptedSparkleRestoration, updatePreparation?.phase == .sparkleInstalling,
                updatePreparation?.targetBuild == DailyDiskProduct.installedBuildNumber
            {
                attemptedSparkleRestoration = true
                try await updateCoordinator?.restore()
                updatePreparation = try await controlStore?.updatePreparation()
            }
        } catch {
            controlDiagnostic = Self.controlFailureDescription(error, stage: "updateState")
            errorMessage = "无法读取更新准备状态，请检查本地控制文件。"
        }
    }

    private func allowNormalWork() async -> Bool {
        guard !isPreparingUpdate else { return false }
        do {
            try await controlStore?.requireUpdatesInactive()
            return true
        } catch {
            errorMessage = "已暂停运行以安装更新，请先在设置中恢复运行。"
            return false
        }
    }

    func prepareForUpdate() async {
        guard !isPreparingUpdate, let updateCoordinator else { return }
        isPreparingUpdate = true
        defer { isPreparingUpdate = false }
        do {
            try await updateCoordinator.prepare()
            errorMessage = nil
            actionMessage = "已暂停每日任务。请退出应用后安装更新，重新打开后恢复运行。"
        } catch UpdatePreparationError.busy {
            errorMessage = "请等待扫描及报告保存完成后，再准备安装更新。"
        } catch let error as UpdatePreparationError {
            errorMessage = error.errorDescription
        } catch {
            errorMessage = "无法完成更新准备。若任务已暂停，可在设置中恢复运行后重试。"
        }
        await refreshUpdatePreparation()
        launchAgentStatus = await launchAgentManager.status()
    }

    func restoreAfterUpdate() async {
        guard !isPreparingUpdate, let updateCoordinator else { return }
        isPreparingUpdate = true
        defer { isPreparingUpdate = false }
        do {
            try await updateCoordinator.restore()
            errorMessage = nil
            actionMessage = "已结束更新准备并恢复原任务设置。"
        } catch {
            errorMessage = "暂时无法恢复运行。请确认安装已结束后重试；安装锁残留时按安装文档处理。"
        }
        await refreshUpdatePreparation()
        launchAgentStatus = await launchAgentManager.status()
    }

    func installDailyRun() async {
        guard await allowNormalWork() else { return }
        guard !scanState.isActive else { return }
        scanState = .requesting
        errorMessage = nil
        actionMessage = nil
        do {
            try await launchAgentManager.register()
            launchAgentStatus = await launchAgentManager.status()
            actionMessage =
                launchAgentStatus == .requiresApproval
                ? "请在“登录项与扩展”中允许 DailyDisk。"
                : "已启用每天 05:00 自动检查。"
            scanState = .idle
            await refresh()
            if launchAgentStatus == .enabled, !scanState.isActive {
                await scanNow()
            }
        } catch {
            controlDiagnostic = Self.controlFailureDescription(error, stage: "registration")
            scanState = .failed(.launchAgentUnavailable)
            errorMessage = "无法启用后台检查。请确认应用位于“应用程序”文件夹，再重试。"
        }
    }

    func uninstallDailyRun() async {
        guard await allowNormalWork() else { return }
        guard let controlStore, !scanState.isActive, !isSubmittingScanRequest,
            helperRuntimeStatus?.isRunning != true
        else {
            errorMessage = "无法安全移除每日任务，请确认后台任务已结束后重试。"
            return
        }
        do {
            try await launchAgentManager.unregisterIfIdle(controlStore: controlStore)
            launchAgentStatus = await launchAgentManager.status()
            errorMessage = nil
            actionMessage = "每日任务已移除。"
        } catch UpdatePreparationError.busy {
            errorMessage = "后台任务尚未结束，请稍后再移除每日任务。"
        } catch {
            errorMessage = "移除每日任务失败。"
        }
    }

    func stopCurrentHelper() async {
        guard let progress = scanState.progress, progress.phase.allowsCancellation, let controlStore else {
            errorMessage = "当前没有可安全停止的检查，请等待后台任务完成。"
            return
        }
        do {
            try await launchAgentManager.requestStop(requestID: progress.requestID, controlStore: controlStore)
            actionMessage = "已请求停止后台任务。"
            helperRuntimeStatus = try? await launchAgentManager.runtimeStatus()
        } catch {
            errorMessage = "停止后台任务失败。"
        }
    }

    @Published private(set) var isVerifying = false

    func verifyDatabase() async {
        guard !isVerifying, !scanState.isActive else { return }
        isVerifying = true
        defer { isVerifying = false }
        do {
            inspectionSnapshot = try await inspectionService.loadSnapshot(verify: true)
        } catch {
            errorMessage = "无法完成数据库检查。请先运行一次磁盘检查以恢复未完成的写入，再重试。"
        }
    }

    func copySanitizedDiagnostics() async {
        var text: String
        do {
            // Copy only the displayed diagnostics. Verification can read many
            // gigabytes and must remain an explicit, separate operation.
            if let inspectionSnapshot {
                text = inspectionService.sanitizedDiagnostics(from: inspectionSnapshot)
            } else {
                let snapshot = try await inspectionService.loadSnapshot(historyLimit: 10, verify: false)
                text = inspectionService.sanitizedDiagnostics(from: snapshot)
            }
        } catch {
            text = "DailyDisk \(DailyDiskProduct.version)\ndatabase inspection: unavailable"
        }
        if let controlDiagnostic { text += "\ncontrol: \(controlDiagnostic)" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        actionMessage = "脱敏诊断已复制。"
    }

    private func recordControlFailure(_ error: Error, stage: String) {
        controlDiagnostic = Self.controlFailureDescription(error, stage: stage)
        scanState = .failed(.controlChannel)
    }

    static func controlFailureDescription(_ error: Error, stage: String) -> String {
        let category: String
        if let error = error as? RunControlStoreError {
            // This enum contains only closed categories, integers and phases.
            category = String(describing: error)
        } else if let error = error as? LaunchAgentManagerError {
            switch error {
            case .unstableApplicationPath: category = "unstableApplicationPath"
            case .serviceUnavailable: category = "serviceUnavailable"
            case .launchctlFailed(let code): category = "launchctlFailed(\(code))"
            case .signalFailed(let code): category = "signalFailed(\(code))"
            case .runtimeStatusUnavailable: category = "runtimeStatusUnavailable"
            }
        } else if error is DecodingError {
            category = "invalidControlJSON"
        } else {
            let native = error as NSError
            category = "other(code: \(native.code))"
        }
        return "\(stage): \(category)"
    }

    func openDataDirectory() {
        NSWorkspace.shared.open(dataResetter.dataRootURL)
    }

    func resetHistory() async {
        guard await allowNormalWork() else { return }
        actionMessage = nil
        guard !scanState.isActive, !isSubmittingScanRequest, !isVerifying else {
            errorMessage = "请先等待或停止当前扫描。"
            return
        }
        do {
            guard let controlStore else {
                throw DailyDiskDataResetError.unsafeRoot
            }
            launchAgentStatus = await launchAgentManager.status()
            // Exclude both readers and writers before changing registration.
            // An explicit reset must not depend on decoding the damaged data.
            let resetLease = try DatabaseResetLease(databaseURL: inspectionService.databaseURL)
            if launchAgentStatus == .enabled || launchAgentStatus == .requiresApproval {
                try await launchAgentManager.unregisterIfIdle(controlStore: controlStore)
                launchAgentStatus = await launchAgentManager.status()
            }
            guard launchAgentStatus == .notRegistered else {
                throw LaunchAgentManagerError.serviceUnavailable(launchAgentStatus)
            }
            let runtime = try await launchAgentManager.runtimeStatus()
            guard !runtime.isRunning else { throw UpdatePreparationError.busy }
            helperRuntimeStatus = runtime
            try await controlStore.resetHistory(using: dataResetter, holding: resetLease)
            inspectionSnapshot = nil
            setReportPathDisclosure(false)
            applyReports([])
            spaceUsageRevision &+= 1
            spaceUsage = nil
            loadingSpaceUsage = false
            spaceUsageFailed = false
            trackedRequestID = nil
            loadedTerminalRequestID = nil
            errorMessage = nil
            scanState = .idle
            await refreshDetailRetention()
            await refreshCompletionNotifications(force: true)
            actionMessage = "历史、基线和本地报告已重置。"
        } catch UpdatePreparationError.busy {
            errorMessage = "后台任务或更新尚未结束，未重置历史。请稍后重试。"
        } catch let error as SQLiteStoreError where error.code == EWOULDBLOCK {
            errorMessage = "数据库正在使用中，未重置历史。请稍后重试。"
        } catch {
            errorMessage = "安全重置未完成。"
        }
    }

    func openLoginItemsSettings() { LaunchAgentManager.openLoginItemsSettings() }

    func openLatestReport() {
        guard let report = latestReport else { return }
        let directory = LocalReportWriter.defaultReportDirectory
            .appendingPathComponent(report.runID.rawValue.uuidString, isDirectory: true)
        NSWorkspace.shared.open(directory)
    }

    var monitoredVolumes: [MonitoredVolume] {
        topology?.volumes.filter { $0.inventoryMode == .full } ?? []
    }

    var metricsOnlyVolumes: [MonitoredVolume] {
        topology?.volumes.filter { $0.inventoryMode == .metricsOnly } ?? []
    }

    private func ensureOutstandingRequestIsStarted() async {
        guard await allowNormalWork() else { return }
        guard let controlStore, launchAgentStatus == .enabled else { return }
        let hasActive = (try? await controlStore.activeRequest()) != nil
        let hasPending = (try? await controlStore.pendingRequest()) != nil
        guard hasActive || hasPending else { return }
        _ = try? await launchAgentManager.startIfNeeded(controlStore: controlStore)
    }

    private func applyMaintenanceError(_ category: ScanProgressErrorCategory?) {
        switch category {
        case .insufficientSpace: errorMessage = "临时磁盘空间不足，未执行压缩。请释放空间后重试。"
        case .maintenanceRecovery: errorMessage = "存在未完成的检查或待发布报告，请先运行一次检查完成恢复，再回收空间。"
        case .maintenanceInterrupted: errorMessage = "上次空间维护中断，数据库已验证。可以手动重新回收空间。"
        default: break
        }
    }

    private func reloadInspectionAfterTerminal() async {
        guard trackedRequestID != loadedTerminalRequestID || inspectionSnapshot == nil else { return }
        do {
            let snapshot = try await inspectionService.loadSnapshot(historyLimit: historyLimit, verify: false)
            await refreshDetailRetention()
            inspectionSnapshot = snapshot
            applyReports(from: snapshot)
            if snapshot.writerState?.leaseIsHeld != true {
                loadedTerminalRequestID = trackedRequestID
            }
        } catch {
            // Keep the last known report visible if verification is temporarily unavailable.
        }
    }

    private func applyReports(from snapshot: RuntimeInspectionSnapshot) {
        // While the helper is migrating tables, a lightweight read can return
        // a temporary empty snapshot. It must not invalidate the selection.
        guard !snapshot.reports.isEmpty || snapshot.health != .waitingForWriter else { return }
        applyReports(snapshot.reports, hasOlderReports: snapshot.hasOlderReports)
    }

    private func applyReports(_ values: [DailyReport], hasOlderReports: Bool = false) {
        if values.isEmpty { historyLimit = 30 }
        canLoadOlderReports = hasOlderReports
        reports = values
        latestReport = values.first
        if let selectedReport,
            let refreshed = values.first(where: {
                $0.runID == selectedReport.runID
                    && $0.storageDomainID == selectedReport.storageDomainID
            })
        {
            self.selectedReport =
                refreshed.pathRanking == nil && selectedReport.pathRanking != nil ? selectedReport : refreshed
        } else if selectedReport == nil || !hasOlderReports {
            selectedReport = values.first
        }
    }

    private func startProgressPolling() {
        guard progressPollingTask == nil else { return }
        let interval = pollingInterval
        progressPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshScanState()
                guard self != nil else { break }
                let delay = self?.scanState.isActive == true ? interval : max(interval, .seconds(2))
                try? await Task.sleep(for: delay)
            }
            self?.progressPollingTask = nil
        }
    }
}
