import AppIntents
import WidgetKit

/// State that only the widgets keep: the price chart range and whether the
/// Balance widget hides its amounts. Kept in the App Group; the app never
/// reads it.
enum WidgetPreferences {
    private static let defaults = UserDefaults(suiteName: appGroupIdentifier)
    private static let priceRangeKey = "widget.priceRange"
    private static let hidesAmountsKey = "widget.hidesAmounts"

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
}

/// A range tap on a Price widget. Changes the chart in place: the widget
/// reads the samples the app saved and fetches nothing.
struct SelectPriceRangeIntent: AppIntent {
    static let title: LocalizedStringResource = "Show Price Range"
    static let isDiscoverable = false

    @Parameter(title: "Range")
    var range: String

    init() {}

    init(range: String) {
        self.range = range
    }

    func perform() async throws -> some IntentResult {
        if WidgetPriceCharts.ranges.contains(range) {
            WidgetPreferences.priceRange = range
        }
        WidgetCenter.shared.reloadTimelines(ofKind: "PriceWidget")
        return .result()
    }
}

/// The eye button on the Balance widget: hides the amounts, or shows them.
struct ToggleAmountsIntent: AppIntent {
    static let title: LocalizedStringResource = "Hide or Show Amounts"
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        WidgetPreferences.hidesAmounts.toggle()
        WidgetCenter.shared.reloadTimelines(ofKind: "BalanceWidget")
        return .result()
    }
}
