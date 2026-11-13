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

    /// Each onion and `only` set of a `closeJoinedRendCircuits` call.
    /// `closeAnswer` nil never answers, as a tor that hangs.
    private(set) var closed: [String] = []
    private(set) var closeOnly: [Set<String>?] = []
    var closeAnswer: BuiltInTor.CircuitSweep? = .init(joined: ["14"], closed: 1)

    func closeJoinedRendCircuits(to onion: String, only: Set<String>?,
                                 done: @escaping @Sendable (_ joined: [String], _ closed: Int) -> Void) {
        closed.append(onion)
        closeOnly.append(only)
        if let closeAnswer { done(closeAnswer.joined, closeAnswer.closed) }
    }

    func send(_ event: TorEngineEvent) { handler?(event) }
}

@MainActor
final class BuiltInTorTests: XCTestCase {
    private static let suite = "BuiltInTorTests"
    private var defaults: UserDefaults!
    private var engines: [FakeTorEngine] = []
    /// False: the phone was not unlocked since its restart, so the saved
    /// switch cannot be read.
    private var switchReadable = true

    override func setUp() async throws {
        switchReadable = true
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

    private func makeTor(sends: SendsInFlight, sendWaitLimit: Duration = BuiltInTor.sendWaitLimit) -> BuiltInTor {
        BuiltInTor(defaults: defaults, arguments: { ["tor"] }, makeEngine: { [unowned self] in
            let engine = FakeTorEngine()
            engines.append(engine)
            return engine
        }, sendsInFlight: sends, sendWaitLimit: sendWaitLimit)
    }

    private func makeTor(failAfter: Duration = .seconds(90)) -> BuiltInTor {
        BuiltInTor(defaults: defaults, failAfter: failAfter, arguments: { ["tor"] }, makeEngine: { [unowned self] in
            let engine = FakeTorEngine()
            engines.append(engine)
            return engine
        }, switchReadable: { [unowned self] in switchReadable })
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

    /// DI5. Before the first unlock after a restart UserDefaults reads as
    /// empty, so the switch reads "off". Background work must not take
    /// that for Tor off and go direct: it skips its run.
    func testWaitUntilReadySkipsWhileTheSwitchCannotBeRead() async {
        switchReadable = false
        let tor = makeTor()
        let ready = await tor.waitUntilReady(timeout: .seconds(5))
        XCTAssertFalse(ready, "The run is skipped, never sent direct")
        XCTAssertTrue(engines.isEmpty)
        XCTAssertEqual(TorNetwork.currentRoute(defaults, readable: false), .blocked)

        // The switch can be read again, and it is off: the work goes.
        switchReadable = true
        let readyNow = await tor.waitUntilReady(timeout: .seconds(5))
        XCTAssertTrue(readyNow)
        XCTAssertEqual(TorNetwork.currentRoute(defaults, readable: true), .direct)
    }

    /// DI5. The background price check makes no request in that state, and
    /// does not ask tor (the switch is not known).
    func testPriceCheckSkipsWhileProtectedDataIsNotAvailable() async {
        var asked: [String] = []
        let locked = await MoneroOneApp.priceCheck(
            protectedDataAvailable: false,
            torReady: { asked.append("tor"); return true },
            fetch: { asked.append("fetch"); return true }
        )
        XCTAssertEqual(locked, .skippedStoresNotReadable)
        XCTAssertFalse(locked.ran)
        XCTAssertEqual(asked, [])

        let torLate = await MoneroOneApp.priceCheck(
            protectedDataAvailable: true,
            torReady: { false },
            fetch: { asked.append("fetch"); return true }
        )
        XCTAssertEqual(torLate, .skippedTorNotReady)
        XCTAssertEqual(asked, [])

        let saved = await MoneroOneApp.priceCheck(protectedDataAvailable: true, torReady: { true }, fetch: { true })
        XCTAssertEqual(saved, .priceSaved)
        XCTAssertTrue(saved.ran)
        let none = await MoneroOneApp.priceCheck(protectedDataAvailable: true, torReady: { true }, fetch: { false })
        XCTAssertEqual(none, .noPrice)
        XCTAssertTrue(none.ran)
    }

    /// The background price check ends its task once. The task can expire
    /// first, and the check then ends later: before, the task was completed
    /// a second time.
    func testThePriceCheckTaskIsCompletedOnce() {
        var completions: [Bool] = []
        let complete = MoneroOneApp.firstCallOnly { completions.append($0) }
        complete(false)
        complete(true)
        XCTAssertEqual(completions, [false], "The expiration ended the task; the late check adds nothing")

        var other: [Bool] = []
        let completeOther = MoneroOneApp.firstCallOnly { other.append($0) }
        completeOther(true)
        XCTAssertEqual(other, [true], "Each task has its own count")
    }

    // MARK: Command line and port choice

    func testArgumentsPickAFreePortOn127001() {
        let arguments = BuiltInTorConfig.arguments(dataDirectory: "/data/Tor", ipv6Only: false, torrc: "/app/torrc")
        XCTAssertEqual(arguments.first, "tor")
        XCTAssertEqual(value(after: "--SocksPort", in: arguments), "127.0.0.1:auto")
        XCTAssertFalse(arguments.contains { $0.contains("9050") }, "Never the system tor port")
        XCTAssertEqual(value(after: "--ControlPort", in: arguments), "0", "No control port")
        XCTAssertEqual(value(after: "--DataDirectory", in: arguments), "/data/Tor")
        XCTAssertEqual(value(after: "--Log", in: arguments), "notice stdout", "No log file")
        XCTAssertEqual(value(after: "--DormantCanceledByStartup", in: arguments), "1")
        XCTAssertNil(value(after: "--ClientUseIPv4", in: arguments))
    }

    /// With no `-f`, tor reads `~/.torrc`, and HOME is the app container,
    /// which another app that escapes its sandbox can write.
    func testArgumentsNameTheBundledTorrcOnly() {
        let arguments = BuiltInTorConfig.arguments(dataDirectory: "/data/Tor", ipv6Only: false, torrc: "/app/torrc")
        XCTAssertEqual(value(after: "-f", in: arguments), "/app/torrc")
        XCTAssertEqual(value(after: "--defaults-torrc", in: arguments), "/app/torrc")
        XCTAssertFalse(arguments.contains("--torrc-file"))
        XCTAssertFalse(arguments.contains { $0.contains(".torrc") })
    }

    func testBundledTorrcSetsNothingAndSitsOutsideTheContainer() throws {
        let path = try BuiltInTorConfig.bundledTorrc()
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        XCTAssertFalse(path.hasPrefix(home + "/"), "the torrc is in the app container")
        let options = try String(contentsOfFile: path, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        XCTAssertEqual(options, [], "the bundled torrc sets an option")
    }

    func testArgumentsOnAnIPv6OnlyNetwork() {
        let arguments = BuiltInTorConfig.arguments(dataDirectory: "/data/Tor", ipv6Only: true, torrc: "/app/torrc")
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

    // MARK: Ready needs a circuit

    func testCircuitEstablishedParse() {
        XCTAssertTrue(TorControl.circuitEstablished(from: "status/circuit-established=1"))
        XCTAssertFalse(TorControl.circuitEstablished(from: "status/circuit-established=0"))
        XCTAssertFalse(TorControl.circuitEstablished(from: "OK"))
    }

    /// Tor's bootstrap stays at 100 after its network was off: Ready waits
    /// for circuit-established, which tor clears at off.
    func testReadyWaitsForACircuitAfterNetworkOffAndOn() async throws {
        let control = FakeTorControl()
        let events = EventLog()
        let engine = EmbeddedTorEngine(circuitPoll: .milliseconds(20), nudgeAfter: .seconds(60))
        engine.attach(control: control) { events.append($0) }
        control.circuit = true
        engine.askBootstrapPhase()
        try await waitUntil { events.readyCount == 1 }
        XCTAssertEqual(events.all.last, .ready(Self.proxy(45678)))

        engine.setNetwork(enabled: false)
        control.circuit = false
        engine.setNetwork(enabled: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(events.readyCount, 1, "No Ready on bootstrap 100 alone")
        XCTAssertGreaterThan(control.count("GETINFO status/circuit-established"), 3, "It keeps checking")
        XCTAssertEqual(control.commands.filter { $0.hasPrefix("SETCONF") },
                       ["SETCONF DisableNetwork=1", "SETCONF DisableNetwork=0"], "No nudge before nudgeAfter")

        control.circuit = true
        try await waitUntil { events.readyCount == 2 }
        XCTAssertEqual(events.all.last, .ready(Self.proxy(45678)))
        let checks = control.count("GETINFO status/circuit-established")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(control.count("GETINFO status/circuit-established"), checks, "Checks stop at Ready")
    }

    // MARK: Ready needs an open exit circuit

    private static let g = "$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA~guard"
    private static let m = "$BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB~middle"
    private static let x = "$CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC~exit"
    private static let path = "\(g),\(m),\(x)"
    static let builtGeneral = "1375 BUILT \(path) BUILD_FLAGS=NEED_CAPACITY PURPOSE=GENERAL TIME_CREATED=2026-11-06T22:46:11.777209"
    static let builtConfluxLinked = "13 BUILT \(path) BUILD_FLAGS=NEED_CAPACITY,NEED_UPTIME PURPOSE=CONFLUX_LINKED CONFLUX_ID=2BDC"
    /// Cycle 12 of the Android F2 run: circuit-established=1, but only an
    /// onion-service circuit was open and every exit circuit waited for a
    /// better guard. No wallet connection could go out.
    static let noExit = [
        "20 BUILT \(path) BUILD_FLAGS=IS_INTERNAL,NEED_CAPACITY,NEED_UPTIME PURPOSE=HS_CLIENT_REND HS_STATE=HSCR_JOINED",
        "21 GUARD_WAIT \(path) BUILD_FLAGS=NEED_CAPACITY PURPOSE=GENERAL",
        "22 GUARD_WAIT \(path) BUILD_FLAGS=NEED_CAPACITY PURPOSE=MEASURE_TIMEOUT",
        "23 EXTENDED \(g),\(m) BUILD_FLAGS=NEED_CAPACITY PURPOSE=GENERAL",
        "24 BUILT \(path) BUILD_FLAGS=NEED_CAPACITY,NEED_UPTIME PURPOSE=CONFLUX_UNLINKED CONFLUX_ID=2BDC",
        "25 BUILT \(path) BUILD_FLAGS=IS_INTERNAL,NEED_CAPACITY PURPOSE=GENERAL",
        "26 BUILT \(g) BUILD_FLAGS=ONEHOP_TUNNEL,IS_INTERNAL,NEED_CAPACITY PURPOSE=GENERAL",
        "27 LAUNCHED BUILD_FLAGS=NEED_CAPACITY PURPOSE=GENERAL",
    ]

    func testExitCircuitParse() {
        // One circuit comes on the first line, after "circuit-status=".
        XCTAssertTrue(TorControl.exitCircuitOpen(inCircuitStatus: ["circuit-status=\(Self.builtGeneral)", "OK"]))
        XCTAssertTrue(TorControl.exitCircuitOpen(inCircuitStatus: ["circuit-status=\(Self.builtConfluxLinked)", "OK"]))
        // More come as a data block, through the parser as from tor.
        var parser = TorControlParser()
        let block = (["250+circuit-status="] + Self.noExit + [Self.builtConfluxLinked, ".", "250 OK", ""]).joined(separator: "\r\n")
        let messages = parser.feed(Data(block.utf8))
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(TorControl.exitCircuitOpen(inCircuitStatus: messages[0].lines))

        XCTAssertFalse(TorControl.exitCircuitOpen(inCircuitStatus: ["circuit-status="] + Self.noExit + ["OK"]))
        for line in Self.noExit {
            XCTAssertFalse(TorControl.exitCircuitOpen(inCircuitStatus: ["circuit-status=\(line)", "OK"]), line)
        }
        XCTAssertFalse(TorControl.exitCircuitOpen(inCircuitStatus: ["circuit-status=", "OK"]))
        XCTAssertFalse(TorControl.exitCircuitOpen(inCircuitStatus: []))
    }

    /// Circuit-established=1 from an onion-service circuit alone is not
    /// Ready. A BUILT GENERAL circuit then makes it Ready.
    func testAnOnionServiceCircuitAloneIsNotReady() async throws {
        let control = FakeTorControl()
        let events = EventLog()
        let engine = EmbeddedTorEngine(circuitPoll: .milliseconds(20), nudgeAfter: .seconds(60))
        engine.attach(control: control) { events.append($0) }
        control.circuit = true
        control.circuits = Self.noExit
        engine.askBootstrapPhase()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(events.readyCount, 0, "No Ready with only an onion-service circuit open")
        XCTAssertGreaterThan(control.count("GETINFO circuit-status"), 3, "It keeps checking")
        XCTAssertEqual(control.count("GETINFO net/listeners/socks"), 0)

        control.circuits = Self.noExit + [Self.builtGeneral]
        try await waitUntil { events.readyCount == 1 }
        XCTAssertEqual(events.all.last, .ready(Self.proxy(45678)))
        let checks = control.count("GETINFO circuit-status")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(control.count("GETINFO circuit-status"), checks, "Checks stop at Ready")
        XCTAssertEqual(control.count("SETCONF DisableNetwork=1"), 0)
    }

    func testABuiltGeneralCircuitIsReady() async throws {
        let control = FakeTorControl()
        let events = EventLog()
        let engine = EmbeddedTorEngine(circuitPoll: .milliseconds(20), nudgeAfter: .seconds(60))
        engine.attach(control: control) { events.append($0) }
        control.circuit = true
        control.circuits = [Self.builtGeneral]
        engine.askBootstrapPhase()
        try await waitUntil { events.readyCount == 1 }
        XCTAssertEqual(events.all.last, .ready(Self.proxy(45678)))
        XCTAssertEqual(control.count("GETINFO circuit-status"), 1)
    }

    func testALinkedConfluxSetIsReady() async throws {
        let control = FakeTorControl()
        let events = EventLog()
        let engine = EmbeddedTorEngine(circuitPoll: .milliseconds(20), nudgeAfter: .seconds(60))
        engine.attach(control: control) { events.append($0) }
        control.circuit = true
        control.circuits = Self.noExit + [Self.builtConfluxLinked]
        engine.askBootstrapPhase()
        try await waitUntil { events.readyCount == 1 }
        XCTAssertEqual(events.all.last, .ready(Self.proxy(45678)))
    }

    /// As tor after its main guards were marked down at an on: no exit
    /// circuit until an off. After nudgeAfter, one off and on heals it.
    func testNoExitCircuitAfterNudgeAfterTurnsTheNetworkOffAndOn() async throws {
        let control = FakeTorControl()
        let events = EventLog()
        let engine = EmbeddedTorEngine(circuitPoll: .milliseconds(20), nudgeAfter: .milliseconds(300))
        engine.attach(control: control) { events.append($0) }
        control.circuit = true
        engine.askBootstrapPhase()
        try await waitUntil { events.readyCount == 1 }

        engine.setNetwork(enabled: false)
        control.stuck = true
        let on = ContinuousClock.now
        engine.setNetwork(enabled: true)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(events.readyCount, 1, "Not Ready while stuck")
        XCTAssertEqual(control.count("SETCONF DisableNetwork=1"), 1, "No nudge before nudgeAfter")

        try await waitUntil { events.readyCount == 2 }
        XCTAssertGreaterThanOrEqual(on.duration(to: .now), .milliseconds(300), "Ready only after the nudge")
        XCTAssertEqual(control.commands.filter { $0.hasPrefix("SETCONF") },
                       ["SETCONF DisableNetwork=1", "SETCONF DisableNetwork=0",
                        "SETCONF DisableNetwork=1", "SETCONF DisableNetwork=0"], "One nudge")
        XCTAssertFalse(control.stuck)
    }

    /// With no circuit after nudgeAfter, tor's network goes off and on once
    /// more, then again after each further nudgeAfter.
    func testNoCircuitTurnsTheNetworkOffAndOnAgain() async throws {
        let control = FakeTorControl()
        let events = EventLog()
        let engine = EmbeddedTorEngine(circuitPoll: .milliseconds(20), nudgeAfter: .milliseconds(300))
        let on = ContinuousClock.now
        engine.attach(control: control) { events.append($0) }
        engine.askBootstrapPhase()
        try await waitUntil { control.count("SETCONF DisableNetwork=1") == 1 }
        XCTAssertGreaterThanOrEqual(on.duration(to: .now), .milliseconds(300), "Not before nudgeAfter")
        try await waitUntil { control.count("SETCONF DisableNetwork=0") == 1 }
        XCTAssertEqual(Array(control.commands.filter { $0.hasPrefix("SETCONF") }),
                       ["SETCONF DisableNetwork=1", "SETCONF DisableNetwork=0"])
        XCTAssertEqual(events.readyCount, 0)

        try await waitUntil { control.count("SETCONF DisableNetwork=1") == 2 }
        XCTAssertGreaterThanOrEqual(on.duration(to: .now), .milliseconds(600), "The next one after another nudgeAfter")

        control.circuit = true
        try await waitUntil { events.readyCount == 1 }
        let nudges = control.count("SETCONF DisableNetwork=1")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(control.count("SETCONF DisableNetwork=1"), nudges, "No nudge after Ready")
    }

    /// A reply to a question asked before a network change is dropped.
    func testRepliesFromBeforeANetworkChangeAreDropped() async throws {
        let control = FakeTorControl()
        let events = EventLog()
        let engine = EmbeddedTorEngine(circuitPoll: .milliseconds(20), nudgeAfter: .seconds(60))
        engine.attach(control: control) { events.append($0) }
        control.circuit = true

        // A bootstrap 100 asked before off.
        control.hold = true
        engine.askBootstrapPhase()
        engine.setNetwork(enabled: false)
        control.hold = false
        control.releaseHeld()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(events.all.isEmpty, "\(events.all)")
        XCTAssertEqual(control.count("GETINFO status/circuit-established"), 0)

        // A circuit asked before off.
        engine.setNetwork(enabled: true)
        try await waitUntil { events.readyCount == 1 }
        engine.setNetwork(enabled: false)
        control.circuit = false
        engine.setNetwork(enabled: true)
        try await waitUntil { control.count("GETINFO status/circuit-established") > 3 }
        control.hold = true
        try await waitUntil { control.heldCount > 0 }
        control.circuit = true
        engine.setNetwork(enabled: false)
        control.hold = false
        control.releaseHeld()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(events.readyCount, 1, "No Ready from a circuit reply of the last epoch")

        // A listener asked before off.
        control.holdListener = true
        engine.setNetwork(enabled: true)
        try await waitUntil { control.heldCount > 0 }
        engine.setNetwork(enabled: false)
        control.holdListener = false
        control.releaseHeld()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(events.readyCount, 1, "No Ready from a listener reply of the last epoch")
    }

    private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Onion circuits before a retry (N8)

    private static let us = "5tvl5acn3sm7id4gzc4mj6n7lrwlyrhssr2r57zkxk6eugxwix4ze4qd"
    private static let eu = "zu3oyzi45x3ul24sncs4245nlpz76jzizm36tvrkfvq2r33azzjv5syd"
    private static let rend = "BUILD_FLAGS=IS_INTERNAL,NEED_CAPACITY,NEED_UPTIME PURPOSE=HS_CLIENT_REND"
    /// The circuits of the bundled tor while the wallet syncs from the US onion.
    static let onionCircuits = [
        "14 BUILT \(path) \(rend) HS_STATE=HSCR_JOINED REND_QUERY=\(us) TIME_CREATED=2026-11-11T18:13:21.497411",
        "15 BUILT \(path) \(rend) HS_STATE=HSCR_CONNECTING REND_QUERY=\(us)",
        "16 BUILT \(path) \(rend) HS_STATE=HSCR_ESTABLISHED_WAITING REND_QUERY=\(us)",
        "17 LAUNCHED BUILD_FLAGS=IS_INTERNAL,NEED_CAPACITY PURPOSE=HS_CLIENT_REND HS_STATE=HSCR_CONNECTING",
        "18 BUILT \(path) BUILD_FLAGS=IS_INTERNAL,NEED_CAPACITY PURPOSE=HS_CLIENT_INTRO HS_STATE=HSCI_DONE REND_QUERY=\(us)",
        "19 BUILT \(path) \(rend) HS_STATE=HSCR_JOINED REND_QUERY=\(eu)",
        builtGeneral,
        "30 BUILT \(path) \(rend) HS_STATE=HSCR_JOINED REND_QUERY=\(us.uppercased())",
    ]

    func testJoinedRendCircuitsParse() {
        // Only the joined rend circuits to that onion: not one still being
        // set up, an intro circuit, another onion or an exit circuit.
        XCTAssertEqual(TorControl.joinedRendCircuits(inCircuitStatus: ["circuit-status="] + Self.onionCircuits + ["OK"],
                                                     onion: Self.us + ".onion"), ["14", "30"])
        XCTAssertEqual(TorControl.joinedRendCircuits(inCircuitStatus: Self.onionCircuits, onion: " \(Self.us.uppercased()).ONION "),
                       ["14", "30"])
        XCTAssertEqual(TorControl.joinedRendCircuits(inCircuitStatus: Self.onionCircuits, onion: Self.eu), ["19"])
        // One circuit comes on the first line, after "circuit-status=".
        XCTAssertEqual(TorControl.joinedRendCircuits(inCircuitStatus: ["circuit-status=\(Self.onionCircuits[0])", "OK"],
                                                     onion: Self.us), ["14"])
        // Through the parser, as tor sends a data block.
        var parser = TorControlParser()
        let block = (["250+circuit-status="] + Self.onionCircuits + [".", "250 OK", ""]).joined(separator: "\r\n")
        let messages = parser.feed(Data(block.utf8))
        XCTAssertEqual(TorControl.joinedRendCircuits(inCircuitStatus: messages[0].lines, onion: Self.us), ["14", "30"])

        XCTAssertEqual(TorControl.joinedRendCircuits(inCircuitStatus: Self.onionCircuits, onion: ".onion"), [])
        XCTAssertEqual(TorControl.joinedRendCircuits(inCircuitStatus: Self.onionCircuits, onion: "node.monero.one"), [])
        XCTAssertEqual(TorControl.joinedRendCircuits(inCircuitStatus: ["circuit-status=", "OK"], onion: Self.us), [])
        XCTAssertEqual(TorControl.joinedRendCircuits(inCircuitStatus: Self.noExit, onion: Self.us), [], "No REND_QUERY")
    }

    private func close(_ engine: EmbeddedTorEngine, _ onion: String, only: Set<String>? = nil) async -> BuiltInTor.CircuitSweep {
        await withCheckedContinuation { continuation in
            engine.closeJoinedRendCircuits(to: onion, only: only) { continuation.resume(returning: .init(joined: $0, closed: $1)) }
        }
    }

    func testTheEngineClosesEachJoinedCircuitToTheOnion() async {
        let control = FakeTorControl()
        let engine = EmbeddedTorEngine(circuitPoll: .milliseconds(20), nudgeAfter: .seconds(60))
        let noControl = await close(engine, Self.us)
        XCTAssertEqual(noControl, .init(joined: [], closed: 0))
        engine.attach(control: control) { _ in }
        control.circuits = Self.onionCircuits

        let closed = await close(engine, Self.us + ".onion")
        XCTAssertEqual(closed, .init(joined: ["14", "30"], closed: 2))
        XCTAssertEqual(control.commands, ["GETINFO circuit-status", "CLOSECIRCUIT 14", "CLOSECIRCUIT 30"])

        control.circuits = Array(Self.onionCircuits[1...4])
        let none = await close(engine, Self.us)
        XCTAssertEqual(none, .init(joined: [], closed: 0))
        XCTAssertEqual(control.commands.count, 4, "Only the circuit-status question: circuits being set up stay")

        // A later retry in a row: only the circuits joined at the previous one.
        control.circuits = Self.onionCircuits
        let only = await close(engine, Self.us, only: ["30", "9"])
        XCTAssertEqual(only, .init(joined: ["14", "30"], closed: 1))
        XCTAssertEqual(Array(control.commands.dropFirst(4)), ["GETINFO circuit-status", "CLOSECIRCUIT 30"])
        let keepAll = await close(engine, Self.us, only: [])
        XCTAssertEqual(keepAll, .init(joined: ["14", "30"], closed: 0))
        XCTAssertEqual(control.commands.count, 7, "Circuit 14 joined since the previous retry: it stays")
    }

    func testOnionCircuitsCloseOnlyWhileTorIsReadyAndNoSendRuns() async {
        let sends = SendsInFlight()
        let tor = makeTor(sends: sends)
        let onion = Self.us + ".onion"
        let off = await tor.closeJoinedOnionCircuits(to: onion)
        XCTAssertNil(off)
        tor.setEnabled(true)
        let connecting = await tor.closeJoinedOnionCircuits(to: onion)
        XCTAssertNil(connecting)
        engines[0].send(.ready(Self.proxy(53_731)))
        await deliverEvents()
        sends.begin()
        let duringSend = await tor.closeJoinedOnionCircuits(to: onion)
        XCTAssertNil(duringSend)
        XCTAssertEqual(engines[0].closed, [], "Not before Ready, and never while a send is in flight")

        sends.end()
        let ready = await tor.closeJoinedOnionCircuits(to: onion)
        XCTAssertEqual(ready, .init(joined: ["14"], closed: 1))
        let later = await tor.closeJoinedOnionCircuits(to: onion, only: ["14"])
        XCTAssertEqual(later, .init(joined: ["14"], closed: 1))
        XCTAssertEqual(engines[0].closed, [onion, onion])
        XCTAssertEqual(engines[0].closeOnly, [nil, ["14"]])

        // A tor that does not answer holds the retry for the limit only.
        engines[0].closeAnswer = nil
        let started = ContinuousClock.now
        let noAnswer = await tor.closeJoinedOnionCircuits(to: onion)
        XCTAssertNil(noAnswer)
        XCTAssertLessThan(started.duration(to: .now), BuiltInTor.circuitCloseLimit + .seconds(1))
    }

    // MARK: The linked tor

    /// Runs the real tor of this process: it takes the command line,
    /// answers on the control socket, and turns its network off and on.
    /// A second tor does not start. Tor stays in the test process with its
    /// network off: it cannot exit (see `TorEngine`).
    ///
    /// A `~/.torrc` in the app container that tor would refuse is there the
    /// whole time: tor must not read it.
    func testEmbeddedTorAnswersAndTurnsItsNetworkOffAndOn() async throws {
        try XCTSkipIf(BuiltInTor.shared.status != .off, "The app's own tor is running")
        XCTAssertTrue(EmbeddedTorEngine.version.hasPrefix("tor 0.4.9.14"), EmbeddedTorEngine.version)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tor-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        let containerTorrc = URL(fileURLWithPath: home).appendingPathComponent(".torrc")
        XCTAssertFalse(FileManager.default.fileExists(atPath: containerTorrc.path), "a ~/.torrc is in the container")
        try Data("ThisOptionIsPlantedInTheContainer 1\n".utf8).write(to: containerTorrc)
        defer { try? FileManager.default.removeItem(at: containerTorrc) }
        let arguments = BuiltInTorConfig.arguments(dataDirectory: directory.path, ipv6Only: false,
                                                   torrc: try BuiltInTorConfig.bundledTorrc())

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

        // The first bootstrap. Without a network tor cannot get there: skip
        // the rest, but turn tor's network off first.
        let firstStart = ContinuousClock.now
        guard try await waitForReady(events, after: 0, timeout: .seconds(90)) else {
            engine.setNetwork(enabled: false)
            throw XCTSkip("Tor did not bootstrap in 90 s: no network?")
        }
        let firstReady = firstStart.duration(to: .now)
        let firstCircuit = await circuitEstablished(engine)
        XCTAssertTrue(firstCircuit, "Ready at the first start comes with a circuit")
        let firstExit = await exitCircuitOpen(engine)
        XCTAssertTrue(firstExit, "Ready at the first start comes with an open exit circuit")

        // Off and on: tor's bootstrap stays at 100, but its circuit is gone.
        engine.setNetwork(enabled: false)
        try await Task.sleep(for: .milliseconds(500))
        let offCircuit = await circuitEstablished(engine)
        XCTAssertFalse(offCircuit, "Tor drops its circuit when its network goes off")
        let before = events.all.count
        let on = ContinuousClock.now
        engine.setNetwork(enabled: true)
        let readyAgain = try await waitForReady(events, after: before, timeout: .seconds(90))
        let readyAfter = on.duration(to: .now)
        let readyCircuit = await circuitEstablished(engine)
        let readyExit = await exitCircuitOpen(engine)
        XCTAssertTrue(readyAgain, "Ready after network on")
        XCTAssertTrue(readyCircuit, "Ready after network on comes only with a new circuit")
        XCTAssertTrue(readyExit, "Ready after network on comes only with an open exit circuit")
        // When the circuit came, for the log.
        var circuitAfter = readyCircuit ? readyAfter : nil
        let circuitDeadline = ContinuousClock.now + .seconds(60)
        while circuitAfter == nil, ContinuousClock.now < circuitDeadline {
            try await Task.sleep(for: .milliseconds(100))
            if await circuitEstablished(engine) { circuitAfter = on.duration(to: .now) }
        }
        print("BuiltInTorTests: first ready \(firstReady) (circuit \(firstCircuit)); off circuit \(offCircuit); after on: ready \(readyAfter) (circuit \(readyCircuit)), circuit \(circuitAfter.map { "\($0)" } ?? "none in 60 s")")

        engine.setNetwork(enabled: false)
        XCTAssertFalse(events.all.contains { if case .exited = $0 { true } else { false } })
    }

    /// Waits for a `.ready` event at or after index `after` of the log.
    private func waitForReady(_ events: EventLog, after: Int, timeout: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if events.all.dropFirst(after).contains(where: { if case .ready = $0 { true } else { false } }) {
                return true
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func exitCircuitOpen(_ engine: EmbeddedTorEngine) async -> Bool {
        await withCheckedContinuation { continuation in
            engine.getInfoLines("circuit-status") { lines in
                continuation.resume(returning: lines.map(TorControl.exitCircuitOpen(inCircuitStatus:)) ?? false)
            }
        }
    }

    private func circuitEstablished(_ engine: EmbeddedTorEngine) async -> Bool {
        await withCheckedContinuation { continuation in
            engine.getInfo("status/circuit-established") { line in
                continuation.resume(returning: line == "status/circuit-established=1")
            }
        }
    }

    // MARK: A send in flight

    /// Tor off cuts every stream at once: a send's broadcast over tor would
    /// fail after the node may have taken it. Tor keeps its network until
    /// the send ends, while the route goes direct at once.
    func testToggleOffDuringASendKeepsTorsNetworkUntilTheSendEnds() async throws {
        let sends = SendsInFlight()
        let tor = makeTor(sends: sends)
        tor.setEnabled(true)
        engines[0].send(.ready(Self.proxy(53_741)))
        await deliverEvents()

        sends.begin()
        tor.setEnabled(false)
        XCTAssertEqual(tor.status, .off)
        XCTAssertNil(TorNetwork.liveProxy)
        XCTAssertEqual(route, .direct, "The route changes at once")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(engines[0].network, [], "The send's tor stream stays open")

        sends.end()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(engines[0].network, [false])
    }

    func testToggleOnAgainDuringASendLeavesTheNetworkOn() async throws {
        let sends = SendsInFlight()
        let tor = makeTor(sends: sends)
        tor.setEnabled(true)
        engines[0].send(.ready(Self.proxy(53_742)))
        await deliverEvents()

        sends.begin()
        tor.setEnabled(false)
        tor.setEnabled(true)
        sends.end()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(engines[0].network, [true], "The late network-off of the earlier stop is dropped")
        XCTAssertEqual(tor.status, .connecting(progress: 0))
    }

    func testASendThatDoesNotEndInTimeStillTurnsTheNetworkOff() async throws {
        let sends = SendsInFlight()
        let tor = makeTor(sends: sends, sendWaitLimit: .milliseconds(200))
        tor.setEnabled(true)
        engines[0].send(.ready(Self.proxy(53_743)))
        await deliverEvents()

        sends.begin()
        tor.setEnabled(false)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(engines[0].network, [false])
        sends.end()
    }

    func testToggleOffWithNoSendTurnsTheNetworkOffAtOnce() async {
        let tor = makeTor(sends: SendsInFlight())
        tor.setEnabled(true)
        engines[0].send(.ready(Self.proxy(53_744)))
        await deliverEvents()
        tor.setEnabled(false)
        XCTAssertEqual(engines[0].network, [false])
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [TorEngineEvent] = []
    var all: [TorEngineEvent] { lock.withLock { events } }
    var readyCount: Int { all.filter { if case .ready = $0 { true } else { false } }.count }
    func append(_ event: TorEngineEvent) { lock.withLock { events.append(event) } }
}

/// A control port that answers as tor does: bootstrap 100, the circuit
/// the test sets, and a SOCKS listener. `hold` keeps the replies until
/// `releaseHeld`; `holdListener` keeps only the listener reply.
/// `circuits` sets the circuit-status list; nil gives one BUILT GENERAL
/// circuit while `circuit` is true. `stuck` lists only circuits with no
/// exit until the next network off, as tor after its main guards were
/// marked down.
private final class FakeTorControl: TorControlChannel, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [String] = []
    private var held: [(TorControlMessage, ReplyHandler)] = []
    private var _circuit = false
    private var _hold = false
    private var _holdListener = false
    private var _circuits: [String]?
    private var _stuck = false

    var circuits: [String]? {
        get { lock.withLock { _circuits } }
        set { lock.withLock { _circuits = newValue } }
    }
    var stuck: Bool {
        get { lock.withLock { _stuck } }
        set { lock.withLock { _stuck = newValue } }
    }

    var circuit: Bool {
        get { lock.withLock { _circuit } }
        set { lock.withLock { _circuit = newValue } }
    }
    var hold: Bool {
        get { lock.withLock { _hold } }
        set { lock.withLock { _hold = newValue } }
    }
    var holdListener: Bool {
        get { lock.withLock { _holdListener } }
        set { lock.withLock { _holdListener = newValue } }
    }
    var commands: [String] { lock.withLock { sent } }
    var heldCount: Int { lock.withLock { held.count } }
    func count(_ command: String) -> Int { commands.filter { $0 == command }.count }

    func send(_ command: String, reply: @escaping ReplyHandler) {
        let answer: TorControlMessage? = lock.withLock {
            sent.append(command)
            let message: TorControlMessage
            switch command {
            case "GETINFO status/bootstrap-phase":
                message = TorControlMessage(code: 250, lines: [#"status/bootstrap-phase=NOTICE BOOTSTRAP PROGRESS=100 TAG=done SUMMARY="Done""#, "OK"])
            case "GETINFO status/circuit-established":
                message = TorControlMessage(code: 250, lines: ["status/circuit-established=\(_circuit ? 1 : 0)", "OK"])
            case "GETINFO circuit-status":
                let list = _stuck ? BuiltInTorTests.noExit
                    : _circuits ?? (_circuit ? [BuiltInTorTests.builtGeneral] : [])
                message = TorControlMessage(code: 250, lines: list.count == 1
                    ? ["circuit-status=\(list[0])", "OK"] : ["circuit-status="] + list + ["OK"])
            case "SETCONF DisableNetwork=1":
                _stuck = false
                message = TorControlMessage(code: 250, lines: ["OK"])
            case "GETINFO net/listeners/socks":
                message = TorControlMessage(code: 250, lines: [#"net/listeners/socks="127.0.0.1:45678""#, "OK"])
            default:
                message = TorControlMessage(code: 250, lines: ["OK"])
            }
            if _hold || (_holdListener && command == "GETINFO net/listeners/socks") {
                held.append((message, reply))
                return nil
            }
            return message
        }
        if let answer { reply(answer) }
    }

    func releaseHeld() {
        let all = lock.withLock { () -> [(TorControlMessage, ReplyHandler)] in
            defer { held = [] }
            return held
        }
        all.forEach { $0.1($0.0) }
    }
}
