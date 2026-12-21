import DailyDiskCore
import SwiftUI

struct HistoryView: View {
    @ObservedObject var controller: AppController
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.appearsActive) private var appearsActive
    // A notification can select a report before the window becomes active.
    // Offscreen scroll animations can stall until the display resumes.
    private var reduceMotion: Bool { systemReduceMotion || !appearsActive }
    @State private var appeared = false

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                reportList.frame(width: min(260, max(210, geometry.size.width * 0.285)))
                Divider()
                Group {
                    if let report = controller.selectedReport {
                        ReportDetailView(controller: controller, report: report)
                            .id(report.reportIdentity)
                    } else {
                        ContentUnavailableView("选择一份报告", systemImage: "doc.text.magnifyingglass")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .opacity(appeared ? 1 : 0)
        .offset(x: appeared || reduceMotion ? 0 : 8)
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { appeared = true }
        }
        .background(Theme.content)
        .navigationTitle("历史")
        .navigationSubtitle(loadedCount == 0 ? "暂无报告" : "已加载 \(loadedCount) 份报告")
        .task {
            if controller.inspectionSnapshot == nil { await controller.refresh() }
        }
    }

    private var loadedCount: Int {
        controller.reports.count + (controller.additionalHistoryReport == nil ? 0 : 1)
    }

    @ViewBuilder
    private var reportList: some View {
        if loadedCount == 0 {
            ContentUnavailableView(
                "还没有历史报告",
                systemImage: "clock",
                description: Text("完成一次检查后，报告会按日期保存在这里。")
            )
        } else {
            ScrollViewReader { proxy in
                List(selection: selection) {
                    if let selected = controller.additionalHistoryReport {
                        rows([selected], compact: false)
                        if !controller.reports.isEmpty {
                            Text("最近的报告")
                                .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                                .selectionDisabled()
                                .accessibilityAddTraits(.isHeader)
                        }
                    }
                    ForEach(groups, id: \.day) { group in
                        if group.reports.count > 1 {
                            // A sticky section header would also label later, single-report days.
                            Text(group.day, format: .dateTime.month().day().weekday())
                                .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 4)
                                .listRowSeparator(.hidden, edges: .bottom)
                                .selectionDisabled()
                                .accessibilityAddTraits(.isHeader)
                            rows(group.reports, compact: true)
                        } else {
                            rows(group.reports, compact: false)
                        }
                    }
                    if controller.canLoadOlderReports {
                        Button("加载更早的报告") { Task { await controller.loadOlderReports() } }
                            .disabled(controller.loadingHistory)
                    }
                }
                // Match the two-line height when AppKit estimates offscreen
                // rows. Smaller estimates can leave the last selection clipped.
                .environment(\.defaultMinListRowHeight, 50)
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .task(
                    id: RevealTarget(
                        identity: controller.selectedReport?.reportIdentity,
                        isOutsidePage: controller.additionalHistoryReport != nil)
                ) {
                    guard let identity = controller.selectedReport?.reportIdentity else { return }
                    // Wait for the selected row to be installed before asking List to reveal it.
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                        proxy.scrollTo(identity, anchor: .center)
                    }
                }
            }
        }
    }

    private struct RevealTarget: Equatable {
        let identity: ReportIdentity?
        let isOutsidePage: Bool
    }

    private var selection: Binding<ReportIdentity?> {
        Binding(
            get: { controller.selectedReport?.reportIdentity },
            set: { identity in
                if let report = controller.reports.first(where: { $0.reportIdentity == identity }) {
                    controller.selectReport(report)
                }
            }
        )
    }

    private struct DayGroup {
        let day: Date
        var reports: [DailyReport]
    }

    private var groups: [DayGroup] {
        let calendar = Calendar.autoupdatingCurrent
        var result: [DayGroup] = []
        for report in controller.reports {
            let day = calendar.startOfDay(for: report.generatedAt)
            if result.last?.day == day {
                result[result.count - 1].reports.append(report)
            } else {
                result.append(DayGroup(day: day, reports: [report]))
            }
        }
        return result
    }

    private func rows(_ reports: [DailyReport], compact: Bool) -> some View {
        ForEach(reports, id: \.reportIdentity) { report in
            row(report, compact: compact).tag(report.reportIdentity).id(report.reportIdentity)
        }
    }

    private func row(_ report: DailyReport, compact: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                if !compact {
                    Text(report.generatedAt, format: .dateTime.month().day().weekday())
                        .fontWeight(.semibold)
                }
                Text(
                    [report.generatedAt.formatted(.dateTime.hour().minute()), report.tagLabel]
                        .compactMap { $0 }.joined(separator: " · ")
                )
                .font(compact ? .body : .caption)
                .foregroundStyle(compact ? .primary : .secondary)
            }
            Spacer(minLength: 8)
            Text(report.accounting.physicalUsedDelta.map(signedBytes) ?? "—")
                .monospacedDigit()
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(report.generatedAt.formatted(.dateTime.year().month().day().hour().minute()))
        .accessibilityValue(report.accounting.physicalUsedDelta.map(signedBytes) ?? "基线")
    }
}
