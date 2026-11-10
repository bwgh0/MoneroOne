import MoneroKit
import Security
import XCTest
@testable import MoneroOne

/// 1.1.1 sandbox fix, fixes 1 and 2: the launch re-key pass over every
/// wallet2 file set, and the wallet addresses kept in the Keychain.
/// MoneroKit's WalletPasswordTests cover the file work itself (re-key of an
/// unopened file, crash between the steps, legacy password refused).
final class WalletFileRekeyPassTests: XCTestCase {
    private var cacheIds: [String] = []
    private var roots: [URL] = []

    override func tearDown() {
        let keychain = KeychainStorage()
        for id in cacheIds {
            try? keychain.deleteWalletFileRecord(cacheId: id)
            SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrAccount: id] as CFDictionary)
        }
        for url in roots { try? FileManager.default.removeItem(at: url) }
        cacheIds = []
        roots = []
        super.tearDown()
    }

    private func newCacheId() -> String {
        let id = "rekeypasstest" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        cacheIds.append(id)
        return id
    }

    private func wallet(plistAddress: String?) -> WalletInfo {
        WalletInfo(id: UUID(), name: "Savings", source: .seed(.bip39), createdAt: Date(), restoreHeight: 0, syncResetCount: 0,
                   userCreatedSubaddressIndices: [], cachedPrimaryAddress: plistAddress, cachedBalance: nil)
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

    // MARK: - Records

    func testRecordsKeepTheOpenedAddressAndNeverUndoAReKey() {
        let records = WalletFileRecords()
        let id = newCacheId()

        records.noteOpened(cacheId: id, primaryAddress: "4first", fileUsesWalletPassword: false)
        XCTAssertEqual(KeychainStorage().walletFileRecord(cacheId: id),
                       .found(WalletFileRecord(primaryAddress: "4first", rekeyed: false)))

        records.noteOpened(cacheId: id, primaryAddress: "4second", fileUsesWalletPassword: true)
        records.noteOpened(cacheId: id, primaryAddress: "4third", fileUsesWalletPassword: false)
        XCTAssertEqual(KeychainStorage().walletFileRecord(cacheId: id),
                       .found(WalletFileRecord(primaryAddress: "4third", rekeyed: true)))
        XCTAssertEqual(WalletFileRecords().primaryAddress(cacheId: id), "4third", "a fresh cache reads the Keychain")
    }

    func testKitOptionsRefuseTheLegacyPasswordOnceReKeyed() throws {
        let records = WalletFileRecords()
        let id = newCacheId()

        let before = try records.kitOptions(cacheId: id)
        XCTAssertTrue(before.allowLegacyPassword)
        XCTAssertNil(before.expectedPrimaryAddress)

        records.save(WalletFileRecord(primaryAddress: "4kept", rekeyed: true), cacheId: id)
        let after = try records.kitOptions(cacheId: id)
        XCTAssertFalse(after.allowLegacyPassword)
        XCTAssertEqual(after.expectedPrimaryAddress, "4kept")
        XCTAssertEqual(after.password, before.password)
    }

    // MARK: - Transfer ignores the plist address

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

    // Left for the next agent (see SPEC Log): the end-to-end pass over a
    // real unopened wallet and an envelope, the claim (eligible) and the
    // Receive (prepareSwitchToWallet) checks with a tampered plist.
}
