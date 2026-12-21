import AppKit
import DailyDiskCore
import DailyDiskPlatform
import Darwin
import SwiftUI

@main
enum DailyDiskEntryPoint {
    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == HomebrewInstallation.installCommand
            || arguments.first == HomebrewInstallation.uninstallCommand
        {
            // A Caskroom payload is an installer, not another GUI instance.
            // Avoid registering the staged app with Launch Services.
            Task { exit(await HomebrewInstallation.run(arguments: arguments)) }
            dispatchMain()
        }
        if arguments.first == NotificationDelivery.command || arguments.first == NotificationDelivery.statusCommand {
            NSApplication.shared.setActivationPolicy(.prohibited)
            Task { @MainActor in
                exit(await NotificationDelivery.run(arguments: arguments))
            }
            dispatchMain()
        }
        DailyDiskApplication.main()
    }
}

struct DailyDiskApplication: App {
    @NSApplicationDelegateAdaptor(DailyDiskNotificationDelegate.self) private var notificationDelegate
    @ObservedObject private var notificationNavigation = NotificationNavigation.shared
    @StateObject private var controller: AppController
    @State private var section: MainSection? = .overview
    @State private var settingsPage: SettingsPage = .general
    @StateObject private var updatePresentation: UpdatePresentation

    init() {
        let controller = AppController()
        _controller = StateObject(wrappedValue: controller)
        _updatePresentation = StateObject(wrappedValue: controller.softwareUpdater.presentation)
    }
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow

    private var settingsBinding: Binding<Bool> {
        Binding(
            get: { updatePresentation.showsSettings },
            set: { if !$0 || !updatePresentation.installing { updatePresentation.showsSettings = $0 } }
        )
    }

    private func openSettings(_ page: SettingsPage) {
        guard !updatePresentation.installing else { return }
        settingsPage = page
        settingsBinding.wrappedValue = true
    }

    var body: some Scene {
        WindowGroup("DailyDisk", id: "main") {
            MainWindow(controller: controller, section: $section, openSettings: openSettings)
                .frame(minWidth: 900, minHeight: 600)
                .tint(Theme.accent)
                .sheet(isPresented: settingsBinding, onDismiss: updatePresentation.settingsDidDismiss) {
                    PreferencesView(controller: controller, page: $settingsPage)
                }
                .background(NotificationWindowCapture())
                .onAppear { notificationNavigation.openMainWindow = { openWindow(id: "main") } }
                .task {
                    await controller.refresh()
                    controller.softwareUpdater.checkAutomaticallyIfDue()
                }
                .task(id: notificationNavigation.reportID) {
                    guard let id = notificationNavigation.reportID else { return }
                    let opened = await controller.openNotificationReport(id)
                    guard !Task.isCancelled, notificationNavigation.reportID == id else { return }
                    if opened { section = .history }
                    notificationNavigation.reportID = nil
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task {
                            await controller.refresh()
                            controller.softwareUpdater.checkAutomaticallyIfDue()
                        }
                    }
                }
        }
        .defaultSize(width: 1100, height: 740)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { openSettings(.general) }
                    .keyboardShortcut(",")
                    .disabled(updatePresentation.installing)
            }
            CommandGroup(after: .appInfo) {
                CheckForSoftwareUpdates(updater: controller.softwareUpdater)
            }
            CommandGroup(replacing: .appInfo) {
                Button("关于 DailyDisk") {
                    NSApplication.shared.orderFrontStandardAboutPanel(
                        options: [
                            .applicationName: "DailyDisk", .version: DailyDiskProduct.version,
                            .applicationVersion: DailyDiskProduct.installedBuildNumber,
                        ]
                    )
                }
            }
        }
    }
}

struct CheckForSoftwareUpdates: View {
    @ObservedObject var updater: SoftwareUpdater
    var body: some View {
        Button("检查更新…") { updater.checkForUpdates() }.disabled(!updater.canCheck)
    }
}
