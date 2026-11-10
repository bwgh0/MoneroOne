import Foundation
import MoneroKit

/// What the Keychain keeps for one wallet2 file set (one cache id), next to
/// its password (`KeychainStorage.walletFileRecordService`).
struct WalletFileRecord: Codable, Equatable {
    /// The primary address wallet2 read from the file. Nil until known.
    var primaryAddress: String?
    /// True once the file opens with its Keychain password only. From then
    /// on a file in that folder that opens with the folder name (the
    /// password of builds before 1.1.1) was put there by someone else.
    var rekeyed: Bool
    /// True once `primaryAddress` is the one the wallet's own keys give (the
    /// seed or the view-only address in the Keychain), not the file's alone.
    /// Until then the address is not used for payments: the file can be one
    /// that another app put there before the first 1.1.1 launch.
    var addressChecked = false
}

/// The Keychain records of the wallet files, with a cache in memory.
/// Thread-safe.
final class WalletFileRecords: @unchecked Sendable {
    static let shared = WalletFileRecords()

    private let lock = NSLock()
    private var cache: [String: WalletFileRecord] = [:]

    func read(cacheId: String) -> KeychainStorage.WalletFileRecordRead {
        if let cached = lock.withLock({ cache[cacheId] }) { return .found(cached) }
        let read = KeychainStorage().walletFileRecord(cacheId: cacheId)
        if case .found(let record) = read {
            lock.withLock { cache[cacheId] = record }
        }
        return read
    }

    /// The wallet's primary address as the Keychain keeps it, once checked
    /// against the wallet's keys. Nil when the Keychain has none: the address
    /// is never taken from the app container.
    func primaryAddress(cacheId: String) -> String? {
        guard case .found(let record) = read(cacheId: cacheId), record.addressChecked,
              let address = record.primaryAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
              !address.isEmpty, !NullKeyAddress.isNullKey(address) else { return nil }
        return address
    }

    /// The primary address of `wallet`'s main file (`derivedWalletId`).
    func primaryAddress(of wallet: WalletInfo) -> String? {
        wallet.derivedWalletId.flatMap { primaryAddress(cacheId: $0) }
    }

    /// Saves `record` unless it is there already.
    func save(_ record: WalletFileRecord, cacheId: String) {
        if case .found(let current) = read(cacheId: cacheId), current == record { return }
        do {
            try KeychainStorage().saveWalletFileRecord(record, cacheId: cacheId)
            lock.withLock { cache[cacheId] = record }
        } catch {
            DiagnosticLog.shared.log("Wallet file record not saved: \(error.localizedDescription)")
        }
    }

    /// A Kit opened the file. The address is what wallet2 read: the file's
    /// own when it matched the kept address, else the one the Kit made
    /// again from the wallet's credentials. `matchesKeys`: the Kit checked
    /// it against the wallet's keys (`Kit.openedAddressMatchesCredentials`).
    /// A re-key and a check are never undone.
    func noteOpened(cacheId: String, primaryAddress: String, fileUsesWalletPassword: Bool, matchesKeys: Bool) {
        guard !primaryAddress.isEmpty, !NullKeyAddress.isNullKey(primaryAddress) else { return }
        let current: WalletFileRecord?
        switch read(cacheId: cacheId) {
        case .found(let record): current = record
        case .notFound: current = nil
        case .failed: return
        }
        if matchesKeys, let kept = current?.primaryAddress, kept != primaryAddress {
            // The launch pass read another address from the file than the
            // wallet's keys give: that file was not this wallet's.
            DiagnosticLog.shared.log("Wallet file record: the file's address was not the wallet's own; the address from its keys is kept")
        }
        let checked = matchesKeys || (current?.addressChecked == true && current?.primaryAddress == primaryAddress)
        save(WalletFileRecord(primaryAddress: primaryAddress,
                              rekeyed: (current?.rekeyed ?? false) || fileUsesWalletPassword,
                              addressChecked: checked),
             cacheId: cacheId)
    }

    func forget(cacheId: String) {
        lock.withLock { cache[cacheId] = nil }
    }

    /// What a Kit needs to open `cacheId`: its Keychain password, whether
    /// the folder-name password may still open the file, and the address
    /// the file must open to. `keysGiveAddress`: the Kit holds a seed or a
    /// view-only address, so with no checked address it makes the address
    /// from those, not from the file (`MoneroCore.addressFromCredentials`).
    /// A hardware wallet's Kit gets the file's address as the launch pass
    /// read it. Throws when the Keychain does not answer, so the wallet does
    /// not open with less checking.
    func kitOptions(cacheId: String, keysGiveAddress: Bool) throws -> (password: String, allowLegacyPassword: Bool, expectedPrimaryAddress: String?) {
        let password = try KeychainStorage().walletFilePassword(cacheId: cacheId)
        switch read(cacheId: cacheId) {
        case .found(let record):
            let expected = record.addressChecked || !keysGiveAddress ? record.primaryAddress : nil
            return (password, !record.rekeyed, expected)
        case .notFound:
            return (password, true, nil)
        case .failed:
            throw KeychainError.saveFailed
        }
    }
}

/// Re-keys every wallet2 file set on disk at launch. Builds before 1.1.1
/// encrypted each `.keys` file with its folder name, which another app that
/// reads the container can see. A Kit re-keys the file it opens; this pass
/// does the rest: wallets the user does not open, and payment-link
/// envelopes. It runs on its own queue, one wallet at a time, and never
/// waits: while a Kit has a wallet open (wallet2 runs one at a time), it
/// stops and runs again at the next lock or launch. Each file set is
/// crash-safe and idempotent (see MoneroKit's `WalletFileRekey`), and its
/// Keychain password is saved before its file changes.
final class WalletFileRekeyPass: @unchecked Sendable {
    static let shared = WalletFileRekeyPass()

    struct FileSet: Equatable {
        let cacheId: String
        let networkType: MoneroKit.NetworkType
    }

    enum Outcome: Equatable {
        /// The Keychain record says the file is done: no wallet2 work.
        case skipped
        case ran(WalletFileRekeyResult)
        /// No password or record could be read or made. Next launch.
        case keychainFailed
    }

    private let queue = DispatchQueue(label: "one.monero.MoneroOne.walletFileRekey", qos: .utility)
    private let lock = NSLock()
    private var isQueued = false

    /// Starts a pass after `delay` unless one is queued. `first` (the active
    /// wallet's cache id) goes first. Unit tests call `run` instead.
    func start(first: String? = nil, after delay: TimeInterval = 0) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        let queueIt = lock.withLock {
            guard !isQueued else { return false }
            isQueued = true
            return true
        }
        guard queueIt else { return }
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            lock.withLock { isQueued = false }
            let sets = Self.order(Self.fileSets(), first: first)
            let outcomes = run(sets)
            let done = outcomes.filter {
                if case .ran(.rekeyed) = $0 { return true }
                return false
            }.count
            if done > 0 || outcomes.contains(.ran(.busy)) {
                DiagnosticLog.shared.log("Wallet file rekey: \(done) re-keyed, \(outcomes.count) of \(sets.count) checked")
            }
        }
    }

    /// One pass over `sets`, in order. Stops at the first `.busy`.
    @discardableResult
    func run(_ sets: [FileSet], records: WalletFileRecords = .shared) -> [Outcome] {
        var outcomes: [Outcome] = []
        for set in sets {
            let outcome = autoreleasepool { rekey(set, records: records) }
            outcomes.append(outcome)
            if outcome == .ran(.busy) { break }
        }
        return outcomes
    }

    private func rekey(_ set: FileSet, records: WalletFileRecords) -> Outcome {
        let record: WalletFileRecord?
        switch records.read(cacheId: set.cacheId) {
        case .found(let found): record = found
        case .notFound: record = nil
        case .failed: return .keychainFailed
        }
        if let record, record.rekeyed, record.primaryAddress != nil { return .skipped }
        guard MoneroKit.Kit.walletFileExists(walletId: set.cacheId, networkType: set.networkType) else {
            return .ran(.noWalletFile)
        }

        // The password goes to the Keychain before the file changes.
        let password: String
        do {
            password = try KeychainStorage().walletFilePassword(cacheId: set.cacheId)
        } catch {
            return .keychainFailed
        }
        let result: WalletFileRekeyResult
        do {
            result = try MoneroKit.Kit.rekeyWalletFile(
                walletId: set.cacheId,
                walletPassword: password,
                expectedPrimaryAddress: record?.primaryAddress,
                networkType: set.networkType
            )
        } catch {
            return .ran(.failed)
        }

        switch result {
        case .rekeyed(let address):
            // The file's address stays unchecked until a Kit opens it with
            // the wallet's keys (`WalletFileRecord.addressChecked`).
            records.save(WalletFileRecord(primaryAddress: record?.primaryAddress ?? address, rekeyed: true,
                                          addressChecked: record?.addressChecked ?? false), cacheId: set.cacheId)
        case .alreadyRekeyed(let address):
            records.save(WalletFileRecord(primaryAddress: record?.primaryAddress ?? address, rekeyed: true,
                                          addressChecked: record?.addressChecked ?? false), cacheId: set.cacheId)
        case .noWalletFile, .busy, .deviceWallet, .unreadable, .otherWallet, .failed:
            break
        }
        return .ran(result)
    }

    /// Every wallet2 file set under `Application Support/MoneroKit`: one per
    /// cache id folder and network, and one per payment-link envelope.
    static func fileSets(root: URL? = nil) -> [FileSet] {
        let fm = FileManager.default
        guard let root = root ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MoneroKit") else { return [] }
        let envelopes = String(EnvelopeRuntime.cacheId(for: "").dropLast())

        func names(_ url: URL) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        }
        func sets(cacheId: String, folder: URL) -> [FileSet] {
            names(folder).compactMap { name in
                guard name.hasPrefix("network_"), let raw = Int32(name.dropFirst("network_".count)),
                      let network = MoneroKit.NetworkType(rawValue: raw) else { return nil }
                return FileSet(cacheId: cacheId, networkType: network)
            }
        }

        var result: [FileSet] = []
        var envelopeSets: [FileSet] = []
        for name in names(root) {
            if name == envelopes {
                let folder = root.appendingPathComponent(name)
                for id in names(folder) {
                    envelopeSets += sets(cacheId: EnvelopeRuntime.cacheId(for: id), folder: folder.appendingPathComponent(id))
                }
            } else {
                result += sets(cacheId: name, folder: root.appendingPathComponent(name))
            }
        }
        return result + envelopeSets
    }

    /// `first` at the front, the rest as they were.
    static func order(_ sets: [FileSet], first: String?) -> [FileSet] {
        guard let first else { return sets }
        return sets.filter { $0.cacheId == first } + sets.filter { $0.cacheId != first }
    }
}
