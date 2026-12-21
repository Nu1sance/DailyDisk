import DailyDiskPlatform
import SwiftUI

struct NotificationSettings: View {
    @ObservedObject var controller: AppController

    var body: some View {
        SettingsGroup("系统权限") {
            HStack {
                Label(notificationLabel, systemImage: allowed ? "bell.badge" : "bell.slash")
                    .foregroundStyle(allowed ? Theme.positive : .secondary)
                Spacer()
                if controller.notificationState == .notDetermined || controller.notificationState == .provisional {
                    Button("允许通知") { Task { await controller.requestNotifications() } }
                        .buttonStyle(.borderedProminent)
                }
                Button("打开通知设置") { controller.openNotificationSettings() }
            }
            if controller.notificationState == .denied {
                SettingsNote("系统已关闭通知。下方偏好会保留，请在系统设置中允许 DailyDisk 发送通知。")
            } else {
                SettingsNote("通知仅显示汇总数值，隐藏文件路径。横幅、声音和角标受系统设置与专注模式影响。")
            }
            if controller.completionNotifications.lastDelivery == .unavailable {
                SettingsNote("上次通知未能提交，报告已保存。请检查系统通知设置。")
            }
        }
        SettingsGroup("检查完成后") {
            SettingsToggle(
                "检查完成后通知",
                isOn: Binding(
                    get: { controller.completionNotifications.enabled },
                    set: { value in Task { await controller.setNotificationPreferences(enabled: value) } }))
            SettingsToggle(
                "播放提示音",
                isOn: Binding(
                    get: { controller.completionNotifications.sound },
                    set: { value in Task { await controller.setNotificationPreferences(sound: value) } })
            )
            .disabled(!controller.completionNotifications.enabled)
            Divider()
            HStack {
                SettingsNote("测试通知使用当前提示音设置。")
                Button("发送测试通知") { Task { await controller.sendTestNotification() } }
                    .disabled(!allowed)
            }
        }
        SettingsGroup("未读报告") {
            SettingsToggle(
                "应用图标显示未读报告角标",
                isOn: Binding(
                    get: { controller.completionNotifications.badges },
                    set: { value in Task { await controller.setNotificationPreferences(badges: value) } }))
            HStack {
                Text("未读 \(controller.completionNotifications.unread.count) 份")
                    .monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("全部标为已读") { Task { await controller.markAllReportsRead() } }
                    .disabled(controller.completionNotifications.unread.isEmpty)
            }
            SettingsNote("在历史中查看报告后，该报告会自动标为已读。")
        }
    }

    private var allowed: Bool {
        switch controller.notificationState {
        case .authorized, .ephemeral, .provisional: true
        default: false
        }
    }

    private var notificationLabel: String {
        switch controller.notificationState {
        case .notDetermined: "尚未请求"
        case .denied: "已拒绝"
        case .authorized: "已允许"
        case .provisional: "临时允许"
        case .ephemeral: "临时会话"
        case .unknown: "未知"
        }
    }
}
