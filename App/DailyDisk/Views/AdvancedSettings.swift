import SwiftUI

struct AdvancedSettings: View {
    @ObservedObject var controller: AppController
    @State private var confirmReset = false

    var body: some View {
        DisclosureGroup("高级操作") {
            VStack(alignment: .leading, spacing: 12) {
                if controller.updatePreparation == nil {
                    Button("暂停运行以手动替换应用") { Task { await controller.prepareForUpdate() } }
                        .disabled(controller.isPreparingUpdate)
                    Text("仅在手动替换应用时使用。暂停新检查并暂时移除每日任务，替换后请在“通用”中恢复运行。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Button("重新完整检查磁盘") {
                    Task { await controller.scanNow(requestedMode: .fullReconciliation) }
                }
                .disabled(controller.scanState.isActive || controller.launchAgentStatus != .enabled)
                Text("通常无需手动使用。DailyDisk 每天 05:00 会自动完整核对一次。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(.top, 10)
        }
        .card(padding: 16)
        SettingsGroup("重置") {
            Button("重置历史与基线…", role: .destructive) {
                confirmReset = true
            }
            .tint(.red)
            .disabled(controller.scanState.isActive || controller.isVerifying)
            Text("这会移除定时任务，并删除 DailyDisk 的数据库、基线、报告、日志和提醒状态。不会删除你的文件，也不会撤销完全磁盘访问或通知权限。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .confirmationDialog(
            "确认重置 DailyDisk？",
            isPresented: $confirmReset,
            titleVisibility: .visible
        ) {
            Button("删除历史与基线", role: .destructive) {
                Task { await controller.resetHistory() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("重置后，下一次扫描会重新建立完整基线。完全磁盘访问和通知授权不会自动撤销。")
        }
    }
}
