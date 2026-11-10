import AppIntents
import WidgetKit

/// A range tap on a Price widget. Changes the chart in place: the widget
/// reads the samples the app saved and fetches no chart.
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
