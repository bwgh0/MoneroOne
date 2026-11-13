import XCTest
import SwiftUI
import Accessibility
@testable import MoneroOne

/// What VoiceOver gets from the wallet rows and the charts, read from the
/// accessibility tree SwiftUI builds for it. Moving one modifier changes
/// this tree without changing the screen, and XCUITest cannot see rotor
/// actions, so the tree is checked here.
@MainActor
final class VoiceOverTests: XCTestCase {
    private var window: UIWindow?

    override func setUpWithError() throws {
        try super.setUpWithError()
        // SwiftUI builds the tree only while accessibility is on. This is
        // the switch AccessibilitySnapshot uses in its tests.
        guard let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
              let symbol = dlsym(library, "_AXSApplicationAccessibilitySetEnabled") else {
            throw XCTSkip("No switch to turn accessibility on")
        }
        typealias SetEnabled = @convention(c) (Bool) -> Void
        unsafeBitCast(symbol, to: SetEnabled.self)(true)
    }

    override func tearDown() {
        window = nil
        super.tearDown()
    }

    // MARK: - Wallet rows

    /// One stop per wallet: name and balance, no separate pencil, no
    /// address read aloud, and Rename / Delete / Move up / Move down on
    /// the rotor in that order.
    func testWalletRowIsOneElementWithItsActionsOnTheRotor() {
        let savings = wallet("Savings", emoji: "🏦", source: .viewOnly, address: "44AFFq5kSiGBoZ4NMDwY")
        var calls: [String] = []
        let rows = VStack {
            row(wallet("Wallet 1", source: .seed(.polyseed), address: "49pYEPhMVg43jhDUMquM"), active: false)
            WalletRow(
                wallet: savings, isActive: false, balance: 1.25, address: savings.cachedPrimaryAddress,
                onTap: {}, onRename: { calls.append("rename") }, onDelete: { calls.append("delete") },
                onMoveUp: { calls.append("up") }, onMoveDown: { calls.append("down") }, isLifted: false
            )
            row(wallet("Wallet 2", source: .seed(.polyseed), address: "4B2CxkXw4Wy7cpwrQTdJ"), active: false)
        }

        let elements = accessibilityElements(in: host(rows, height: 420))

        XCTAssertEqual(elements.map { $0.accessibilityLabel ?? "" }, [
            "Wallet 1, last known balance \(MoneroOne.XMRFormatter.format(0)) XMR",
            "Savings, last known balance \(MoneroOne.XMRFormatter.format(1.25)) XMR, view-only",
            "Wallet 2, last known balance \(MoneroOne.XMRFormatter.format(0)) XMR",
        ], "one element per wallet")
        let middle = elements[1]
        XCTAssertEqual(middle.accessibilityCustomActions?.map(\.name), ["Edit", "Delete", "Move up", "Move down"])
        XCTAssertEqual(moreContent(of: middle), ["Address: 44AFFq5kSiGBoZ4NMDwY", "Icon: 🏦"])

        for action in middle.accessibilityCustomActions ?? [] {
            _ = action.actionHandler?(action)
        }
        XCTAssertEqual(calls, ["rename", "delete", "up", "down"])
    }

    /// The active wallet is Selected and has no Delete: it is deleted from
    /// Edit Wallet, as on screen.
    func testActiveWalletRowIsSelectedWithoutDelete() {
        let first = wallet("Wallet 1", source: .seed(.polyseed), address: "49pYEPhMVg43jhDUMquM")
        let elements = accessibilityElements(in: host(row(first, active: true, first: true), height: 140))

        XCTAssertEqual(elements.count, 1)
        XCTAssertTrue(elements[0].accessibilityTraits.contains(.selected))
        XCTAssertEqual(elements[0].accessibilityCustomActions?.map(\.name), ["Edit", "Move down"])
    }

    /// A hardware wallet reads as one, active or not, as the shield badge on
    /// its icon shows. The device link belongs to the balance card pill.
    func testHardwareWalletRowSaysItIsAHardwareWallet() {
        let trezor = WalletSource.hardware(.trezor(TrezorBinding(model: "Safe 7", deviceId: "T1")))
        let rows = VStack {
            row(wallet("Cold", source: trezor, address: "48edfHu7V9Z84YzzMa6f"), active: false)
            row(wallet("Travel", source: trezor, address: "4AdUndXHHZ6cfufTMvpp"), active: true)
        }

        let elements = accessibilityElements(in: host(rows, height: 280))

        XCTAssertEqual(elements.map { $0.accessibilityLabel ?? "" }, [
            "Cold, last known balance \(MoneroOne.XMRFormatter.format(0)) XMR, hardware wallet",
            "Travel, \(MoneroOne.XMRFormatter.format(0)) XMR, hardware wallet",
        ])
    }

    /// IK5: the address of a wallet that is not open comes from the wallet
    /// list file. VoiceOver gets no more of it than the row shows.
    func testVoiceOverGetsTheFullAddressOnlyOfTheOpenWallet() {
        let address = "4" + String(repeating: "A", count: 94)
        XCTAssertEqual(WalletRow.spokenAddress(address, isActive: true), address)
        XCTAssertEqual(WalletRow.spokenAddress(address, isActive: false), ReceiveAddressLogic.shortAddress(address))
        XCTAssertNotEqual(WalletRow.spokenAddress(address, isActive: false), address)
        XCTAssertNil(WalletRow.spokenAddress("", isActive: false))
        XCTAssertNil(WalletRow.spokenAddress(nil, isActive: true))
    }

    func testUnknownWalletBalanceIsNotAnnouncedAsZero() {
        let unknown = wallet("New wallet", source: .seed(.polyseed), address: "")
        let view = WalletRow(
            wallet: unknown, isActive: false, balance: nil, address: nil,
            onTap: {}, onRename: {}, onDelete: {}, onMoveUp: nil,
            onMoveDown: nil, isLifted: false
        )
        let elements = accessibilityElements(in: host(view, height: 140))
        XCTAssertEqual(elements.count, 1)
        XCTAssertEqual(elements.first?.accessibilityLabel, "New wallet, balance unavailable")
    }

    // MARK: - Charts

    /// The chart is one adjustable element: its value sums the line up, a
    /// swipe up or down steps through the markers and stops at the ends,
    /// each step pins the sample like a tap, and the rotor has an Audio
    /// Graph of every sample.
    func testChartStepsThroughItsMarkers() {
        let points = samples(price: { 1000 + Double($0) * 5 })
        let markers = [5, 20, 40].map { i in
            ChartMarker(
                timestamp: points[i].timestamp, value: points[i].price, style: i == 20 ? .sent : .received,
                accessibilityLabel: i == 20 ? "Sent 0.5000 XMR" : "Received 1.0000 XMR",
                accessibilityValue: "sample \(i)"
            )
        }
        let speech = ChartSpeech(
            title: "Portfolio", span: "past week", currencyCode: "usd",
            note: "3 transactions", markerHint: "Moves between transactions"
        )
        var selected: [Date?] = []
        let chart = SampledLineChart(
            points: points, domain: 950...1300, timestamp: \.timestamp, value: \.price,
            axes: .init(time: .week, currencyCode: "USD"), markers: markers, speech: speech,
            onSelect: { selected.append($0?.timestamp) }
        )
        let root = host(chart.frame(height: 240), height: 260)

        let elements = accessibilityElements(in: root)
        XCTAssertEqual(elements.count, 1, "one stop, not one per day")
        guard let element = elements.first else { return }
        XCTAssertEqual(element.accessibilityLabel, "Portfolio chart, past week")
        XCTAssertEqual(element.accessibilityValue, speech.summary(first: 1000, last: 1245))
        XCTAssertTrue(element.accessibilityTraits.contains(.adjustable))
        XCTAssertEqual(element.accessibilityHint, "Moves between transactions")

        let graph = (element as? AXChart)?.accessibilityChartDescriptor
        XCTAssertEqual(graph?.series.first?.dataPoints.count, points.count, "every sample")
        XCTAssertEqual(graph?.series.first?.dataPoints.compactMap(\.label).count, 3, "the markers' words")

        var heard: [String] = []
        for up in [true, true, true, true, false, false, false] {
            if up { element.accessibilityIncrement() } else { element.accessibilityDecrement() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            heard.append(accessibilityElements(in: root).first?.accessibilityValue ?? "")
        }
        XCTAssertEqual(heard, [
            "Received 1.0000 XMR, sample 5, 1 of 3",
            "Sent 0.5000 XMR, sample 20, 2 of 3",
            "Received 1.0000 XMR, sample 40, 3 of 3",
            "Received 1.0000 XMR, sample 40, 3 of 3",
            "Sent 0.5000 XMR, sample 20, 2 of 3",
            "Received 1.0000 XMR, sample 5, 1 of 3",
            "Received 1.0000 XMR, sample 5, 1 of 3",
        ])
        XCTAssertEqual(selected.last, points[5].timestamp, "the header shows the pinned sample")
    }

    /// Without markers there is nothing to step to.
    func testChartWithoutMarkersIsNotAdjustable() {
        let points = samples(price: { 500 + Double($0) })
        let chart = SampledLineChart(
            points: points, domain: 450...600, timestamp: \.timestamp, value: \.price,
            axes: nil, speech: ChartSpeech(title: "Monero price", span: "past week", currencyCode: "eur"),
            onSelect: { _ in }
        )

        let elements = accessibilityElements(in: host(chart.frame(height: 200), height: 220))

        XCTAssertEqual(elements.count, 1)
        XCTAssertEqual(elements.first?.accessibilityLabel, "Monero price chart, past week")
        XCTAssertFalse(elements.first?.accessibilityTraits.contains(.adjustable) ?? true)
    }

    /// Wallet history remains adjustable even when no transfer fell in the
    /// range. Clearing the parent's selection must clear the overlay too.
    func testPersistentHistoryAdjustsSamplesAndHonorsExternalNow() throws {
        let points = samples(price: { 500 + Double($0) })
        let selection = PersistentHistorySelection()
        let speech = ChartSpeech(title: "Balance history", span: "past week", currencyCode: "usd")
        let root = host(PersistentHistoryHarness(points: points, speech: speech, selection: selection), height: 220)
        let chart = try XCTUnwrap(accessibilityElements(in: root).first)
        XCTAssertTrue(chart.accessibilityTraits.contains(.adjustable))

        chart.accessibilityDecrement()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(selection.point?.timestamp, points[points.count - 2].timestamp)
        XCTAssertTrue(accessibilityElements(in: root).first?.accessibilityValue?.contains(speech.format(548)) == true)

        selection.point = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(accessibilityElements(in: root).first?.accessibilityValue, speech.summary(first: 500, last: 549))

        selection.point = points[10]
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let historical = try XCTUnwrap(accessibilityElements(in: root).first)
        XCTAssertTrue(historical.accessibilityValue?.contains(speech.format(510)) == true)
        historical.accessibilityIncrement()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(selection.point?.timestamp, points[11].timestamp)

        selection.point = points[points.count - 2]
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        accessibilityElements(in: root).first?.accessibilityIncrement()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertNil(selection.point, "moving to the current tip returns to Now")
    }

    /// Market research has no wallet-history controls or ledger fetches.
    func testPriceDestinationHasOneChartAndDoesNotLoadWalletHistory() {
        let wallet = ChartWallet()
        let price = ChartPrices(points: samples(price: { 500 + Double($0) }))
        let view = host(ChartModesHarness(wallet: wallet, price: price), height: 874)
        let elements = accessibilityElements(in: view)
        let labels = elements.compactMap(\.accessibilityLabel)
        XCTAssertTrue(labels.contains("Monero price chart, past week"))
        XCTAssertFalse(labels.contains("Portfolio chart, past week"))
        XCTAssertFalse(labels.contains("Chart mode"))
        XCTAssertEqual(elements.filter { $0.accessibilityLabel == "1 week" }.count, 1)
        XCTAssertEqual(wallet.historyLoads, 0)
        XCTAssertEqual(price.rangeLoads, 1)
    }

    // MARK: - Balance card

    /// A tap on the card opens History, and VoiceOver gets one action for
    /// it: Show history on the amount's rotor. The History button keeps
    /// its own label, and the rest of the card gets no action and no
    /// button trait.
    func testBalanceOffersShowHistoryOnTheRotor() throws {
        var opened: [Bool] = []
        let card = BalanceCard(
            balance: 1.25, unlockedBalance: 1.25, syncState: .synced, connectionStage: .synced,
            priceService: PriceService(),
            isHistoryExpanded: Binding(get: { false }, set: { opened.append($0) })
        )
        .environmentObject(WalletManager())

        let elements = accessibilityElements(in: host(card, height: 400))
        let balance = try XCTUnwrap(elements.first { $0.accessibilityLabel?.hasPrefix("Balance:") == true })
        XCTAssertEqual(balance.accessibilityCustomActions?.map(\.name), ["Show history"])
        XCTAssertTrue(elements.contains { $0.accessibilityLabel == "Balance history" }, "the History button keeps its label")
        let actions = elements.flatMap { $0.accessibilityCustomActions ?? [] }.map(\.name)
        XCTAssertEqual(actions, ["Show history"], "one history action on the card")
        let status = try XCTUnwrap(elements.first { $0.accessibilityLabel == "Sync status: synced" })
        XCTAssertFalse(status.accessibilityTraits.contains(.button), "the card's tap makes no button of its text")

        for action in balance.accessibilityCustomActions ?? [] {
            _ = action.actionHandler?(action)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(opened, [true], "Show history opens History")
    }

    /// Regular width: the chart has a card of its own, so the balance card
    /// has no History button and no Show history action.
    func testBalanceWithoutInlineHistoryHasNoHistoryControls() throws {
        let card = BalanceCard(
            balance: 1.25, unlockedBalance: 1.25, syncState: .synced, connectionStage: .synced,
            priceService: PriceService(),
            hasInlineHistory: false
        )
        .environmentObject(WalletManager())

        let elements = accessibilityElements(in: host(card, height: 400))
        XCTAssertNotNil(elements.first { $0.accessibilityLabel?.hasPrefix("Balance:") == true })
        XCTAssertFalse(elements.contains { $0.accessibilityLabel == "Balance history" }, "no History button")
        let actions = elements.flatMap { $0.accessibilityCustomActions ?? [] }.map(\.name)
        XCTAssertEqual(actions, [], "no history action")
    }

    // MARK: - QR focus mode

    /// The Receive QR is a button: VoiceOver's double tap grows it into
    /// focus mode (a clear full screen presentation over the screen, so the
    /// screen behind leaves VoiceOver), and the escape gesture (two-finger
    /// Z) shrinks it back.
    func testQRFocusModeOpensOnDoubleTapAndClosesOnEscape() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let address = "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A"
        let screen = QRFocusContainer { focus in
            VStack(spacing: 24) {
                Text(verbatim: "Behind")
                FocusableQRPlate(
                    item: QRFocusItem(content: "monero:\(address)", title: "Main Address"),
                    side: 280,
                    focus: focus,
                    label: "QR code for receiving Monero"
                )
            }
        }
        let controller = UIHostingController(rootView: screen)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        self.window = window
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))

        let small = try XCTUnwrap(accessibilityElements(in: controller.view).first { $0.accessibilityLabel == "QR code for receiving Monero" })
        XCTAssertTrue(small.accessibilityTraits.contains(.button), "VoiceOver says it can be activated")
        XCTAssertTrue(small.accessibilityActivate())
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        let presented = try XCTUnwrap(controller.presentedViewController, "double tap opens focus mode")

        let focused = accessibilityElements(in: presented.view)
        // No address text; VoiceOver names the code instead.
        XCTAssertFalse(focused.contains { $0.accessibilityLabel?.contains(address.prefix(8)) == true }, "no address in focus mode")
        XCTAssertFalse(focused.contains { $0.accessibilityLabel == "Behind" }, "the screen behind is not in focus mode")
        let code = try XCTUnwrap(focused.first { $0.accessibilityLabel == "QR code for Monero address" }, "the large code")
        XCTAssertEqual(code.accessibilityValue, "Main Address")
        XCTAssertTrue(performEscape(from: code), "escape from the code closes focus mode")
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))

        XCTAssertNil(controller.presentedViewController, "escape closes focus mode")
        let after = accessibilityElements(in: controller.view)
        XCTAssertTrue(after.contains { $0.accessibilityLabel == "QR code for receiving Monero" }, "the small code is back")
        XCTAssertTrue(after.contains { $0.accessibilityLabel == "Behind" }, "the screen is back")
    }

    // MARK: - Send: Link as the recipient

    private func addressStep(isLinkMode: Bool) -> [NSObject] {
        let step = SendAddressStep(
            recipientInput: .constant(""),
            showScanner: .constant(false),
            isLinkMode: .constant(isLinkMode),
            isConnected: true,
            isValidAddress: false,
            lookup: OpenAliasLookupModel(),
            onContinue: { _ in }
        )
        return accessibilityElements(in: host(NavigationStack { step }, height: 600))
    }

    /// The Link button reads as on screen and says what it does.
    func testSendLinkButtonReadsLink() {
        let link = addressStep(isLinkMode: false).first { $0.accessibilityLabel == "Link" }
        XCTAssertNotNil(link)
        XCTAssertEqual(link?.accessibilityHint, "Sends the money as a link anyone can claim")
    }

    /// With Link chosen, the recipient reads as a payment link and ✕ says what it removes.
    func testSendLinkTokenReadsAsTheRecipient() {
        let elements = addressStep(isLinkMode: true)
        XCTAssertTrue(elements.contains { $0.accessibilityLabel == "Recipient, payment link. Anyone with the link can claim it" })
        XCTAssertTrue(elements.contains { $0.accessibilityLabel == "Remove payment link" })
        // Only the "Recipient" caption is left: the address field is gone.
        let field = "Recipient name, address or OpenAlias"
        XCTAssertEqual(elements.filter { $0.accessibilityLabel == "Recipient" }.count, 1)
        XCTAssertFalse(elements.contains { $0.accessibilityLabel == field })
        XCTAssertTrue(addressStep(isLinkMode: false).contains { $0.accessibilityLabel == field })
    }

    // MARK: - Helpers

    private func wallet(_ name: String, emoji: String = "💰", source: WalletSource, address: String) -> WalletInfo {
        WalletInfo(
            id: UUID(), name: name, emoji: emoji, source: source, createdAt: Date(), restoreHeight: 0,
            syncResetCount: 0, userCreatedSubaddressIndices: [], cachedPrimaryAddress: address, cachedBalance: 0
        )
    }

    private func row(_ wallet: WalletInfo, active: Bool, first: Bool = false) -> WalletRow {
        WalletRow(
            wallet: wallet, isActive: active, balance: 0, address: wallet.cachedPrimaryAddress,
            onTap: {}, onRename: {}, onDelete: active ? nil : {},
            onMoveUp: first ? nil : {}, onMoveDown: {}, isLifted: false
        )
    }

    /// 50 samples, 3.5 hours apart, across the past week.
    private func samples(price: (Int) -> Double) -> [PriceDataPoint] {
        let start = Date().addingTimeInterval(-7 * 24 * 3600)
        return (0..<50).map { PriceDataPoint(timestamp: start.addingTimeInterval(Double($0) * 3.5 * 3600), price: price($0)) }
    }

    private func host<V: View>(_ view: V, height: CGFloat) -> UIView {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: height))
        let controller = UIHostingController(rootView: view)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        self.window = window
        return controller.view
    }

    /// The elements VoiceOver visits, in order.
    private func accessibilityElements(in root: NSObject) -> [NSObject] {
        var found: [NSObject] = []
        func walk(_ node: NSObject) {
            if node.isAccessibilityElement {
                found.append(node)
            } else if let children = node.accessibilityElements as? [NSObject], !children.isEmpty {
                children.forEach(walk)
            } else if case let count = node.accessibilityElementCount(), count != NSNotFound, count > 0 {
                (0..<count).compactMap { node.accessibilityElement(at: $0) as? NSObject }.forEach(walk)
            } else if let view = node as? UIView {
                view.subviews.forEach(walk)
            }
        }
        walk(root)
        return found
    }

    /// What VoiceOver's escape gesture does: offer it to the focused
    /// element, then to each container above it, until one takes it.
    private func performEscape(from element: NSObject) -> Bool {
        var node: NSObject? = element
        let container = Selector(("accessibilityContainer"))
        while let current = node {
            if current.accessibilityPerformEscape() { return true }
            let parent = current.responds(to: container)
                ? current.perform(container)?.takeUnretainedValue() as? NSObject
                : nil
            node = parent ?? (current as? UIView)?.superview
        }
        return false
    }

    /// The More Content rotor. SwiftUI's elements answer it without
    /// declaring the protocol, so ask for the property by name.
    private func moreContent(of element: NSObject) -> [String] {
        guard element.responds(to: Selector(("accessibilityCustomContent"))),
              let content = element.value(forKey: "accessibilityCustomContent") as? [AXCustomContent] else { return [] }
        return content.map { "\($0.label): \($0.value)" }
    }
}

@MainActor
private final class ChartWallet: WalletManager {
    private(set) var historyLoads = 0

    override func balanceLedger() async -> BalanceLedger {
        historyLoads += 1
        return BalanceLedger(balance: displayBalance, changes: [])
    }
}

@MainActor
private final class ChartPrices: PriceService {
    let points: [PriceDataPoint]
    private(set) var rangeLoads = 0

    init(points: [PriceDataPoint]) {
        self.points = points
        super.init()
        xmrPrice = points.last?.price
    }

    override func chartData(for range: String) -> [PriceDataPoint] { points }

    override func selectChartRange(_ range: String) {
        rangeLoads += 1
        currentChartRange = range
    }
}

private struct ChartModesHarness: View {
    let wallet: WalletManager
    let price: PriceService
    @State private var path: [ChartView.Destination] = []

    var body: some View {
        ChartView(path: $path)
            .environmentObject(wallet)
            .environmentObject(price)
            .environmentObject(PriceAlertService())
    }
}

@MainActor
private final class PersistentHistorySelection: ObservableObject {
    @Published var point: PriceDataPoint?
}

private struct PersistentHistoryHarness: View {
    let points: [PriceDataPoint]
    let speech: ChartSpeech
    @ObservedObject var selection: PersistentHistorySelection
    @State private var cursor = ChartCursor()

    var body: some View {
        SampledLineChart(
            points: points, domain: 450...600, timestamp: \.timestamp, value: \.price,
            axes: nil, speech: speech, cursor: cursor,
            onSelect: { selection.point = $0 }
        )
        .equatable()
        .frame(height: 200)
        .onChange(of: selection.point?.timestamp, initial: true) { _, timestamp in
            cursor.timestamp = timestamp
        }
    }
}
