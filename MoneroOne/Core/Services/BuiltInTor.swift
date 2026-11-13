import CTor
import Darwin
import Foundation
import os

private let torLogger = Logger(subsystem: "one.monero.MoneroOne", category: "Tor")

// MARK: - Configuration

/// The command line of built-in tor.
enum BuiltInTorConfig {
    /// The SOCKS listener: 127.0.0.1, at a free port that the system picks
    /// at each start. So it is never 9050, the port of a system tor.
    static let socksPort = "127.0.0.1:auto"

    /// The torrc in the app bundle. It sets nothing.
    static let torrcResource = "torrc"

    /// The path of `torrcResource`. Read-only, and signed with the app.
    static func bundledTorrc(in bundle: Bundle = .main) throws -> String {
        guard let path = bundle.path(forResource: torrcResource, ofType: nil) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return path
    }

    /// The arguments for `tor_run_main`. `ipv6Only` is true on a network
    /// with no IPv4 address (NAT64, as App Review uses). `torrc` is the
    /// bundled torrc: with no `-f`, tor reads `~/.torrc`, and HOME is the
    /// app container, which another app that escapes its sandbox can
    /// write. The defaults file is the same empty one.
    static func arguments(dataDirectory: String, ipv6Only: Bool, torrc: String) -> [String] {
        var arguments = [
            "tor",
            "-f", torrc,
            "--defaults-torrc", torrc,
            "--ignore-missing-torrc",
            "--DataDirectory", dataDirectory,
            "--SocksPort", socksPort,
            // No control port. The app controls tor through the socket of
            // tor_main_configuration_setup_control_socket, which only this
            // process holds. Tor exits when that socket closes.
            "--ControlPort", "0",
            "--ClientOnly", "1",
            "--AvoidDiskWrites", "1",
            "--ReducedConnectionPadding", "1",
            // A tor that was idle at its last exit starts dormant and waits
            // for a request. No request comes before tor is ready, so it
            // would wait forever.
            "--DormantCanceledByStartup", "1",
            "--DisableDebuggerAttachment", "0",
            "--ClientUseIPv6", "1",
            // stdout only: tor writes no log file.
            "--Log", "notice stdout",
        ]
        if ipv6Only {
            arguments += ["--ClientUseIPv4", "0", "--ClientPreferIPv6ORPort", "1"]
        }
        return arguments
    }

    /// True when an interface has a global IPv6 address and no interface
    /// has an IPv4 address. Loopback and link-local addresses do not count.
    static func networkIsIPv6Only() -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return false }
        defer { freeifaddrs(list) }
        var hasIPv4 = false
        var hasIPv6 = false
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let address = entry.pointee.ifa_addr else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                // IPv4 link-local addresses (169.254/16) do not count.
                if UInt32(bigEndian: ipv4) >> 16 != 0xA9FE { hasIPv4 = true }
            case AF_INET6:
                let first = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr.__u6_addr.__u6_addr8.0 }
                // fe80::/10 is link-local; 2000::/3 is global unicast.
                if first & 0xE0 == 0x20 { hasIPv6 = true }
            default:
                break
            }
        }
        return hasIPv6 && !hasIPv4
    }

    /// Tor's data folder: Application Support/Tor, owner only, not in
    /// backups. It keeps the consensus between launches, so a later start
    /// is faster.
    static func dataDirectory() throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        var directory = support.appendingPathComponent("Tor", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Tor refuses a data folder that others can read.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return directory
    }
}

// MARK: - Control protocol

/// One bootstrap status of tor.
struct TorBootstrap: Equatable, Sendable {
    let progress: Int
    let tag: String
    let isWarning: Bool
}

/// One reply or event of tor's control protocol.
struct TorControlMessage: Equatable, Sendable {
    /// The status code, such as 250 (OK) or 650 (an event).
    let code: Int
    /// Each line without its code and separator. A data block gives one
    /// line for each line of data.
    let lines: [String]

    var isEvent: Bool { code / 100 == 6 }
}

enum TorControl {
    /// The bootstrap status in a `status/bootstrap-phase` reply or a
    /// `STATUS_CLIENT` event, such as
    /// `NOTICE BOOTSTRAP PROGRESS=85 TAG=ap_conn_done SUMMARY="..."`.
    static func bootstrap(from line: String) -> TorBootstrap? {
        let words = line.split(separator: " ")
        guard let index = words.firstIndex(of: "BOOTSTRAP"), index > words.startIndex else { return nil }
        let isWarning = words[index - 1].hasSuffix("WARN")
        var progress: Int?
        var tag = ""
        for word in words[(index + 1)...] {
            if word.hasPrefix("PROGRESS=") {
                progress = Int(word.dropFirst("PROGRESS=".count))
            } else if word.hasPrefix("TAG=") {
                tag = String(word.dropFirst("TAG=".count))
            }
        }
        guard let progress, (0...100).contains(progress) else { return nil }
        return TorBootstrap(progress: progress, tag: tag, isWarning: isWarning)
    }

    /// The SOCKS proxy in a `net/listeners/socks` reply, such as
    /// `net/listeners/socks="127.0.0.1:53721"`. Only a listener on
    /// 127.0.0.1 counts, and never port 9050.
    static func socksProxy(fromListeners line: String) -> TorNetwork.Proxy? {
        guard let equals = line.firstIndex(of: "=") else { return nil }
        let quote = CharacterSet(charactersIn: "\"")
        for value in line[line.index(after: equals)...].split(separator: " ") {
            let text = value.trimmingCharacters(in: quote)
            if let proxy = TorNetwork.parseProxy(text), proxy.host == "127.0.0.1",
               proxy.port.rawValue != 0, proxy.port.rawValue != 9050 {
                return proxy
            }
        }
        return nil
    }

    /// True only for the reply `status/circuit-established=1`: tor has a
    /// working circuit now.
    static func circuitEstablished(from line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces) == "status/circuit-established=1"
    }

    /// True when the lines of tor's reply to `GETINFO circuit-status` have
    /// an open (BUILT) circuit to an exit: purpose GENERAL or a linked
    /// conflux set, and not an internal or one-hop circuit. Onion-service
    /// circuits, circuits that wait for a better guard (GUARD_WAIT) and
    /// circuits still in their build do not count. Tor sends one circuit as
    /// `circuit-status=<circuit>`, and more as a data block that starts
    /// with `circuit-status=`.
    static func exitCircuitOpen(inCircuitStatus lines: [String]) -> Bool {
        lines.contains { line in
            var text = Substring(line.trimmingCharacters(in: .whitespaces))
            if text.hasPrefix("circuit-status=") { text = text.dropFirst("circuit-status=".count) }
            let fields = text.split(separator: " ")
            guard fields.count >= 3, fields[1] == "BUILT" else { return false }
            return fields.contains { $0 == "PURPOSE=GENERAL" || $0 == "PURPOSE=CONFLUX_LINKED" }
                && !fields.contains { $0.hasPrefix("BUILD_FLAGS=") && ($0.contains("IS_INTERNAL") || $0.contains("ONEHOP_TUNNEL")) }
        }
    }

    /// The ids of the circuits in tor's reply to `GETINFO circuit-status`
    /// that carry the streams to `onion` (with or without ".onion"):
    /// purpose HS_CLIENT_REND, state HSCR_JOINED, REND_QUERY the onion.
    /// Circuits still being set up (HSCR_CONNECTING, HSCR_ESTABLISHED_*) are
    /// not listed: they end or join by themselves.
    static func joinedRendCircuits(inCircuitStatus lines: [String], onion: String) -> [String] {
        var query = onion.trimmingCharacters(in: .whitespaces).lowercased()
        if query.hasSuffix(".onion") { query.removeLast(".onion".count) }
        guard !query.isEmpty else { return [] }
        return lines.compactMap { line in
            var text = Substring(line.trimmingCharacters(in: .whitespaces))
            if text.hasPrefix("circuit-status=") { text = text.dropFirst("circuit-status=".count) }
            let fields = text.split(separator: " ")
            guard fields.count >= 3, fields[0].allSatisfy({ $0.isASCII && $0.isNumber }),
                  fields.contains("PURPOSE=HS_CLIENT_REND"), fields.contains("HS_STATE=HSCR_JOINED"),
                  fields.contains(where: { $0.lowercased() == "rend_query=\(query)" }) else { return nil }
            return String(fields[0])
        }
    }
}

/// Splits the bytes of a control connection into replies and events.
struct TorControlParser {
    private var buffer = Data()
    private var lines: [String] = []
    private var inDataBlock = false

    mutating func feed(_ data: Data) -> [TorControlMessage] {
        buffer.append(data)
        var messages: [TorControlMessage] = []
        let crlf = Data("\r\n".utf8)
        while let end = buffer.firstRange(of: crlf) {
            let line = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex..<end.upperBound)
            if inDataBlock {
                if line == "." {
                    inDataBlock = false
                } else {
                    lines.append(line.hasPrefix(".") ? String(line.dropFirst()) : line)
                }
                continue
            }
            guard line.count >= 4, let code = Int(line.prefix(3)) else { continue }
            let separator = line[line.index(line.startIndex, offsetBy: 3)]
            lines.append(String(line.dropFirst(4)))
            switch separator {
            case "+":
                inDataBlock = true
            case " ":
                messages.append(TorControlMessage(code: code, lines: lines))
                lines = []
            default:
                break
            }
        }
        return messages
    }
}

/// Sends commands to tor's control port. Tests use a fake.
protocol TorControlChannel: AnyObject, Sendable {
    /// Gets the reply, or nil when the connection closed first.
    typealias ReplyHandler = @Sendable (TorControlMessage?) -> Void

    /// Sends one command. Replies come in the order of the commands.
    func send(_ command: String, reply: @escaping ReplyHandler)
}

extension TorControlChannel {
    func send(_ command: String) { send(command) { _ in } }
}

/// The owning control connection to built-in tor. A reader thread reads
/// replies and events. Replies come in the order of the commands. It stays
/// open while the app runs: tor exits when it closes.
final class TorControlConnection: TorControlChannel, @unchecked Sendable {

    private let fd: Int32
    private let onEvent: @Sendable (TorControlMessage) -> Void
    private let lock = NSLock()
    private var handlers: [ReplyHandler] = []
    private var closed = false

    init(fd: Int32, onEvent: @escaping @Sendable (TorControlMessage) -> Void) {
        self.fd = fd
        self.onEvent = onEvent
        // A write after tor exits must fail, not stop the app with SIGPIPE.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    func open() {
        let thread = Thread { [self] in readLoop() }
        thread.name = "one.monero.tor.control"
        thread.start()
    }

    func send(_ command: String, reply: @escaping ReplyHandler) {
        let bytes = Array((command + "\r\n").utf8)
        lock.lock()
        guard !closed else {
            lock.unlock()
            reply(nil)
            return
        }
        handlers.append(reply)
        if !writeAll(bytes) {
            // The reader then sees the end and fails the handlers.
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        lock.unlock()
    }

    private func writeAll(_ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + offset, bytes.count - offset) }
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += written
        }
        return true
    }

    private func readLoop() {
        var parser = TorControlParser()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            if count <= 0 { break }
            for message in parser.feed(Data(chunk[0..<count])) {
                if message.isEvent {
                    onEvent(message)
                } else {
                    lock.lock()
                    let handler = handlers.isEmpty ? nil : handlers.removeFirst()
                    lock.unlock()
                    handler?(message)
                }
            }
        }
        lock.lock()
        closed = true
        let pending = handlers
        handlers = []
        lock.unlock()
        Darwin.close(fd)
        pending.forEach { $0(nil) }
    }
}

// MARK: - Engine

enum TorEngineEvent: Equatable, Sendable {
    case bootstrap(TorBootstrap)
    /// Bootstrap is done. The SOCKS proxy, or nil when tor has no
    /// listener on 127.0.0.1.
    case ready(TorNetwork.Proxy?)
    /// `tor_run_main` returned: tor died.
    case exited(Int32)
}

/// Runs the one tor of the process. Tests use a fake.
///
/// Tor never exits on purpose. When `tor_run_main` returns, tor frees its
/// locks while its worker threads still run, and a worker then aborts the
/// app (`tor_mutex_acquire`, seen in BuiltInTorTests). So Tor off turns
/// tor's network off (DisableNetwork) and tor stays in memory.
protocol TorEngine: AnyObject {
    /// Starts tor with its network on. `handler` gets each event, on any
    /// thread. False when tor did not start; then no event comes.
    func start(arguments: [String], handler: @escaping @Sendable (TorEngineEvent) -> Void) -> Bool
    /// Turns tor's network on or off. Tor closes its SOCKS listener and
    /// every connection while it is off. After on, the bootstrap status
    /// follows, and `.ready` with the SOCKS port once tor has a circuit.
    func setNetwork(enabled: Bool)
    /// Closes tor's joined circuits to `onion`
    /// (`TorControl.joinedRendCircuits`), or only those of them in `only`.
    /// `done` gets the ids of all the joined circuits and how many tor closed.
    func closeJoinedRendCircuits(to onion: String, only: Set<String>?,
                                 done: @escaping @Sendable (_ joined: [String], _ closed: Int) -> Void)
}

/// Tor in this process, through the tor_api.h functions of TorKit.
///
/// `.ready` needs bootstrap 100, a circuit (`status/circuit-established`)
/// and an open exit circuit (`circuit-status`). Tor's bootstrap stays at
/// 100 after its network was off and on: only the circuit shows that tor
/// works again. Tor clears it when its network goes off and sets it once it
/// has built a new circuit, an onion-service circuit too. So it alone can
/// say yes while no wallet connection can go out: when tor's first
/// connections after on fail, tor marks its main guards down and holds
/// every exit circuit behind the open onion-service circuit (Android, F2).
/// With no exit circuit `nudgeAfter` after network on, tor's network goes
/// off and on once more, as a user toggle does, and again after each
/// further `nudgeAfter`. Off closes every circuit, so tor starts again.
final class EmbeddedTorEngine: TorEngine, @unchecked Sendable {
    /// The time between two circuit checks.
    static let circuitPoll: Duration = .milliseconds(500)
    /// After this long with no exit circuit, tor's network goes off and on
    /// again. A slow guard, or main guards marked down after failed first
    /// connections, can otherwise hold tor without one for minutes.
    static let nudgeAfter: Duration = .seconds(30)

    private let circuitPoll: Duration
    private let nudgeAfter: Duration
    private let lock = NSLock()
    private var control: TorControlChannel?
    private var handler: (@Sendable (TorEngineEvent) -> Void)?
    /// Changes at each network change. A reply to a question asked before
    /// the change is dropped.
    private var epoch = 0
    /// The circuit checks of this epoch began.
    private var checkingCircuit = false
    /// The network on, or the last nudge: the next nudge counts from here.
    private var lastTry = ContinuousClock.now

    init(circuitPoll: Duration = EmbeddedTorEngine.circuitPoll,
         nudgeAfter: Duration = EmbeddedTorEngine.nudgeAfter) {
        self.circuitPoll = circuitPoll
        self.nudgeAfter = nudgeAfter
    }

    /// Only one tor can run in a process, and only once: after
    /// `tor_run_main` returns, tor's freed state makes a second run unsafe.
    /// So this stays true after tor exits, and tor starts again only at the
    /// next launch.
    private static let processLock = NSLock()
    private static var processHasTor = false

    /// The version of the linked tor, such as "tor 0.4.9.14".
    static var version: String { String(cString: tor_api_get_provider_version()) }

    func start(arguments: [String], handler: @escaping @Sendable (TorEngineEvent) -> Void) -> Bool {
        let claimed = Self.processLock.withLock {
            guard !Self.processHasTor else { return false }
            Self.processHasTor = true
            return true
        }
        guard claimed else { return false }
        guard let configuration = tor_main_configuration_new() else {
            Self.processLock.withLock { Self.processHasTor = false }
            return false
        }
        let argv = TorArgv(arguments)
        let run = TorRun(configuration: configuration, argv: argv)
        let fd = tor_main_configuration_set_command_line(configuration, argv.count, argv.pointer) == 0
            ? tor_main_configuration_setup_control_socket(configuration)
            : INVALID_TOR_CONTROL_SOCKET
        guard fd != INVALID_TOR_CONTROL_SOCKET else {
            run.free()
            Self.processLock.withLock { Self.processHasTor = false }
            return false
        }
        let control = TorControlConnection(fd: fd) { [weak self] message in
            self?.handleEvent(message)
        }
        attach(control: control, handler: handler)

        let thread = Thread {
            let code = tor_run_main(run.configuration)
            // Tor reads its arguments until it returns. processHasTor stays
            // true: tor never runs twice in a process.
            run.free()
            handler(.exited(code))
        }
        thread.name = "one.monero.tor"
        thread.stackSize = 4 << 20
        thread.qualityOfService = .userInitiated
        thread.start()

        control.open()
        control.send("SETEVENTS STATUS_CLIENT")
        askBootstrapPhase()
        return true
    }

    /// Takes the control connection and the event handler. `start` calls
    /// it; tests call it with a fake connection.
    func attach(control: TorControlChannel, handler: @escaping @Sendable (TorEngineEvent) -> Void) {
        lock.withLock {
            self.control = control
            self.handler = handler
            lastTry = .now
        }
    }

    /// An event on the control connection, such as a STATUS_CLIENT
    /// bootstrap status.
    func handleEvent(_ message: TorControlMessage) {
        guard let line = message.lines.first, let bootstrap = TorControl.bootstrap(from: line) else { return }
        report(bootstrap, epoch: lock.withLock { epoch })
    }

    func setNetwork(enabled: Bool) {
        let control: TorControlChannel? = lock.withLock {
            epoch += 1
            checkingCircuit = false
            if enabled { lastTry = .now }
            return self.control
        }
        control?.send("SETCONF DisableNetwork=\(enabled ? 0 : 1)")
        if enabled { askBootstrapPhase() }
    }

    /// The first line of tor's reply to `GETINFO key`, or nil.
    func getInfo(_ key: String, reply: @escaping @Sendable (String?) -> Void) {
        getInfoLines(key) { reply($0?.first) }
    }

    /// Every line of tor's reply to `GETINFO key`, or nil.
    func getInfoLines(_ key: String, reply: @escaping @Sendable ([String]?) -> Void) {
        let control = lock.withLock { self.control }
        guard let control else { return reply(nil) }
        control.send("GETINFO \(key)") { message in
            reply(message.flatMap { $0.code == 250 ? $0.lines : nil })
        }
    }

    func closeJoinedRendCircuits(to onion: String, only: Set<String>?,
                                 done: @escaping @Sendable (_ joined: [String], _ closed: Int) -> Void) {
        guard let control = lock.withLock({ self.control }) else { return done([], 0) }
        control.send("GETINFO circuit-status") { reply in
            let joined = reply.map { $0.code == 250 ? TorControl.joinedRendCircuits(inCircuitStatus: $0.lines, onion: onion) : [] } ?? []
            let ids = joined.filter { only?.contains($0) ?? true }
            guard let last = ids.last else { return done(joined, 0) }
            let closed = OSAllocatedUnfairLock(initialState: 0)
            // Replies come in the order of the commands: the last one ends it.
            for id in ids {
                control.send("CLOSECIRCUIT \(id)") { reply in
                    let count = closed.withLock { count in
                        if reply?.code == 250 { count += 1 }
                        return count
                    }
                    if id == last { done(joined, count) }
                }
            }
        }
    }

    func askBootstrapPhase() {
        let (control, epoch) = lock.withLock { (self.control, self.epoch) }
        control?.send("GETINFO status/bootstrap-phase") { [weak self] reply in
            guard let reply, reply.code == 250, let line = reply.lines.first,
                  let bootstrap = TorControl.bootstrap(from: line) else { return }
            self?.report(bootstrap, epoch: epoch)
        }
    }

    private func report(_ bootstrap: TorBootstrap, epoch: Int) {
        let state: (check: Bool, handler: (@Sendable (TorEngineEvent) -> Void)?)? = lock.withLock {
            guard epoch == self.epoch else { return nil }
            guard bootstrap.progress == 100, !checkingCircuit else { return (false, handler) }
            checkingCircuit = true
            return (true, handler)
        }
        guard let state, let handler = state.handler else { return }
        handler(.bootstrap(bootstrap))
        if state.check { checkCircuit(epoch: epoch) }
    }

    /// Asks tor for its circuit and an open exit circuit until it has
    /// both, then for its SOCKS listener. It stops when the network changes
    /// (a new epoch).
    private func checkCircuit(epoch: Int) {
        guard let control = lock.withLock({ epoch == self.epoch ? self.control : nil }) else { return }
        control.send("GETINFO status/circuit-established") { [weak self] reply in
            // Nil: the connection closed, and `.exited` follows.
            guard let self, let reply else { return }
            if reply.code == 250, let line = reply.lines.first, TorControl.circuitEstablished(from: line) {
                checkExitCircuit(epoch: epoch)
            } else {
                waitForCircuit(epoch: epoch)
            }
        }
    }

    /// Circuit-established is 1. Ready also needs an open circuit that can
    /// carry the wallet's connections out to the internet.
    private func checkExitCircuit(epoch: Int) {
        guard let control = lock.withLock({ epoch == self.epoch ? self.control : nil }) else { return }
        control.send("GETINFO circuit-status") { [weak self] reply in
            guard let self, let reply else { return }
            if reply.code == 250, TorControl.exitCircuitOpen(inCircuitStatus: reply.lines) {
                askForListener(epoch: epoch)
            } else {
                waitForCircuit(epoch: epoch)
            }
        }
    }

    private func waitForCircuit(epoch: Int) {
        let state: (control: TorControlChannel?, waited: Duration?)? = lock.withLock {
            guard epoch == self.epoch else { return nil }
            let waited = lastTry.duration(to: .now)
            guard waited > nudgeAfter else { return (nil, nil) }
            lastTry = .now
            return (control, waited)
        }
        guard let state else { return }
        if let control = state.control, let waited = state.waited {
            let seconds = Double(waited.components.seconds) + Double(waited.components.attoseconds) / 1e18
            DiagnosticLog.shared.log(String(format: "Tor: no exit circuit after %.0f s, network off and on", seconds))
            control.send("SETCONF DisableNetwork=1")
            control.send("SETCONF DisableNetwork=0")
        }
        let poll = circuitPoll.components
        let delay = Double(poll.seconds) + Double(poll.attoseconds) / 1e18
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.checkCircuit(epoch: epoch)
        }
    }

    private func askForListener(epoch: Int) {
        let state: (control: TorControlChannel?, handler: (@Sendable (TorEngineEvent) -> Void)?)? = lock.withLock {
            epoch == self.epoch ? (control, handler) : nil
        }
        guard let state, let control = state.control, let handler = state.handler else { return }
        // Only the port that tor itself reports listening on.
        control.send("GETINFO net/listeners/socks") { [weak self] reply in
            guard let self, lock.withLock({ epoch == self.epoch }) else { return }
            let line = reply.flatMap { $0.code == 250 ? $0.lines.first : nil }
            handler(.ready(line.flatMap(TorControl.socksProxy(fromListeners:))))
        }
    }

    /// The C strings of tor's command line.
    private final class TorArgv: @unchecked Sendable {
        let pointer: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
        let count: Int32

        init(_ arguments: [String]) {
            pointer = .allocate(capacity: arguments.count + 1)
            for (index, argument) in arguments.enumerated() {
                pointer[index] = strdup(argument)
            }
            pointer[arguments.count] = nil
            count = Int32(arguments.count)
        }

        func free() {
            for index in 0..<Int(count) { Darwin.free(pointer[index]) }
            pointer.deallocate()
        }
    }

    private struct TorRun: @unchecked Sendable {
        let configuration: OpaquePointer
        let argv: TorArgv

        func free() {
            tor_main_configuration_free(configuration)
            argv.free()
        }
    }
}

// MARK: - Service

/// Built-in Tor: runs tor in the app while the Tor switch is on. When tor
/// has bootstrapped, `TorNetwork.liveProxy` is its SOCKS port, and every
/// connection goes through it. Before that, and after tor stops, the route
/// is blocked: nothing connects, and nothing goes direct.
///
/// Tor starts the first time the switch is on, and then stays in memory
/// until the app ends (see `TorEngine`). Tor off turns its network off.
@MainActor
final class BuiltInTor: ObservableObject {
    static let shared = BuiltInTor()

    enum Status: Equatable {
        case off
        case connecting(progress: Int)
        case connected
        /// Tor died, or was not ready in time. A running tor keeps trying.
        case failed
    }

    @Published private(set) var status: Status = .off

    /// The time to bootstrap before the status shows the failure.
    static let failAfter: Duration = .seconds(90)

    private let defaults: UserDefaults
    private let failAfter: Duration
    private let arguments: () throws -> [String]
    private let makeEngine: () -> TorEngine
    private let sendsInFlight: SendsInFlight
    private let sendWaitLimit: Duration
    /// False while UserDefaults cannot be read (`ProtectedData`).
    private let switchReadable: () -> Bool

    /// The longest wait for a send in flight before tor's network goes off:
    /// wallet2's own commit timeout (3 min 30 s) and a margin.
    static let sendWaitLimit: Duration = .seconds(240)

    /// The tor of this process, from its start until it dies.
    private var engine: TorEngine?
    /// Tor ran and exited. It cannot run again in this process, so the
    /// status stays failed (fail closed) until the next launch.
    private(set) var exitedForThisLaunch = false
    private var networkOn = false
    /// Changes at each start and at each network change, so a late event
    /// or timer of an earlier one is dropped.
    private var epoch = 0
    private var failTask: Task<Void, Never>?
    private var startedAt: ContinuousClock.Instant?
    private var footprintAtStart: Int?
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    init(defaults: UserDefaults = .standard,
         failAfter: Duration = BuiltInTor.failAfter,
         arguments: @escaping () throws -> [String] = BuiltInTor.defaultArguments,
         makeEngine: @escaping () -> TorEngine = { EmbeddedTorEngine() },
         sendsInFlight: SendsInFlight = .shared,
         sendWaitLimit: Duration = BuiltInTor.sendWaitLimit,
         switchReadable: @escaping () -> Bool = { ProtectedData.shared.isAvailable }) {
        self.defaults = defaults
        self.failAfter = failAfter
        self.arguments = arguments
        self.makeEngine = makeEngine
        self.sendsInFlight = sendsInFlight
        self.sendWaitLimit = sendWaitLimit
        self.switchReadable = switchReadable
    }

    nonisolated static func defaultArguments() throws -> [String] {
        let directory = try BuiltInTorConfig.dataDirectory()
        return BuiltInTorConfig.arguments(dataDirectory: directory.path,
                                          ipv6Only: BuiltInTorConfig.networkIsIPv6Only(),
                                          torrc: try BuiltInTorConfig.bundledTorrc())
    }

    var isEnabled: Bool { TorNetwork.isEnabled(defaults) }

    /// The Tor switch. It saves the switch first, so the route changes
    /// before tor starts or stops.
    func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: TorNetwork.enabledKey)
        sync()
    }

    /// Starts or stops tor to match the switch. A tor that died stays dead
    /// until the next launch. Call it at launch and when the app comes to
    /// the foreground.
    func sync() {
        if isEnabled { start() } else { stop() }
    }

    /// For background work. With the switch on, it starts tor and waits
    /// until tor is ready. True when the work can connect now: Tor is off,
    /// or tor is ready. False when tor is not ready after `timeout`: skip
    /// the work, so it never goes direct. Also false while the switch
    /// reads "off" and cannot be read (before the first unlock after a
    /// restart UserDefaults reads as empty): that is not Tor off.
    func waitUntilReady(timeout: Duration) async -> Bool {
        guard isEnabled else { return switchReadable() }
        sync()
        if status == .connected { return true }
        guard engine != nil else { return false }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            waiters[id] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.resumeWaiter(id, with: false)
            }
        }
    }

    /// The longest wait for tor's answer before a retry goes on without it.
    static let circuitCloseLimit: Duration = .seconds(2)

    /// Before a retry on an onion node (N8). wallet2's streams to the onion
    /// share one SOCKS isolation key, so tor puts them all on one
    /// rendezvous circuit. When that circuit stops carrying data, tor never
    /// retires it: it does not move a late onion stream, and each new stream
    /// renews the circuit's dirty time. So every retry went to the same
    /// stuck circuit until a relaunch. This closes tor's joined circuits to
    /// `onion`, and the retry's stream builds a new one. Only while tor is
    /// ready and no send is in flight: a cut during a commit can hide a send
    /// that the node took. With `only`, it closes only the joined circuits
    /// in it (`WalletManager` picks them). Returns the ids of all the joined
    /// circuits and how many closed, or nil when it did not ask tor or got
    /// no answer.
    func closeJoinedOnionCircuits(to onion: String, only: Set<String>? = nil) async -> CircuitSweep? {
        guard status == .connected, sendsInFlight.isIdle, let engine else { return nil }
        let sweep: CircuitSweep? = await withCheckedContinuation { continuation in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<CircuitSweep?, Never>?>(initialState: continuation)
            let finish: @Sendable (CircuitSweep?) -> Void = { value in
                pending.withLock { $0?.resume(returning: value); $0 = nil }
            }
            engine.closeJoinedRendCircuits(to: onion, only: only) { finish(CircuitSweep(joined: $0, closed: $1)) }
            Task { [limit = Self.circuitCloseLimit] in
                try? await Task.sleep(for: limit)
                finish(nil)
            }
        }
        DiagnosticLog.shared.log(sweep.map { "Tor: closed \($0.closed) of \($0.joined.count) joined circuit(s) to the onion node before the retry" }
                                 ?? "Tor: no answer about the onion circuits, the retry goes on")
        return sweep
    }

    struct CircuitSweep: Equatable, Sendable {
        var joined: [String]
        var closed: Int
    }

    private func start() {
        guard !networkOn else { return }
        if exitedForThisLaunch {
            // Never call tor_run_main twice in a process. Fail closed.
            networkOn = true
            TorNetwork.setLiveProxy(nil)
            status = .failed
            DiagnosticLog.shared.log("Tor: tor exited earlier, no node connects until the next launch")
            resumeWaiters(with: false)
            return
        }
        if let engine {
            beginConnecting()
            engine.setNetwork(enabled: true)
            DiagnosticLog.shared.log("Tor: network on")
            return
        }
        let arguments: [String]
        do {
            arguments = try self.arguments()
        } catch {
            DiagnosticLog.shared.log("Tor: no data folder (\(error.localizedDescription)), no node connects")
            status = .failed
            resumeWaiters(with: false)
            return
        }
        let engine = makeEngine()
        self.engine = engine
        beginConnecting()
        let started = engine.start(arguments: arguments) { [weak self, weak engine] event in
            // FIFO, so events keep their order.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(event, from: engine) }
            }
        }
        guard started else {
            self.engine = nil
            networkOn = false
            failTask?.cancel()
            status = .failed
            DiagnosticLog.shared.log("Tor: tor did not start, no node connects")
            resumeWaiters(with: false)
            return
        }
        DiagnosticLog.shared.log("Tor: starting \(Self.engineVersion(engine))")
    }

    private func beginConnecting() {
        networkOn = true
        epoch += 1
        let epoch = epoch
        status = .connecting(progress: 0)
        startedAt = .now
        footprintAtStart = Self.footprintMB()
        failTask?.cancel()
        failTask = Task { [weak self, failAfter = self.failAfter] in
            try? await Task.sleep(for: failAfter)
            guard !Task.isCancelled else { return }
            self?.bootstrapTimedOut(epoch: epoch)
        }
    }

    private func stop() {
        failTask?.cancel()
        failTask = nil
        TorNetwork.setLiveProxy(nil)
        if networkOn {
            networkOn = false
            epoch += 1
            turnNetworkOffAfterSends(epoch: epoch)
        }
        status = .off
        // Tor is off: the route is direct, as the user chose.
        resumeWaiters(with: true)
    }

    /// Tor's network off cuts every stream at once. A send whose broadcast
    /// runs over tor would then fail after the node may have taken it, and
    /// a retry pays twice. So tor keeps its network until the send ends,
    /// bounded by wallet2's own commit timeout. Nothing new connects through
    /// it meanwhile: the route changed at the stop, and the stopping wallet
    /// opens no new connection (MoneroKit's CommitGate).
    private func turnNetworkOffAfterSends(epoch stopEpoch: Int) {
        guard let engine else { return }
        if sendsInFlight.isIdle {
            engine.setNetwork(enabled: false)
            DiagnosticLog.shared.log("Tor: network off")
            return
        }
        DiagnosticLog.shared.log("Tor: network off once the send in flight ends")
        Task { [weak self, sendsInFlight, sendWaitLimit] in
            let ended = await sendsInFlight.waitUntilIdle(timeout: sendWaitLimit)
            // Tor came on again, or died: its network stays as it is now.
            guard let self, self.epoch == stopEpoch, !self.networkOn, let engine = self.engine else { return }
            engine.setNetwork(enabled: false)
            DiagnosticLog.shared.log(ended ? "Tor: network off" : "Tor: network off, the send did not end in time")
        }
    }

    private func handle(_ event: TorEngineEvent, from source: TorEngine?) {
        guard let source, source === engine else { return }
        if case .exited(let code) = event {
            died(code: code)
            return
        }
        guard networkOn else { return }
        switch event {
        case .bootstrap(let bootstrap):
            torLogger.info("Tor bootstrap \(bootstrap.progress, privacy: .public)% \(bootstrap.tag, privacy: .public)\(bootstrap.isWarning ? " (warning)" : "", privacy: .public)")
            // After a failure the status stays until tor is ready.
            if case .connecting = status, bootstrap.progress < 100 {
                status = .connecting(progress: bootstrap.progress)
            }
        case .ready(let proxy):
            guard let proxy else {
                DiagnosticLog.shared.log("Tor: no SOCKS listener on 127.0.0.1, no node connects")
                status = .failed
                resumeWaiters(with: false)
                return
            }
            failTask?.cancel()
            failTask = nil
            TorNetwork.setLiveProxy(proxy)
            status = .connected
            DiagnosticLog.shared.log("Tor: ready\(readySummary())")
            resumeWaiters(with: true)
        case .exited:
            break
        }
    }

    private func died(code: Int32) {
        engine = nil
        exitedForThisLaunch = true
        failTask?.cancel()
        failTask = nil
        TorNetwork.setLiveProxy(nil)
        if networkOn {
            networkOn = false
            status = .failed
        }
        DiagnosticLog.shared.log("Tor: tor exited (\(code)), no node connects until the next launch")
        resumeWaiters(with: false)
    }

    private func bootstrapTimedOut(epoch: Int) {
        guard epoch == self.epoch, networkOn, status != .connected else { return }
        status = .failed
        DiagnosticLog.shared.log("Tor: not ready after \(failAfter), still trying")
        resumeWaiters(with: false)
    }

    private static func engineVersion(_ engine: TorEngine) -> String {
        engine is EmbeddedTorEngine ? EmbeddedTorEngine.version : "(test)"
    }

    private func resumeWaiters(with value: Bool) {
        let all = waiters
        waiters = [:]
        all.values.forEach { $0.resume(returning: value) }
    }

    private func resumeWaiter(_ id: UUID, with value: Bool) {
        waiters.removeValue(forKey: id)?.resume(returning: value)
    }

    /// " in 4.2 s, memory +38 MB": the bootstrap time and the growth of the
    /// app's memory since the start.
    private func readySummary() -> String {
        var parts: [String] = []
        if let startedAt {
            let elapsed = startedAt.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            parts.append(String(format: "in %.1f s", seconds))
        }
        if let before = footprintAtStart, let now = Self.footprintMB() {
            parts.append("memory \(now - before >= 0 ? "+" : "")\(now - before) MB (\(now) MB)")
        }
        return parts.isEmpty ? "" : " " + parts.joined(separator: ", ")
    }

    /// The app's memory footprint in MB, as Xcode's memory gauge shows it.
    nonisolated static func footprintMB() -> Int? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Int(info.phys_footprint / 1_048_576)
    }
}
