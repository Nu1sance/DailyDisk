import DailyDiskPlatform
import SwiftUI

struct FullDiskAccessView: View {
    @ObservedObject var controller: AppController

    var body: some View {
        SettingsGroup("完全磁盘访问权限") {
            HStack {
                accessStatus
                Spacer()
                Button("重新检测") { Task { await controller.refresh() } }
                    .disabled(controller.isRefreshing)
            }
            Divider()
            SettingsNote("授权后，部分系统保护区域仍可能无法读取。实际覆盖范围以每次检查报告为准。")
        }
        if controller.fullDiskAccess.status == .likelyGranted {
            DisclosureGroup("如何管理磁盘权限") { instructions.padding(.top, 14) }
                .card(padding: 16)
        } else {
            SettingsGroup("如何开启权限") {
                instructions
            }
        }
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 16) {
            instruction(1, "打开系统设置", "进入“隐私与安全性 → 完全磁盘访问权限”。")
            instruction(2, "启用 DailyDisk", "如果列表中没有应用，请添加当前安装的 DailyDisk.app。")
            if Bundle.main.bundleURL.pathExtension == "app" {
                Text((Bundle.main.bundleURL.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.leading, 42).textSelection(.enabled)
            }
            instruction(3, "重新打开 DailyDisk", "修改授权后请退出应用并重新打开，再检测访问权限。")
            Button("打开完全磁盘访问设置") { controller.openFullDiskAccessSettings() }
                .buttonStyle(.borderedProminent)
                .padding(.leading, 42)
        }
    }

    private var accessStatus: some View {
        HStack(spacing: 14) {
            Image(systemName: statusIcon)
                .font(.system(size: 28))
                .foregroundStyle(statusColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(statusTitle)
                    .font(.headline)
                Text(statusDetail).font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8)
    }

    private func instruction(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(String(number))
                .font(.system(.body, design: .monospaced).bold())
                .frame(width: 28, height: 28)
                .foregroundStyle(Theme.accent).background(Theme.accent.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary)
            }
        }
    }

    private var statusIcon: String {
        switch controller.fullDiskAccess.status {
        case .likelyGranted: "checkmark.shield.fill"
        case .likelyDenied: "xmark.shield.fill"
        case .inconclusive: "questionmark.diamond.fill"
        }
    }

    private var statusColor: Color {
        switch controller.fullDiskAccess.status {
        case .likelyGranted: .green
        case .likelyDenied: .orange
        case .inconclusive: .secondary
        }
    }

    private var statusTitle: String {
        switch controller.fullDiskAccess.status {
        case .likelyGranted: "已允许读取受保护目录"
        case .likelyDenied: "访问可能未开启"
        case .inconclusive: "无法自动确认"
        }
    }

    private var statusDetail: String {
        let probe = controller.fullDiskAccess
        if probe.status == .inconclusive {
            return "检测结果不足以确认权限，请重新检测或查看系统设置。"
        }
        return "可访问 \(probe.accessiblePaths.count) 项，拒绝 \(probe.deniedPaths.count) 项。"
    }
}
