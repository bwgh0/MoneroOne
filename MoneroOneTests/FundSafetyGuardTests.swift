import MoneroKit
import XCTest
@testable import MoneroOne

/// The 1.1.1 audit guards (AUDIT-FIXES.md B1-B3, I1): no Send path takes a
/// burn address, 0 piconero never becomes Send All, Create never makes a
/// wallet from an empty or broken word list, and Change PIN ends with every
/// wallet on the new PIN or every wallet on the old one. The seed shown, the
/// receive address and the send destination stay the same on real wallets.
@MainActor
final class FundSafetyGuardTests: XCTestCase {

    private let pin = "123456"
    private let newPin = "654321"
    private let keychain = KeychainStorage()
    private let store = WalletStore()
    /// A real mainnet address (the Monero general fund).
    private let realAddress = "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A"
    private let viewKey = String(repeating: "ab", count: 32)
    private let trezor = WalletSource.hardware(.trezor(TrezorBinding(model: "Trezor Safe 7", deviceId: "test-device", peripheralUUID: nil)))

    override func setUp() async throws {
        UserDefaults.standard.set(false, forKey: "isTestnet")
        KeychainStorage.failWriteForTesting = nil
        WalletManager().deleteAllWallets()
        keychain.resetFailedAttempts()
    }

    override func tearDown() async throws {
        KeychainStorage.failWriteForTesting = nil
        WalletManager().deleteAllWallets()
        keychain.resetFailedAttempts()
        UserDefaults.standard.removeObject(forKey: "isTestnet")
    }

    // MARK: - Burn addresses (B1)

    private struct Net {
        let type: MoneroKit.NetworkType
        let standard: UInt8
        let integrated: UInt8
        let subaddress: UInt8
    }

    private let nets = [
        Net(type: .mainnet, standard: 0x12, integrated: 0x13, subaddress: 0x2a),
        Net(type: .testnet, standard: 0x35, integrated: 0x36, subaddress: 0x3f),
    ]

    private var realKeys: (spend: [UInt8], view: [UInt8]) {
        let bytes = FundSafetyAddress.decode(realAddress)!
        return (Array(bytes[1 ..< 33]), Array(bytes[33 ..< 65]))
    }

    /// Every burn form: each small-order key as the spend key, the view key
    /// or both, in the standard, integrated and subaddress forms.
    private func burnAddresses(on net: Net) -> [String] {
        let real = realKeys
        var out: [String] = []
        for point in FundSafetyAddress.smallOrderPoints {
            for (spend, view) in [(point, real.view), (real.spend, point), (point, point)] {
                out.append(FundSafetyAddress.encode(tag: net.standard, spend: spend, view: view))
                out.append(FundSafetyAddress.encode(tag: net.integrated, spend: spend, view: view, paymentId: [1, 2, 3, 4, 5, 6, 7, 8]))
                out.append(FundSafetyAddress.encode(tag: net.subaddress, spend: spend, view: view))
            }
        }
        return out
    }

    func testBuilderRebuildsTheKnownBurnConstants() {
        let zero = [UInt8](repeating: 0, count: 32)
        XCTAssertEqual(FundSafetyAddress.encode(tag: 0x12, spend: zero, view: zero), NullKeyAddress.mainnet)
        XCTAssertEqual(FundSafetyAddress.encode(tag: 0x35, spend: zero, view: zero), NullKeyAddress.testnet)
        XCTAssertEqual(FundSafetyAddress.encode(tag: 0x12, spend: realKeys.spend, view: realKeys.view), realAddress)
    }

    func testSendAddressCheckRefusesEveryBurnFormOnEveryNet() {
        let manager = WalletManager()
        for net in nets {
            for address in burnAddresses(on: net) {
                XCTAssertTrue(NullKeyAddress.isNullKey(address), address)
                for type in [MoneroKit.NetworkType.mainnet, .testnet] {
                    XCTAssertFalse(MoneroWallet.isValidAddress(address, networkType: type), address)
                }
                // OpenAlias: never "valid" and never "other network".
                XCTAssertEqual(OpenAliasLookupModel.check(address, network: net.type), .invalid, address)
                if net.type == .mainnet {
                    // Typed, pasted, QR and contacts: WalletManager.isValidAddress.
                    XCTAssertFalse(manager.isValidAddress(address), address)
                }
            }
        }
        // Stagenet forms, and the abbey seed's address (identity spend key).
        let stagenet = Net(type: .mainnet, standard: 0x18, integrated: 0x19, subaddress: 0x24)
        for address in burnAddresses(on: stagenet) {
            XCTAssertTrue(NullKeyAddress.isNullKey(address), address)
        }
        let abbey = "41fJjQDhryD11111111111111111111111111111111112N1GuTZeagfRbbKcALdcZev4QXGGuoLh2x36LhaxLSxCc2YDhi"
        XCTAssertTrue(NullKeyAddress.isNullKey(abbey))
        XCTAssertFalse(MoneroWallet.isValidAddress(abbey, networkType: .mainnet))
    }

    func testRealAddressesStillPass() throws {
        let manager = WalletManager()
        let real = realKeys
        for net in nets {
            let forms = [
                FundSafetyAddress.encode(tag: net.standard, spend: real.spend, view: real.view),
                FundSafetyAddress.encode(tag: net.integrated, spend: real.spend, view: real.view, paymentId: [1, 2, 3, 4, 5, 6, 7, 8]),
                FundSafetyAddress.encode(tag: net.subaddress, spend: real.spend, view: real.view),
            ]
            for address in forms {
                XCTAssertFalse(NullKeyAddress.isNullKey(address), address)
                XCTAssertTrue(MoneroWallet.isValidAddress(address, networkType: net.type), address)
                XCTAssertNoThrow(try MoneroWallet.checkRecipient(address))
                XCTAssertEqual(OpenAliasLookupModel.check(address, network: net.type), .valid)
                if net.type == .mainnet { XCTAssertTrue(manager.isValidAddress(address)) }
            }
        }
    }

    func testCheckRecipientRefusesBurnAddresses() {
        for address in burnAddresses(on: nets[0]) + [NullKeyAddress.mainnet, NullKeyAddress.testnet] {
            XCTAssertEqual(sendFailure { try MoneroWallet.checkRecipient(address) }, String(localized: "Invalid address"), address)
        }
    }

    /// The wallet's send calls refuse a burn address before they ask for a
    /// running wallet, so nothing is ever built for it. A real address gets
    /// through to the next check unchanged.
    func testWalletSendCallsRefuseABurnAddressFirst() async {
        let wallet = MoneroWallet()
        let invalidAddress = String(localized: "Invalid address")
        for address in [NullKeyAddress.mainnet, burnAddresses(on: nets[0])[1], burnAddresses(on: nets[0])[5]] {
            await assertSendFailure(invalidAddress) { _ = try await wallet.prepareSend(to: address, amount: 1) }
            await assertSendFailure(invalidAddress) { _ = try await wallet.prepareSend(to: address, amount: nil) }
            await assertSendFailure(invalidAddress) { _ = try await wallet.send(to: address, amount: 1) }
            await assertSendFailure(invalidAddress) { _ = try await wallet.sendAll(to: address) }
        }
        do {
            _ = try await wallet.prepareSend(to: realAddress, amount: 1)
            XCTFail("A wallet that never started cannot build")
        } catch {
            guard let walletError = error as? WalletError, case .notUnlocked = walletError else {
                return XCTFail("A real address passes the address check, got \(error)")
            }
        }
    }

    func testPaymentLinkRefusesABurnAddress() throws {
        _ = try addKeyOnlyWallet(source: trezor)
        let manager = WalletManager()
        for address in [NullKeyAddress.mainnet, burnAddresses(on: nets[0])[2]] {
            manager.openPaymentLink(try XCTUnwrap(URL(string: "monero:\(address)?tx_amount=1")))
            XCTAssertNil(manager.pendingPaymentRequest, address)
            XCTAssertEqual(manager.paymentLinkError, MoneroPaymentURI.ParseError.invalidAddress.message)
        }
        manager.openPaymentLink(try XCTUnwrap(URL(string: "monero:\(realAddress)?tx_amount=1")))
        XCTAssertEqual(manager.pendingPaymentRequest?.address, realAddress, "A real address opens Send unchanged")
    }

    func testScannedCodeWithABurnAddressIsRefused() {
        let scanned = MoneroPaymentURI.parseScanned("monero:\(NullKeyAddress.mainnet)?tx_amount=1")
        XCTAssertFalse(WalletManager().isValidAddress(scanned.address))
        XCTAssertEqual(MoneroPaymentURI.parseScanned(realAddress).address, realAddress)
    }

    func testTransferAndClaimSkipABurnAddress() {
        let isValid: (String) -> Bool = { MoneroWallet.isValidAddress($0, networkType: .mainnet) }
        XCTAssertEqual(TransferDestinationState.of(savedAddress: NullKeyAddress.mainnet, needsRestore: false, isValidAddress: isValid), .needsOpen)
        XCTAssertEqual(TransferDestinationState.of(savedAddress: realAddress, needsRestore: false, isValidAddress: isValid), .ready(address: realAddress))

        let wallet = WalletInfo(
            id: UUID(), name: "Kept", source: trezor, createdAt: Date(), restoreHeight: 3_500_000,
            syncResetCount: 0, userCreatedSubaddressIndices: [], cachedPrimaryAddress: nil,
            cachedBalance: nil, derivedWalletId: String(repeating: "3", count: 32)
        )
        let burn = burnAddresses(on: nets[0])[0]
        XCTAssertTrue(PaymentLinkClaimDestinations.eligible(
            wallets: [wallet], active: nil, activeBalance: nil, isValidAddress: isValid, keptAddress: { _ in burn }
        ).isEmpty)
        XCTAssertEqual(PaymentLinkClaimDestinations.eligible(
            wallets: [wallet], active: nil, activeBalance: nil, isValidAddress: isValid, keptAddress: { _ in self.realAddress }
        ).map(\.address), [realAddress])
    }

    // MARK: - Zero amount (B3)

    func testZeroPiconeroIsNeverASend() throws {
        let invalidAmount = String(localized: "Invalid amount")
        for amount: Decimal in [0, -1, Decimal(string: "0.0000000000001")!, Decimal(string: "-0.000000000001")!] {
            XCTAssertEqual(sendFailure { _ = try MoneroWallet.piconero(forSending: amount) }, invalidAmount, "\(amount)")
        }
        XCTAssertEqual(try MoneroWallet.piconero(forSending: Decimal(string: "0.000000000001")!), 1)
        XCTAssertEqual(try MoneroWallet.piconero(forSending: Decimal(string: "1.5")!), 1_500_000_000_000)
        XCTAssertEqual(try MoneroWallet.piconero(forSending: Decimal(string: "0.0000000000019")!), 1, "Truncates below 1 piconero")
    }

    func testWalletSendCallsRefuseZero() async {
        let wallet = MoneroWallet()
        let invalidAmount = String(localized: "Invalid amount")
        await assertSendFailure(invalidAmount) { _ = try await wallet.send(to: self.realAddress, amount: 0) }
        await assertSendFailure(invalidAmount) {
            _ = try await wallet.send(to: self.realAddress, amount: Decimal(string: "0.0000000000001")!)
        }
    }

    // MARK: - Create seed (B2)

    func testNewSeedCheckTakesGeneratedSeedsAndRefusesBadOnes() {
        let manager = WalletManager()
        for type in WalletManager.SeedType.allCases {
            XCTAssertFalse(WalletManager.isUsableNewSeed([], type: type))
            for _ in 0 ..< 20 {
                let words = manager.generateNewWallet(type: type)
                XCTAssertTrue(WalletManager.isUsableNewSeed(words, type: type), "\(type), \(words.count) words")

                XCTAssertFalse(WalletManager.isUsableNewSeed(Array(words.dropLast()), type: type))
                XCTAssertFalse(WalletManager.isUsableNewSeed(words + [words[0]], type: type))
                var blank = words
                blank[3] = ""
                XCTAssertFalse(WalletManager.isUsableNewSeed(blank, type: type))
                var unknown = words
                unknown[5] = "zzzz"
                XCTAssertFalse(WalletManager.isUsableNewSeed(unknown, type: type))
            }
        }
        let polyseed = manager.generatePolyseed()
        XCTAssertFalse(WalletManager.isUsableNewSeed(polyseed, type: .bip39), "16 words are not a BIP39 seed")
        XCTAssertFalse(WalletManager.isUsableNewSeed(manager.generateNewWallet(type: .bip39), type: .polyseed))
    }

    func testAddWalletRefusesAnEmptyOrBlankMnemonic() throws {
        let manager = WalletManager()
        let good = manager.generatePolyseed()
        let cases: [(mnemonic: [String], display: [String]?)] = [
            ([], nil), ([""], nil), (["  "], nil), (Array(good.dropLast()) + [" "], nil),
            (good, []), (good, ["", " "]),
        ]
        for item in cases {
            XCTAssertThrowsError(try manager.addWallet(name: "Empty", mnemonic: item.mnemonic, pin: pin, displayMnemonic: item.display)) { error in
                guard let walletError = error as? WalletError, case .invalidMnemonic = walletError else {
                    return XCTFail("Expected invalidMnemonic, got \(error)")
                }
            }
        }
        XCTAssertTrue(manager.wallets.isEmpty, "No wallet was made")
        XCTAssertFalse(WalletManager().hasWallet)
    }

    // MARK: - Change PIN (I1)

    private struct Fixture {
        let plainId: UUID
        let plainSeed: [String]
        let passphraseId: UUID
        let passphraseSeed: [String]
        let passphraseDisplay: [String]
        let keyOnlyId: UUID
    }

    /// A plain seed wallet, a seed-passphrase wallet and a Trezor wallet,
    /// all under `pin`.
    private func addThreeWallets() throws -> Fixture {
        let manager = WalletManager()
        let plain = manager.generatePolyseed()
        try manager.addWallet(name: "Plain", mnemonic: plain, pin: pin)
        let plainId = try XCTUnwrap(manager.activeWallet?.id)

        let created = try SeedPassphraseDerivation.create(words: manager.generatePolyseed(), passphrase: "correct horse battery")
        try manager.addWallet(name: "Passphrase", mnemonic: created.walletWords, pin: pin, displayMnemonic: created.displayWords)
        let passphraseId = try XCTUnwrap(manager.activeWallet?.id)
        XCTAssertNotEqual(plainId, passphraseId)

        let keyOnlyId = try addKeyOnlyWallet(source: trezor)
        return Fixture(plainId: plainId, plainSeed: plain, passphraseId: passphraseId,
                       passphraseSeed: created.walletWords, passphraseDisplay: created.displayWords, keyOnlyId: keyOnlyId)
    }

    private func addKeyOnlyWallet(source: WalletSource) throws -> UUID {
        let id = UUID()
        try keychain.saveViewOnly(address: realAddress, viewKey: viewKey, pin: pin, walletId: id)
        store.addWallet(WalletInfo(
            id: id, name: "Key only", source: source, createdAt: Date(), restoreHeight: 3_500_000,
            syncResetCount: 0, userCreatedSubaddressIndices: [], cachedPrimaryAddress: realAddress,
            cachedBalance: nil, derivedWalletId: String(repeating: "2", count: 32)
        ))
        store.setActiveWalletId(id)
        return id
    }

    /// Every wallet opens with `openPin` and shows the same words and keys.
    private func assertWallets(_ f: Fixture, openWith openPin: String, file: StaticString = #filePath, line: UInt = #line) throws {
        // Compared without printing: a failure message must not show words.
        XCTAssertTrue(try keychain.getSeed(pin: openPin, walletId: f.plainId) == f.plainSeed.joined(separator: " "), "Plain seed", file: file, line: line)
        XCTAssertNil(try keychain.getDisplaySeed(pin: openPin, walletId: f.plainId), "A plain wallet has no written words apart", file: file, line: line)
        XCTAssertTrue(try keychain.getSeed(pin: openPin, walletId: f.passphraseId) == f.passphraseSeed.joined(separator: " "), "Passphrase wallet seed", file: file, line: line)
        XCTAssertTrue(try keychain.getDisplaySeed(pin: openPin, walletId: f.passphraseId) == f.passphraseDisplay.joined(separator: " "), "Written words", file: file, line: line)
        let keys = try XCTUnwrap(try keychain.getViewOnly(pin: openPin, walletId: f.keyOnlyId), file: file, line: line)
        XCTAssertEqual(keys.address, realAddress, file: file, line: line)
        XCTAssertEqual(keys.viewKey, viewKey, file: file, line: line)
        XCTAssertTrue(keychain.hasViewOnly(walletId: f.keyOnlyId), file: file, line: line)
        XCTAssertFalse(keychain.hasSeed(walletId: f.keyOnlyId), file: file, line: line)
    }

    /// The seed shown, the receive address and the send destination stay
    /// the same after Change PIN, on a plain and a seed-passphrase wallet.
    func testChangePinKeepsSeedsAndAddresses() async throws {
        let f = try addThreeWallets()
        let probe = MoneroWallet()
        let plainAddress = try await probe.probePrimaryAddress(seed: f.plainSeed, networkType: .mainnet)
        let passphraseAddress = try await probe.probePrimaryAddress(seed: f.passphraseSeed, networkType: .mainnet)

        try WalletManager().reencryptAllWallets(oldPin: pin, newPin: newPin)

        try assertWallets(f, openWith: newPin)
        let plainAfter = try XCTUnwrap(try keychain.getSeed(pin: newPin, walletId: f.plainId)).split(separator: " ").map(String.init)
        let passphraseAfter = try XCTUnwrap(try keychain.getSeed(pin: newPin, walletId: f.passphraseId)).split(separator: " ").map(String.init)
        let plainAddressAfter = try await probe.probePrimaryAddress(seed: plainAfter, networkType: .mainnet)
        let passphraseAddressAfter = try await probe.probePrimaryAddress(seed: passphraseAfter, networkType: .mainnet)
        XCTAssertEqual(plainAddressAfter, plainAddress, "Receive address")
        XCTAssertEqual(passphraseAddressAfter, passphraseAddress, "Receive address of the passphrase wallet")
        for address in [plainAddress, passphraseAddress, realAddress] {
            XCTAssertNoThrow(try MoneroWallet.checkRecipient(address), "Send destination")
            XCTAssertTrue(WalletManager().isValidAddress(address))
        }
        XCTAssertNil(try keychain.getSeed(pin: pin, walletId: f.plainId), "The old PIN no longer opens it")
    }

    /// A write fails in the middle of the second wallet: its PIN hash and
    /// salt are already new, its seed is not. Every wallet goes back to the
    /// old PIN with the same words, and the new PIN opens none.
    func testChangePinFailureMidwayPutsEveryWalletBackOnTheOldPin() throws {
        let f = try addThreeWallets()
        let failing = "one.monero.MoneroOne.wallet.\(f.passphraseId.uuidString).seed"
        var failures = 0
        KeychainStorage.failWriteForTesting = { account in
            guard account == failing, failures == 0 else { return false }
            failures += 1
            return true
        }

        XCTAssertThrowsError(try WalletManager().reencryptAllWallets(oldPin: pin, newPin: newPin))
        KeychainStorage.failWriteForTesting = nil
        XCTAssertEqual(failures, 1)

        try assertWallets(f, openWith: pin)
        XCTAssertTrue(try WalletManager().verifyPin(pin))
        XCTAssertNil(try keychain.getSeed(pin: newPin, walletId: f.plainId), "The first wallet went back to the old PIN")
        keychain.resetFailedAttempts()

        // The next try works.
        try WalletManager().reencryptAllWallets(oldPin: pin, newPin: newPin)
        try assertWallets(f, openWith: newPin)
    }

    /// A write fails on the last wallet: both seed wallets, already on the
    /// new PIN, go back to the old one.
    func testChangePinFailureOnTheLastWalletPutsBothSeedWalletsBack() throws {
        let f = try addThreeWallets()
        let failing = "one.monero.MoneroOne.wallet.\(f.keyOnlyId.uuidString).viewonly"
        var failures = 0
        KeychainStorage.failWriteForTesting = { account in
            guard account == failing, failures == 0 else { return false }
            failures += 1
            return true
        }

        XCTAssertThrowsError(try WalletManager().reencryptAllWallets(oldPin: pin, newPin: newPin))
        KeychainStorage.failWriteForTesting = nil

        try assertWallets(f, openWith: pin)
        XCTAssertNil(try keychain.getSeed(pin: newPin, walletId: f.passphraseId))
        keychain.resetFailedAttempts()
    }

    /// One save that fails leaves the old copy whole.
    func testFailedSeedSaveKeepsTheOldCopy() throws {
        let id = UUID()
        let words = WalletManager().generatePolyseed().joined(separator: " ")
        try keychain.saveSeed(words, pin: pin, walletId: id, displaySeed: "written words")
        for suffix in ["seed", "displayseed", "salt"] {
            let failing = "one.monero.MoneroOne.wallet.\(id.uuidString).\(suffix)"
            KeychainStorage.failWriteForTesting = { $0 == failing }
            XCTAssertThrowsError(try keychain.saveSeed("other words", pin: newPin, walletId: id, displaySeed: "other written words"), suffix)
            KeychainStorage.failWriteForTesting = nil
            XCTAssertTrue(try keychain.getSeed(pin: pin, walletId: id) == words, suffix)
            XCTAssertTrue(try keychain.getDisplaySeed(pin: pin, walletId: id) == "written words", suffix)
        }
        keychain.deleteSeed(walletId: id)
    }

    /// Saving over a wallet still clears what the new save does not hold:
    /// written words a seed no longer has, and a seed under a view-only pair.
    func testSaveOverAWalletRemovesStaleItems() throws {
        let id = UUID()
        try keychain.saveSeed("seed words", pin: pin, walletId: id, displaySeed: "written words")
        try keychain.saveSeed("new seed words", pin: pin, walletId: id)
        XCTAssertEqual(try keychain.getSeed(pin: pin, walletId: id), "new seed words")
        XCTAssertNil(try keychain.getDisplaySeed(pin: pin, walletId: id))

        try keychain.saveViewOnly(address: realAddress, viewKey: viewKey, pin: pin, walletId: id)
        XCTAssertFalse(keychain.hasSeed(walletId: id))
        XCTAssertEqual(try keychain.getViewOnly(pin: pin, walletId: id)?.address, realAddress)
        keychain.deleteSeed(walletId: id)
        keychain.deleteViewOnly(walletId: id)
    }

    // MARK: - Helpers

    private func sendFailure(_ body: () throws -> Void) -> String? {
        do {
            try body()
            return nil
        } catch let MoneroCoreError.transactionSendFailed(message) {
            return message
        } catch {
            return "\(error)"
        }
    }

    private func assertSendFailure(_ expected: String, file: StaticString = #filePath, line: UInt = #line,
                                   _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \"\(expected)\"", file: file, line: line)
        } catch let MoneroCoreError.transactionSendFailed(message) {
            XCTAssertEqual(message, expected, file: file, line: line)
        } catch {
            XCTFail("Expected \"\(expected)\", got \(error)", file: file, line: line)
        }
    }
}

/// Monero base58 and Keccak-256, to build test addresses from raw keys.
enum FundSafetyAddress {
    /// The 8 points of order 1, 2, 4 or 8.
    static let smallOrderPoints: [[UInt8]] = [
        "0000000000000000000000000000000000000000000000000000000000000000",
        "0000000000000000000000000000000000000000000000000000000000000080",
        "0100000000000000000000000000000000000000000000000000000000000000",
        "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05",
        "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc85",
        "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a",
        "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa",
        "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
    ].map { hex in stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! } }

    private static let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
    private static let encodedSizes = [0, 2, 3, 5, 6, 7, 9, 10, 11]

    static func encode(tag: UInt8, spend: [UInt8], view: [UInt8], paymentId: [UInt8]? = nil) -> String {
        var payload = [tag] + spend + view + (paymentId ?? [])
        payload += Keccak.hash(payload).prefix(4)
        var out = ""
        var index = 0
        while index < payload.count {
            let block = Array(payload[index ..< min(index + 8, payload.count)])
            var number: UInt64 = 0
            for byte in block { number = number << 8 | UInt64(byte) }
            var chars = [Character](repeating: alphabet[0], count: encodedSizes[block.count])
            var i = chars.count - 1
            while number > 0 {
                chars[i] = alphabet[Int(number % 58)]
                number /= 58
                i -= 1
            }
            out += String(chars)
            index += 8
        }
        return out
    }

    static func decode(_ string: String) -> [UInt8]? {
        let chars = Array(string)
        var out: [UInt8] = []
        var index = 0
        while index < chars.count {
            let block = chars[index ..< min(index + 11, chars.count)]
            guard let size = encodedSizes.firstIndex(of: block.count) else { return nil }
            var number: UInt64 = 0
            for char in block {
                guard let digit = alphabet.firstIndex(of: char) else { return nil }
                number = number &* 58 &+ UInt64(digit)
            }
            out += (0 ..< size).reversed().map { UInt8(truncatingIfNeeded: number >> (8 * $0)) }
            index += 11
        }
        return out
    }

    /// Keccak-256 with the original padding (Monero's cn_fast_hash).
    private enum Keccak {
        private static let rc: [UInt64] = [
            0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
            0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
            0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
            0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
            0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
            0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
        ]
        private static let rotation: [UInt64] = [
            0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39,
            41, 45, 15, 21, 8, 18, 2, 61, 56, 14,
        ]

        static func hash(_ message: [UInt8]) -> [UInt8] {
            let rate = 136
            var padded = message
            padded.append(0x01)
            while padded.count % rate != 0 { padded.append(0) }
            padded[padded.count - 1] |= 0x80
            var state = [UInt64](repeating: 0, count: 25)
            for blockStart in stride(from: 0, to: padded.count, by: rate) {
                for lane in 0 ..< rate / 8 {
                    var value: UInt64 = 0
                    for b in 0 ..< 8 { value |= UInt64(padded[blockStart + lane * 8 + b]) << (8 * UInt64(b)) }
                    state[lane] ^= value
                }
                permute(&state)
            }
            var out: [UInt8] = []
            for lane in 0 ..< 4 {
                for b in 0 ..< 8 { out.append(UInt8(truncatingIfNeeded: state[lane] >> (8 * UInt64(b)))) }
            }
            return out
        }

        private static func rotl(_ x: UInt64, _ n: UInt64) -> UInt64 {
            n == 0 ? x : (x << n) | (x >> (64 - n))
        }

        private static func permute(_ a: inout [UInt64]) {
            for round in 0 ..< 24 {
                var c = [UInt64](repeating: 0, count: 5)
                for x in 0 ..< 5 { c[x] = a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20] }
                for x in 0 ..< 5 {
                    let d = c[(x + 4) % 5] ^ rotl(c[(x + 1) % 5], 1)
                    for y in 0 ..< 5 { a[x + 5 * y] ^= d }
                }
                var b = [UInt64](repeating: 0, count: 25)
                for x in 0 ..< 5 {
                    for y in 0 ..< 5 {
                        b[y + 5 * ((2 * x + 3 * y) % 5)] = rotl(a[x + 5 * y], rotation[x + 5 * y])
                    }
                }
                for x in 0 ..< 5 {
                    for y in 0 ..< 5 {
                        a[x + 5 * y] = b[x + 5 * y] ^ (~b[(x + 1) % 5 + 5 * y] & b[(x + 2) % 5 + 5 * y])
                    }
                }
                a[0] ^= rc[round]
            }
        }
    }
}
