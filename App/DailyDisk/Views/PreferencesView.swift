import SwiftUI

enum SettingsPage: String, CaseIterable {
    case general = "通用"
    case notifications = "通知"
    case storage = "数据与存储"
    case permissions = "磁盘权限"
    case diagnostics = "诊断"

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .notifications: "bell"
        case .storage: "internaldrive"
        case .permissions: "lock.shield"
        case .diagnostics: "stethoscope"
        }
    }
}

struct PreferencesView: View {
    @ObservedObject var controller: AppController
    @Binding var page: SettingsPage
    @State private var feedback: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("设置").font(.title3.weight(.semibold))
                    .padding(.leading, 20).padding(.top, 24)
                List(selection: Binding<SettingsPage?>(get: { page }, set: { if let value = $0 { page = value } })) {
                    ForEach(SettingsPage.allCases, id: \.self) { item in
                        Label(item.rawValue, systemImage: item.symbol)
                            .padding(.vertical, 5)
                            .tag(item)
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            }
            .frame(width: 174)
            Divider()
            VStack(spacing: 0) {
                HStack {
                    Text(page.rawValue).font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 28).padding(.vertical, 20)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if let error = controller.errorMessage {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warning)
                        }
                        content
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 28).padding(.vertical, 22)
                }
                .id(page)
                .transition(.opacity)
            }
            .background(Theme.content)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: page)
        }
        .tint(Theme.accent)
        .labeledContentStyle(SettingsValueStyle())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let feedback {
                Text(feedback).font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.vertical, 10)
                    .background(.regularMaterial)
            }
        }
        .frame(width: 800, height: 600)
        .onReceive(controller.$actionMessage.dropFirst()) { message in feedback = message }
        .onChange(of: controller.errorMessage) { _, error in
            if error != nil { feedback = nil }
        }
        .onChange(of: page) { _, _ in feedback = nil }
    }

    @ViewBuilder
    private var content: some View {
        switch page {
        case .general: SettingsView(controller: controller)
        case .notifications: NotificationSettings(controller: controller)
        case .storage: StorageSettings(controller: controller)
        case .permissions: FullDiskAccessView(controller: controller)
        case .diagnostics: DiagnosticsView(controller: controller)
        }
    }
}

/// Settings share the same content edges, caption size and surface as report cards.
struct SettingsGroup<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 12) { content }.card(padding: 16)
        }
    }
}

struct SettingsNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SettingsValueStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline) {
            configuration.label
            Spacer(minLength: 12)
            configuration.content.monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

struct SettingsToggle: View {
    let title: String
    @Binding var isOn: Bool

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        _isOn = isOn
    }

    var body: some View {
        HStack {
            Text(title).accessibilityHidden(true)
            Spacer()
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch)
                .accessibilityLabel(title)
        }
    }
}
