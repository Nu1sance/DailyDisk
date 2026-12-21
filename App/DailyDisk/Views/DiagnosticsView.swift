import DailyDiskCore
import Foundation
import SwiftUI

struct DiagnosticsView: View {
    @ObservedObject var controller: AppController

    var body: some View {
        if let diagnostic = controller.controlDiagnostic {
            SettingsGroup("最近一次后台连接错误") { Text(diagnostic).textSelection(.enabled) }
        }
        databaseHealth.task {
            if controller.inspectionSnapshot == nil { await controller.refresh() }
        }
        helperStatus
        recentRuns
        errorSummary
        AdvancedSettings(controller: controller)
    }

    private var databaseHealth: some View {
        SettingsGroup("数据库健康") {
            HStack {
                if let snapshot = controller.inspectionSnapshot {
                    switch snapshot.health {
                    case .notChecked:
                        Label("尚未执行完整验证", systemImage: "circle.dotted")
                    case .notInitialized:
                        Label("尚未建立数据库", systemImage: "internaldrive")
                    case .waitingForWriter:
                        Label("等待后台任务完成后再验证", systemImage: "hourglass")
                    case .migrationPending:
                        Label("数据库待升级", systemImage: "clock.arrow.circlepath")
                    case .verified(let verification):
                        Label(
                            verification.isHealthy ? "数据库健康" : "数据库需要检查",
                            systemImage: verification.isHealthy
                                ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(verification.isHealthy ? Theme.positive : Theme.warning)
                    }
                } else {
                    Text(controller.isRefreshing ? "正在读取状态…" : "无法读取状态")
                }
                Spacer()
                Button(controller.isVerifying ? "正在验证…" : "验证数据库") {
                    Task { await controller.verifyDatabase() }
                }
                .disabled(controller.isVerifying || controller.scanState.isActive)
            }
            if case .migrationPending(let current, let expected) = controller.inspectionSnapshot?.health {
                SettingsNote("下次磁盘检查会自动升级数据库（\(current) → \(expected)）。升级后可再次验证，无需重置历史。")
            }
            if let snapshot = controller.inspectionSnapshot, case .verified(let verification) = snapshot.health {
                DisclosureGroup("验证详情") {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent(
                            "Schema",
                            value: "\(verification.schemaVersion) / \(verification.expectedSchemaVersion)"
                        )
                        LabeledContent("完整性检查", value: verification.integrityCheck == "ok" ? "通过" : "未通过")
                        LabeledContent("外键违规", value: verification.foreignKeyViolationCount.formatted())
                        LabeledContent("不变量违规", value: verification.invariantViolationCount.formatted())
                        LabeledContent("报告内容异常", value: verification.reportPayloadViolationCount.formatted())
                        LabeledContent("遗留运行", value: verification.abandonedRunCount.formatted())
                        if let diagnostics = snapshot.diagnostics {
                            Divider()
                            LabeledContent("数据库", value: storageBytes(diagnostics.databaseBytes))
                            LabeledContent("WAL", value: storageBytes(diagnostics.walBytes))
                            Text(
                                diagnostics.tableCounts.keys.sorted().map {
                                    "\($0) \(diagnostics.tableCounts[$0] ?? 0)"
                                }.joined(separator: "   ")
                            ).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }.padding(.top, 8)
                }
            }
        }
    }

    private var helperStatus: some View {
        SettingsGroup("后台任务") {
            HStack {
                Text(launchStatus)
                Divider().frame(height: 15)
                Text(runtimeStatus).foregroundStyle(.secondary)
                Spacer()
                Button("复制脱敏诊断") { Task { await controller.copySanitizedDiagnostics() } }
            }
            if let status = controller.helperRuntimeStatus, status.processID != nil || status.lastExitCode != nil {
                DisclosureGroup("进程详情") {
                    if let pid = status.processID { LabeledContent("PID", value: String(pid)) }
                    if let code = status.lastExitCode { LabeledContent("上次退出码", value: String(code)) }
                }
            }
        }
    }

    private var runtimeStatus: String {
        guard let status = controller.helperRuntimeStatus else { return "运行状态未知" }
        return status.isRunning ? "正在运行" : "当前未运行"
    }

    private var recentRuns: some View {
        SettingsGroup("最近运行") {
            if let runs = controller.inspectionSnapshot?.recentRuns, !runs.isEmpty {
                ForEach(runs.prefix(8), id: \.id) { run in
                    if run.id != runs.first?.id { Divider() }
                    HStack(spacing: 12) {
                        Text(run.startedAt, format: .dateTime.month().day().hour().minute())
                            .monospacedDigit().foregroundStyle(.secondary).frame(width: 118, alignment: .leading)
                        Text(run.displayKind)
                        Spacer()
                        if let duration = run.displayDuration {
                            Text(duration).monospacedDigit().foregroundStyle(.secondary)
                        }
                        Label(run.displayStatus, systemImage: run.statusSymbol)
                            .foregroundStyle(
                                run.status == .succeeded
                                    ? Theme.positive : run.status == .running ? Theme.accent : Theme.warning)
                    }
                    .accessibilityElement(children: .combine)
                }
            } else {
                Text("没有运行记录").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var errorSummary: some View {
        if let errors = controller.inspectionSnapshot?.recentErrorKinds, !errors.isEmpty {
            SettingsGroup("最近错误类别") {
                ForEach(errors.keys.sorted(), id: \.self) { key in
                    LabeledContent(key, value: (errors[key] ?? 0).formatted())
                }
                .padding(.top, 6)
            }
        }
    }

    private var launchStatus: String {
        switch controller.launchAgentStatus {
        case .enabled: "已启用"
        case .notRegistered: "未安装"
        case .requiresApproval: "等待批准"
        case .notFound: "资源缺失"
        case .unknown: "未知"
        }
    }
}

extension ScanRun {
    var displayKind: String {
        let mode =
            switch kind {
            case .full: "全量检查"
            case .incremental: "增量检查"
            case .recovery: "恢复检查"
            }
        switch reason {
        case .initialBaseline: return "首次建立基线"
        case .manual: return "手动" + mode
        case .dailySchedule: return "定时" + mode
        case .weeklyReconciliation: return "每周" + mode
        case .eventHistoryLost: return mode + " · 事件丢失"
        case .eventStoreChanged: return mode + " · 日志更换"
        case .topologyChanged: return mode + " · 磁盘变动"
        case .inventoryDrift: return mode + " · 索引偏差"
        }
    }

    var displayDuration: String? {
        guard let finishedAt, finishedAt >= startedAt else { return nil }
        let duration = finishedAt.timeIntervalSince(startedAt)
        guard duration.isFinite, duration < Double(Int64.max) else { return nil }
        if duration < 1 { return "不到 1 秒" }
        return Duration.seconds(duration.rounded(.down)).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(Locale(identifier: "zh_CN")))
    }

    var displayStatus: String {
        switch status {
        case .running: "进行中"
        case .succeeded: "已完成"
        case .failed: "失败"
        case .interrupted: "已中断"
        }
    }

    var statusSymbol: String {
        switch status {
        case .running: "clock"
        case .succeeded: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        case .interrupted: "stop.circle"
        }
    }
}
