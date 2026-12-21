import DailyDiskCore
import SwiftUI

struct StorageSettings: View {
    @ObservedObject var controller: AppController
    @State private var confirmingReclaim = false

    var body: some View {
        usageSummary
            .task(id: controller.inspectionRevision) {
                await controller.refreshSpaceUsage()
            }
        DetailRetentionSettings(controller: controller)
        maintenance
        HStack {
            Label("仅保存在本机", systemImage: "lock").foregroundStyle(.secondary)
            Spacer()
            Button("打开私有数据目录") { controller.openDataDirectory() }
                .help("~/Library/Application Support/DailyDisk")
            Button("打开最近报告") { controller.openLatestReport() }
                .disabled(controller.latestReport == nil)
        }
        .font(.callout)
    }

    private var usageSummary: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("DailyDisk 当前占用").font(.headline)
                Spacer()
                Button {
                    Task { await controller.refreshSpaceUsage() }
                } label: {
                    Label("刷新占用", systemImage: "arrow.clockwise")
                }
                .controlSize(.small).disabled(controller.loadingSpaceUsage)
            }
            if let usage = controller.spaceUsage {
                HStack(alignment: .firstTextBaseline) {
                    Text(storageBytes(usage.allocatedBytes)).font(.system(size: 29, weight: .semibold))
                    Spacer()
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2).fill(Theme.unattributed)
                            .frame(width: 9, height: 9).accessibilityHidden(true)
                        Text("数据库可复用 \(storageBytes(usage.reusableBytes))")
                    }.foregroundStyle(.secondary)
                }.monospacedDigit()
                if let fraction = Self.reusableFraction(total: usage.allocatedBytes, reusable: usage.reusableBytes) {
                    GeometryReader { geometry in
                        HStack(spacing: 0) {
                            Rectangle().fill(Theme.accent)
                            Rectangle().fill(Theme.unattributed).frame(width: geometry.size.width * fraction)
                        }
                    }
                    .frame(height: 9).clipShape(Capsule()).accessibilityHidden(true)
                }
                SettingsNote("可复用空间已计入占用。清理明细后，文件大小可能保持不变。报告记录的是检查时的占用变化。")
            } else if controller.loadingSpaceUsage {
                ProgressView("正在读取占用…").controlSize(.small)
            } else {
                SettingsNote(controller.spaceUsageFailed ? "占用读取失败，请等待后台任务结束后重试。" : "尚未建立数据库。首次检查后可查看占用。")
            }
        }
        .card()
    }

    // Logical SQLite free pages can exceed physical allocation on a sparse filesystem.
    static func reusableFraction(total: Int64, reusable: Int64) -> Double? {
        guard total > 0, (0...total).contains(reusable) else { return nil }
        return Double(reusable) / Double(total)
    }

    private var maintenance: some View {
        SettingsGroup("数据库维护") {
            if let usage = controller.spaceUsage {
                if let date = usage.lastMaintenanceAt, let reclaimed = usage.lastReclaimedBytes {
                    LabeledContent("上次成功维护", value: relativeDateTime(date))
                    LabeledContent(
                        reclaimed >= 0 ? "占用减少" : "占用增加", value: storageBytes(Int64(clamping: reclaimed.magnitude)))
                }
                if usage.removedDevicePairs > 0 {
                    LabeledContent("升级已清理的重复明细", value: "\(usage.removedDevicePairs.formatted()) 对")
                }
                if usage.deviceRepairPending {
                    Text("历史明细待整理。后台会在有足够空间且没有待恢复报告时自动继续。")
                        .font(.callout).foregroundStyle(.secondary)
                } else if usage.deviceCompactionPending && usage.maintenanceStatus == "insufficientSpace" {
                    Text("重复明细已清理，临时空间不足。空间充足后，后台会在下次检查时自动压缩。")
                        .font(.callout).foregroundStyle(.secondary)
                } else if usage.deviceCompactionPending && usage.maintenanceStatus == "interrupted" {
                    Text("压缩曾中断，数据库已验证。后台将在七天冷却期后自动重试。")
                        .font(.callout).foregroundStyle(.secondary)
                } else if let status = usage.maintenanceStatus, status != "completed" {
                    SettingsNote(maintenanceStatus(status))
                }
            }
            HStack {
                SettingsNote("需要腾出磁盘空间时可手动压缩。回收不会按期限删除明细，也不会更改基线和历史报告。")
                Button("回收数据库空间…") { confirmingReclaim = true }
                    .disabled(
                        controller.scanState.isActive || controller.isVerifying || controller.loadingSpaceUsage
                            || controller.spaceUsage == nil || controller.launchAgentStatus != .enabled)
            }
            if controller.launchAgentStatus != .enabled {
                SettingsNote("请先在“通用”中启用每日任务，以便后台执行维护。")
            } else if let usage = controller.spaceUsage, usage.reusableBytes == 0,
                !usage.deviceRepairPending && !usage.deviceCompactionPending
            {
                SettingsNote("当前没有可复用的空闲页，通常无需手动回收。")
            }
            if controller.scanState.progress?.phase.isSpaceMaintenance == true {
                ScanProgressView(state: controller.scanState, onCancel: {})
            }
        }
        .confirmationDialog("回收数据库空间？", isPresented: $confirmingReclaim, titleVisibility: .visible) {
            Button("开始回收") { Task { await controller.reclaimSpace() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("压缩需要数据库文件大小两倍另加 1 GB 的可用空间，开始后不可取消。实际释放量可能与可复用空间不同。")
        }
    }

    private func maintenanceStatus(_ status: String) -> String {
        switch status {
        case "running": "维护进行中。若后台已停止，将在下次运行时验证恢复。"
        case "insufficientSpace": "临时空间不足，未执行压缩。请释放空间后重试。"
        case "interrupted": "上次维护中断，数据库已验证，未自动重试压缩。"
        case "failed": "上次维护未完成，请查看诊断。"
        default: "维护状态未知。"
        }
    }
}

private struct DetailRetentionSettings: View {
    @ObservedObject var controller: AppController
    @State private var pending: DetailRetention?

    var body: some View {
        SettingsGroup("历史数据") {
            HStack {
                Text("变化明细保留期限").accessibilityHidden(true)
                Spacer()
                Picker(
                    "变化明细保留期限",
                    selection: Binding<DetailRetention?>(
                        get: { controller.detailRetention },
                        set: { value in
                            guard let value else { return }
                            if value.shortens(controller.detailRetention) {
                                pending = value
                            } else {
                                Task { await controller.saveDetailRetention(value) }
                            }
                        })
                ) {
                    if controller.detailRetention == nil {
                        Text(
                            controller.detailPreferenceError != nil
                                ? "无法读取" : controller.detailPreferenceLoaded ? "尚未选择（保留全部）" : "正在读取…"
                        )
                        .tag(nil as DetailRetention?)
                    }
                    ForEach(DetailRetention.allCases, id: \.self) { value in
                        Text(value.days.map { "\($0) 天" } ?? "永久").tag(Optional(value))
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(
                    !controller.detailPreferenceLoaded || controller.savingDetailRetention
                        || controller.scanState.isActive)
            }
            SettingsNote("每次检查前按期限清理过期明细。最新报告的明细和所有报告的摘要、排名与趋势会保留。")
            if controller.scanState.isActive {
                SettingsNote("后台任务结束后可以修改保留期限。")
            }
            if let error = controller.detailPreferenceError {
                Text(error).font(.callout).foregroundStyle(Theme.warning)
            }
        }
        .task { await controller.refreshDetailRetention() }
        .confirmationDialog(
            "缩短变化明细保留期限？",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible,
            presenting: pending
        ) { value in
            Button("保留 \(value.rawValue) 天", role: .destructive) {
                Task { await controller.saveDetailRetention(value) }
            }
            Button("取消", role: .cancel) {}
        } message: { value in
            Text("下次检查前将自动删除超过 \(value.rawValue) 天的旧明细，包括已有历史中的明细。此操作不可撤销。报告摘要和当前基线会保留。")
        }
    }
}
