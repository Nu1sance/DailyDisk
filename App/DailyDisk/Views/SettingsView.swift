import DailyDiskCore
import DailyDiskPlatform
import SwiftUI

struct SettingsView: View {
    @ObservedObject var controller: AppController

    var body: some View {
        SettingsGroup("每日检查") {
            HStack(spacing: 14) {
                Image(systemName: "clock")
                    .font(.system(size: 26, weight: .medium)).foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("每天 05:00").font(.title3.weight(.semibold)).monospacedDigit()
                    Text("内置磁盘 · 全量检查").foregroundStyle(.secondary)
                }
                Spacer()
                Label(
                    launchStatusLabel,
                    systemImage: controller.launchAgentStatus == .enabled ? "checkmark.circle.fill" : "circle.dotted"
                )
                .foregroundStyle(controller.launchAgentStatus == .enabled ? Theme.positive : .secondary)
            }
            Divider()
            SettingsNote("错过计划时间后，登录时会检查是否需要补跑。检查完成后，后台任务自动退出。")
            HStack {
                if controller.launchAgentStatus == .enabled
                    || controller.launchAgentStatus == .requiresApproval
                {
                    Button("移除每日任务") {
                        Task { await controller.uninstallDailyRun() }
                    }
                    .disabled(controller.scanState.isActive || controller.helperRuntimeStatus?.isRunning == true)
                } else {
                    Button("安装每日任务") {
                        Task { await controller.installDailyRun() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                if controller.launchAgentStatus == .requiresApproval {
                    Button("打开登录项设置") {
                        controller.openLoginItemsSettings()
                    }
                }
            }
            if controller.helperRuntimeStatus?.isRunning == true {
                Button("停止当前后台任务", role: .destructive) {
                    Task { await controller.stopCurrentHelper() }
                }
                .disabled(controller.scanState.progress?.phase.allowsCancellation != true)
            }
        }
        SettingsGroup("软件更新") {
            LabeledContent("当前版本", value: "\(DailyDiskProduct.version) (\(DailyDiskProduct.installedBuildNumber))")
            Divider()
            SoftwareUpdateSettings(
                updater: controller.softwareUpdater, blockedReason: controller.softwareUpdateBlockReason)
            if controller.updatePreparation != nil {
                SettingsNote(updatePreparationMessage)
                Button("恢复运行") { Task { await controller.restoreAfterUpdate() } }
                    .disabled(
                        controller.isPreparingUpdate
                            || controller.updatePreparation?.requiresExternalInstallationResolution == true
                            || (controller.updatePreparation?.phase == .sparkleInstalling
                                && controller.updatePreparation?.targetBuild
                                    != DailyDiskProduct.installedBuildNumber)
                    )
            }
        }
    }

    private var updatePreparationMessage: String {
        switch controller.updatePreparation?.phase {
        case .externalInstalling:
            "Homebrew 安装尚未完成，扫描保持暂停。若安装已中断，请退出应用并重试原 brew 命令。"
        case .externalRecoveryRequired:
            "Homebrew 安装需要恢复。请退出应用并重试原 brew 命令。不要删除更新状态文件或强行恢复每日任务。"
        case .sparkleInstalling:
            "正在更新，扫描已暂停。新版本启动后会恢复原有每日任务。若安装中断，请重新检查更新并完成安装。"
        default:
            "已进入更新准备，新的扫描已暂停。手动安装完成或放弃安装后，请恢复运行。"
        }
    }

    private var launchStatusLabel: String {
        switch controller.launchAgentStatus {
        case .enabled: "已启用"
        case .notRegistered: "未安装"
        case .requiresApproval: "等待系统批准"
        case .notFound: "应用资源缺失"
        case .unknown: "未知"
        }
    }
}

private struct SoftwareUpdateSettings: View {
    @ObservedObject var updater: SoftwareUpdater
    var blockedReason: String?
    var body: some View {
        if updater.isConfigured {
            SettingsToggle(
                "每天自动检查更新",
                isOn: Binding(
                    get: { updater.automaticallyChecks }, set: { updater.automaticallyChecks = $0 }))
            SettingsNote("应用退出期间错过的检查会在下次打开时补查。下载与安装需你确认。")
            if let update = updater.availableUpdate {
                LabeledContent("可用版本", value: update.version)
                AvailableSoftwareUpdateButton(updater: updater, blockedReason: blockedReason)
            }
        }
        CheckForSoftwareUpdates(updater: updater)
        if let message = updater.message {
            SettingsNote(message)
        }
    }
}
