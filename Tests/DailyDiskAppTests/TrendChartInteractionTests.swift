import Foundation
import Testing

@testable import DailyDiskApp

@Test("Chart scale overflow cannot trap or reverse the displayed cumulative change")
@MainActor
func trendNumericLimits() {
    #expect(TrendChartView.axisLabel(0) == "0")
    #expect(TrendChartView.axisLabel(-4096) == storageBytes(-4096))
    #expect(TrendChartView.axisLabel(.infinity) == nil)
    #expect(TrendChartView.axisLabel(.nan) == nil)
    #expect(TrendChartView.axisLabel(Double(Int64.max)) == nil)
    #expect(TrendChartView.cumulativeDelta([.max, 1]) == nil)
    #expect(TrendChartView.cumulativeDelta([.min, -1]) == nil)
    #expect(TrendChartView.cumulativeDelta([.max, 1, .min]) == 0)
}

@Test("Narrow charts keep both endpoint dates without changing the scan columns")
@MainActor
func trendDates() {
    #expect(TrendChartView.dateIndices(count: 0, width: 0).isEmpty)
    #expect(TrendChartView.dateIndices(count: 2, width: 0) == [0, 1])
    #expect(TrendChartView.dateIndices(count: 14, width: 750) == Array(0..<14))
    let indices = TrendChartView.dateIndices(count: 14, width: 550)
    #expect(indices.first == 0 && indices.last == 13)
    #expect(zip(indices, indices.dropFirst()).allSatisfy { $1 - $0 >= 2 })
}

@Test("Trend columns include date labels and zero-height bars but exclude axes and margins")
@MainActor
func trendColumnHitRegions() {
    let plot = CGRect(x: 40, y: 8, width: 280, height: 80)
    for index in 0..<14 {
        for y in [8.0, 48.0, 100.0, 120.0] {
            #expect(
                TrendChartView.reportIndex(
                    at: CGPoint(x: 50 + Double(index) * 20, y: y),
                    plot: plot, chartHeight: 120, count: 14) == index)
        }
    }
    for point in [
        CGPoint(x: 39, y: 40), CGPoint(x: 320, y: 40),
        CGPoint(x: 50, y: 7), CGPoint(x: 50, y: 121),
    ] {
        #expect(TrendChartView.reportIndex(at: point, plot: plot, chartHeight: 120, count: 14) == nil)
    }
    #expect(TrendChartView.reportIndex(at: CGPoint(x: 40, y: 8), plot: plot, chartHeight: 120, count: 14) == 0)
    #expect(TrendChartView.reportIndex(at: CGPoint(x: 319, y: 8), plot: plot, chartHeight: 120, count: 14) == 13)
    #expect(TrendChartView.reportIndex(at: .zero, plot: .zero, chartHeight: 120, count: 0) == nil)
}
