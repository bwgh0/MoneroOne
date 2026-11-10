import CMonero
import HsToolKit
import MoneroKit
import Security
import XCTest
@testable import MoneroOne

/// 1.1.1 sandbox fix, fixes 1 and 2: the launch re-key pass over every
/// wallet2 file set, and the wallet addresses kept in the Keychain.
/// MoneroKit's WalletPasswordTests cover the file work itself (re-key of an
/// unopened file, crash between the steps, legacy password refused, the
/// address the seed gives).
@MainActor
final class WalletFileRekeyPassTests: XCTestCase {
    private var cacheIds: [String] = []
    private var roots: [URL] = []
    private var savedWallets: Data?
    private var savedActiveId: String?
    private static let offlineNode = MoneroKit.Node(url: URL(string: "http://localhost:1")!, isTrusted: false)

    override func setUp() async throws {
        savedWallets = UserDefaults.standard.data(forKey: "one.monero.walletStore.wallets")
        savedActiveId = UserDefaults.standard.string(forKey: "one.monero.walletStore.activeWalletId")
    }

    override func tearDown() async throws {
        let keychain = KeychainStorage()
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        for id in cacheIds {
            keychain.deleteWalletFileRecord(cacheId: id)
            SecItemDelete([kSecClass: kSecClassGenericPassword,
                           kSecAttrService: KeychainStorage.walletFilePasswordService,
                           kSecAttrAccount: id] as CFDictionary)
            if let dir = support?.appendingPathComponent("MoneroKit/\(id)") {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        for url in roots { try? FileManager.default.removeItem(at: url) }
        cacheIds = []
        roots = []
        if let savedWallets {
            UserDefaults.standard.set(savedWallets, forKey: "one.monero.walletStore.wallets")
        } else {
            UserDefaults.standard.removeObject(forKey: "one.monero.walletStore.wallets")
        }
        if let savedActiveId {
            UserDefaults.standard.set(savedActiveId, forKey: "one.monero.walletStore.activeWalletId")
        } else {
            UserDefaults.standard.removeObject(forKey: "one.monero.walletStore.activeWalletId")
        }
    }

    private func newCacheId() -> String {
        let id = "rekeypasstest" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        cacheIds.append(id)
        return id
    }

    private func wallet(plistAddress: String?, cacheId: String? = nil) -> WalletInfo {
        WalletInfo(id: UUID(), name: "Savings", source: .seed(.bip39), createdAt: Date(), restoreHeight: 0, syncResetCount: 0,
                   userCreatedSubaddressIndices: [], cachedPrimaryAddress: plistAddress, cachedBalance: nil,
                   derivedWalletId: cacheId)
    }

    // MARK: - Files as 1.1.0 left them

    private func walletPath(_ cacheId: String) throws -> String {
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        return support.appendingPathComponent(
            "MoneroKit/\(cacheId)/network_\(MoneroKit.NetworkType.mainnet.rawValue)/monero_core/wallet").path
    }

    /// wallet2 files for `seed` under `cacheId`, encrypted with the cache id
    /// (the folder name), as builds before 1.1.1 wrote them. A Kit makes
    /// them (it refuses the cache id as its password), then wallet2's own
    /// change_password puts the cache id on the keys file and the cache.
    /// Returns the primary address.
    private func makeLegacyFiles(seed: [String], cacheId: String) async throws -> String {
        let made = String(repeating: "7e", count: 32)
        let kit = try MoneroKit.Kit(wallet: MoneroWallet.kitCredentials(for: seed), account: 0, walletId: cacheId,
                                    walletPassword: made, node: Self.offlineNode,
                                    reachabilityManager: ReachabilityManager(), logger: nil, moneroCoreLogLevel: 0)
        await kit.prepareOnly()
        let address = kit.runtimePrimaryAddress
        await kit.stopAsync()
        XCTAssertFalse(address.isEmpty, "the wallet did not open")

        let path = try walletPath(cacheId)
        let manager = MONERO_WalletManagerFactory_getWalletManager()
        let ptr = try XCTUnwrap(MONERO_WalletManager_openWallet(manager, path, made, MoneroKit.NetworkType.mainnet.rawValue))
        XCTAssertEqual(MONERO_Wallet_status(ptr), 0)
        XCTAssertTrue(MONERO_Wallet_setPassword(ptr, cacheId))
        MONERO_WalletManager_closeWallet(manager, ptr, false)
        XCTAssertTrue(opens(cacheId, password: cacheId), "the file does not open with the folder name")
        return address
    }

    /// verifyWalletPassword aborts the process on a missing file: check first.
    private func opens(_ cacheId: String, password: String) -> Bool {
        guard let keys = try? walletPath(cacheId) + ".keys", FileManager.default.fileExists(atPath: keys) else {
            XCTFail("no wallet.keys file for \(cacheId)")
            return false
        }
        return MONERO_WalletManager_verifyWalletPassword(MONERO_WalletManagerFactory_getWalletManager(), keys, password, true, 1)
    }

    private func movedAside(_ cacheId: String) throws -> [String] {
        let folder = URL(fileURLWithPath: try walletPath(cacheId)).deletingLastPathComponent().deletingLastPathComponent()
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.contains("unreadable") }
    }

    /// Opens `cacheId` the way `MoneroWallet.create` does for a seed, and
    /// records it the way `MoneroWallet.recordWalletFile` does.
    private func openAsTheApp(seed: [String], cacheId: String, records: WalletFileRecords) async throws -> MoneroKit.Kit {
        let file = try records.kitOptions(cacheId: cacheId, keysGiveAddress: true)
        let kit = try MoneroKit.Kit(wallet: MoneroWallet.kitCredentials(for: seed), account: 0, walletId: cacheId,
                                    walletPassword: file.password, allowLegacyPassword: file.allowLegacyPassword,
                                    expectedPrimaryAddress: file.expectedPrimaryAddress, node: Self.offlineNode,
                                    reachabilityManager: ReachabilityManager(), logger: nil, moneroCoreLogLevel: 0)
        await kit.prepareOnly()
        records.noteOpened(cacheId: cacheId, primaryAddress: kit.openedPrimaryAddress,
                           fileUsesWalletPassword: kit.walletFileUsesWalletPassword,
                           matchesKeys: kit.openedAddressMatchesCredentials)
        await kit.stopAsync()
        return kit
    }

    // MARK: - File sets

    func testFileSetsListEveryWalletFolderThenTheEnvelopes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rekey-\(UUID().uuidString)")
        roots.append(root)
        for path in ["aaa/network_0", "bbb/network_1", "bbb/notes", ".hidden/network_0", "envelopes/e1/network_0"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }

        XCTAssertEqual(WalletFileRekeyPass.fileSets(root: root), [
            .init(cacheId: "aaa", networkType: .mainnet),
            .init(cacheId: "bbb", networkType: .testnet),
            .init(cacheId: EnvelopeRuntime.cacheId(for: "e1"), networkType: .mainnet),
        ])
    }

    func testOrderPutsTheActiveWalletFirst() {
        let a = WalletFileRekeyPass.FileSet(cacheId: "a", networkType: .mainnet)
        let b = WalletFileRekeyPass.FileSet(cacheId: "b", networkType: .mainnet)
        let c = WalletFileRekeyPass.FileSet(cacheId: "c", networkType: .mainnet)

        XCTAssertEqual(WalletFileRekeyPass.order([a, b, c], first: "b"), [b, a, c])
        XCTAssertEqual(WalletFileRekeyPass.order([a, b, c], first: nil), [a, b, c])
        XCTAssertEqual(WalletFileRekeyPass.order([a, b, c], first: "x"), [a, b, c])
    }

    // MARK: - Pass

    func testPassSkipsAFileSetItsRecordMarksDone() {
        let records = WalletFileRecords()
        let id = newCacheId()
        records.save(WalletFileRecord(primaryAddress: "4kept", rekeyed: true), cacheId: id)

        XCTAssertEqual(WalletFileRekeyPass.shared.run([.init(cacheId: id, networkType: .mainnet)], records: records), [.skipped])
    }

    func testPassWithNoWalletFileWritesNothing() {
        let records = WalletFileRecords()
        let id = newCacheId()

        XCTAssertEqual(WalletFileRekeyPass.shared.run([.init(cacheId: id, networkType: .mainnet)], records: records),
                       [.ran(.noWalletFile)])
        XCTAssertEqual(KeychainStorage().walletFileRecord(cacheId: id), .notFound)
    }

    /// Fix 1 end to end: a wallet the user does not open and a payment-link
    /// envelope, both as 1.1.0 left them. After the pass the folder name
    /// opens neither, and the first open checks the address with the seed.
    func testPassReKeysAnUnopenedWalletAndAnEnvelope() async throws {
        let records = WalletFileRecords()
        let seed = WalletManager().generateNewWallet()
        let walletId = newCacheId()
        let envelopeFolder = newCacheId()
        let envelopeId = EnvelopeRuntime.cacheId(for: envelopeFolder)
        cacheIds.append(envelopeId)
        let address = try await makeLegacyFiles(seed: seed, cacheId: walletId)
        let envelopeAddress = try await makeLegacyFiles(seed: WalletManager().generateNewWallet(), cacheId: envelopeId)

        let sets = WalletFileRekeyPass.fileSets()
        XCTAssertTrue(sets.contains(.init(cacheId: walletId, networkType: .mainnet)))
        XCTAssertTrue(sets.contains(.init(cacheId: envelopeId, networkType: .mainnet)))

        let run = [WalletFileRekeyPass.FileSet(cacheId: walletId, networkType: .mainnet),
                   WalletFileRekeyPass.FileSet(cacheId: envelopeId, networkType: .mainnet)]
        XCTAssertEqual(WalletFileRekeyPass.shared.run(run, records: records),
                       [.ran(.rekeyed(primaryAddress: address)), .ran(.rekeyed(primaryAddress: envelopeAddress))])
        for id in [walletId, envelopeId] {
            XCTAssertFalse(opens(id, password: id), "\(id): the folder name still opens the file")
            XCTAssertTrue(opens(id, password: try KeychainStorage().walletFilePassword(cacheId: id)))
        }
        // The address is the file's: kept, but not used for payments yet.
        XCTAssertEqual(KeychainStorage().walletFileRecord(cacheId: walletId),
                       .found(WalletFileRecord(primaryAddress: address, rekeyed: true, addressChecked: false)))
        XCTAssertNil(WalletFileRecords().primaryAddress(cacheId: walletId))

        // The next pass does no wallet2 work.
        XCTAssertEqual(WalletFileRekeyPass.shared.run(run, records: records), [.skipped, .skipped])

        // The first open: the folder name is refused, the seed gives the
        // address, and the file passes.
        let kit = try await openAsTheApp(seed: seed, cacheId: walletId, records: records)
        XCTAssertEqual(kit.openedPrimaryAddress, address)
        XCTAssertTrue(kit.openedAddressMatchesCredentials)
        XCTAssertEqual(try movedAside(walletId), [], "the wallet's own file was moved aside")
        XCTAssertEqual(WalletFileRecords().primaryAddress(cacheId: walletId), address)
        XCTAssertEqual(try records.kitOptions(cacheId: walletId, keysGiveAddress: true).expectedPrimaryAddress, address)
    }

    /// The trust-on-first-use gap: a file that another app put in the
    /// wallet's folder before the first 1.1.1 launch. The pass re-keys it
    /// and reads its address, but that address pays nothing. The first open
    /// takes the address from the seed and does not use the file.
    func testAFilePlantedBeforeTheFirstLaunchIsNotTrusted() async throws {
        let records = WalletFileRecords()
        let seed = WalletManager().generateNewWallet()
        let walletId = newCacheId()
        let planted = try await makeLegacyFiles(seed: WalletManager().generateNewWallet(), cacheId: walletId)
        let info = wallet(plistAddress: planted, cacheId: walletId)

        XCTAssertEqual(WalletFileRekeyPass.shared.run([.init(cacheId: walletId, networkType: .mainnet)], records: records),
                       [.ran(.rekeyed(primaryAddress: planted))])
        XCTAssertNil(records.primaryAddress(of: info))
        XCTAssertEqual(PaymentLinkClaimDestinations.eligible(wallets: [info], active: nil, activeBalance: nil,
                                                             isValidAddress: { _ in true },
                                                             keptAddress: records.primaryAddress(of:)), [])
        XCTAssertNil(WalletAddressMatch.wallet(for: planted, wallets: [info], activeWalletId: nil, activePrimaryAddress: "",
                                               keptAddress: records.primaryAddress(of:)))

        let kit = try await openAsTheApp(seed: seed, cacheId: walletId, records: records)
        let own = kit.openedPrimaryAddress
        XCTAssertFalse(own.isEmpty)
        XCTAssertNotEqual(own, planted, "the planted file was used")
        XCTAssertTrue(kit.openedAddressMatchesCredentials)
        XCTAssertEqual(try movedAside(walletId).count, 1, "the planted file was not moved aside")
        XCTAssertEqual(KeychainStorage().walletFileRecord(cacheId: walletId),
                       .found(WalletFileRecord(primaryAddress: own, rekeyed: true, addressChecked: true)))
        XCTAssertEqual(PaymentLinkClaimDestinations.eligible(wallets: [info], active: nil, activeBalance: nil,
                                                             isValidAddress: { _ in true },
                                                             keptAddress: records.primaryAddress(of:)).map(\.address), [own])
    }

    // MARK: - Records

    func testRecordsKeepTheOpenedAddressAndNeverUndoAReKeyOrACheck() {
        let records = WalletFileRecords()
        let id = newCacheId()

        records.noteOpened(cacheId: id, primaryAddress: "4first", fileUsesWalletPassword: false, matchesKeys: false)
        XCTAssertEqual(KeychainStorage().walletFileRecord(cacheId: id),
                       .found(WalletFileRecord(primaryAddress: "4first", rekeyed: false, addressChecked: false)))
        XCTAssertNil(records.primaryAddress(cacheId: id), "an unchecked address was served")

        records.noteOpened(cacheId: id, primaryAddress: "4second", fileUsesWalletPassword: true, matchesKeys: true)
        records.noteOpened(cacheId: id, primaryAddress: "4second", fileUsesWalletPassword: false, matchesKeys: false)
        XCTAssertEqual(KeychainStorage().walletFileRecord(cacheId: id),
                       .found(WalletFileRecord(primaryAddress: "4second", rekeyed: true, addressChecked: true)))
        XCTAssertEqual(WalletFileRecords().primaryAddress(cacheId: id), "4second", "a fresh cache reads the Keychain")

        // Another address with no check is not trusted.
        records.noteOpened(cacheId: id, primaryAddress: "4third", fileUsesWalletPassword: false, matchesKeys: false)
        XCTAssertEqual(KeychainStorage().walletFileRecord(cacheId: id),
                       .found(WalletFileRecord(primaryAddress: "4third", rekeyed: true, addressChecked: false)))
        XCTAssertNil(WalletFileRecords().primaryAddress(cacheId: id))
    }

    func testKitOptionsRefuseTheLegacyPasswordOnceReKeyed() throws {
        let records = WalletFileRecords()
        let id = newCacheId()

        let before = try records.kitOptions(cacheId: id, keysGiveAddress: true)
        XCTAssertTrue(before.allowLegacyPassword)
        XCTAssertNil(before.expectedPrimaryAddress)

        // An address the pass read from the file: a seed or view-only Kit
        // makes its own; a hardware wallet's Kit uses it.
        records.save(WalletFileRecord(primaryAddress: "4fromfile", rekeyed: true), cacheId: id)
        let unchecked = try records.kitOptions(cacheId: id, keysGiveAddress: true)
        XCTAssertFalse(unchecked.allowLegacyPassword)
        XCTAssertNil(unchecked.expectedPrimaryAddress)
        XCTAssertEqual(unchecked.password, before.password)
        XCTAssertEqual(try records.kitOptions(cacheId: id, keysGiveAddress: false).expectedPrimaryAddress, "4fromfile")

        records.save(WalletFileRecord(primaryAddress: "4kept", rekeyed: true, addressChecked: true), cacheId: id)
        XCTAssertEqual(try records.kitOptions(cacheId: id, keysGiveAddress: true).expectedPrimaryAddress, "4kept")
        XCTAssertEqual(try records.kitOptions(cacheId: id, keysGiveAddress: false).expectedPrimaryAddress, "4kept")
    }

    // MARK: - Transfer, claim and Receive ignore the plist address

    func testAPlistAddressWithNoKeptAddressMatchesNoWallet() {
        let tampered = wallet(plistAddress: "4tampered")

        XCTAssertNil(WalletAddressMatch.wallet(for: "4tampered", wallets: [tampered], activeWalletId: nil, activePrimaryAddress: ""))
        XCTAssertNil(WalletAddressMatch.savedAddress(of: tampered, activeWalletId: nil, activePrimaryAddress: ""))
    }

    func testTheKeptAddressWinsOverATamperedPlistAddress() {
        let tampered = wallet(plistAddress: "4tampered")
        let kept: (WalletInfo) -> String? = { _ in "4kept" }

        XCTAssertEqual(WalletAddressMatch.wallet(for: "4kept", wallets: [tampered], activeWalletId: nil,
                                                 activePrimaryAddress: "", keptAddress: kept)?.id, tampered.id)
        XCTAssertNil(WalletAddressMatch.wallet(for: "4tampered", wallets: [tampered], activeWalletId: nil,
                                               activePrimaryAddress: "", keptAddress: kept))
        XCTAssertEqual(WalletAddressMatch.savedAddress(of: tampered, activeWalletId: nil, activePrimaryAddress: "",
                                                       keptAddress: kept), "4kept")
    }

    func testClaimPaysTheCheckedKeychainAddressNotThePlist() {
        let records = WalletFileRecords()
        let id = newCacheId()
        let tampered = wallet(plistAddress: "4tampered", cacheId: id)
        func eligible() -> [PaymentLinkClaimDestination] {
            PaymentLinkClaimDestinations.eligible(wallets: [tampered], active: nil, activeBalance: nil,
                                                  isValidAddress: { $0.hasPrefix("4") }, keptAddress: records.primaryAddress(of:))
        }

        XCTAssertEqual(eligible(), [], "no Keychain record: the plist address was used")
        records.save(WalletFileRecord(primaryAddress: "4fromfile", rekeyed: true), cacheId: id)
        XCTAssertEqual(eligible(), [], "an unchecked address was used")
        records.save(WalletFileRecord(primaryAddress: "4kept", rekeyed: true, addressChecked: true), cacheId: id)
        XCTAssertEqual(eligible().map(\.address), ["4kept"])
    }

    func testReceiveAfterASwitchShowsTheKeychainAddressNotThePlist() throws {
        let store = WalletStore()
        let id = newCacheId()
        let open = wallet(plistAddress: "4open")
        let tampered = wallet(plistAddress: "4tampered", cacheId: id)
        store.deleteAll()
        store.saveWallets([open, tampered])
        store.setActiveWalletId(open.id)

        let manager = WalletManager()
        XCTAssertNotNil(manager.prepareSwitchToWallet(id: tampered.id))
        XCTAssertEqual(manager.primaryAddress, "", "no Keychain record: the plist address shows")
        XCTAssertEqual(manager.address, "")

        WalletFileRecords.shared.save(WalletFileRecord(primaryAddress: "4kept", rekeyed: true, addressChecked: true), cacheId: id)
        XCTAssertNotNil(manager.prepareSwitchToWallet(id: open.id))
        XCTAssertNotNil(manager.prepareSwitchToWallet(id: tampered.id))
        XCTAssertEqual(manager.primaryAddress, "4kept")
        XCTAssertEqual(manager.address, "4kept")
        store.deleteAll()
    }
}
