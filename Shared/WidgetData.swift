import Foundation
import os.log

private let widgetLog = OSLog(subsystem: "one.monero.MoneroOne", category: "Widget")

/// App Group identifier for sharing data between app and widgets
public let appGroupIdentifier = "group.one.monero.MoneroOne"

/// Shared data model for home screen widgets
public struct WidgetData: Codable {
    public var balance: Decimal
    public var balanceFormatted: String
    public var fiatBalance: String?
    public var syncStatus: SyncStatus
    public var lastUpdated: Date
    public var recentTransactions: [WidgetTransaction]
    public var isTestnet: Bool
    public var isEnabled: Bool

    // Price widget data (optional - only populated when price widget enabled)
    public var currentPrice: Double?
    public var priceChange24h: Double?
    public var priceCurrency: String?  // "usd", "eur", etc.
    public var priceHigh24h: Double?
    public var priceLow24h: Double?
    public var priceLastUpdated: Date?

    public enum SyncStatus: String, Codable {
        case synced
        case syncing
        case connecting
        case offline

        public var displayText: String {
            switch self {
            case .synced: return String(localized: "Synced", comment: "Wallet sync status")
            case .syncing: return String(localized: "Syncing...", comment: "Wallet sync status")
            case .connecting: return String(localized: "Connecting...", comment: "Connection stage")
            case .offline: return String(localized: "Offline", comment: "Wallet sync status")
            }
        }

        public var iconName: String {
            switch self {
            case .synced: return "checkmark.circle.fill"
            case .syncing: return "arrow.triangle.2.circlepath"
            case .connecting: return "antenna.radiowaves.left.and.right"
            case .offline: return "wifi.slash"
            }
        }
    }

    public init(
        balance: Decimal = 0,
        balanceFormatted: String = "0.0000",
        fiatBalance: String? = nil,
        syncStatus: SyncStatus = .offline,
        lastUpdated: Date = Date(),
        recentTransactions: [WidgetTransaction] = [],
        isTestnet: Bool = false,
        isEnabled: Bool = false,
        currentPrice: Double? = nil,
        priceChange24h: Double? = nil,
        priceCurrency: String? = nil,
        priceHigh24h: Double? = nil,
        priceLow24h: Double? = nil,
        priceLastUpdated: Date? = nil
    ) {
        self.balance = balance
        self.balanceFormatted = balanceFormatted
        self.fiatBalance = fiatBalance
        self.syncStatus = syncStatus
        self.lastUpdated = lastUpdated
        self.recentTransactions = recentTransactions
        self.isTestnet = isTestnet
        self.isEnabled = isEnabled
        self.currentPrice = currentPrice
        self.priceChange24h = priceChange24h
        self.priceCurrency = priceCurrency
        self.priceHigh24h = priceHigh24h
        self.priceLow24h = priceLow24h
        self.priceLastUpdated = priceLastUpdated
    }

    // Custom decoder to handle old data without new fields
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        balance = try container.decode(Decimal.self, forKey: .balance)
        balanceFormatted = try container.decode(String.self, forKey: .balanceFormatted)
        fiatBalance = try container.decodeIfPresent(String.self, forKey: .fiatBalance)
        syncStatus = try container.decode(SyncStatus.self, forKey: .syncStatus)
        lastUpdated = try container.decode(Date.self, forKey: .lastUpdated)
        recentTransactions = try container.decode([WidgetTransaction].self, forKey: .recentTransactions)
        isTestnet = try container.decodeIfPresent(Bool.self, forKey: .isTestnet) ?? false
        // Default to true for existing data (if it was saved, widget was enabled)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true

        // Price widget fields (optional, backward compatible)
        currentPrice = try container.decodeIfPresent(Double.self, forKey: .currentPrice)
        priceChange24h = try container.decodeIfPresent(Double.self, forKey: .priceChange24h)
        priceCurrency = try container.decodeIfPresent(String.self, forKey: .priceCurrency)
        priceHigh24h = try container.decodeIfPresent(Double.self, forKey: .priceHigh24h)
        priceLow24h = try container.decodeIfPresent(Double.self, forKey: .priceLow24h)
        priceLastUpdated = try container.decodeIfPresent(Date.self, forKey: .priceLastUpdated)
    }

    private enum CodingKeys: String, CodingKey {
        case balance, balanceFormatted, fiatBalance, syncStatus, lastUpdated, recentTransactions, isTestnet, isEnabled
        case currentPrice, priceChange24h, priceCurrency, priceHigh24h, priceLow24h, priceLastUpdated
    }
}

/// Transaction data for widgets
public struct WidgetTransaction: Codable, Identifiable {
    public var id: String
    public var isIncoming: Bool
    public var amount: Decimal
    public var amountFormatted: String
    public var timestamp: Date
    public var isConfirmed: Bool

    public init(id: String, isIncoming: Bool, amount: Decimal, amountFormatted: String, timestamp: Date, isConfirmed: Bool) {
        self.id = id
        self.isIncoming = isIncoming
        self.amount = amount
        self.amountFormatted = amountFormatted
        self.timestamp = timestamp
        self.isConfirmed = isConfirmed
    }
}

/// The price chart samples of one range, as the app's chart draws them:
/// every real sample, then the live price, in the selected currency.
/// `times[i]` is when `prices[i]` was sampled.
public struct WidgetPriceSeries: Codable, Equatable {
    public var times: [Date]
    public var prices: [Double]

    public init(times: [Date], prices: [Double]) {
        self.times = times
        self.prices = prices
    }

    /// The series with a newer live price as its last point, as the app's
    /// chart adds its live tip. The saved samples are never altered. Returns
    /// the series as it is when the price is not newer than its last point.
    public func withTip(at time: Date?, price: Double?) -> WidgetPriceSeries {
        guard let time, let price, price.isFinite, price > 0,
              times.count == prices.count, let last = times.last, time > last else { return self }
        return WidgetPriceSeries(times: times + [time], prices: prices + [price])
    }
}

/// The price chart of each range the price widgets offer, saved by the app
/// whenever it loads a range or the price. The widgets never fetch a chart,
/// so a range tap needs no network (and none with Tor on).
public struct WidgetPriceCharts: Codable, Equatable {
    /// Range keys, as the app's chart cache uses them.
    public static let ranges = ["1D", "7D", "1M", "1Y"]

    public var currency: String
    public var series: [String: WidgetPriceSeries]

    public init(currency: String, series: [String: WidgetPriceSeries]) {
        self.currency = currency
        self.series = series
    }

    /// These charts, plus each range of `saved` that these lack, when both
    /// are in the same currency. A save never replaces a saved range with
    /// nothing: a price check in the background loads only some ranges.
    /// Saved charts in another currency are dropped.
    public func keepingRanges(of saved: WidgetPriceCharts?) -> WidgetPriceCharts {
        guard let saved, saved.currency == currency else { return self }
        var merged = series
        for (range, old) in saved.series where merged[range] == nil && Self.ranges.contains(range) {
            merged[range] = old
        }
        return WidgetPriceCharts(currency: currency, series: merged)
    }
}

/// State in the App Group that the widgets read: the price chart range and
/// whether the Balance widget hides its amounts (both set by the widgets),
/// and whether the Price widget may fetch the price (set by the app).
enum WidgetPreferences {
    private static let defaults = UserDefaults(suiteName: appGroupIdentifier)
    private static let priceRangeKey = "widget.priceRange"
    private static let hidesAmountsKey = "widget.hidesAmounts"
    private static let priceFetchAllowedKey = "widget.priceFetchAllowed"

    /// The range every Price widget charts. "1D" until a range is tapped.
    static var priceRange: String {
        get {
            let saved = defaults?.string(forKey: priceRangeKey) ?? ""
            return WidgetPriceCharts.ranges.contains(saved) ? saved : "1D"
        }
        set { defaults?.set(newValue, forKey: priceRangeKey) }
    }

    static var hidesAmounts: Bool {
        get { defaults?.bool(forKey: hidesAmountsKey) ?? false }
        set { defaults?.set(newValue, forKey: hidesAmountsKey) }
    }

    /// True only while a wallet exists and the app's network route is
    /// direct (Use Tor off). The app keeps it current; false until the app
    /// first sets it. The Price widget fetches the price only when true.
    static var priceFetchAllowed: Bool {
        get { defaults?.bool(forKey: priceFetchAllowedKey) ?? false }
        set {
            // Writes only a change: each write posts a defaults change,
            // which runs the app's route observers again.
            guard defaults?.object(forKey: priceFetchAllowedKey) as? Bool != newValue else { return }
            defaults?.set(newValue, forKey: priceFetchAllowedKey)
        }
    }
}

/// Helper to save/load widget data from App Group using file-based storage
/// (More reliable than UserDefaults for App Group sharing on simulator)
public class WidgetDataManager {
    public static let shared = WidgetDataManager()

    private let containerURL: URL?
    private let fileName = "widgetData.json"

    private init() {
        containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
        if let url = containerURL {
            os_log("✅ App Group container at: %{public}@", log: widgetLog, type: .info, url.path)
        } else {
            os_log("❌ Failed to get App Group container for: %{public}@", log: widgetLog, type: .error, appGroupIdentifier)
        }
    }

    private var fileURL: URL? {
        containerURL?.appendingPathComponent(fileName)
    }

    private let queue = DispatchQueue(label: "one.monero.MoneroOne.widgetData")

    /// Serialized load-modify-save. The wallet writer (utility queue) and the
    /// price writer (main) used to race each other's unsynchronized
    /// load-modify-save and could publish stale or zeroed fields.
    public func update(_ mutate: (inout WidgetData) -> Void) {
        queue.sync {
            var data = load() ?? WidgetDataManager.placeholder
            mutate(&data)
            save(data)
        }
    }

    public func save(_ data: WidgetData) {
        guard let url = fileURL else {
            os_log("❌ Save failed: No App Group container available", log: widgetLog, type: .error)
            return
        }

        do {
            let encoded = try JSONEncoder().encode(data)
            try encoded.write(to: url, options: .atomic)
            // Balance and recent-transaction amounts shouldn't ride along in a
            // device backup. Re-applied after every write because an atomic
            // write replaces the file, and the flag lives on the file.
            var mutableURL = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutableURL.setResourceValues(values)
            #if DEBUG
            os_log("✅ Saved data to %{public}@ (enabled=%d, balance=%{public}@)", log: widgetLog, type: .info, url.lastPathComponent, data.isEnabled ? 1 : 0, data.balanceFormatted)
            #endif
        } catch {
            os_log("❌ Save failed: %{public}@", log: widgetLog, type: .error, error.localizedDescription)
        }
    }

    public func load() -> WidgetData? {
        guard let url = fileURL else {
            os_log("❌ Load failed: No App Group container available", log: widgetLog, type: .error)
            return nil
        }

        os_log("📖 Reading from %{public}@", log: widgetLog, type: .debug, url.path)

        guard FileManager.default.fileExists(atPath: url.path) else {
            os_log("❌ Load failed: File does not exist", log: widgetLog, type: .error)
            return nil
        }

        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(WidgetData.self, from: data)
            os_log("✅ Loaded data (enabled=%d)", log: widgetLog, type: .info, decoded.isEnabled ? 1 : 0)
            return decoded
        } catch {
            os_log("❌ Load failed: %{public}@", log: widgetLog, type: .error, error.localizedDescription)
            return nil
        }
    }

    private var priceChartsURL: URL? {
        containerURL?.appendingPathComponent("widgetPriceCharts.json")
    }

    /// Saves the price charts in their own file, so the wallet's frequent
    /// load-modify-save of `widgetData.json` does not carry them. A saved
    /// range that `charts` lacks stays (see `keepingRanges(of:)`).
    public func savePriceCharts(_ charts: WidgetPriceCharts) {
        guard let url = priceChartsURL else { return }
        queue.sync {
            do {
                let merged = charts.keepingRanges(of: loadPriceCharts())
                try JSONEncoder().encode(merged).write(to: url, options: .atomic)
            } catch {
                os_log("❌ Price charts save failed: %{public}@", log: widgetLog, type: .error, error.localizedDescription)
            }
        }
    }

    public func loadPriceCharts() -> WidgetPriceCharts? {
        guard let url = priceChartsURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetPriceCharts.self, from: data)
    }

    public func clear() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
        if let charts = priceChartsURL {
            try? FileManager.default.removeItem(at: charts)
        }
    }

    public static var placeholder: WidgetData {
        WidgetData(
            balance: 0,
            balanceFormatted: "0.0000",
            fiatBalance: nil,
            syncStatus: .offline,
            lastUpdated: Date(),
            recentTransactions: [],
            isTestnet: false,
            isEnabled: false
        )
    }

    /// Placeholder for price widget - no fake prices, will show "unavailable" state
    public static var pricePlaceholder: WidgetData {
        WidgetData(
            balance: 0,
            balanceFormatted: "0.0000",
            fiatBalance: nil,
            syncStatus: .offline,
            lastUpdated: Date(),
            recentTransactions: [],
            isTestnet: false,
            isEnabled: true,
            currentPrice: nil,
            priceChange24h: nil,
            priceCurrency: "usd",
            priceHigh24h: nil,
            priceLow24h: nil,
            priceLastUpdated: nil
        )
    }
}
