import Foundation
import Network

// MARK: - Route

/// The one route for every connection the app makes. The Tor switch is
/// `torEnabled` in UserDefaults. With it on, the app runs tor itself
/// (`BuiltInTor`), and each connection goes through tor's SOCKS port as
/// SOCKS5, so tor resolves the host names and the device never looks one
/// up. Until tor has bootstrapped, nothing connects: the route is blocked.
/// There is no direct fallback. With Tor off, connections go direct.
///
/// wallet2 reads the same route through `MoneroKit.Node.proxy` and
/// connects with SOCKS4a, which also sends the host name to tor. A route
/// that waits for tor gives wallet2 a proxy that fails to parse, and wallet2
/// then connects nowhere.
enum TorNetwork {
    /// The UserDefaults key of the Tor switch.
    static let enabledKey = "torEnabled"
    /// The key of the Tor setting before built-in Tor: a SOCKS proxy
    /// `host:port`, empty when Tor was off. Read once, for the migration.
    static let legacyProxyKey = "proxyAddress"
    /// The proxy text while Tor is on and tor is not ready. It fails to
    /// parse, so the route is blocked.
    static let notReadyProxyText = "tor-not-ready"
    /// Posted after a change that can change the route: any UserDefaults
    /// change, and built-in tor becoming ready or stopping.
    static let routeInputsDidChange = Notification.Name("one.monero.tor.routeInputsDidChange")

    struct Proxy: Equatable, Sendable {
        let host: String
        let port: NWEndpoint.Port
    }

    enum Route: Equatable, Sendable {
        case direct
        case tor(Proxy)
        /// Tor is on, but tor is not ready: no connection.
        case blocked

        var isTor: Bool { self != .direct }
    }

    enum RouteError: Error, Equatable {
        /// Tor is on and tor is not ready, so there is no proxy to use.
        case proxyInvalid
        /// Tor is on and the target is a local address, which
        /// Network.framework reaches past the proxy.
        case localTarget
        /// The route changed while the request ran.
        case routeChanged
    }

    /// The route for a proxy text: empty is direct, `host:port` is Tor,
    /// anything else is blocked.
    static func route(for proxyText: String?) -> Route {
        let text = (proxyText ?? "").trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return .direct }
        guard let proxy = parseProxy(text) else { return .blocked }
        return .tor(proxy)
    }

    /// The proxy text for the Tor switch and tor's SOCKS proxy: empty with
    /// Tor off, `notReadyProxyText` until tor is ready, then `host:port`.
    static func proxyText(enabled: Bool, live: Proxy?) -> String {
        guard enabled else { return "" }
        guard let live else { return notReadyProxyText }
        let host = live.host.contains(":") ? "[\(live.host)]" : live.host
        return "\(host):\(live.port.rawValue)"
    }

    /// The route for the Tor switch and tor's SOCKS proxy.
    static func route(enabled: Bool, live: Proxy?) -> Route {
        route(for: proxyText(enabled: enabled, live: live))
    }

    /// The proxy text for the saved Tor switch. `readable` is false while
    /// the saved switch cannot be read: before the first unlock after a
    /// restart UserDefaults reads as empty, so the switch reads "off". That
    /// is not the user's Tor off. The text is then `notReadyProxyText`, and
    /// nothing connects until the switch can be read. A switch that reads
    /// "on" was read.
    static func proxyText(enabled: Bool, readable: Bool, live: Proxy?) -> String {
        guard enabled || readable else { return notReadyProxyText }
        return proxyText(enabled: enabled, live: live)
    }

    /// The route for the saved Tor switch and tor's SOCKS proxy.
    static func route(enabled: Bool, readable: Bool, live: Proxy?) -> Route {
        route(for: proxyText(enabled: enabled, readable: readable, live: live))
    }

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    /// The proxy text every connection uses now. wallet2 gets this text.
    /// `readable`: UserDefaults can be read (`ProtectedData`).
    static func proxyText(_ defaults: UserDefaults = .standard,
                          readable: Bool = ProtectedData.shared.isAvailable) -> String {
        proxyText(enabled: isEnabled(defaults), readable: readable, live: liveProxy)
    }

    /// The route for the Tor switch now. While the switch cannot be read,
    /// the route is blocked, never direct.
    static func currentRoute(_ defaults: UserDefaults = .standard,
                             readable: Bool = ProtectedData.shared.isAvailable) -> Route {
        route(for: proxyText(defaults, readable: readable))
    }

    /// Moves the Tor setting from before built-in Tor: a saved proxy (Tor
    /// on) turns the switch on, and no proxy leaves it off. Runs once: a
    /// saved switch is never changed. The old setting stays as it is, so an
    /// older build still finds it. True when it saved the switch.
    @discardableResult
    static func migrateLegacySetting(_ defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: enabledKey) == nil else { return false }
        let legacy = (defaults.string(forKey: legacyProxyKey) ?? "").trimmingCharacters(in: .whitespaces)
        defaults.set(!legacy.isEmpty, forKey: enabledKey)
        return true
    }

    // MARK: Built-in tor's proxy

    private static let live = LiveProxy()

    /// Built-in tor's SOCKS proxy once tor has bootstrapped, else nil.
    /// Only in memory, so a new launch never finds the port of an old one.
    static var liveProxy: Proxy? { live.value }

    /// Set by `BuiltInTor` when tor is ready (the proxy) and when it stops
    /// or dies (nil). A change posts `routeInputsDidChange`.
    static func setLiveProxy(_ proxy: Proxy?) {
        if live.set(proxy) {
            NotificationCenter.default.post(name: routeInputsDidChange, object: nil)
        }
    }

    private final class LiveProxy: @unchecked Sendable {
        private let lock = NSLock()
        private var proxy: Proxy?
        var value: Proxy? { lock.withLock { proxy } }
        /// True when the value changed.
        func set(_ new: Proxy?) -> Bool {
            lock.withLock {
                defer { proxy = new }
                return proxy != new
            }
        }
    }

    /// `host:port`, split at the last `:`. A bracketed IPv6 host loses its
    /// brackets. Nil when it fails to parse.
    static func parseProxy(_ raw: String) -> Proxy? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard let colon = text.lastIndex(of: ":") else { return nil }
        var host = String(text[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        let portText = text[text.index(after: colon)...]
        guard !host.isEmpty,
              portText.allSatisfy(\.isASCII), portText.allSatisfy(\.isNumber),
              let value = UInt16(portText), value > 0,
              let port = NWEndpoint.Port(rawValue: value) else { return nil }
        return Proxy(host: host, port: port)
    }

    /// SOCKS5 through `proxy`, with no failover to a direct connection.
    static func proxyConfiguration(for proxy: Proxy) -> ProxyConfiguration {
        var configuration = ProxyConfiguration(
            socksv5Proxy: .hostPort(host: NWEndpoint.Host(proxy.host), port: proxy.port)
        )
        configuration.allowFailover = false
        return configuration
    }

    /// Puts the route on a session configuration. Throws for a blocked route.
    static func apply(_ route: Route, to configuration: URLSessionConfiguration) throws {
        switch route {
        case .direct:
            configuration.proxyConfigurations = []
        case .tor(let proxy):
            configuration.proxyConfigurations = [proxyConfiguration(for: proxy)]
        case .blocked:
            throw RouteError.proxyInvalid
        }
    }

    /// Puts the route on connection parameters. Throws for a blocked route.
    static func apply(_ route: Route, to parameters: NWParameters, description: String) throws {
        switch route {
        case .direct:
            return
        case .tor(let proxy):
            let context = NWParameters.PrivacyContext(description: description)
            context.proxyConfigurations = [proxyConfiguration(for: proxy)]
            parameters.setPrivacyContext(context)
        case .blocked:
            throw RouteError.proxyInvalid
        }
    }

    /// True when a connection to `host` must not start on `route`.
    /// Network.framework connects to some local addresses directly, past
    /// the proxy, even with failover off. So with Tor on, no connection goes
    /// to a non-public IP address. A host name always goes to the proxy.
    static func blocksTarget(host: String, on route: Route) -> Bool {
        route.isTor && NodeLoginProbe.isNonPublicAddress(host)
    }

    /// Calls `block` after each change that can change the route. Pass the
    /// token to `NotificationCenter.default.removeObserver(_:)` when done.
    static func observeRouteInputs(_ block: @escaping @Sendable () -> Void) -> NSObjectProtocol {
        _ = defaultsForwarder
        return NotificationCenter.default.addObserver(forName: routeInputsDidChange,
                                                      object: nil, queue: nil) { _ in block() }
    }

    /// Posts `routeInputsDidChange` after each UserDefaults change.
    private static let defaultsForwarder: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: UserDefaults.didChangeNotification, object: nil, queue: nil
    ) { _ in
        NotificationCenter.default.post(name: routeInputsDidChange, object: nil)
    }

    /// Calls `handler` once the route that `current` gives differs from
    /// `route`. It checks after each change of the Tor switch or of tor's
    /// state. Pass the token to `NotificationCenter.default.removeObserver(_:)`
    /// when done.
    static func onRouteChange(from route: Route,
                              current: @escaping @Sendable () -> Route = { TorNetwork.currentRoute() },
                              _ handler: @escaping @Sendable () -> Void) -> NSObjectProtocol {
        let fired = FiredOnce()
        return observeRouteInputs {
            if current() != route, fired.fire() { handler() }
        }
    }

    private final class FiredOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        /// True on the first call only.
        func fire() -> Bool {
            lock.withLock {
                defer { done = true }
                return !done
            }
        }
    }
}

// MARK: - Session

/// A URLSession that follows the Tor route. Each request reads the route
/// first. A route change invalidates the session of the old route and
/// cancels its requests, so no direct session outlives a switch to Tor, and
/// a response that arrives after a route change is dropped.
final class TorURLSession: @unchecked Sendable {
    /// For plain requests: the default configuration, as `URLSession.shared` has.
    static let shared = TorURLSession()

    private let lock = NSLock()
    private let makeConfiguration: @Sendable () -> URLSessionConfiguration
    private let delegate: URLSessionDelegate?
    private let routeProvider: @Sendable () -> TorNetwork.Route
    private var session: URLSession?
    private var sessionRoute: TorNetwork.Route?
    private var observer: NSObjectProtocol?

    init(configuration: @escaping @Sendable () -> URLSessionConfiguration = { .default },
         delegate: URLSessionDelegate? = nil,
         route: @escaping @Sendable () -> TorNetwork.Route = { TorNetwork.currentRoute() }) {
        makeConfiguration = configuration
        self.delegate = delegate
        routeProvider = route
        observer = TorNetwork.observeRouteInputs { [weak self] in
            self?.dropSessionIfRouteChanged()
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        session?.invalidateAndCancel()
    }

    /// The route a new request takes now.
    var route: TorNetwork.Route { routeProvider() }

    /// The session for `route`. A session made for another route is
    /// invalidated first. Throws for a blocked route, and makes no session.
    func session(for route: TorNetwork.Route) throws -> URLSession {
        try lock.withLock {
            if let session, sessionRoute == route { return session }
            session?.invalidateAndCancel()
            session = nil
            sessionRoute = nil
            let configuration = makeConfiguration()
            try TorNetwork.apply(route, to: configuration)
            let made = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            session = made
            sessionRoute = route
            return made
        }
    }

    /// Ends the session of an old route, and every request in it.
    func dropSessionIfRouteChanged() {
        let current = routeProvider()
        lock.withLock {
            guard let old = session, sessionRoute != current else { return }
            old.invalidateAndCancel()
            session = nil
            sessionRoute = nil
        }
    }

    /// Checks the target, then gives the session for the current route.
    private func prepare(_ request: URLRequest) throws -> (URLSession, TorNetwork.Route) {
        let route = routeProvider()
        if let host = request.url?.host, TorNetwork.blocksTarget(host: host, on: route) {
            throw TorNetwork.RouteError.localTarget
        }
        return (try session(for: route), route)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (session, route) = try prepare(request)
        let result = try await session.data(for: request)
        guard routeProvider() == route else { throw TorNetwork.RouteError.routeChanged }
        return result
    }

    func data(from url: URL) async throws -> (Data, URLResponse) {
        try await data(for: URLRequest(url: url))
    }

    /// The completion form. When the route allows no connection, it returns
    /// nil and calls `completion` with the error at once.
    @discardableResult
    func dataTask(with request: URLRequest,
                  completion: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask? {
        let session: URLSession
        let route: TorNetwork.Route
        do {
            (session, route) = try prepare(request)
        } catch {
            completion(nil, nil, error)
            return nil
        }
        let task = session.dataTask(with: request) { [routeProvider] data, response, error in
            if error == nil, routeProvider() != route {
                completion(nil, nil, TorNetwork.RouteError.routeChanged)
            } else {
                completion(data, response, error)
            }
        }
        task.resume()
        return task
    }
}
