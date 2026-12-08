import SwiftUI
import BackgroundTasks
import UIKit
import os.log

private let logger = Logger(subsystem: "one.monero.MoneroOne", category: "App")

@main
struct MoneroOneApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var walletManager: WalletManager
    @StateObject private var priceService: PriceService
    @StateObject private var priceHistoryService: PriceHistoryService
    @StateObject private var priceAlertService = PriceAlertService()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("autoLockMinutes") private var autoLockMinutes = 5
    @AppStorage("appearanceMode") private var appearanceMode = 0
    /// `LockClock` time when the app went to the background: the date
    /// and time setting cannot move it.
    @State private var backgroundTime: TimeInterval?
    private let isBalanceHistoryFixture: Bool

    static let priceCheckTaskId = "one.monero.MoneroOne.priceCheck"

    private var colorScheme: ColorScheme? {
        AppearanceMode(rawValue: appearanceMode)?.colorScheme
    }

    init() {
        #if DEBUG && targetEnvironment(simulator)
        // Explicitly opted-in UI verification data. No seed is generated,
        // no wallet is opened, and the fixture never runs on a phone.
        if CommandLine.arguments.contains("--uitesting") && CommandLine.arguments.contains("--balance-history-fixture") {
            let prices = BalanceHistoryFixturePrices()
            _walletManager = StateObject(wrappedValue: BalanceHistoryFixtureWallet())
            _priceService = StateObject(wrappedValue: prices)
            _priceHistoryService = StateObject(wrappedValue: PriceHistoryService(priceService: prices, cacheDirectory: nil))
            isBalanceHistoryFixture = true
            return
        }
        #endif

        _walletManager = StateObject(wrappedValue: WalletManager())
        isBalanceHistoryFixture = false
        // The history service prices by the currency the price service
        // selects, so both state objects share one PriceService instance.
        let priceService = PriceService()
        _priceService = StateObject(wrappedValue: priceService)
        _priceHistoryService = StateObject(wrappedValue: PriceHistoryService(priceService: priceService))

        #if DEBUG
        // UI test state reset — clear all persisted data for a clean slate
        if CommandLine.arguments.contains("--uitesting") && CommandLine.arguments.contains("--reset-state") {
            if let bundleId = Bundle.main.bundleIdentifier {
                UserDefaults.standard.removePersistentDomain(forName: bundleId)
            }
            KeychainStorage().deleteAll()
            WalletStore().deleteAll()
        }
        #endif

        // The launch checks and moves below read UserDefaults and the
        // Keychain, and write what they find. Before the first unlock after
        // a restart both read as empty, so they wait until the stores can be
        // read (`ProtectedData`). On a normal launch they run here, at once.
        ProtectedData.shared.whenAvailable { late in
            UserDefaults.standard.set(true, forKey: ProtectedData.readableMarkerKey)
            // Only at once: a session that an earlier run left running can
            // be taken over only at the start of a run (Apple's header).
            if !late {
                TrustedLocationSyncManager.shared.resumeBackgroundSessionAtLaunch()
            }
            // What's New: at every launch, before onboarding can create a
            // wallet. With no wallet list on disk (UserDefaults, deleted with the
            // app, unlike the Keychain) the newest notes count as seen, so a
            // fresh install, or an update before any wallet, shows no banner.
            WhatsNewModel.shared.launchCheck(hadWalletFiles: !WalletStore().loadWallets().isEmpty)

            // Migrate keychain items (fast no-op after first run — uses UserDefaults flags)
            KeychainStorage().migrateKeychainAccessibilityIfNeeded()
            KeychainStorage().migrateRateLimitIfNeeded()
            // Confirm Sends moves from UserDefaults into the Keychain, once.
            KeychainStorage().migrateConfirmSendsIfNeeded()

            // Move node logins out of plain-text UserDefaults into the Keychain,
            // before any wallet starts. Quick no-ops once nothing is left to move.
            NodeCredentialStore.migrateFromUserDefaultsIfNeeded()
            NodeManager.migrateCustomNodeLogins()
            // The same for the Trusted Locations list (place names and
            // coordinates).
            TrustedLocationStore().migrateFromUserDefaultsIfNeeded()

            // A saved Tor proxy from before built-in Tor turns the Tor switch on.
            // Then built-in tor starts when the switch is on. Until tor is
            // ready, no connection is made.
            TorNetwork.migrateLegacySetting()
            BuiltInTor.shared.sync()
            // Until now the route was blocked, because the Tor switch could
            // not be read. Everything that follows the route reads it again.
            if late {
                NotificationCenter.default.post(name: TorNetwork.routeInputsDidChange, object: nil)
            }
        }

        // Register background task for price checking
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.priceCheckTaskId,
            using: nil
        ) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Self.handlePriceCheck(task: refreshTask)
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if isBalanceHistoryFixture {
                    MainTabView()
                        .edgeBreathingRoom()
                } else {
                    ContentView()
                }
            }
                .hidesBehindWalletTasks()
                .environmentObject(walletManager)
                .environmentObject(priceService)
                .environmentObject(priceHistoryService)
                .environmentObject(priceAlertService)
                .preferredColorScheme(colorScheme)
                .onAppear {
                    guard !isBalanceHistoryFixture else { return }
                    TrustedLocationSyncManager.shared.configure(walletManager: walletManager)
                    priceService.priceAlertService = priceAlertService
                    // The Price widget fetches the price itself only while
                    // a wallet exists and Use Tor is off.
                    let manager = walletManager
                    PriceService.mirrorWidgetPriceFetch { manager.hasWallet }
                    // Defer all price network calls until a wallet exists.
                    // Avoids IP/connection leak on first launch before seed.
                    if walletManager.hasWallet {
                        priceService.startAutoRefresh()
                        priceHistoryService.startAutoRefresh()
                        schedulePriceCheck()
                    }
                }
                .onChange(of: walletManager.hasWallet) { hasWallet in
                    guard !isBalanceHistoryFixture else { return }
                    let manager = walletManager
                    PriceService.mirrorWidgetPriceFetch { manager.hasWallet }
                    if hasWallet {
                        priceService.startAutoRefresh()
                        priceHistoryService.startAutoRefresh()
                        schedulePriceCheck()
                    }
                }
                // `monero:` links from Safari, Messages, the camera and
                // other apps. The dashboard opens Send once it is unlocked.
                .onOpenURL { url in
                    // Claim links (https://monero.one/c#...) go to Payment
                    // Links; everything else is a `monero:` link.
                    if PaymentLinksCoordinator.shared.handle(url: url, networkType: walletManager.networkType, activeAddress: walletManager.primaryAddress) { return }
                    walletManager.openPaymentLink(url)
                }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    guard let url = activity.webpageURL else { return }
                    PaymentLinksCoordinator.shared.handle(url: url, networkType: walletManager.networkType, activeAddress: walletManager.primaryAddress)
                }
                .presentsPaymentLinkClaims(walletManager: walletManager, priceService: priceService)
                .alert(
                    "Can't Open Payment Link",
                    isPresented: Binding(
                        get: { walletManager.paymentLinkError != nil && !walletManager.isSendFlowPresented },
                        set: { if !$0 { walletManager.paymentLinkError = nil } }
                    )
                ) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(walletManager.paymentLinkError ?? "")
                }
        }
        .onChange(of: scenePhase) { newPhase in
            handleScenePhaseChange(newPhase: newPhase)
        }
    }

    private func handleScenePhaseChange(newPhase: ScenePhase) {
        guard !isBalanceHistoryFixture else { return }
        // The app switcher picture shows the cover, not a seed or a balance.
        if newPhase == .active {
            BiometricPrompt.sceneBecameActive()
        }
        if AppSwitcherCover.covers(newPhase, biometricPromptUp: BiometricPrompt.isUp) {
            AppSwitcherCover.show(style: UIUserInterfaceStyle(colorScheme))
        } else if newPhase == .active {
            AppSwitcherCover.hide()
        }
        // Add-wallet sheet is a long-running user flow (typing a seed, pasting
        // an address + view key from a password manager). Locking mid-flow
        // unmounts MainTabView and destroys the sheet + any partially-entered
        // input. Auto-lock waits while the sheet is up, for at most
        // `AutoLockPolicy.addWalletLimit`.
        let suppressLock = walletManager.addWalletSheetPresented
        switch newPhase {
        case .inactive:
            // Lock immediately when going inactive (before background)
            if walletManager.isUnlocked && autoLockMinutes == 0 && !suppressLock {
                walletManager.lock()
            }
        case .background:
            // Marks the start of each background gap in the diagnostic log.
            DiagnosticLog.shared.log("App: background (wallet \(walletManager.isUnlocked ? "unlocked" : "locked"), Trusted Locations \(TrustedLocationSyncManager.shared.isEnabled ? "on" : "off"))")
            if walletManager.isUnlocked && autoLockMinutes == 0 && !suppressLock {
                // Lock immediately (backup in case inactive didn't trigger)
                walletManager.lock()
            } else if walletManager.isUnlocked && autoLockMinutes != AutoLockSetting.never {
                // Store time for delayed lock check (also Immediately with
                // the Add Wallet sheet up: it locks after the sheet's limit)
                backgroundTime = LockClock.now()
                // Trusted Locations on, Always permission and sync allowed
                // here: iOS keeps the app running, so the sync goes on at
                // once (no pause) and the Live Activity shows the real
                // state. Before, the pause held the sync until the poll
                // timer (up to 2 minutes). The timer resumes wallet2 in the
                // background anyway, so this adds no new time in which a
                // suspension could tear a fetch.
                if !TrustedLocationSyncManager.shared.appDidEnterBackground() {
                    pauseSyncForBackground()
                }
            }
            // The Price widget's fetch permission, current as the app leaves.
            let manager = walletManager
            PriceService.mirrorWidgetPriceFetch { manager.hasWallet }
            // Schedule next price check when going to background.
            // Skip if no wallet exists yet to avoid IP leak before seed.
            if walletManager.hasWallet {
                schedulePriceCheck()
            }
        case .active:
            if backgroundTime != nil {
                DiagnosticLog.shared.log("App: active")
            }
            // Starts tor when the switch is on and tor did not start yet
            // (for example no data folder at launch). A tor that exited
            // is not started again: it stays failed, and no node connects
            // until the next launch.
            BuiltInTor.shared.sync()
            // A chart left open across a long background is stale; the live
            // tip would draw one long straight segment out to "now".
            if walletManager.hasWallet {
                Task {
                    await priceService.refreshIfStale()
                    await priceHistoryService.refreshIfStale()
                }
            }
            // Check if we should lock based on time in background
            if walletManager.isUnlocked, let bgTime = backgroundTime,
               AutoLockPolicy.shouldLock(background: bgTime, now: LockClock.now(), autoLockMinutes: autoLockMinutes, addWalletOpen: suppressLock) {
                walletManager.lock()
            }
            backgroundTime = nil

            // Trigger sync refresh when returning to foreground
            if walletManager.isUnlocked {
                logger.info("App became active, resuming sync and triggering refresh")
            } else {
                logger.info("App became active but wallet is locked, skipping refresh")
            }
            walletManager.appDidBecomeActive()
        @unknown default:
            break
        }
    }

    /// Pause wallet2's refresh thread under a background-task assertion so
    /// iOS doesn't suspend us mid-HTTP-fetch and leave wallet2's asio state
    /// torn (which crashes when the app resumes and the async op completes
    /// against freed memory). Use `pauseSyncAsync` so the bg-task assertion
    /// is held until wallet2 has actually stopped scanning, not just until
    /// the dispatch was queued.
    private func pauseSyncForBackground() {
        let app = UIApplication.shared
        var taskId: UIBackgroundTaskIdentifier = .invalid
        taskId = app.beginBackgroundTask(withName: "PauseWalletSync") {
            app.endBackgroundTask(taskId)
            taskId = .invalid
        }
        Task {
            await walletManager.pauseSyncAsync()
            if taskId != .invalid {
                app.endBackgroundTask(taskId)
            }
        }
    }

    private func schedulePriceCheck() {
        let request = BGAppRefreshTaskRequest(identifier: Self.priceCheckTaskId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60) // 15 minutes
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            logger.error("Failed to schedule price check: \(error.localizedDescription)")
            Self.logScheduleFailure(error)
        }
    }

    /// Writes a failed price check schedule to the diagnostic log, so it can
    /// be read on the phone (os_log needs a Mac).
    static func logScheduleFailure(_ error: Error) {
        let nsError = error as NSError
        DiagnosticLog.shared.log("Price check: schedule failed (\(nsError.domain) \(nsError.code))")
    }

    static func handlePriceCheck(task: BGAppRefreshTask) {
        // Schedule next check
        let request = BGAppRefreshTaskRequest(identifier: priceCheckTaskId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            logScheduleFailure(error)
        }
        DiagnosticLog.shared.log("Price check: background run started")

        // The check and the expiration can both end the task. It is
        // completed once.
        let complete = firstCallOnly { task.setTaskCompleted(success: $0) }

        // Perform price check
        Task {
            let outcome = await priceCheck(
                protectedDataAvailable: ProtectedData.shared.isAvailable,
                torReady: { await BuiltInTor.shared.waitUntilReady(timeout: .seconds(20)) },
                fetch: { await runPriceCheck() }
            )
            DiagnosticLog.shared.log(outcome.logLine)
            complete(outcome.ran)
        }

        task.expirationHandler = {
            complete(false)
        }
    }

    /// Passes only the first call on, from any thread.
    static func firstCallOnly(_ body: @escaping (Bool) -> Void) -> (Bool) -> Void {
        let called = OSAllocatedUnfairLock(initialState: false)
        return { value in
            let isFirst = called.withLock { done in
                defer { done = true }
                return !done
            }
            if isFirst { body(value) }
        }
    }

    enum PriceCheckOutcome: Equatable {
        case skippedStoresNotReadable
        case skippedTorNotReady
        case priceSaved
        case noPrice

        var logLine: String {
            switch self {
            case .skippedStoresNotReadable: return "Price check: skipped, the phone was not unlocked since its restart"
            case .skippedTorNotReady: return "Price check: skipped, tor not ready"
            case .priceSaved: return "Price check: price saved"
            case .noPrice: return "Price check: no price"
            }
        }

        /// The check made its requests.
        var ran: Bool { self == .priceSaved || self == .noPrice }
    }

    /// One background price check. iOS can run it in a process that
    /// started before the first unlock after a restart. UserDefaults reads
    /// as empty there, so the Tor switch reads "off": the check makes no
    /// request and does not ask tor. With Tor on, it waits for tor inside
    /// the task's time (`torReady`), and skips this run when tor is not
    /// ready. It never goes direct. `fetch` is true when a price was saved.
    static func priceCheck(protectedDataAvailable: Bool,
                           torReady: () async -> Bool,
                           fetch: () async -> Bool) async -> PriceCheckOutcome {
        guard protectedDataAvailable else { return .skippedStoresNotReadable }
        guard await torReady() else { return .skippedTorNotReady }
        return await fetch() ? .priceSaved : .noPrice
    }

    /// The background price check: the price, and the samples of the range
    /// the Price widget shows, loaded at the same time inside the task's
    /// time. Both save to the widget, so its chart ends at the new price.
    /// The other saved ranges stay as they are.
    @MainActor
    @discardableResult
    private static func runPriceCheck() async -> Bool {
        let priceService = PriceService()
        let alertService = PriceAlertService()

        async let chart: Void = priceService.fetchChartData(range: WidgetPreferences.priceRange)
        await priceService.fetchPrice()
        await chart

        guard let price = priceService.xmrPrice else { return false }
        // The chart can load before the price, and a chart saves to the
        // widget only with a price: save once more with both.
        priceService.savePriceWidgetData()

        let triggered = alertService.checkAlerts(
            currentPrice: price,
            currency: priceService.selectedCurrency
        )
        for alert in triggered {
            PriceAlertNotificationManager.shared.sendAlert(alert, currentPrice: price)
        }
        return true
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Synthetic, offline data used only with both explicit UI-test launch flags.
/// Keep this separate from wallet persistence and all production chart data.
@MainActor
private final class BalanceHistoryFixtureWallet: WalletManager {
    static let end = ISO8601DateFormatter().date(from: "2026-09-28T16:00:00Z")!
    static let address = "4" + String(repeating: "A", count: 94)

    override init() {
        super.init()
        let wallet = WalletInfo(
            id: UUID(uuidString: "AE86C999-BA9E-48A8-B932-C3F2577B5E50")!,
            name: "History Demo", emoji: "💰", source: .seed(.polyseed),
            createdAt: Self.end.addingTimeInterval(-7 * 86_400),
            restoreHeight: 0, syncResetCount: 0, userCreatedSubaddressIndices: [],
            cachedPrimaryAddress: Self.address, cachedBalance: Decimal(string: "12.4826")
        )
        wallets = [wallet]
        activeWallet = wallet
        isUnlocked = true
        balance = Decimal(string: "12.4826")!
        unlockedBalance = balance
        address = Self.address
        primaryAddress = Self.address
        syncState = .synced
        connectionStage = .synced
        transactions = [
            event("history-received-latest", type: .incoming, amount: "0.5", hoursAgo: 6),
            event("history-sent-recent", type: .outgoing, amount: "0.12", hoursAgo: 30),
            event("history-received-middle", type: .incoming, amount: "1.25", hoursAgo: 78),
            event("history-sent-early", type: .outgoing, amount: "0.08", hoursAgo: 126),
            event("history-received-opening", type: .incoming, amount: "10.9326", hoursAgo: 150)
        ]
    }

    private func event(_ id: String, type: MoneroTransaction.TransactionType, amount: String, hoursAgo: Double) -> MoneroTransaction {
        MoneroTransaction(
            id: id, type: type, amount: Decimal(string: amount)!, fee: 0,
            address: Self.address, timestamp: Self.end.addingTimeInterval(-hoursAgo * 3_600),
            confirmations: 120, status: .confirmed, memo: nil, blockHeight: 3_600_000,
            subaddressIndex: type == .incoming ? 0 : nil
        )
    }

    override func balanceLedger() async -> BalanceLedger {
        BalanceLedger(balance: balance, transactions: transactions, countsPendingIncoming: false)
    }

    override func refresh() async {}
    override func resumeSync() {}
}

@MainActor
private final class BalanceHistoryFixturePrices: PriceService {
    private let samples: [PriceDataPoint] = (0...168).map { hour in
        PriceDataPoint(
            timestamp: BalanceHistoryFixtureWallet.end.addingTimeInterval(Double(hour - 168) * 3_600),
            price: 255 + Double(hour) * 0.12 + sin(Double(hour) / 7) * 3
        )
    }

    override init() {
        super.init()
        selectedCurrency = "usd"
        usdToSelectedRate = 1
        xmrPrice = samples.last?.price
        lastUpdated = BalanceHistoryFixtureWallet.end
        priceChange24h = 2.4
        showFiatFirst = false
    }

    /// 24H holds no transfers and 1Y has no data, so the card's height can
    /// be checked against a range without dots and an empty one.
    override func chartData(for range: String) -> [PriceDataPoint] {
        switch range {
        case "1D": return Array(samples.suffix(6))
        case "1Y": return []
        default: return samples
        }
    }
    override func selectChartRange(_ range: String) { currentChartRange = range }
    override func startAutoRefresh() {}
    override func refreshIfStale() async {}
    override func fetchPrice() async {}
    override func fetchChartData(range: String = "7D", force: Bool = false) async {}
}
#endif

/// A plain window in the launch screen's color over the whole app, sheets
/// included, while the scene is not active. iOS takes the app switcher
/// picture then, so the picture shows no seed and no balance.
@MainActor
enum AppSwitcherCover {
    private static var windows: [ObjectIdentifier: UIWindow] = [:]

    /// Inactive (the app switcher, Control Center) and background cover
    /// the app. Face ID's own prompt also makes the scene inactive: the
    /// app stays in view behind it.
    static func covers(_ phase: ScenePhase, biometricPromptUp: Bool) -> Bool {
        switch phase {
        case .background: return true
        case .inactive: return !biometricPromptUp
        case .active: return false
        @unknown default: return true
        }
    }

    static var isShown: Bool {
        windows.values.contains { !$0.isHidden }
    }

    /// `style` is the app's Appearance setting, so the cover has the
    /// color the app shows.
    static func show(style: UIUserInterfaceStyle) {
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            let id = ObjectIdentifier(scene)
            let window = windows[id] ?? UIWindow(windowScene: scene)
            // Above every sheet and alert. No root view controller, so
            // it never sets the screen's orientation.
            window.windowLevel = .alert + 1
            window.backgroundColor = .systemBackground
            window.overrideUserInterfaceStyle = style
            window.accessibilityViewIsModal = true
            window.isHidden = false
            windows[id] = window
        }
    }

    static func hide() {
        for window in windows.values {
            window.isHidden = true
        }
        windows.removeAll()
    }
}

private extension UIUserInterfaceStyle {
    init(_ scheme: ColorScheme?) {
        switch scheme {
        case .dark: self = .dark
        case .light: self = .light
        default: self = .unspecified
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, shouldAllowExtensionPointIdentifier extensionPointIdentifier: UIApplication.ExtensionPointIdentifier) -> Bool {
        MainActor.assumeIsolated {
            SeedKeyboardGuard.allows(extensionPointIdentifier)
        }
    }
}
