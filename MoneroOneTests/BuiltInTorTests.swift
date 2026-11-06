import Network
import XCTest
@testable import MoneroOne

/// A tor that sends what the test tells it to.
private final class FakeTorEngine: TorEngine, @unchecked Sendable {
    private(set) var arguments: [String]?
    /// Each `setNetwork` call.
    private(set) var network: [Bool] = []
    private var handler: (@Sendable (TorEngineEvent) -> Void)?

    func start(arguments: [String], handler: @escaping @Sendable (TorEngineEvent) -> Void) -> Bool {
        self.arguments = arguments
        self.handler = handler
        return true
    }

    func setNetwork(enabled: Bool) { network.append(enabled) }

    func send(_ event: TorEngineEvent) { handler?(event) }
}

@MainActor
final class BuiltInTorTests: XCTestCase {
    private static let suite = "BuiltInTorTests"
    private var defaults: UserDefaults!
    private var engines: [FakeTorEngine] = []

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
        engines = []
        let savedLive = TorNetwork.liveProxy
        addTeardownBlock {
            TorNetwork.setLiveProxy(savedLive)
            UserDefaults().removePersistentDomain(forName: Self.suite)
        }
        TorNetwork.setLiveProxy(nil)
    }

    private func makeTor(failAfter: Duration = .seconds(90)) -> BuiltInTor {
        BuiltInTor(defaults: defaults, failAfter: failAfter, arguments: { ["tor"] }) { [unowned self] in
            let engine = FakeTorEngine()
            engines.append(engine)
            return engine
        }
    }

    /// Runs the main-queue work queued before this call: the engine events.
    private func deliverEvents() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private static func proxy(_ port: UInt16) -> TorNetwork.Proxy {
        TorNetwork.Proxy(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
    }

    private var route: TorNetwork.Route { TorNetwork.currentRoute(defaults) }

    // MARK: Migration

    func testMigrationTurnsTorOnForASavedProxy() {
        defaults.set("127.0.0.1:9050", forKey: TorNetwork.legacyProxyKey)
        XCTAssertTrue(TorNetwork.migrateLegacySetting(defaults))
        XCTAssertTrue(TorNetwork.isEnabled(defaults))
        XCTAssertEqual(defaults.string(forKey: TorNetwork.legacyProxyKey), "127.0.0.1:9050",
                       "The old setting stays for an older build")
        // Built-in tor is not ready yet, so the route is blocked, not the old proxy.
        XCTAssertEqual(route, .blocked)
    }

    func testMigrationLeavesTorOffWithoutAProxy() {
        XCTAssertTrue(TorNetwork.migrateLegacySetting(defaults))
        XCTAssertFalse(TorNetwork.isEnabled(defaults))
        XCTAssertEqual(defaults.object(forKey: TorNetwork.enabledKey) as? Bool, false)

        defaults.removePersistentDomain(forName: Self.suite)
        defaults.set("  ", forKey: TorNetwork.legacyProxyKey)
        TorNetwork.migrateLegacySetting(defaults)
        XCTAssertFalse(TorNetwork.isEnabled(defaults))
        XCTAssertEqual(route, .direct)
    }

    func testMigrationRunsOnce() {
        defaults.set(false, forKey: TorNetwork.enabledKey)
        defaults.set("127.0.0.1:9050", forKey: TorNetwork.legacyProxyKey)
        XCTAssertFalse(TorNetwork.migrateLegacySetting(defaults))
        XCTAssertFalse(TorNetwork.isEnabled(defaults), "A saved switch is never changed")
    }

    // MARK: Fail closed

    func testFailsClosedBeforeBootstrap() async {
        let tor = makeTor()
        tor.setEnabled(true)
        XCTAssertEqual(engines.count, 1)
        XCTAssertEqual(tor.status, .connecting(progress: 0))
        XCTAssertEqual(TorNetwork.proxyText(defaults), TorNetwork.notReadyProxyText)
        XCTAssertEqual(route, .blocked)

        engines[0].send(.bootstrap(TorBootstrap(progress: 45, tag: "requesting_descriptors", isWarning: false)))
        await deliverEvents()
        XCTAssertEqual(tor.status, .connecting(progress: 45))
        XCTAssertEqual(route, .blocked)

        // 100% alone is not ready: the route waits for tor's SOCKS port.
        engines[0].send(.bootstrap(TorBootstrap(progress: 100, tag: "done", isWarning: false)))
        await deliverEvents()
        XCTAssertEqual(route, .blocked)
        XCTAssertNil(TorNetwork.liveProxy)
    }

    func testNotReadyProxyTextBlocksWallet2AndRequests() throws {
        XCTAssertEqual(TorNetwork.route(for: TorNetwork.notReadyProxyText), .blocked)
        XCTAssertNil(TorNetwork.parseProxy(TorNetwork.notReadyProxyText), "wallet2 gets a proxy it cannot use")
        let configuration = URLSessionConfiguration.ephemeral
        XCTAssertThrowsError(try TorNetwork.apply(.blocked, to: configuration))
    }

    func testNoListenerOn127001FailsClosed() async {
        let tor = makeTor()
        tor.setEnabled(true)
        engines[0].send(.ready(nil))
        await deliverEvents()
        XCTAssertEqual(tor.status, .failed)
        XCTAssertNil(TorNetwork.liveProxy)
        XCTAssertEqual(route, .blocked)
    }

    func testTorExitFailsClosedUntilTheNextLaunch() async {
        let tor = makeTor()
        tor.setEnabled(true)
        engines[0].send(.ready(Self.proxy(53_721)))
        await deliverEvents()
        XCTAssertEqual(tor.status, .connected)

        engines[0].send(.exited(1))
        await deliverEvents()
        XCTAssertEqual(tor.status, .failed)
        XCTAssertTrue(tor.exitedForThisLaunch)
        XCTAssertNil(TorNetwork.liveProxy)
        XCTAssertEqual(route, .blocked, "No direct fallback")

        // The foreground check never runs tor a second time in this process.
        tor.sync()
        XCTAssertEqual(engines.count, 1)
        XCTAssertEqual(tor.status, .failed)
        XCTAssertEqual(route, .blocked)
        let ready = await tor.waitUntilReady(timeout: .seconds(5))
        XCTAssertFalse(ready, "Background work skips its run")
        XCTAssertEqual(engines.count, 1)

        // Off goes direct, as the user chose. On again stays failed.
        tor.setEnabled(false)
        XCTAssertEqual(tor.status, .off)
        XCTAssertEqual(route, .direct)
        tor.setEnabled(true)
        XCTAssertEqual(engines.count, 1)
        XCTAssertEqual(tor.status, .failed)
        XCTAssertEqual(route, .blocked)

        // The next launch (a new BuiltInTor) starts tor again.
        let nextLaunch = makeTor()
        nextLaunch.sync()
        XCTAssertEqual(engines.count, 2)
        XCTAssertEqual(nextLaunch.status, .connecting(progress: 0))
    }

    func testBootstrapThatEndsInAnExitFailsClosed() async {
        let tor = makeTor()
        tor.setEnabled(true)
        engines[0].send(.bootstrap(TorBootstrap(progress: 10, tag: "conn_done", isWarning: false)))
        engines[0].send(.exited(1))
        await deliverEvents()
        XCTAssertEqual(tor.status, .failed)
        XCTAssertNil(TorNetwork.liveProxy)
        XCTAssertEqual(route, .blocked)
        // A late event of the dead tor changes nothing.
        engines[0].send(.ready(Self.proxy(53_725)))
        await deliverEvents()
        XCTAssertEqual(tor.status, .failed)
        XCTAssertNil(TorNetwork.liveProxy)
    }

    func testFailureShowsAfterTheTimeoutAndTorKeepsTrying() async throws {
        let tor = makeTor(failAfter: .milliseconds(50))
        tor.setEnabled(true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(tor.status, .failed)
        XCTAssertTrue(engines[0].network.isEmpty, "Tor keeps trying")
        XCTAssertEqual(route, .blocked)

        // A later bootstrap still connects.
        engines[0].send(.ready(Self.proxy(53_722)))
        await deliverEvents()
        XCTAssertEqual(tor.status, .connected)
        XCTAssertEqual(route, .tor(Self.proxy(53_722)))
    }

    // MARK: Toggle on and off

    func testToggleOnRoutesThroughTorsPort() async {
        let tor = makeTor()
        tor.setEnabled(true)
        XCTAssertTrue(TorNetwork.isEnabled(defaults))
        engines[0].send(.ready(Self.proxy(53_723)))
        await deliverEvents()
        XCTAssertEqual(tor.status, .connected)
        XCTAssertEqual(TorNetwork.liveProxy, Self.proxy(53_723))
        XCTAssertEqual(TorNetwork.proxyText(defaults), "127.0.0.1:53723")
        XCTAssertEqual(route, .tor(Self.proxy(53_723)))
    }

    func testToggleOffTurnsTorsNetworkOffAndGoesDirect() async {
        let tor = makeTor()
        tor.setEnabled(true)
        engines[0].send(.ready(Self.proxy(53_724)))
        await deliverEvents()

        tor.setEnabled(false)
        XCTAssertFalse(TorNetwork.isEnabled(defaults))
        XCTAssertEqual(engines[0].network, [false], "Tor stays in memory with its network off")
        XCTAssertEqual(tor.status, .off)
        XCTAssertNil(TorNetwork.liveProxy)
        XCTAssertEqual(TorNetwork.proxyText(defaults), "")
        XCTAssertEqual(route, .direct)

        // A late event of the network before changes nothing.
        engines[0].send(.ready(Self.proxy(53_724)))
        await deliverEvents()
        XCTAssertEqual(tor.status, .off)
        XCTAssertNil(TorNetwork.liveProxy)
    }

    func testToggleOnAgainTurnsTheNetworkOnInTheSameTor() async {
        let tor = makeTor()
        tor.setEnabled(true)
        engines[0].send(.ready(Self.proxy(53_725)))
        await deliverEvents()
        tor.setEnabled(false)
        tor.setEnabled(true)
        XCTAssertEqual(engines.count, 1, "Only one tor runs in a process")
        XCTAssertEqual(engines[0].network, [false, true])
        XCTAssertEqual(tor.status, .connecting(progress: 0))
        XCTAssertEqual(route, .blocked, "The old port is gone")

        // Tor's new listener has a new port.
        engines[0].send(.ready(Self.proxy(53_726)))
        await deliverEvents()
        XCTAssertEqual(tor.status, .connected)
        XCTAssertEqual(TorNetwork.liveProxy, Self.proxy(53_726))
    }

    func testSyncDoesNotTouchARunningTor() async {
        let tor = makeTor()
        tor.setEnabled(true)
        engines[0].send(.ready(Self.proxy(53_728)))
        await deliverEvents()
        tor.sync()
        XCTAssertEqual(engines.count, 1)
        XCTAssertTrue(engines[0].network.isEmpty)
        XCTAssertEqual(tor.status, .connected)
    }

    func testSyncWithTorOffStartsNothing() {
        let tor = makeTor()
        tor.sync()
        XCTAssertTrue(engines.isEmpty)
        XCTAssertEqual(tor.status, .off)
        XCTAssertEqual(route, .direct)
    }

    // MARK: Background work

    func testWaitUntilReadyWithTorOffGoesAtOnce() async {
        let tor = makeTor()
        let ready = await tor.waitUntilReady(timeout: .seconds(5))
        XCTAssertTrue(ready)
        XCTAssertTrue(engines.isEmpty, "Tor off starts no tor")
    }

    func testWaitUntilReadyStartsTorAndWaits() async {
        defaults.set(true, forKey: TorNetwork.enabledKey)
        let tor = makeTor()
        let task = Task { await tor.waitUntilReady(timeout: .seconds(5)) }
        await deliverEvents()
        XCTAssertEqual(engines.count, 1)
        engines[0].send(.ready(Self.proxy(53_727)))
        let ready = await task.value
        XCTAssertTrue(ready)
    }

    func testWaitUntilReadySkipsWhenTorIsLate() async {
        defaults.set(true, forKey: TorNetwork.enabledKey)
        let tor = makeTor()
        let ready = await tor.waitUntilReady(timeout: .milliseconds(50))
        XCTAssertFalse(ready, "The run is skipped, never sent direct")
        XCTAssertEqual(route, .blocked)
    }

    // MARK: Command line and port choice

    func testArgumentsPickAFreePortOn127001() {
        let arguments = BuiltInTorConfig.arguments(dataDirectory: "/data/Tor", ipv6Only: false)
        XCTAssertEqual(arguments.first, "tor")
        XCTAssertEqual(value(after: "--SocksPort", in: arguments), "127.0.0.1:auto")
        XCTAssertFalse(arguments.contains { $0.contains("9050") }, "Never the system tor port")
        XCTAssertEqual(value(after: "--ControlPort", in: arguments), "0", "No control port")
        XCTAssertEqual(value(after: "--DataDirectory", in: arguments), "/data/Tor")
        XCTAssertEqual(value(after: "--Log", in: arguments), "notice stdout", "No log file")
        XCTAssertEqual(value(after: "--DormantCanceledByStartup", in: arguments), "1")
        XCTAssertNil(value(after: "--ClientUseIPv4", in: arguments))
    }

    func testArgumentsOnAnIPv6OnlyNetwork() {
        let arguments = BuiltInTorConfig.arguments(dataDirectory: "/data/Tor", ipv6Only: true)
        XCTAssertEqual(value(after: "--ClientUseIPv4", in: arguments), "0")
        XCTAssertEqual(value(after: "--ClientUseIPv6", in: arguments), "1")
        XCTAssertEqual(value(after: "--ClientPreferIPv6ORPort", in: arguments), "1")
    }

    private func value(after option: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: option), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    func testSocksListenerParse() {
        XCTAssertEqual(TorControl.socksProxy(fromListeners: #"net/listeners/socks="127.0.0.1:53721""#), Self.proxy(53_721))
        XCTAssertEqual(TorControl.socksProxy(fromListeners: #"net/listeners/socks="[::1]:5000" "127.0.0.1:6000""#), Self.proxy(6_000))
        XCTAssertNil(TorControl.socksProxy(fromListeners: #"net/listeners/socks="0.0.0.0:7000""#))
        XCTAssertNil(TorControl.socksProxy(fromListeners: #"net/listeners/socks="127.0.0.1:9050""#))
        XCTAssertNil(TorControl.socksProxy(fromListeners: #"net/listeners/socks="#))
        XCTAssertNil(TorControl.socksProxy(fromListeners: "OK"))
    }

    func testDataDirectoryIsPrivateAndNotBackedUp() throws {
        let directory = try BuiltInTorConfig.dataDirectory()
        XCTAssertEqual(directory.lastPathComponent, "Tor")
        XCTAssertTrue(directory.path.contains("/Library/Application Support/"))
        let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        let permissions = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o700)
    }

    // MARK: Control protocol

    func testBootstrapParse() {
        XCTAssertEqual(TorControl.bootstrap(from: #"STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=85 TAG=ap_conn_done SUMMARY="Connecting to a relay to build circuits""#),
                       TorBootstrap(progress: 85, tag: "ap_conn_done", isWarning: false))
        XCTAssertEqual(TorControl.bootstrap(from: #"status/bootstrap-phase=NOTICE BOOTSTRAP PROGRESS=100 TAG=done SUMMARY="Done""#),
                       TorBootstrap(progress: 100, tag: "done", isWarning: false))
        XCTAssertEqual(TorControl.bootstrap(from: #"STATUS_CLIENT WARN BOOTSTRAP PROGRESS=10 TAG=conn_done SUMMARY="x" WARNING="No route to host" REASON=NOROUTE"#)?.isWarning, true)
        XCTAssertNil(TorControl.bootstrap(from: "STATUS_CLIENT NOTICE CIRCUIT_ESTABLISHED"))
        XCTAssertNil(TorControl.bootstrap(from: "STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=101 TAG=x"))
    }

    func testControlParserSplitsRepliesAndEvents() {
        var parser = TorControlParser()
        let bytes = Data("250-status/bootstrap-phase=NOTICE BOOTSTRAP PROGRESS=5 TAG=conn\r\n250 OK\r\n650 STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=10 TAG=conn_done\r\n250+data=\r\n..dot\r\nline\r\n.\r\n250 OK\r\n".utf8)
        // Fed in two parts, cut inside a line.
        var messages = parser.feed(bytes.prefix(30))
        XCTAssertTrue(messages.isEmpty)
        messages = parser.feed(bytes.dropFirst(30))
        XCTAssertEqual(messages, [
            TorControlMessage(code: 250, lines: ["status/bootstrap-phase=NOTICE BOOTSTRAP PROGRESS=5 TAG=conn", "OK"]),
            TorControlMessage(code: 650, lines: ["STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=10 TAG=conn_done"]),
            TorControlMessage(code: 250, lines: ["data=", ".dot", "line", "OK"]),
        ])
        XCTAssertTrue(messages[1].isEvent)
        XCTAssertFalse(messages[0].isEvent)
    }

    // MARK: The linked tor

    /// Runs the real tor of this process: it takes the command line,
    /// answers on the control socket, and turns its network off and on.
    /// A second tor does not start. Tor stays in the test process with its
    /// network off: it cannot exit (see `TorEngine`).
    func testEmbeddedTorAnswersAndTurnsItsNetworkOffAndOn() async throws {
        try XCTSkipIf(BuiltInTor.shared.status != .off, "The app's own tor is running")
        XCTAssertTrue(EmbeddedTorEngine.version.hasPrefix("tor 0.4.9.14"), EmbeddedTorEngine.version)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tor-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let arguments = BuiltInTorConfig.arguments(dataDirectory: directory.path, ipv6Only: false)

        let engine = EmbeddedTorEngine()
        let events = EventLog()
        let firstAnswer = expectation(description: "bootstrap status")
        firstAnswer.assertForOverFulfill = false
        let started = engine.start(arguments: arguments) { event in
            events.append(event)
            if case .bootstrap = event { firstAnswer.fulfill() }
        }
        XCTAssertTrue(started)
        await fulfillment(of: [firstAnswer], timeout: 20)
        XCTAssertFalse(events.all.contains { if case .exited = $0 { true } else { false } },
                       "Tor took every argument")

        XCTAssertFalse(EmbeddedTorEngine().start(arguments: arguments) { _ in }, "One tor per process")

        engine.setNetwork(enabled: false)
        let before = events.all.count
        engine.setNetwork(enabled: true)
        // After network on, tor answers with its bootstrap status again.
        let deadline = ContinuousClock.now + .seconds(20)
        while events.all.count == before, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThan(events.all.count, before)
        engine.setNetwork(enabled: false)
        XCTAssertFalse(events.all.contains { if case .exited = $0 { true } else { false } })
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [TorEngineEvent] = []
    var all: [TorEngineEvent] { lock.withLock { events } }
    func append(_ event: TorEngineEvent) { lock.withLock { events.append(event) } }
}
