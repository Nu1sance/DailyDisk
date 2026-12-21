import Charts
import DailyDiskCore
import Foundation
import SwiftUI

/// Physical deltas of the most recent non-baseline reports, oldest first, with the latest highlighted.
struct TrendChartView: View {
    let reports: [DailyReport]
    let highlighted: ReportIdentity?
    var openReport: (DailyReport) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredIndex: Int?
    @State private var hoverLocation = CGPoint.zero
    @State private var plotWidth: CGFloat = 0

    var body: some View {
        Chart(Array(reports.enumerated()), id: \.offset) { index, report in
            let value = Double(report.accounting.physicalUsedDelta ?? 0)
            BarMark(
                x: .value("检查", index),
                y: .value("磁盘净变化", value),
                width: .fixed(22)
            )
            .foregroundStyle(hoveredIndex == index ? Theme.chartHover : color(report, value))
            .opacity(hoveredIndex == nil || hoveredIndex == index ? 1 : 0.55)
            .cornerRadius(3)
            .accessibilityLabel(report.generatedAt.formatted(.dateTime.month().day().hour().minute()))
            .accessibilityValue(
                "\(signedBytes(report.accounting.physicalUsedDelta ?? 0))，\((report.accounting.physicalUsedDelta ?? 0).formatted()) 字节"
            )
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let anchor = proxy.plotFrame {
                    let plot = geometry[anchor]
                    ZStack(alignment: .topLeading) {
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .help("双击查看这次检查")
                            .gesture(
                                SpatialTapGesture(count: 2).onEnded { event in
                                    guard
                                        let index = Self.reportIndex(
                                            at: event.location, plot: plot,
                                            chartHeight: geometry.size.height, count: reports.count)
                                    else { return }
                                    hoveredIndex = nil
                                    openReport(reports[index])
                                }
                            )
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let location):
                                    hoverLocation = location
                                    hoveredIndex = Self.reportIndex(
                                        at: location, plot: plot, chartHeight: plot.maxY, count: reports.count)
                                case .ended:
                                    hoveredIndex = nil
                                }
                            }
                        if let index = hoveredIndex, reports.indices.contains(index) {
                            let width = min(136.0, geometry.size.width)
                            let center = min(max(hoverLocation.x, width / 2), geometry.size.width - width / 2)
                            let preferredY = hoverLocation.y >= 48 ? hoverLocation.y - 28 : hoverLocation.y + 28
                            let centerY = min(max(preferredY, 20), geometry.size.height - 20)
                            hoverCard(reports[index])
                                .frame(width: width, height: 38)
                                .position(x: center, y: centerY)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                                .transition(.opacity)
                        }
                    }
                    .onChange(of: plot.width, initial: true) { _, width in plotWidth = width }
                }
            }
        }
        .accessibilityRepresentation {
            VStack {
                ForEach(reports, id: \.reportIdentity) { report in
                    Button {
                        openReport(report)
                    } label: {
                        Text(
                            "\(report.generatedAt.formatted(.dateTime.month().day().hour().minute()))，\(signedBytes(report.accounting.physicalUsedDelta ?? 0))"
                        )
                    }
                    .accessibilityHint("查看这次检查的历史报告")
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hoveredIndex)
        .onChange(of: reports.map(\.reportIdentity)) { _, _ in hoveredIndex = nil }
        .onDisappear { hoveredIndex = nil }
        .chartXScale(domain: -0.5...(Double(max(reports.count, 1)) - 0.5))
        .chartXAxis {
            AxisMarks(values: Self.dateIndices(count: reports.count, width: plotWidth)) { value in
                AxisValueLabel(centered: false, anchor: .top, collisionResolution: .disabled) {
                    if let index = value.as(Int.self), reports.indices.contains(index) {
                        Text(
                            reports[index].generatedAt,
                            format: .dateTime.month(.defaultDigits).day().locale(Locale(identifier: "zh_CN"))
                        )
                        .font(.caption.monospacedDigit()).fixedSize()
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(Theme.hairline)
                AxisValueLabel {
                    if let bytes = value.as(Double.self), let label = Self.axisLabel(bytes) {
                        Text(label)
                    }
                }
            }
        }
    }

    // Charts can extend the axis beyond the data. A rounded Double at the
    // upper Int64 boundary is already outside the representable range.
    static func axisLabel(_ bytes: Double) -> String? {
        guard let value = Int64(exactly: bytes.rounded(.towardZero)) else { return nil }
        return value == 0 ? "0" : storageBytes(value)
    }

    static func cumulativeDelta(_ values: [Int64]) -> Int64? {
        Int64(exactly: values.reduce(Int128(0)) { $0 + Int128($1) })
    }

    // Thin labels only. Keep the underlying scan columns and both endpoint dates.
    static func dateIndices(count: Int, width: CGFloat) -> [Int] {
        guard count > 1 else { return count == 1 ? [0] : [] }
        let step = max(1, Int(ceil(46 * CGFloat(count) / max(1, width))))
        let intervals = max(1, (count - 1) / step)
        return (0...intervals).map { Int((Double($0 * (count - 1)) / Double(intervals)).rounded()) }
    }

    // Include the date labels below the plot, but exclude the value axis and outside margins.
    static func reportIndex(at point: CGPoint, plot: CGRect, chartHeight: CGFloat, count: Int) -> Int? {
        guard count > 0, plot.width > 0,
            point.x >= plot.minX, point.x < plot.maxX,
            point.y >= plot.minY, point.y <= chartHeight
        else { return nil }
        guard let index = Int(exactly: ((point.x - plot.minX) / plot.width * CGFloat(count)).rounded(.down))
        else { return nil }
        return (0..<count).contains(index) ? index : nil
    }

    private func hoverCard(_ report: DailyReport) -> some View {
        let bytes = report.accounting.physicalUsedDelta ?? 0
        return VStack(alignment: .leading, spacing: 2) {
            Text(report.generatedAt.formatted(.dateTime.month().day().hour().minute()))
                .font(.caption2).foregroundStyle(.secondary)
            Text(signedBytes(bytes))
                .font(.caption.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Theme.content, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.hairline))
    }

    private func color(_ report: DailyReport, _ value: Double) -> Color {
        if value >= 0, report.reportIdentity == highlighted { return Theme.accent }
        return value >= 0 ? Theme.unattributed : Theme.release
    }
}

extension AppController {
    /// Up to `limit` most recent non-baseline reports for the same storage domain, oldest first.
    func recentTrend(for report: DailyReport, limit: Int = 14) -> [DailyReport] {
        Array(
            reports
                .filter { $0.storageDomainID == report.storageDomainID && !$0.isBaseline }
                .prefix(limit)
                .reversed()
        )
    }
}
