import Foundation
import Combine
import WidgetKit

struct PriceDataPoint: Identifiable, Equatable {
    var id: Double { timestamp.timeIntervalSince1970 }
    let timestamp: Date
    let price: Double
}

@MainActor
class PriceService: ObservableObject {
    /// Maximum accepted move between consecutive updates (refresh is every 5
    /// minutes). The bounds and checks live in `PriceFeed`, which the Price
    /// widget shares.
    nonisolated private static let maxPriceDeviation = PriceFeed.maxPriceDeviation
    /// Maximum age of a server-stamped response.
    nonisolated private static let maxResponseAge = PriceFeed.maxResponseAge

    /// The price API stamps responses with JavaScript `Date.now()`, i.e.
    /// milliseconds, while everything here works in seconds. Without this the
    /// age came out hugely negative and the staleness guard never tripped.
    nonisolated static func responseTimestampSeconds(_ raw: Double) -> TimeInterval {
        PriceFeed.responseTimestampSeconds(raw)
    }

    nonisolated static func isPlausiblePrice(_ price: Double) -> Bool {
        PriceFeed.isPlausiblePrice(price)
    }

    @Published var xmrPrice: Double?
    @Published var priceChange24h: Double?
    @Published var lastUpdated: Date?
    @Published var selectedCurrency: String = "usd"
    @Published var isLoading = false
    @Published var error: String?
    /// Raw API samples per range, in USD, ascending in time. Never smoothed,
    /// resampled or patched: what the chart draws is what the API returned,
    /// so scrubbing, high/low and % change all report real prices.
    @Published private(set) var chartDataCache: [String: [PriceDataPoint]] = [:]
    private var chartDataTimestamps: [String: Date] = [:]
    private var chartFetchTasks: [String: Task<Void, Never>] = [:]
    @Published var currentChartRange: String = "7D"
    @Published private(set) var loadingChartRanges: Set<String> = []
    @Published var usdToSelectedRate: Double = 1.0

    /// UserDefaults key for Fiat Mode.
    nonisolated static let fiatFirstKey = "showFiatFirst"

    /// Fiat Mode: the balance card and the transaction rows show the fiat
    /// value on top and the XMR amount under it. A view with no price to
    /// show keeps XMR on top.
    @Published var showFiatFirst: Bool = UserDefaults.standard.bool(forKey: PriceService.fiatFirstKey) {
        didSet { UserDefaults.standard.set(showFiatFirst, forKey: Self.fiatFirstKey) }
    }

    /// True while a fetch is running for the range on screen.
    var isLoadingChart: Bool { loadingChartRanges.contains(currentChartRange) }

    /// Samples for the range on screen, ending at the live price.
    var chartData: [PriceDataPoint] { chartData(for: currentChartRange) }

    /// Samples for `range` plus the live price as a final point, so every
    /// range ends at "now" rather than at the last API interval. The tip is
    /// derived on read; the cache itself stays pure API data.
    func chartData(for range: String) -> [PriceDataPoint] {
        Self.chartSeries(samples: chartDataCache[range] ?? [], liveTip: liveTip)
    }

    /// The live price as a chart point, stamped with when it was fetched so
    /// its identity is stable between refreshes.
    private var liveTip: PriceDataPoint? {
        guard let price = xmrPrice, let at = lastUpdated, usdToSelectedRate > 0 else { return nil }
        return PriceDataPoint(timestamp: at, price: price / usdToSelectedRate)
    }

    private var refreshTimer: Timer?
    private let refreshInterval: TimeInterval = 300 // 5 minutes
    private var priceFetchTask: Task<Void, Never>?
    private var currencyChangeDebounceTask: Task<Void, Never>?

    // Retry configuration
    private let maxRetries = 3
    private let initialRetryDelay: TimeInterval = 2
    private let requestTimeout: TimeInterval = 15

    // URLSession with cert pinning for monero.one. It follows the Tor setting.
    private let priceSession = TorURLSession(configuration: {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return config
    }, delegate: PriceCertPinningDelegate())

    // Optional alert service for triggering price alerts
    weak var priceAlertService: PriceAlertService?

    /// Codes the app accepts, in picker order. Both tables derive from
    /// `FiatCurrency.all`, the one list the app and the widget share.
    static let supportedCurrencies: [String] = FiatCurrency.all.map(\.code)

    static let currencySymbols: [String: String] =
        Dictionary(uniqueKeysWithValues: FiatCurrency.all.map { ($0.code, $0.symbol) })

    init() {
        loadCurrency()
        ProtectedData.shared.whenAvailable { [weak self] late in
            if late { self?.reloadSettings() }
        }
    }

    /// The currency and Fiat Mode as saved, for a service that read them
    /// before the first unlock (USD, Fiat Mode off).
    func reloadSettings() {
        loadCurrency()
        let fiatFirst = UserDefaults.standard.bool(forKey: Self.fiatFirstKey)
        if fiatFirst != showFiatFirst { showFiatFirst = fiatFirst }
    }

    deinit {
        refreshTimer?.invalidate()
    }

    private func loadCurrency() {
        if let saved = UserDefaults.standard.string(forKey: "selectedCurrency"), saved != selectedCurrency {
            selectedCurrency = saved
        }
    }

    func setCurrency(_ currency: String) {
        // Cancel any pending debounce and in-flight fetch
        currencyChangeDebounceTask?.cancel()
        priceFetchTask?.cancel()

        selectedCurrency = currency
        UserDefaults.standard.set(currency, forKey: "selectedCurrency")

        // Clear stale price to trigger loading state and prevent showing
        // old price value with new currency symbol
        xmrPrice = nil
        priceChange24h = nil
        // The rate was for the previous currency. Back to the API's native
        // unit (USD) until the new currency's quote arrives, so a failed
        // switch cannot leave the chart converting with a stale rate.
        usdToSelectedRate = 1.0

        // Debounce: wait 300ms before fetching to avoid rate limits during rapid switching
        currencyChangeDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000) // 300ms
            guard !Task.isCancelled else { return }

            priceFetchTask = Task {
                await fetchPrice()
            }
        }
    }

    var currencySymbol: String {
        FiatCurrency.symbol(for: selectedCurrency)
    }

    /// Execute an async operation with exponential backoff retry
    func fetchWithRetry<T>(
        retries: Int = 3,
        operation: @escaping () async throws -> T
    ) async throws -> T {
        var lastError: Error?
        var delay = initialRetryDelay

        for attempt in 1...retries {
            do {
                return try await operation()
            } catch {
                // A missing quote is a fact about the feed, not a hiccup:
                // asking again returns the same answer, so surface it at once.
                if case PriceError.missingQuote = error { throw error }
                lastError = error
                if attempt < retries {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    delay *= 2 // exponential backoff
                }
            }
        }
        throw lastError ?? URLError(.unknown)
    }

    func startAutoRefresh() {
        // Idempotent: callable from multiple lifecycle hooks without double-firing.
        guard refreshTimer == nil else { return }

        Task {
            await fetchPrice()
            // Prefetch ALL chart ranges for instant switching
            let ranges = ["7D", "1D", "1M", "1Y", "All"]
            for range in ranges {
                await fetchChartData(range: range)
            }
        }

        refreshTimer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.fetchPrice()
                // Keep the range on screen current. A stale chart with a live
                // tip draws one long straight segment out to "now".
                await self.fetchChartData(range: self.currentChartRange)
            }
        }
    }

    /// Refresh the price and the chart on screen when they have gone stale,
    /// for example after the app returns to the foreground.
    func refreshIfStale() async {
        let priceAge = lastUpdated.map { Date().timeIntervalSince($0) } ?? .infinity
        if priceAge >= refreshInterval {
            await fetchPrice()
        }
        await fetchChartData(range: currentChartRange)
    }

    func fetchPrice() async {
        isLoading = true
        error = nil

        do {
            try await fetchWithRetry(retries: maxRetries) {
                try await self.performPriceFetch()
            }
        } catch {
            // Don't update error state if this task was cancelled -
            // a newer task is handling the fetch
            guard !Task.isCancelled else { return }
            self.error = String(localized: "Price unavailable")
        }

        // Don't update loading state if this task was cancelled
        guard !Task.isCancelled else { return }
        isLoading = false
    }

    /// Performs the actual price fetch via monero.one price API
    private func performPriceFetch() async throws {
        let (data, response) = try await priceSession.data(from: PriceFeed.priceURL)

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }

        let result = try JSONDecoder().decode(PriceResponse.self, from: data)

        guard !Task.isCancelled else { return }

        try applyPriceResponse(result)
    }

    /// Validates a decoded price response and, when it passes, publishes it.
    /// Kept apart from the network step so a fixture can drive it.
    func applyPriceResponse(_ result: PriceResponse) throws {
        guard let quote = result.quotes[selectedCurrency] else {
            throw PriceError.missingQuote(currency: selectedCurrency)
        }

        // Sanity-check before this value is allowed anywhere near money math.
        // The fiat entry mode divides a fiat amount by this price to produce
        // the XMR that actually gets sent, so a bogus price silently inflates
        // (or deflates) the amount. Certificate pinning stops a network
        // attacker, but a compromised or malfunctioning backend is still on the
        // other side of it, and nothing else downstream validates this.
        guard Self.isPlausiblePrice(quote.price) else {
            throw PriceError.implausiblePrice(quote.price)
        }
        // Reject a big jump against the last known-good price rather than
        // acting on it. Legitimate XMR moves are nowhere near this in the
        // 5-minute refresh window; anything larger is more likely bad data.
        if let previous = xmrPrice, previous > 0 {
            let ratio = quote.price / previous
            guard ratio > (1 - Self.maxPriceDeviation), ratio < (1 + Self.maxPriceDeviation) else {
                throw PriceError.implausibleDeviation(previous: previous, new: quote.price)
            }
        }
        // A replayed or badly cached response would otherwise be
        // indistinguishable from a fresh one. `timestamp` was already decoded
        // and thrown away.
        let responseAge = Date().timeIntervalSince1970 - Self.responseTimestampSeconds(result.timestamp)
        guard responseAge < Self.maxResponseAge else {
            throw PriceError.staleResponse(age: responseAge)
        }

        xmrPrice = quote.price
        priceChange24h = quote.change24h
        lastUpdated = Date()

        // Calculate USD to selected currency conversion rate for chart data
        if selectedCurrency == "usd" {
            usdToSelectedRate = 1.0
        } else if let usdQuote = result.quotes["usd"],
                  usdQuote.price > 0 {
            usdToSelectedRate = quote.price / usdQuote.price
        }

        // Check price alerts
        if let price = xmrPrice, let alertService = priceAlertService {
            let triggered = alertService.checkAlerts(
                currentPrice: price,
                currency: selectedCurrency
            )
            for alert in triggered {
                PriceAlertNotificationManager.shared.sendAlert(alert, currentPrice: price)
            }
        }

        savePriceWidgetData()
    }

    /// What `xmrAmount` is worth at the live price, formatted in the
    /// selected currency. Nil until a price has been fetched.
    func formatFiatValue(_ xmrAmount: Decimal) -> String? {
        guard let price = xmrPrice else { return nil }

        let fiatValue = (xmrAmount as NSDecimalNumber).doubleValue * price
        return formatFiat(Decimal(fiatValue))
    }

    /// Formats a fiat amount in the selected currency, e.g. "$12.34". Takes
    /// a value rather than an XMR amount, so values priced from history and
    /// values priced live format the same way.
    func formatFiat(_ value: Decimal) -> String {
        fiatFormatter().string(from: value as NSDecimalNumber) ?? "\(value)"
    }

    private var cachedFiatFormatter: (currency: String, formatter: NumberFormatter)?

    /// One formatter per currency. Transaction rows format on every render
    /// and building a `NumberFormatter` each time is slow.
    private func fiatFormatter() -> NumberFormatter {
        if let cached = cachedFiatFormatter, cached.currency == selectedCurrency {
            return cached.formatter
        }
        let formatter = FiatCurrency.formatter(for: selectedCurrency)
        cachedFiatFormatter = (selectedCurrency, formatter)
        return formatter
    }

    func formatPriceChange() -> String? {
        guard let change = priceChange24h else { return nil }
        let sign = change >= 0 ? "+" : ""
        return "\(sign)\(String(format: "%.2f", change))%"
    }

    // MARK: - Chart Data

    /// Seconds of history each range shows. The API returns more than asked
    /// (about 1100 samples whatever the range), so the client trims.
    nonisolated static func chartSpan(for range: String) -> TimeInterval? {
        switch range {
        case "1D": return 24 * 60 * 60
        case "7D": return 7 * 24 * 60 * 60
        case "1M": return 30 * 24 * 60 * 60
        case "1Y": return 365 * 24 * 60 * 60
        default: return nil // "All"
        }
    }

    /// How long cached samples stay fresh: the API's sample interval for the
    /// range, so a refresh lands about when a new sample exists.
    nonisolated static func chartCacheTTL(for range: String) -> TimeInterval {
        switch range {
        case "1D": return 5 * 60
        case "7D": return 15 * 60
        default: return 60 * 60
        }
    }

    /// Selects the range a chart screen shows and makes sure it is loaded.
    func selectChartRange(_ range: String) {
        currentChartRange = range
        if chartDataCache[range] == nil {
            // Flag before the fetch task starts so the screen shows a
            // spinner on this frame rather than an empty chart.
            loadingChartRanges.insert(range)
        }
        Task { await fetchChartData(range: range) }
    }

    /// Fetch chart data for ranges: "1D", "7D", "1M", "1Y", "All".
    /// Returns at once when the cache is fresh, and joins an in-flight fetch
    /// for the same range rather than starting a second one.
    func fetchChartData(range: String = "7D", force: Bool = false) async {
        if !force, let cached = chartDataCache[range], !cached.isEmpty,
           let fetchedAt = chartDataTimestamps[range],
           Date().timeIntervalSince(fetchedAt) < Self.chartCacheTTL(for: range) {
            return
        }
        if let inflight = chartFetchTasks[range] {
            await inflight.value
            return
        }
        let task = Task {
            await performChartFetch(range: range)
            chartFetchTasks[range] = nil
        }
        chartFetchTasks[range] = task
        await task.value
    }

    private func performChartFetch(range: String) async {
        loadingChartRanges.insert(range)
        defer { loadingChartRanges.remove(range) }

        guard let url = URL(string: "https://monero.one/api/v1/chart?range=\(range)") else { return }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (data, response) = try await TorURLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else { return }
            let result = try JSONDecoder().decode(CMCChartResponse.self, from: data)
            let samples = Self.chartSamples(from: result.data.points, range: range, now: Date())
            guard samples.count >= 2 else { return }
            chartDataCache[range] = samples
            chartDataTimestamps[range] = Date()
            if WidgetPriceCharts.ranges.contains(range) {
                savePriceWidgetData()
            }
        } catch {
            // Keep existing data on error
        }
    }

    /// Turns raw API points into the samples a range draws. Pure so it can
    /// be tested. Drops unparsable, non-finite and non-positive prices,
    /// keeps one sample per timestamp, sorts, trims to the range's span and
    /// removes isolated spikes. No smoothing and no resampling: every point
    /// drawn is a real sample.
    nonisolated static func chartSamples(from points: [CMCPoint], range: String, now: Date) -> [PriceDataPoint] {
        var byTime: [Double: Double] = [:]
        for point in points {
            guard let ts = Double(point.s), ts.isFinite,
                  let price = point.v.first, price.isFinite, price > 0 else { continue }
            byTime[ts] = price
        }
        var samples = byTime
            .map { PriceDataPoint(timestamp: Date(timeIntervalSince1970: $0.key), price: $0.value) }
            .sorted { $0.timestamp < $1.timestamp }
        if let span = chartSpan(for: range) {
            let cutoff = now.addingTimeInterval(-span)
            samples.removeAll { $0.timestamp < cutoff }
        }
        return removingIsolatedSpikes(samples)
    }

    /// Drops an interior sample only when it is more than `factor` away from
    /// both the sample before and the sample after it. A real move persists
    /// into the next sample; a feed glitch does not. A level-based filter
    /// (against the median) is wrong here: it deleted 2014-2017 from "All".
    nonisolated static func removingIsolatedSpikes(_ samples: [PriceDataPoint], factor: Double = 5) -> [PriceDataPoint] {
        guard samples.count >= 3 else { return samples }
        var kept: [PriceDataPoint] = []
        kept.reserveCapacity(samples.count)
        for (i, sample) in samples.enumerated() {
            if i > 0, i < samples.count - 1 {
                let prev = samples[i - 1].price
                let next = samples[i + 1].price
                let farFromPrev = sample.price > prev * factor || sample.price < prev / factor
                let farFromNext = sample.price > next * factor || sample.price < next / factor
                if farFromPrev && farFromNext { continue }
            }
            kept.append(sample)
        }
        return kept
    }

    /// The drawn series: the samples, plus the live price as a final point
    /// when it is newer than the last sample. Samples are never altered.
    nonisolated static func chartSeries(samples: [PriceDataPoint], liveTip: PriceDataPoint?) -> [PriceDataPoint] {
        guard let tip = liveTip, let last = samples.last, tip.timestamp > last.timestamp else { return samples }
        return samples + [tip]
    }

    /// Y axis bounds for a set of values: the data's own min and max with a
    /// little headroom, so the chart never clips a real sample. Derived on
    /// every read; a cached domain went stale when the live tip or the
    /// currency changed.
    nonisolated static func chartYDomain(for values: [Double]) -> ClosedRange<Double> {
        ChartYDomain.fitting(values)
    }

    /// The price widgets' charts: each widget range as the app draws it
    /// (every cached sample, then the live tip), converted at `rate`. Pure
    /// so it can be tested. No resampling: the widget plots these samples at
    /// their own times. A range with fewer than two samples is left out.
    nonisolated static func widgetCharts(cache: [String: [PriceDataPoint]], liveTip: PriceDataPoint?,
                                         rate: Double, currency: String) -> WidgetPriceCharts {
        var series: [String: WidgetPriceSeries] = [:]
        for range in WidgetPriceCharts.ranges {
            let points = chartSeries(samples: cache[range] ?? [], liveTip: liveTip)
            guard points.count >= 2 else { continue }
            series[range] = WidgetPriceSeries(times: points.map(\.timestamp), prices: points.map { $0.price * rate })
        }
        return WidgetPriceCharts(currency: currency, series: series)
    }

    var priceRange: (min: Double, max: Double)? {
        guard !chartData.isEmpty else { return nil }
        // Apply currency conversion (chart data is always in USD)
        let prices = chartData.map { $0.price * usdToSelectedRate }
        return (prices.min() ?? 0, prices.max() ?? 0)
    }

    // MARK: - Widget Data

    /// Whether the Price widget may fetch the price itself: only while a
    /// wallet exists (no request before one, as in the app) and the route
    /// is direct. With Use Tor on (tor ready or not) the widget makes no
    /// request. Pure so it can be tested.
    nonisolated static func widgetMayFetchPrice(hasWallet: Bool, route: TorNetwork.Route) -> Bool {
        hasWallet && route == .direct
    }

    private static var widgetFetchObserver: NSObjectProtocol?

    /// Mirrors `widgetMayFetchPrice` into the App Group, now and after each
    /// route change (the Use Tor switch, tor ready or stopped). A change off
    /// the direct route clears it at once, on the thread of the change.
    static func mirrorWidgetPriceFetch(hasWallet: @escaping () -> Bool) {
        WidgetPreferences.priceFetchAllowed = widgetMayFetchPrice(hasWallet: hasWallet(), route: TorNetwork.currentRoute())
        guard widgetFetchObserver == nil else { return }
        widgetFetchObserver = TorNetwork.observeRouteInputs {
            guard TorNetwork.currentRoute() == .direct else {
                WidgetPreferences.priceFetchAllowed = false
                return
            }
            Task { @MainActor in
                WidgetPreferences.priceFetchAllowed = widgetMayFetchPrice(hasWallet: hasWallet(), route: TorNetwork.currentRoute())
            }
        }
    }

    /// Save price data to widget data store
    func savePriceWidgetData() {
        // Serialized read-modify-write: only the price fields change here, the
        // wallet fields written by WalletManager are left untouched.
        WidgetDataManager.shared.update { widgetData in
        // Update with current price data
        widgetData.currentPrice = xmrPrice
        widgetData.priceChange24h = priceChange24h
        widgetData.priceCurrency = selectedCurrency
        widgetData.priceLastUpdated = lastUpdated

        let dayData = chartData(for: "1D")
        if !dayData.isEmpty {
            // 24h high/low from every real sample
            let prices = dayData.map { $0.price * usdToSelectedRate }
            widgetData.priceHigh24h = prices.max()
            widgetData.priceLow24h = prices.min()
        }

        }

        // Every widget range, at their sample times. Only with a price: until
        // the selected currency's quote arrives the rate is still USD's.
        if xmrPrice != nil {
            WidgetDataManager.shared.savePriceCharts(Self.widgetCharts(
                cache: chartDataCache, liveTip: liveTip, rate: usdToSelectedRate, currency: selectedCurrency))
        }

        // Reload widget timelines
        WidgetCenter.shared.reloadTimelines(ofKind: "PriceWidget")
    }
}

/// Reasons a price response was rejected. Surfaced instead of being applied —
/// the previous value (and the "last updated" stamp the UI shows) stays put, so
/// a bad response can't quietly change what a send is worth.
enum PriceError: LocalizedError {
    case implausiblePrice(Double)
    case implausibleDeviation(previous: Double, new: Double)
    case staleResponse(age: TimeInterval)
    /// The feed has no quote for the selected currency. Not transient: the
    /// upstream rate API lacks it, so a retry returns the same response.
    case missingQuote(currency: String)

    var errorDescription: String? {
        switch self {
        case .implausiblePrice:
            return String(localized: "Received an implausible XMR price. Keeping the last known value.")
        case .implausibleDeviation:
            return String(localized: "XMR price moved implausibly far in one update. Keeping the last known value.")
        case .staleResponse:
            return String(localized: "Received an out-of-date price response. Keeping the last known value.")
        case .missingQuote(let currency):
            return String(localized: "The price feed has no \(currency.uppercased()) quote.", comment: "Currency code, e.g. EUR")
        }
    }
}

// MARK: - Chart API Response

struct CMCChartResponse: Codable {
    let data: CMCChartData
}

struct CMCChartData: Codable {
    let points: [CMCPoint]
}

struct CMCPoint: Codable {
    let s: String  // timestamp as string
    let v: [Double]  // [price, volume, marketCap]
}
