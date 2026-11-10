import SwiftUI
import WidgetKit
import Charts
import os.log

private let widgetLog = OSLog(subsystem: "one.monero.MoneroOne.WidgetsExtension", category: "Price")

struct PriceWidget: Widget {
    let kind = "PriceWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: PriceProvider()) { entry in
            if #available(iOS 17.0, *) {
                PriceWidgetView(entry: entry)
                    .containerBackground(.fill.tertiary, for: .widget)
            } else {
                PriceWidgetView(entry: entry)
                    .padding()
                    .background(Color(.systemBackground))
            }
        }
        .configurationDisplayName("XMR Price")
        .description("View the Monero price and its chart over 24 hours, a week, a month or a year.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct PriceProvider: TimelineProvider {
    func placeholder(in context: Context) -> PriceEntry {
        PriceEntry(date: Date(), data: WidgetDataManager.pricePlaceholder, range: "1D", series: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (PriceEntry) -> Void) {
        completion(Self.entry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PriceEntry>) -> Void) {
        os_log("getTimeline called for PriceWidget", log: widgetLog, type: .info)

        // The widget draws what the app saved in the App Group (the price,
        // and every range's samples). With Use Tor off it first fetches a
        // stale price itself, directly and with the app's certificate pins,
        // so the price moves while the app is closed. With Use Tor on it
        // makes no network request. The app reloads this timeline whenever
        // it saves.
        Task {
            _ = await WidgetPriceRefresh.refresh()
            let entry = Self.entry()

            // Determine refresh interval based on data availability
            let hasData = entry.data.currentPrice != nil
            let refreshMinutes = hasData ? 15 : 2  // Retry sooner if no data (waiting for app)
            os_log("Next refresh in %d minutes (hasData=%d)", log: widgetLog, type: .info, refreshMinutes, hasData ? 1 : 0)

            let nextUpdate = Calendar.current.date(byAdding: .minute, value: refreshMinutes, to: Date())!
            completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
        }
    }

    /// The saved price and the samples of the range the widgets show.
    private static func entry() -> PriceEntry {
        let range = WidgetPreferences.priceRange
        guard let cached = WidgetDataManager.shared.load(), cached.currentPrice != nil else {
            os_log("No cached data available - waiting for main app", log: widgetLog, type: .info)
            return PriceEntry(date: Date(), data: WidgetDataManager.pricePlaceholder, range: range, series: nil)
        }
        // Samples saved in another currency would draw against the wrong
        // price; they are replaced on the app's next save.
        let charts = WidgetDataManager.shared.loadPriceCharts()
        // The saved price as the chart's last point when it is newer than
        // the range's samples, so the chart ends at the price shown.
        let series = (charts?.currency == cached.priceCurrency ? charts?.series[range] : nil)?
            .withTip(at: cached.priceLastUpdated, price: cached.currentPrice)
        return PriceEntry(date: Date(), data: cached, range: range, series: series)
    }
}

struct PriceEntry: TimelineEntry {
    let date: Date
    let data: WidgetData
    /// The range the medium and large widgets chart ("1D", "7D", "1M", "1Y").
    let range: String
    /// That range's samples, in the price's currency. Nil until the app has
    /// loaded the range.
    let series: WidgetPriceSeries?
}

struct PriceWidgetView: View {
    @Environment(\.widgetFamily) var family
    let entry: PriceEntry

    var body: some View {
        if entry.data.currentPrice == nil {
            noDataView
        } else {
            switch family {
            case .systemSmall:
                smallView
            case .systemMedium:
                mediumView
            case .systemLarge:
                largeView
            default:
                smallView
            }
        }
    }

    private var noDataView: some View {
        VStack(spacing: 8) {
            Image("MoneroSymbol")
                .resizable()
                .scaledToFill()
                .frame(width: 32, height: 32)
                .clipShape(Circle())
                .scaleEffect(1.15)
                .clipShape(Circle())

            Text("XMR Price")
                .font(.headline.weight(.semibold))

            Text("Open Monero One to load")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .widgetURL(URL(string: "moneroone://price"))
    }

    // MARK: - Small View (2x2) - "Price Glance"

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Logo
            Image("MoneroSymbol")
                .resizable()
                .scaledToFill()
                .frame(width: 36, height: 36)
                .clipShape(Circle())
                .scaleEffect(1.15)
                .clipShape(Circle())

            // Name
            Text("Monero")
                .font(.subheadline.weight(.medium))
                .foregroundColor(.secondary)
                .padding(.top, 6)

            Spacer()

            // Current price (large)
            if let price = entry.data.currentPrice {
                Text(formatPrice(price))
                    .font(.system(.title2, design: .default).bold())
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
            }

            // 24h change badge
            if let change = entry.data.priceChange24h {
                priceChangeBadge(change)
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(URL(string: "moneroone://price"))
    }

    // MARK: - Medium View (4x2) - "Price + Mini Chart"

    private var mediumView: some View {
        HStack(spacing: 12) {
            // Left side - Price info
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image("MoneroSymbol")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 24, height: 24)
                        .clipShape(Circle())
                        .scaleEffect(1.15)
                        .clipShape(Circle())

                    Text("Monero")
                        .font(.subheadline.weight(.semibold))
                }

                Spacer()

                if let price = entry.data.currentPrice {
                    Text(formatPrice(price))
                        .font(.system(.title2, design: .monospaced).bold())
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                }

                if let change = rangeChange {
                    priceChangeBadge(change)
                }

                // High/Low of the range on the chart
                if let low = entry.series?.prices.min(), let high = entry.series?.prices.max() {
                    HStack(spacing: 8) {
                        HStack(spacing: 2) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.green)
                            Text(formatCompactPrice(high))
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        HStack(spacing: 2) {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.red)
                            Text(formatCompactPrice(low))
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Right side - Range row over the chart
            VStack(spacing: 8) {
                rangeRow

                if let points = chartPoints {
                    sparklineChart(points: points)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.trailing, -16) // Extend to widget edge
                        .padding(.bottom, -16)
                } else {
                    chartUnavailable
                }
            }
            .frame(maxWidth: .infinity)
        }
        .widgetURL(URL(string: "moneroone://price"))
    }

    // MARK: - Large View (4x4) - "Full Price Chart"

    private var largeView: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack {
                Image("MoneroSymbol")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 28, height: 28)
                    .clipShape(Circle())
                    .scaleEffect(1.15)
                    .clipShape(Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text("Monero")
                        .font(.subheadline.weight(.semibold))
                    Text("XMR")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    if let price = entry.data.currentPrice {
                        Text(formatPrice(price))
                            .font(.system(.title3, design: .monospaced).bold())
                    }
                    if let change = rangeChange {
                        priceChangeBadge(change)
                    }
                }
            }

            rangeRow

            // Chart with axes, as the app's price chart draws them
            if let points = chartPoints {
                fullChart(points: points)
                    .frame(maxHeight: .infinity)
            } else {
                chartUnavailable
            }

            // Footer
            HStack {
                Spacer()

                if let lastUpdated = entry.data.priceLastUpdated {
                    Text("Updated \(lastUpdated, style: .relative) ago")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                }
            }
        }
        .widgetURL(URL(string: "moneroone://price"))
    }

    // MARK: - Range Row

    /// 24H 1W 1M 1Y as plain text, the selected range in brand. A tap
    /// charts that range in place.
    private var rangeRow: some View {
        HStack(spacing: 0) {
            ForEach(PriceWidgetRange.all, id: \.key) { range in
                let isSelected = range.key == entry.range
                Button(intent: SelectPriceRangeIntent(range: range.key)) {
                    Text(range.title)
                        .font(.caption.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.brand : Color.secondary)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(range.axis.spokenName)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    private var chartUnavailable: some View {
        Text("Chart data unavailable")
            .font(.caption)
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helper Views

    private func priceChangeBadge(_ change: Double) -> some View {
        let isPositive = change >= 0
        return HStack(spacing: 2) {
            Image(systemName: isPositive ? "arrow.up" : "arrow.down")
                .font(.system(size: 8, weight: .bold))
            Text(String(format: "%.2f%%", abs(change)))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(isPositive ? Color.green.opacity(0.15) : Color.red.opacity(0.15))
        .foregroundColor(isPositive ? .green : .red)
        .clipShape(Capsule())
    }

    // MARK: - Chart

    /// Every saved sample at its own time, nil below two samples.
    private var chartPoints: [PriceWidgetPoint]? {
        guard let series = entry.series, series.times.count == series.prices.count, series.prices.count >= 2 else {
            return nil
        }
        return zip(series.times, series.prices).map { PriceWidgetPoint(timestamp: $0, price: $1) }
    }

    /// Change across the charted range, first sample to the live tip, as
    /// the app's price header shows it.
    private var rangeChange: Double? {
        guard let first = entry.series?.prices.first, let last = entry.series?.prices.last,
              (entry.series?.prices.count ?? 0) >= 2, first > 0 else { return nil }
        return (last - first) / first * 100
    }

    private var timeAxis: ChartTimeAxis {
        ChartTimeAxis(rawValue: entry.range) ?? .day
    }

    private var chartLabel: String {
        String(localized: "\(String(localized: "Monero price")) chart, \(timeAxis.spokenSpan)",
               comment: "VoiceOver: chart name, then the time it covers")
    }

    /// The app chart's marks: straight segments through every raw sample,
    /// brand line 2pt over a brand fill that fades from 40% to 0.
    private func chartMarks(points: [PriceWidgetPoint], domain: ClosedRange<Double>) -> some View {
        Chart(points) { point in
            AreaMark(
                x: .value("Time", point.timestamp),
                yStart: .value("Min", domain.lowerBound),
                yEnd: .value("Value", point.price)
            )
            .foregroundStyle(LinearGradient(colors: [Color.brand.opacity(0.4), Color.brand.opacity(0)],
                                            startPoint: .top, endPoint: .bottom))
            .interpolationMethod(.linear)

            LineMark(
                x: .value("Time", point.timestamp),
                y: .value("Value", point.price)
            )
            .foregroundStyle(Color.brand)
            .lineStyle(StrokeStyle(lineWidth: 2))
            .interpolationMethod(.linear)
        }
        .chartYScale(domain: domain)
        .chartXScale(domain: points[0].timestamp...points[points.count - 1].timestamp)
        .chartLegend(.hidden)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(chartLabel)
    }

    private func sparklineChart(points: [PriceWidgetPoint]) -> some View {
        chartMarks(points: points, domain: ChartYDomain.fitting(points.map(\.price)))
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
    }

    /// Axes as the app's price chart labels them: time ticks on calendar
    /// landmarks for the range, three amount labels on the trailing edge.
    private func fullChart(points: [PriceWidgetPoint]) -> some View {
        let domain = ChartYDomain.fitting(points.map(\.price))
        let axis = timeAxis
        let ticks = axis.ticks(in: points[0].timestamp...points[points.count - 1].timestamp)
        let currency = entry.data.priceCurrency ?? "usd"
        return chartMarks(points: points, domain: domain)
            .chartXAxis {
                AxisMarks(values: ticks) { mark in
                    AxisGridLine()
                    AxisValueLabel(collisionResolution: .greedy) {
                        if let date = mark.as(Date.self) {
                            Text(axis.tickLabel(for: date))
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { mark in
                    AxisGridLine()
                    AxisValueLabel {
                        if let amount = mark.as(Double.self) {
                            Text(Self.axisAmount(amount, currencyCode: currency, span: domain.upperBound - domain.lowerBound))
                                .font(.caption2)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                }
            }
    }

    /// Axis amount with as many decimals as the axis span needs, as in the app.
    private static func axisAmount(_ amount: Double, currencyCode: String, span: Double) -> String {
        let formatter = FiatCurrency.formatter(for: currencyCode)
        formatter.maximumFractionDigits = span < 5 ? 2 : 0
        formatter.minimumFractionDigits = formatter.maximumFractionDigits
        return formatter.string(from: NSNumber(value: amount)) ?? "\(Int(amount))"
    }

    // MARK: - Formatting

    private var currencySymbol: String {
        FiatCurrency.symbol(for: entry.data.priceCurrency ?? "usd")
    }

    private func formatPrice(_ price: Double) -> String {
        return "\(currencySymbol)\(String(format: "%.2f", price))"
    }

    private func formatCompactPrice(_ price: Double) -> String {
        return "\(currencySymbol)\(String(format: "%.0f", price))"
    }
}

/// One sample of a Price widget chart.
struct PriceWidgetPoint: Identifiable {
    var id: Date { timestamp }
    let timestamp: Date
    let price: Double
}

/// The ranges the medium and large Price widgets offer, in row order.
struct PriceWidgetRange {
    /// The app's chart cache key.
    let key: String
    let title: String

    var axis: ChartTimeAxis { ChartTimeAxis(rawValue: key) ?? .day }

    static let all: [PriceWidgetRange] = [
        PriceWidgetRange(key: "1D", title: String(localized: "24H", comment: "Chart range button: 24 hours")),
        PriceWidgetRange(key: "7D", title: String(localized: "1W", comment: "Chart range button: 1 week")),
        PriceWidgetRange(key: "1M", title: String(localized: "1M", comment: "Chart range button: 1 month")),
        PriceWidgetRange(key: "1Y", title: String(localized: "1Y", comment: "Chart range button: 1 year")),
    ]
}

// MARK: - Previews

private enum PricePreview {
    /// Sample data for previews only.
    static var data: WidgetData {
        WidgetData(
            balance: 0,
            balanceFormatted: "0.0000",
            syncStatus: .offline,
            lastUpdated: Date(),
            recentTransactions: [],
            isTestnet: false,
            isEnabled: true,
            currentPrice: 455.00,
            priceChange24h: -1.25,
            priceCurrency: "usd",
            priceHigh24h: 465.00,
            priceLow24h: 440.00,
            priceLastUpdated: Date()
        )
    }

    /// A day of 5-minute samples with an uneven walk, ending at 455.
    static func series(count: Int = 288, step: TimeInterval = 300) -> WidgetPriceSeries {
        let now = Date()
        var price = 448.0
        var prices: [Double] = []
        for i in 0..<count {
            price += sin(Double(i) * 0.37) * 1.6 + cos(Double(i) * 0.11) * 0.9
            prices.append(price)
        }
        let shift = 455 - prices[prices.count - 1]
        return WidgetPriceSeries(
            times: (0..<count).map { now.addingTimeInterval(-Double(count - 1 - $0) * step) },
            prices: prices.map { $0 + shift }
        )
    }

    static func entry(range: String = "1D") -> PriceEntry {
        PriceEntry(date: Date(), data: data, range: range,
                   series: range == "7D" ? series(count: 672, step: 900) : series())
    }
}

#Preview("Small", as: .systemSmall) {
    PriceWidget()
} timeline: {
    PricePreview.entry()
}

#Preview("Medium", as: .systemMedium) {
    PriceWidget()
} timeline: {
    PricePreview.entry()
    PricePreview.entry(range: "7D")
}

#Preview("Large", as: .systemLarge) {
    PriceWidget()
} timeline: {
    PricePreview.entry()
    PricePreview.entry(range: "7D")
}
