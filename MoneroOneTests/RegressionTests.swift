import XCTest
import CoreLocation
import CoreImage.CIFilterBuiltins
import AVFoundation
import UIKit
import SwiftUI
import MoneroKit
import HsToolKit
import ObjectiveC
import SQLite3
@testable import MoneroOne

// MARK: - Wallet Lifecycle Regression Tests

@MainActor
final class WalletLifecycleRegressionTests: XCTestCase {

    var walletManager: WalletManager!

    override func setUp() async throws {
        walletManager = WalletManager()
        walletManager.deleteAllWallets()
        UserDefaults.standard.set(false, forKey: "isTestnet")
    }

    override func tearDown() async throws {
        walletManager.deleteAllWallets()
        walletManager = nil
        UserDefaults.standard.removeObject(forKey: "isTestnet")
    }

    // MARK: - Wallet Creation & Seed Recovery

    /// Create wallet with polyseed, save, retrieve seed — must match exactly
    func testPolyseedCreateAndRecoverRoundTrip() async throws {
        let mnemonic = walletManager.generateNewWallet(type: .polyseed)
        XCTAssertEqual(mnemonic.count, 16, "Polyseed must be 16 words")

        let pin = "123456"
        try walletManager.saveWallet(mnemonic: mnemonic, pin: pin)

        let recovered = try walletManager.getSeedPhrase(pin: pin)
        XCTAssertEqual(recovered, mnemonic, "Recovered seed must match original exactly")
    }

    /// Create wallet with BIP39, save, retrieve seed — must match exactly
    func testBip39CreateAndRecoverRoundTrip() async throws {
        let mnemonic = walletManager.generateNewWallet(type: .bip39)
        XCTAssertEqual(mnemonic.count, 24, "BIP39 must be 24 words")

        let pin = "654321"
        try walletManager.saveWallet(mnemonic: mnemonic, pin: pin)

        let recovered = try walletManager.getSeedPhrase(pin: pin)
        XCTAssertEqual(recovered, mnemonic, "Recovered BIP39 seed must match original")
    }

    /// Seed type is persisted correctly based on word count
    func testSeedTypePersistence() async throws {
        let polyseed = walletManager.generateNewWallet(type: .polyseed)
        try walletManager.saveWallet(mnemonic: polyseed, pin: "1234")

        // Multi-wallet refactor moved seed type from `mainnet_seedType`
        // UserDefault into the per-wallet `WalletInfo.source` field.
        XCTAssertEqual(walletManager.activeWallet?.source, .seed(.polyseed))
    }

    /// Unlock with correct PIN succeeds, wrong PIN fails
    func testUnlockCorrectAndWrongPIN() async throws {
        let mnemonic = walletManager.generateNewWallet()
        try walletManager.saveWallet(mnemonic: mnemonic, pin: "123456")

        // Correct PIN
        try await walletManager.unlock(pin: "123456")
        XCTAssertTrue(walletManager.isUnlocked)

        walletManager.lock()

        // Wrong PIN
        do {
            try await walletManager.unlock(pin: "000000")
            XCTFail("Should throw for wrong PIN")
        } catch {
            // Expected
        }
        XCTAssertFalse(walletManager.isUnlocked)
    }

    /// Lock clears ALL sensitive state
    func testLockClearsAllState() async throws {
        let mnemonic = walletManager.generateNewWallet()
        try walletManager.saveWallet(mnemonic: mnemonic, pin: "1234")
        try await walletManager.unlock(pin: "1234")

        walletManager.lock()

        XCTAssertFalse(walletManager.isUnlocked)
        XCTAssertEqual(walletManager.balance, 0)
        XCTAssertEqual(walletManager.unlockedBalance, 0)
        XCTAssertEqual(walletManager.address, "")
        XCTAssertEqual(walletManager.primaryAddress, "")
        XCTAssertTrue(walletManager.subaddresses.isEmpty)
        XCTAssertTrue(walletManager.transactions.isEmpty)
        XCTAssertEqual(walletManager.syncState, .idle)
        XCTAssertEqual(walletManager.connectionStage, .noNetwork)
        XCTAssertEqual(walletManager.daemonHeight, 0)
        XCTAssertEqual(walletManager.walletHeight, 0)
    }

    /// Delete wallet removes everything
    func testDeleteWalletRemovesAllData() async throws {
        let mnemonic = walletManager.generateNewWallet()
        try walletManager.saveWallet(mnemonic: mnemonic, pin: "1234")
        XCTAssertTrue(walletManager.hasWallet)

        walletManager.deleteWallet()

        XCTAssertFalse(walletManager.hasWallet)
        XCTAssertFalse(walletManager.isUnlocked)
        XCTAssertTrue(walletManager.userCreatedSubaddressIndices.isEmpty)
    }

    /// Wallet survives unlock → lock → unlock cycle
    func testRepeatedUnlockLockCycle() async throws {
        let mnemonic = walletManager.generateNewWallet()
        let pin = "123456"
        try walletManager.saveWallet(mnemonic: mnemonic, pin: pin)

        for _ in 0..<3 {
            try await walletManager.unlock(pin: pin)
            XCTAssertTrue(walletManager.isUnlocked)
            walletManager.lock()
            XCTAssertFalse(walletManager.isUnlocked)
        }

        // Seed should still be recoverable
        let recovered = try walletManager.getSeedPhrase(pin: pin)
        XCTAssertEqual(recovered, mnemonic)
    }

    /// Mnemonic validation accepts correct word counts, rejects others
    func testMnemonicValidation() async throws {
        // 16-word polyseed should be accepted
        let polyseed = walletManager.generateNewWallet(type: .polyseed)
        try await walletManager.restoreWallet(mnemonic: polyseed, pin: "1234")
        walletManager.deleteWallet()

        // 6-word invalid should be rejected
        let invalid = ["one", "two", "three", "four", "five", "six"]
        do {
            try await walletManager.restoreWallet(mnemonic: invalid, pin: "1234")
            XCTFail("6 words should be rejected")
        } catch {}

        // Empty should be rejected
        do {
            try await walletManager.restoreWallet(mnemonic: [], pin: "1234")
            XCTFail("no words should be rejected")
        } catch {}
    }

    /// Send and estimateFee throw when wallet is locked
    func testSendAndFeeThrowWhenLocked() async {
        do {
            _ = try await walletManager.send(to: "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A", amount: 1.0)
            XCTFail("send should throw when locked")
        } catch {
            XCTAssertEqual(error as? WalletError, .notUnlocked)
        }

        do {
            _ = try await walletManager.sendAll(to: "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A")
            XCTFail("sendAll should throw when locked")
        } catch {
            XCTAssertEqual(error as? WalletError, .notUnlocked)
        }

        do {
            _ = try await walletManager.estimateFee(to: "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A", amount: 1.0)
            XCTFail("estimateFee should throw when locked")
        } catch {
            XCTAssertEqual(error as? WalletError, .notUnlocked)
        }

        // The review's real transaction: a transfer and a sweep.
        for amount in [Decimal(1), nil] {
            do {
                _ = try await walletManager.prepareSend(to: "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A", amount: amount)
                XCTFail("prepareSend should throw when locked")
            } catch {
                XCTAssertEqual(error as? WalletError, .notUnlocked)
            }
        }
    }

    /// Restore height is saved per-wallet (multi-wallet model — each
    /// network gets its own WalletInfo so heights can't bleed across).
    func testRestoreHeightPerNetwork() async throws {
        let mnemonic = walletManager.generateNewWallet()

        UserDefaults.standard.set(false, forKey: "isTestnet")
        try walletManager.saveWallet(mnemonic: mnemonic, pin: "1234", restoreHeight: 3000000)
        XCTAssertEqual(walletManager.activeWallet?.restoreHeight, 3000000)

        UserDefaults.standard.set(true, forKey: "isTestnet")
        let wm2 = WalletManager()
        try wm2.saveWallet(mnemonic: mnemonic, pin: "1234", restoreHeight: 1500000)
        XCTAssertEqual(wm2.activeWallet?.restoreHeight, 1500000)

        wm2.deleteWallet()
        UserDefaults.standard.set(false, forKey: "isTestnet")
        XCTAssertEqual(walletManager.activeWallet?.restoreHeight, 3000000)
        walletManager.deleteWallet()
    }
}

// MARK: - PIN Management Regression Tests

final class PINManagementRegressionTests: XCTestCase {

    var keychain: KeychainStorage!

    override func setUp() {
        keychain = KeychainStorage()
        keychain.deleteSeed()
        keychain.deleteBiometricPin()
        keychain.resetFailedAttempts()
        UserDefaults.standard.set(false, forKey: "isTestnet")
    }

    override func tearDown() {
        keychain.deleteSeed()
        keychain.deleteBiometricPin()
        keychain.resetFailedAttempts()
        keychain = nil
        UserDefaults.standard.removeObject(forKey: "isTestnet")
    }

    // MARK: - 4-Digit PIN

    func testFourDigitPINSaveAndRetrieve() throws {
        let seed = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        try keychain.saveSeed(seed, pin: "1234")

        let retrieved = try keychain.getSeed(pin: "1234")
        XCTAssertEqual(retrieved, seed)
    }

    func testFourDigitPINWrongPINReturnsNil() throws {
        let seed = "test seed phrase"
        try keychain.saveSeed(seed, pin: "1234")

        let result = try keychain.getSeed(pin: "4321")
        XCTAssertNil(result)
    }

    // MARK: - 6-Digit PIN

    func testSixDigitPINSaveAndRetrieve() throws {
        let seed = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        try keychain.saveSeed(seed, pin: "123456")

        let retrieved = try keychain.getSeed(pin: "123456")
        XCTAssertEqual(retrieved, seed)
    }

    func testSixDigitPINWrongPINReturnsNil() throws {
        let seed = "test seed phrase"
        try keychain.saveSeed(seed, pin: "123456")

        let result = try keychain.getSeed(pin: "654321")
        XCTAssertNil(result)
    }

    // MARK: - PIN Change

    func testChangePINFromFourToSix() throws {
        let seed = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        let oldPin = "1234"
        let newPin = "123456"

        // Save with 4-digit
        try keychain.saveSeed(seed, pin: oldPin)
        XCTAssertEqual(try keychain.getSeed(pin: oldPin), seed)

        // Change to 6-digit
        try keychain.saveSeed(seed, pin: newPin)

        // Old PIN should fail
        XCTAssertNil(try keychain.getSeed(pin: oldPin))
        // New PIN should work
        XCTAssertEqual(try keychain.getSeed(pin: newPin), seed)
    }

    func testChangePINFromSixToFour() throws {
        let seed = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        let oldPin = "123456"
        let newPin = "1234"

        try keychain.saveSeed(seed, pin: oldPin)
        try keychain.saveSeed(seed, pin: newPin)

        XCTAssertNil(try keychain.getSeed(pin: oldPin))
        XCTAssertEqual(try keychain.getSeed(pin: newPin), seed)
    }

    // MARK: - PIN Length Persistence

    func testPinLengthSaveAndRetrieve() {
        keychain.savePinLength(4)
        XCTAssertEqual(keychain.getPinLength(), 4)

        keychain.savePinLength(6)
        XCTAssertEqual(keychain.getPinLength(), 6)
    }

    func testPinLengthSurvivesMultipleWrites() {
        for length in [4, 6, 4, 6, 4] {
            keychain.savePinLength(length)
            XCTAssertEqual(keychain.getPinLength(), length)
        }
    }

    // MARK: - PIN with Leading Zeros

    func testPINWithAllZeros() throws {
        let seed = "test seed phrase"
        try keychain.saveSeed(seed, pin: "0000")
        XCTAssertEqual(try keychain.getSeed(pin: "0000"), seed)
    }

    func testPINWithLeadingZeros() throws {
        let seed = "test seed phrase"
        try keychain.saveSeed(seed, pin: "000123")
        XCTAssertEqual(try keychain.getSeed(pin: "000123"), seed)
        XCTAssertNil(try keychain.getSeed(pin: "123"))  // Different PIN!
    }

    // MARK: - Network-Specific Seed Isolation

    func testMainnetAndTestnetSeedsAreSeparate() throws {
        let mainnetSeed = "mainnet seed one two three four five six seven eight nine ten"
        let testnetSeed = "testnet seed alpha beta gamma delta epsilon zeta eta theta iota"
        let pin = "1234"

        // Save mainnet
        UserDefaults.standard.set(false, forKey: "isTestnet")
        try keychain.saveSeed(mainnetSeed, pin: pin)

        // Save testnet
        UserDefaults.standard.set(true, forKey: "isTestnet")
        try keychain.saveSeed(testnetSeed, pin: pin)

        // Verify isolation
        UserDefaults.standard.set(false, forKey: "isTestnet")
        XCTAssertEqual(try keychain.getSeed(pin: pin), mainnetSeed)

        UserDefaults.standard.set(true, forKey: "isTestnet")
        XCTAssertEqual(try keychain.getSeed(pin: pin), testnetSeed)

        // Cleanup
        keychain.deleteSeed()
        UserDefaults.standard.set(false, forKey: "isTestnet")
        keychain.deleteSeed()
    }

    func testDeleteSeedOnOneNetworkDoesNotAffectOther() throws {
        let mainnetSeed = "mainnet seed"
        let testnetSeed = "testnet seed"
        let pin = "1234"

        UserDefaults.standard.set(false, forKey: "isTestnet")
        try keychain.saveSeed(mainnetSeed, pin: pin)

        UserDefaults.standard.set(true, forKey: "isTestnet")
        try keychain.saveSeed(testnetSeed, pin: pin)

        // Delete testnet
        keychain.deleteSeed()
        XCTAssertFalse(keychain.hasSeed())

        // Mainnet still there
        UserDefaults.standard.set(false, forKey: "isTestnet")
        XCTAssertTrue(keychain.hasSeed())
        XCTAssertEqual(try keychain.getSeed(pin: pin), mainnetSeed)

        keychain.deleteSeed()
    }
}

// MARK: - Address Validation Regression Tests

@MainActor
final class AddressValidationRegressionTests: XCTestCase {

    var walletManager: WalletManager!

    override func setUp() async throws {
        UserDefaults.standard.set(false, forKey: "isTestnet")
        walletManager = WalletManager()
    }

    override func tearDown() async throws {
        walletManager = nil
    }

    func testValidMainnetStandardAddress() {
        let addr = "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A"
        XCTAssertTrue(walletManager.isValidAddress(addr))
    }

    func testValidSubaddress() {
        let addr = "888tNkZrPN6JsEgekjMnABU4TBzc2Dt29EPAvkRxbANsAnjyPbb3iQ1YBRk1UXcdRsiKc9dhwMVgN5S9cQUiyoogDavup3H"
        XCTAssertTrue(walletManager.isValidAddress(addr))
    }

    func testEmptyAddressInvalid() {
        XCTAssertFalse(walletManager.isValidAddress(""))
    }

    func testGarbageAddressInvalid() {
        XCTAssertFalse(walletManager.isValidAddress("not-a-valid-address"))
    }

    func testTruncatedAddressInvalid() {
        XCTAssertFalse(walletManager.isValidAddress("44AFFq5kSiGBoZ4NMDw"))
    }

    func testBitcoinAddressRejected() {
        XCTAssertFalse(walletManager.isValidAddress("bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"))
    }

    func testEthereumAddressRejected() {
        XCTAssertFalse(walletManager.isValidAddress("0x742d35Cc6634C0532925a3b844Bc9e7595f2bD3e"))
    }
}

// MARK: - QR Code Generation Regression Tests

final class QRCodeRegressionTests: XCTestCase {

    func testQRCodeGeneratesForMoneroAddress() {
        let address = "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A"
        let content = "monero:\(address)"

        let qrImage = generateTestQRImage(from: content)
        XCTAssertNotNil(qrImage, "QR code should generate for Monero address")
    }

    func testQRCodeGeneratesForSubaddress() {
        let subaddress = "888tNkZrPN6JsEgekjMnABU4TBzc2Dt29EPAvkRxbANsAnjyPbb3iQ1YBRk1UXcdRsiKc9dhwMVgN5S9cQUiyoogDavup3H"
        let content = "monero:\(subaddress)"

        let qrImage = generateTestQRImage(from: content)
        XCTAssertNotNil(qrImage, "QR code should generate for subaddress")
    }

    func testQRCodeGeneratesForAddressWithAmount() {
        let content = "monero:44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A?tx_amount=1.5"

        let qrImage = generateTestQRImage(from: content)
        XCTAssertNotNil(qrImage, "QR code should generate for address with amount")
    }

    func testQRCodeHasNonZeroSize() {
        let content = "monero:44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A"

        guard let image = generateTestQRImage(from: content) else {
            XCTFail("Failed to generate QR image")
            return
        }

        XCTAssertGreaterThan(image.size.width, 0)
        XCTAssertGreaterThan(image.size.height, 0)
    }

    func testQRCodeEmptyStringStillGenerates() {
        // Even empty content should produce a valid QR code
        let qrImage = generateTestQRImage(from: "")
        // CIFilter may or may not generate for empty, but shouldn't crash
        // The important thing is no crash
    }

    /// Helper: generate QR image using CIFilter (same as QRCodeView)
    private func generateTestQRImage(from string: String) -> UIImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()

        guard let data = string.data(using: .utf8) else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("H", forKey: "inputCorrectionLevel")

        guard let outputImage = filter.outputImage else { return nil }

        let scale: CGFloat = 300 / outputImage.extent.size.width
        let scaledImage = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        guard let cgImage = context.createCGImage(scaledImage, from: scaledImage.extent) else {
            return nil
        }

        return UIImage(cgImage: cgImage)
    }

    // MARK: Scanning the code as the app draws it

    /// The QR as `QRCodeView` draws it, with the flat mark in its cleared
    /// center, still decodes to the full text at every size the app
    /// uses: Donation 240, Receive 280, focus mode 338 on a 402pt phone,
    /// the share and save image 400, and focus mode on a wide display 448.
    @MainActor
    func testQRCodeViewWithLogoDecodesAtAppSizes() throws {
        let contents = [
            "monero:44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A",
            "monero:888tNkZrPN6JsEgekjMnABU4TBzc2Dt29EPAvkRxbANsAnjyPbb3iQ1YBRk1UXcdRsiKc9dhwMVgN5S9cQUiyoogDavup3H?tx_amount=0.5",
        ]
        for content in contents {
            for size in [240, 280, 338, 400, 448] as [CGFloat] {
                let image = try XCTUnwrap(QRCodeRenderer.renderToImage(content: content, size: size))
                XCTAssertEqual(decodedMessages(in: image), [content], "\(content.prefix(12)) at \(Int(size))pt")
            }
        }
    }

    /// Focus mode eases the screen up to full brightness as it opens and
    /// back down as it closes, and puts the old level back at once when it
    /// goes away mid-way.
    @MainActor
    func testFullscreenBrightnessBoostsAndRestores() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        // The simulator's screen keeps its level, so a stand-in takes it.
        let screen = TestScreen()
        screen.brightness = 0.3

        let window = UIWindow(windowScene: scene)
        let view = FullBrightness.BrightnessView()
        view.testScreen = screen
        window.addSubview(view)
        XCTAssertEqual(screen.brightness, 0.3, accuracy: 0.01, "Full brightness waits for focus mode to open")

        view.setOn(true)
        XCTAssertLessThan(screen.brightness, 0.5, "The level eases up, it does not jump")
        XCTAssertTrue(spin(until: { abs(screen.brightness - 1) < 0.01 }), "Level \(screen.brightness), expected 1")

        view.setOn(false)
        XCTAssertGreaterThan(screen.brightness, 0.8, "The level eases down, it does not jump")
        XCTAssertTrue(spin(until: { abs(screen.brightness - 0.3) < 0.01 }), "Level \(screen.brightness), expected 0.3")

        // Gone mid-way up: the old level at once, and the ramp stops.
        view.setOn(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        view.removeFromSuperview()
        XCTAssertEqual(screen.brightness, 0.3, accuracy: 0.01)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(screen.brightness, 0.3, accuracy: 0.01)
    }

    private final class TestScreen: BrightnessScreen {
        var brightness: CGFloat = 0.5
    }

    /// Runs the main run loop until `condition` holds, for at most `timeout`.
    @MainActor
    private func spin(until condition: () -> Bool, timeout: TimeInterval = 2) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func decodedMessages(in image: UIImage) -> [String] {
        guard let ciImage = CIImage(image: image),
              let detector = CIDetector(
                ofType: CIDetectorTypeQRCode,
                context: nil,
                options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
              ) else { return [] }
        return detector.features(in: ciImage).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }
}

// MARK: - Decimal Input Filtering Regression Tests

final class DecimalInputFilteringTests: XCTestCase {

    /// Mirror the filterDecimalInput logic from SendView for testability
    private func filterDecimalInput(_ input: String) -> String {
        var hasDecimal = false
        var result = ""

        for char in input {
            if char.isNumber {
                result.append(char)
            } else if char == "." && !hasDecimal {
                hasDecimal = true
                result.append(char)
            }
        }

        // Limit decimal places to 12 (Monero's precision)
        if let decimalIndex = result.firstIndex(of: ".") {
            let afterDecimal = result.distance(from: decimalIndex, to: result.endIndex) - 1
            if afterDecimal > 12 {
                result = String(result.prefix(result.count - (afterDecimal - 12)))
            }
        }

        return result
    }

    func testWholeNumber() {
        XCTAssertEqual(filterDecimalInput("100"), "100")
    }

    func testDecimalNumber() {
        XCTAssertEqual(filterDecimalInput("1.5"), "1.5")
    }

    func testMultipleDecimalPointsFiltered() {
        XCTAssertEqual(filterDecimalInput("1.2.3"), "1.23")
    }

    func testLettersFiltered() {
        XCTAssertEqual(filterDecimalInput("1a2b3"), "123")
    }

    func testSpecialCharsFiltered() {
        XCTAssertEqual(filterDecimalInput("$1,000.50"), "1000.50")
    }

    func testEmptyString() {
        XCTAssertEqual(filterDecimalInput(""), "")
    }

    func testDecimalPlacesLimitedTo12() {
        let input = "1.1234567890123456"
        let result = filterDecimalInput(input)
        let parts = result.split(separator: ".")
        XCTAssertEqual(parts.count, 2)
        XCTAssertLessThanOrEqual(parts[1].count, 12)
    }

    func testExactly12DecimalPlaces() {
        let input = "1.123456789012"
        XCTAssertEqual(filterDecimalInput(input), "1.123456789012")
    }

    func testLeadingDecimal() {
        XCTAssertEqual(filterDecimalInput(".5"), ".5")
    }

    func testTrailingDecimal() {
        XCTAssertEqual(filterDecimalInput("5."), "5.")
    }

    func testZeroAmount() {
        XCTAssertEqual(filterDecimalInput("0"), "0")
        XCTAssertEqual(filterDecimalInput("0.0"), "0.0")
    }
}

// MARK: - Amount Paste Regression Tests

/// Paste on the amount step took every digit of any clipboard text, so an address gave junk digits.
/// Now only a whole-text amount pastes (same cases as Android's AmountInputPasteTest).
final class AmountPasteTests: XCTestCase {

    func testOneAmountPastes() {
        XCTAssertEqual(SendAmountStep.pastedAmount("1.5", decimalSeparator: "."), "1.5")
        XCTAssertEqual(SendAmountStep.pastedAmount(" 0.123456789012\n", decimalSeparator: "."), "0.123456789012")
        XCTAssertEqual(SendAmountStep.pastedAmount("12", decimalSeparator: "."), "12")
        XCTAssertEqual(SendAmountStep.pastedAmount(".5", decimalSeparator: "."), ".5")
    }

    func testTheLocaleSeparatorOrADotPastes() {
        XCTAssertEqual(SendAmountStep.pastedAmount("12,30", decimalSeparator: ","), "12.30")
        XCTAssertEqual(SendAmountStep.pastedAmount("12.30", decimalSeparator: ","), "12.30")
        XCTAssertNil(SendAmountStep.pastedAmount("12,30", decimalSeparator: "."))
    }

    func testAnAddressLeavesTheAmount() {
        let address = "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A"
        XCTAssertNil(SendAmountStep.pastedAmount(address, decimalSeparator: "."))
        XCTAssertNil(SendAmountStep.pastedAmount("monero:\(address)?tx_amount=1.5", decimalSeparator: "."))
    }

    func testDigitsAreNeverTakenOutOfOtherText() {
        XCTAssertNil(SendAmountStep.pastedAmount("", decimalSeparator: "."))
        XCTAssertNil(SendAmountStep.pastedAmount(".", decimalSeparator: "."))
        XCTAssertNil(SendAmountStep.pastedAmount("hello", decimalSeparator: "."))
        XCTAssertNil(SendAmountStep.pastedAmount("1.5 XMR", decimalSeparator: "."))
        XCTAssertNil(SendAmountStep.pastedAmount("$12.30", decimalSeparator: "."))
        XCTAssertNil(SendAmountStep.pastedAmount("1,234.56", decimalSeparator: "."))
        XCTAssertNil(SendAmountStep.pastedAmount("1.2.3", decimalSeparator: "."))
        XCTAssertNil(SendAmountStep.pastedAmount("1 000", decimalSeparator: "."))
        XCTAssertNil(SendAmountStep.pastedAmount("0.1234567890123", decimalSeparator: "."))
        XCTAssertNil(SendAmountStep.pastedAmount("١٢", decimalSeparator: "."))
    }
}

// MARK: - Send Amount Start Unit Tests

/// With Fiat Mode on, the Send amount started in XMR. Every amount follows Fiat Mode, so it starts in
/// fiat, except with no usable price or an amount that is already filled in.
final class SendAmountStartUnitTests: XCTestCase {

    private let price = 165.42

    func testFiatModeOnStartsInFiat() {
        XCTAssertTrue(SendAmountStep.startsInFiat(fiatMode: true, price: price, amount: ""))
    }

    func testFiatModeOffStartsInXMR() {
        XCTAssertFalse(SendAmountStep.startsInFiat(fiatMode: false, price: price, amount: ""))
        XCTAssertFalse(SendAmountStep.startsInFiat(fiatMode: false, price: nil, amount: ""))
    }

    func testNoPriceStartsInXMR() {
        XCTAssertFalse(SendAmountStep.startsInFiat(fiatMode: true, price: nil, amount: ""))
        XCTAssertFalse(SendAmountStep.startsInFiat(fiatMode: true, price: 0, amount: ""))
        XCTAssertFalse(SendAmountStep.startsInFiat(fiatMode: true, price: .nan, amount: ""))
    }

    func testAFilledInAmountStartsInXMR() {
        XCTAssertFalse(SendAmountStep.startsInFiat(fiatMode: true, price: price, amount: "1.5"))
        XCTAssertFalse(SendAmountStep.startsInFiat(fiatMode: false, price: price, amount: "1.5"))
    }

    // Receive's request amount follows the same rule.

    func testReceiveRequestStartsInFiatWithFiatMode() {
        XCTAssertTrue(ReceiveView.startsInFiat(fiatMode: true, price: price, amount: "", fiatAmount: ""))
        XCTAssertFalse(ReceiveView.startsInFiat(fiatMode: false, price: price, amount: "", fiatAmount: ""))
        XCTAssertFalse(ReceiveView.startsInFiat(fiatMode: true, price: nil, amount: "", fiatAmount: ""))
        XCTAssertFalse(ReceiveView.startsInFiat(fiatMode: true, price: price, amount: "0.5", fiatAmount: ""))
        XCTAssertFalse(ReceiveView.startsInFiat(fiatMode: true, price: price, amount: "", fiatAmount: "20"))
    }

    // Back to the recipient and on again: an amount typed in fiat stays in fiat.

    private let typed = SendAmountStep.TypedFiat(fiat: "50", xmr: "0.302260911618")

    func testAmountTypedInFiatComesBackInFiat() {
        XCTAssertEqual(SendAmountStep.restoredFiat(typed, amount: "0.302260911618", price: price), "50")
    }

    func testAnAmountFilledInSinceKeepsXMR() {
        // A QR code or a monero: link filled in another amount.
        XCTAssertNil(SendAmountStep.restoredFiat(typed, amount: "1.5", price: price))
        XCTAssertNil(SendAmountStep.restoredFiat(typed, amount: "", price: price))
    }

    func testAmountTypedInXMRHasNothingToRestore() {
        XCTAssertNil(SendAmountStep.restoredFiat(nil, amount: "0.302260911618", price: price))
    }

    // A monero: link opened while the step shows fiat.

    // The flow drops the typed fiat on any link, so nothing is kept.

    func testALinkWithAnAmountShowsItInXMR() {
        XCTAssertFalse(SendAmountStep.linkKeepsFiat(amount: "0.01"))
        // Back to the recipient and on again: still the link's amount, in XMR.
        XCTAssertNil(SendAmountStep.restoredFiat(nil, amount: "0.01", price: price))
        XCTAssertFalse(SendAmountStep.startsInFiat(fiatMode: true, price: price, amount: "0.01"))
    }

    func testALinkWithTheTypedAmountDropsTheTypedFiatToo() {
        // The link's amount equals the XMR the typed fiat made: the old fiat
        // must not come back either.
        let amount = typed.xmr
        XCTAssertNil(SendAmountStep.restoredFiat(nil, amount: amount, price: price))
    }

    func testALinkWithNoAmountClearsTheAmountInFiat() {
        // The unit stays fiat; the amount starts over, empty.
        XCTAssertTrue(SendAmountStep.linkKeepsFiat(amount: nil))
        // Back to the recipient and on again: a fresh Send, empty, in fiat.
        XCTAssertNil(SendAmountStep.restoredFiat(nil, amount: "", price: price))
        XCTAssertTrue(SendAmountStep.startsInFiat(fiatMode: true, price: price, amount: ""))
    }

    // The note "Amount pre-filled from …" shows until the user first edits the amount.

    func testAnEditHidesThePrefilledNote() {
        for edit in [SendAmountStep.AmountEdit.key, .paste, .max] {
            XCTAssertNil(SendAmountStep.prefill(.paymentLink, after: edit))
            XCTAssertNil(SendAmountStep.prefill(.qrCode, after: edit))
        }
    }

    func testAUnitSwapKeepsThePrefilledNote() {
        // The same amount in the other unit: still the link's.
        XCTAssertEqual(SendAmountStep.prefill(.paymentLink, after: .unitSwap), .paymentLink)
        XCTAssertEqual(SendAmountStep.prefill(.qrCode, after: .unitSwap), .qrCode)
        XCTAssertNil(SendAmountStep.prefill(nil, after: .unitSwap))
    }

    func testNoUsablePriceRestoresNothing() {
        XCTAssertNil(SendAmountStep.restoredFiat(typed, amount: "0.302260911618", price: nil))
        XCTAssertNil(SendAmountStep.restoredFiat(typed, amount: "0.302260911618", price: .nan))
        XCTAssertNil(SendAmountStep.restoredFiat(typed, amount: "0.302260911618", price: 0))
    }

    // A swap to the other unit and back, with no edit, gives back exactly what was there.

    func testXMRToFiatAndBackKeepsTheExactXMR() {
        // 0.02 XMR shows as 3.31 (3.3084 rounded). Showing it is not an edit:
        // the XMR is not worked out again from the rounded fiat.
        let fiat = SendAmountStep.fiatAfterSwap(entered: nil, amount: "0.02", price: price)
        XCTAssertEqual(fiat, "3.31")
        let swapped = SendAmountStep.TypedFiat(fiat: fiat, xmr: "0.02")
        XCTAssertFalse(SendAmountStep.fiatChangeIsEdit(fiat: fiat, amount: "0.02", swapped: swapped))
    }

    func testAFiatEditAfterTheSwapConvertsAgain() {
        let swapped = SendAmountStep.TypedFiat(fiat: "3.31", xmr: "0.02")
        XCTAssertTrue(SendAmountStep.fiatChangeIsEdit(fiat: "3.3", amount: "0.02", swapped: swapped))
        XCTAssertTrue(SendAmountStep.fiatChangeIsEdit(fiat: "3.31", amount: "0.020009672349", swapped: swapped))
        XCTAssertTrue(SendAmountStep.fiatChangeIsEdit(fiat: "3.31", amount: "0.02", swapped: nil))
    }

    func testFiatToXMRAndBackKeepsTheTypedFiat() {
        // "2.50" at the price would show as "2.5": the typed fiat comes back as typed.
        let entered = SendAmountStep.TypedFiat(fiat: "2.50", xmr: "0.015113045581")
        XCTAssertEqual(SendAmountStep.fiatAfterSwap(entered: entered, amount: "0.015113045581", price: price), "2.50")
        let plain = SendAmountStep.TypedFiat(fiat: "2.5", xmr: "0.015113045581")
        XCTAssertEqual(SendAmountStep.fiatAfterSwap(entered: plain, amount: "0.015113045581", price: price), "2.5")
    }

    func testAnXMREditBetweenSwapsUsesThePrice() {
        let entered = SendAmountStep.TypedFiat(fiat: "2.5", xmr: "0.015113045581")
        // 0.016 x 165.42 = 2.64672
        XCTAssertEqual(SendAmountStep.fiatAfterSwap(entered: entered, amount: "0.016", price: price), "2.65")
        XCTAssertEqual(SendAmountStep.fiatAfterSwap(entered: entered, amount: "", price: price), "")
        XCTAssertEqual(SendAmountStep.fiatAfterSwap(entered: nil, amount: "0", price: price), "")
    }
}

/// Review in Fiat Mode: the fiat amount on top and the exact XMR under it,
/// for the amount, the fee and the Total. Fiat Mode off, or no usable
/// price: XMR on top, as before.
final class ReviewAmountLinesTests: XCTestCase {

    private let price = 165.42
    private let xmr = Decimal(string: "0.302260911618")!

    func testFiatModeWithAPricePutsFiatFirst() {
        XCTAssertTrue(ReviewAmountLines.fiatFirst(fiatMode: true, price: price))
        let lines = ReviewAmountLines(xmr: xmr, fiat: "$50.00", fiatFirst: true)
        XCTAssertEqual(lines.primary, "$50.00")
        XCTAssertEqual(lines.secondary, "0.302260911618 XMR")
    }

    func testFiatModeOffKeepsXMRFirst() {
        XCTAssertFalse(ReviewAmountLines.fiatFirst(fiatMode: false, price: price))
        let lines = ReviewAmountLines(xmr: xmr, fiat: "$50.00", fiatFirst: false)
        XCTAssertEqual(lines.primary, "0.302260911618 XMR")
        XCTAssertEqual(lines.secondary, "≈ $50.00")
    }

    func testNoUsablePriceKeepsXMRFirst() {
        XCTAssertFalse(ReviewAmountLines.fiatFirst(fiatMode: true, price: nil))
        XCTAssertFalse(ReviewAmountLines.fiatFirst(fiatMode: true, price: 0))
        XCTAssertFalse(ReviewAmountLines.fiatFirst(fiatMode: true, price: .infinity))
        // No fiat value: XMR alone, even when Fiat Mode asks for fiat first.
        let lines = ReviewAmountLines(xmr: xmr, fiat: nil, fiatFirst: true)
        XCTAssertEqual(lines.primary, "0.302260911618 XMR")
        XCTAssertNil(lines.secondary)
    }

    func testTheXMRUnderTheFiatIsExact() {
        let fee = Decimal(string: "0.00003152")!
        let lines = ReviewAmountLines(xmr: fee, fiat: "$0.01", fiatFirst: true)
        XCTAssertEqual(lines.secondary, "0.00003152 XMR")
    }

    // MARK: VoiceOver (I3c): a value shown fiat first is read fiat first.

    private let fee = Decimal(string: "0.00003152")!

    func testFiatFirstIsSpokenInTheOrderOfTheScreen() {
        let lines = ReviewAmountLines(xmr: fee, fiat: "$0.01", fiatFirst: true)
        XCTAssertTrue(lines.isFiatFirst)
        XCTAssertEqual(lines.spokenFiatFirst, "$0.01, 0.00003152 XMR")
    }

    func testXMRFirstHasNoFiatFirstSpeech() {
        XCTAssertNil(ReviewAmountLines(xmr: fee, fiat: "$0.01", fiatFirst: false).spokenFiatFirst)
        // No fiat value: XMR is on top, even in Fiat Mode.
        let noFiat = ReviewAmountLines(xmr: fee, fiat: nil, fiatFirst: true)
        XCTAssertFalse(noFiat.isFiatFirst)
        XCTAssertNil(noFiat.spokenFiatFirst)
    }

    func testSendReviewFeeLabelFollowsFiatMode() {
        let fiatFirst = ReviewAmountLines(xmr: fee, fiat: "$0.01", fiatFirst: true)
        XCTAssertEqual(SendReviewFee.accessibilityLabel(fee: fee, lines: fiatFirst),
                       "Network fee: $0.01, 0.00003152 XMR")
        let xmrFirst = ReviewAmountLines(xmr: fee, fiat: "$0.01", fiatFirst: false)
        XCTAssertEqual(SendReviewFee.accessibilityLabel(fee: fee, lines: xmrFirst),
                       "Network fee: 0.00003152 XMR")
    }

    func testLinkReviewFeeRowLabelsFollowFiatMode() {
        let fiatFirst = ReviewAmountLines(xmr: fee, fiat: "$0.01", fiatFirst: true)
        XCTAssertEqual(PaymentLinkReviewStep.valueLabel(title: "Claim fee reserve", value: fee, lines: fiatFirst),
                       "Claim fee reserve: $0.01, 0.00003152 XMR")
        let xmrFirst = ReviewAmountLines(xmr: fee, fiat: "$0.01", fiatFirst: false)
        XCTAssertEqual(PaymentLinkReviewStep.valueLabel(title: "Network Fee", value: fee, lines: xmrFirst),
                       "Network Fee: 0.00003152 XMR")
    }

    // MARK: VoiceOver (I3d): the Send hint reads the amount as the screen
    // shows it, and a loading fee row reads "loading" in the app language.

    private let sent = Decimal(string: "0.004181066248")!

    /// The amount's lines as the Reviews build them: Fiat Mode and the price
    /// pick the order, and with no price there is no fiat value.
    private func sentLines(fiatMode: Bool, price: Double?) -> ReviewAmountLines {
        ReviewAmountLines(xmr: sent, fiat: price == nil ? nil : "$2.50",
                          fiatFirst: ReviewAmountLines.fiatFirst(fiatMode: fiatMode, price: price))
    }

    func testSendHintReadsFiatFirstInFiatModeWithAPrice() {
        XCTAssertEqual(SendReviewFee.sendHint(amount: sent, lines: sentLines(fiatMode: true, price: price)),
                       "Double tap to send $2.50, 0.004181066248 XMR")
        XCTAssertEqual(SendReviewFee.sendHint(amount: sent, lines: sentLines(fiatMode: false, price: price)),
                       "Double tap to send 0.004181066248 XMR")
    }

    func testSendHintKeepsXMRWithNoUsablePrice() {
        for fiatMode in [true, false] {
            XCTAssertEqual(SendReviewFee.sendHint(amount: sent, lines: sentLines(fiatMode: fiatMode, price: nil)),
                           "Double tap to send 0.004181066248 XMR")
        }
        XCTAssertEqual(SendReviewFee.sendHint(amount: sent, lines: sentLines(fiatMode: true, price: 0)),
                       "Double tap to send 0.004181066248 XMR")
    }

    // All Funds: the screen shows what the sweep sends, and the hint reads it.

    func testAllFundsSendsTheBuiltTransactionsAmount() {
        // 0.5 XMR built, of a 0.50003152 balance: the built amount, not the balance.
        XCTAssertEqual(SendReviewFee.sweepAmount(prepared: 500_000_000_000,
                                                 unlockedBalance: Decimal(string: "0.50003152")!,
                                                 fee: fee),
                       Decimal(string: "0.5")!)
    }

    func testAllFundsWithNoBuiltTransactionSendsTheBalanceLessTheFee() {
        // A hardware wallet keeps the estimate.
        let shown = SendReviewFee.sweepAmount(prepared: nil, unlockedBalance: Decimal(string: "0.50003152")!, fee: fee)
        XCTAssertEqual(shown, Decimal(string: "0.5")!)
        XCTAssertEqual(SendReviewFee.sendHint(amount: shown, lines: ReviewAmountLines(xmr: shown, fiat: "$82.71", fiatFirst: false)),
                       "Double tap to send 0.5000 XMR")
    }

    func testLinkFundHintReadsFiatFirstInFiatModeWithAPrice() {
        XCTAssertEqual(PaymentLinkReviewStep.fundHint(amount: sent, lines: sentLines(fiatMode: true, price: price)),
                       "Double tap to fund the link with $2.50, 0.004181066248 XMR")
        XCTAssertEqual(PaymentLinkReviewStep.fundHint(amount: sent, lines: sentLines(fiatMode: false, price: price)),
                       "Double tap to fund the link with 0.004181066248 XMR")
    }

    func testLinkFundHintKeepsXMRWithNoUsablePrice() {
        for fiatMode in [true, false] {
            XCTAssertEqual(PaymentLinkReviewStep.fundHint(amount: sent, lines: sentLines(fiatMode: fiatMode, price: nil)),
                           "Double tap to fund the link with 0.004181066248 XMR")
        }
        XCTAssertEqual(PaymentLinkReviewStep.fundHint(amount: sent, lines: sentLines(fiatMode: true, price: .infinity)),
                       "Double tap to fund the link with 0.004181066248 XMR")
    }

    func testLinkFeeRowLoadingLabelIsLocalized() throws {
        XCTAssertEqual(PaymentLinkReviewStep.loadingLabel(title: "Network Fee"), "Network Fee: loading")
        let de = try XCTUnwrap(Bundle.main.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        XCTAssertEqual(PaymentLinkReviewStep.loadingLabel(title: "Netzwerkgebühr", bundle: de),
                       "Netzwerkgebühr: wird geladen")
        let fr = try XCTUnwrap(Bundle.main.path(forResource: "fr", ofType: "lproj").flatMap(Bundle.init(path:)))
        XCTAssertEqual(PaymentLinkReviewStep.loadingLabel(title: "Frais de réseau", bundle: fr),
                       "Frais de réseau\u{00A0}: chargement")
    }

    func testFiatFirstHintsAreTranslated() throws {
        let de = try XCTUnwrap(Bundle.main.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        XCTAssertEqual(de.localizedString(forKey: "Double tap to send %@", value: nil, table: nil),
                       "Doppeltippen, um %@ zu senden")
        XCTAssertEqual(de.localizedString(forKey: "Double tap to fund the link with %@", value: nil, table: nil),
                       "Doppeltippen, um den Link mit %@ zu füllen")
    }

    @MainActor
    func testPriceServiceOrderNeedsFiatModeAndAPlausiblePrice() {
        let service = PriceService()
        let saved = (service.showFiatFirst, service.xmrPrice)
        defer { service.showFiatFirst = saved.0; service.xmrPrice = saved.1 }
        service.showFiatFirst = true
        service.xmrPrice = price
        XCTAssertTrue(ReviewAmountLines(xmr: xmr, priceService: service).isFiatFirst)
        service.xmrPrice = nil
        XCTAssertFalse(ReviewAmountLines(xmr: xmr, priceService: service).isFiatFirst)
        service.xmrPrice = price
        service.showFiatFirst = false
        XCTAssertFalse(ReviewAmountLines(xmr: xmr, priceService: service).isFiatFirst)
    }
}

// MARK: - Connection Stage Regression Tests

final class ConnectionStageRegressionTests: XCTestCase {

    func testAllStagesHaveDisplayText() {
        let stages: [ConnectionStage] = [
            .noNetwork,
            .reachingNode,
            .connecting,
            .loadingBlocks(wallet: 100, daemon: 3000000),
            .syncing,
            .synced
        ]

        for stage in stages {
            XCTAssertFalse(stage.displayText.isEmpty, "\(stage) should have display text")
        }
    }

    func testStageIndicesAreSequential() {
        XCTAssertEqual(ConnectionStage.noNetwork.stageIndex, 0)
        XCTAssertEqual(ConnectionStage.reachingNode.stageIndex, 1)
        XCTAssertEqual(ConnectionStage.connecting.stageIndex, 2)
        XCTAssertEqual(ConnectionStage.loadingBlocks(wallet: 0, daemon: 0).stageIndex, 3)
        XCTAssertEqual(ConnectionStage.syncing.stageIndex, 4)
        XCTAssertEqual(ConnectionStage.synced.stageIndex, 5)
    }

    func testLoadingBlocksDisplayFormat() {
        // Small heights
        let small = ConnectionStage.loadingBlocks(wallet: 500, daemon: 900)
        XCTAssertTrue(small.displayText.contains("500"))
        XCTAssertTrue(small.displayText.contains("900"))

        // Large heights (millions)
        let large = ConnectionStage.loadingBlocks(wallet: 2500000, daemon: 3200000)
        XCTAssertTrue(large.displayText.contains("M"), "Should format large heights with M suffix")
    }

    func testSyncStateEquality() {
        XCTAssertEqual(WalletManager.SyncState.idle, WalletManager.SyncState.idle)
        XCTAssertEqual(WalletManager.SyncState.synced, WalletManager.SyncState.synced)
        XCTAssertNotEqual(WalletManager.SyncState.idle, WalletManager.SyncState.synced)
    }
}

// MARK: - XMR Formatting Regression Tests

final class XMRFormattingRegressionTests: XCTestCase {

    func testFormatZero() {
        XCTAssertEqual(MoneroOne.XMRFormatter.format(0), "0.0000")
    }

    func testFormatCompactKeepsFourDecimalsAndFourSignificantDigits() {
        let cases: [(String, String)] = [
            ("0", "0.0000"),
            ("3.119", "3.1190"),
            ("1234.56789", "1,234.5678"),
            ("0.0025", "0.0025"),
            ("0.09974088", "0.09974"),
            ("0.00185092", "0.00185"),
            ("0.000580526955", "0.0005805"),
            ("0.00000834", "0.00000834"),
            ("0.000000000001", "0.000000000001"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(MoneroOne.XMRFormatter.formatCompact(Decimal(string: input)!), expected, input)
        }
    }

    func testFormatCompactRoundsTowardZero() {
        // Never shows more than the real amount.
        XCTAssertEqual(MoneroOne.XMRFormatter.formatCompact(Decimal(string: "1.999999999999")!), "1.9999")
        XCTAssertEqual(MoneroOne.XMRFormatter.formatCompact(Decimal(string: "0.000999999")!), "0.0009999")
    }

    func testFormatOneXMR() {
        XCTAssertEqual(MoneroOne.XMRFormatter.format(1), "1.0000")
    }

    func testFormatSmallAmount() {
        let result = MoneroOne.XMRFormatter.format(Decimal(string: "0.0001")!)
        XCTAssertEqual(result, "0.0001")
    }

    func testFormatLargeAmount() {
        let result = MoneroOne.XMRFormatter.format(Decimal(1000000))
        XCTAssertTrue(result.contains("1,000,000") || result.contains("1000000"),
                      "Should handle large amounts: got \(result)")
    }

    func testFormatPreservesPrecision() {
        let value = Decimal(string: "1.123456789012")!
        let result = MoneroOne.XMRFormatter.format(value)

        // Should have at least 4 decimal places
        let parts = result.split(separator: ".")
        XCTAssertGreaterThanOrEqual(parts[1].count, 4)
        // Should not exceed 12
        XCTAssertLessThanOrEqual(parts[1].count, 12)
    }

    func testFormatNeverReturnsEmpty() {
        let values: [Decimal] = [0, 1, 0.0001, 999999, Decimal(string: "0.000000000001")!]
        for value in values {
            let result = MoneroOne.XMRFormatter.format(value)
            XCTAssertFalse(result.isEmpty, "Format should never return empty for \(value)")
        }
    }
}

// MARK: - Trusted Location Regression Tests

final class TrustedLocationRegressionTests: XCTestCase {

    func testTrustedLocationCodableRoundTrip() throws {
        let original = TrustedLocation(
            name: "Home",
            coordinate: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
            radius: 500
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(TrustedLocation.self, from: data)

        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.name, original.name)
        XCTAssertEqual(decoded.coordinate.latitude, original.coordinate.latitude, accuracy: 0.0001)
        XCTAssertEqual(decoded.coordinate.longitude, original.coordinate.longitude, accuracy: 0.0001)
        XCTAssertEqual(decoded.radius, original.radius)
    }

    func testTrustedLocationContainsPointInside() {
        let location = TrustedLocation(
            name: "Test",
            coordinate: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
            radius: 1000
        )

        // Point very close to center
        let nearbyPoint = CLLocation(latitude: 37.7750, longitude: -122.4195)
        XCTAssertTrue(location.contains(nearbyPoint), "Should contain nearby point")
    }

    func testTrustedLocationRejectsPointOutside() {
        let location = TrustedLocation(
            name: "Test",
            coordinate: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
            radius: 100  // Very small radius
        )

        // Point far away
        let farPoint = CLLocation(latitude: 38.0, longitude: -122.0)
        XCTAssertFalse(location.contains(farPoint), "Should reject far point")
    }

    func testTrustedLocationRegionProperties() {
        let location = TrustedLocation(
            name: "Office",
            coordinate: CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0060),
            radius: 200
        )

        let region = location.region
        XCTAssertEqual(region.identifier, location.id.uuidString)
        XCTAssertEqual(region.radius, 200)
        XCTAssertTrue(region.notifyOnEntry)
        XCTAssertTrue(region.notifyOnExit)
    }

    func testRadiusPresets() {
        XCTAssertEqual(TrustedLocation.RadiusPreset.small.rawValue, 200)
        XCTAssertEqual(TrustedLocation.RadiusPreset.medium.rawValue, 500)
        XCTAssertEqual(TrustedLocation.RadiusPreset.large.rawValue, 1000)
        XCTAssertEqual(TrustedLocation.RadiusPreset.extraLarge.rawValue, 2000)
    }

    func testTrustedLocationEquality() {
        let id = UUID()
        let loc1 = TrustedLocation(id: id, name: "Home",
                                    coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0))
        let loc1Copy = TrustedLocation(id: id, name: "Home",
                                        coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0))
        let loc2 = TrustedLocation(id: id, name: "Work",
                                    coordinate: CLLocationCoordinate2D(latitude: 1, longitude: 1))
        let loc3 = TrustedLocation(name: "Other",
                                    coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0))

        // All fields equal = equal (needed for SwiftUI view diffing on rename/move)
        XCTAssertEqual(loc1, loc1Copy)
        // Same ID but different name/coord = not equal (rename triggers SwiftUI update)
        XCTAssertNotEqual(loc1, loc2)
        // Different ID = not equal
        XCTAssertNotEqual(loc1, loc3)
    }
}

// MARK: - Trusted Locations Background Sync Tests

/// iPhone Duo, build 22: the background pause held the sync until the
/// 2-minute poll timer, each wake marked the Live Activity "Synced" before
/// wallet2 had synced (then the % again), and each wake set "Connecting"
/// on a wallet that was connected.
@MainActor
final class TrustedLocationBackgroundSyncTests: XCTestCase {

    func testKeepsSyncingInBackgroundOnlyWhenOnWithSessionAndAllowed() {
        typealias M = TrustedLocationSyncManager
        XCTAssertTrue(M.keepsSyncingInBackground(isEnabled: true, hasBackgroundSession: true, isSyncBlocked: false))
        // Trusted Locations off: pause as before.
        XCTAssertFalse(M.keepsSyncingInBackground(isEnabled: false, hasBackgroundSession: true, isSyncBlocked: false))
        // No background session (no Always permission): iOS suspends the app, so pause.
        XCTAssertFalse(M.keepsSyncingInBackground(isEnabled: true, hasBackgroundSession: false, isSyncBlocked: false))
        // Block Sync outside the trusted zones: pause.
        XCTAssertFalse(M.keepsSyncingInBackground(isEnabled: true, hasBackgroundSession: true, isSyncBlocked: true))
    }

    func testLiveActivityShowsTheRealPercentNotSyncedWhileSyncing() {
        let content = TrustedLocationSyncManager.liveActivityContent(
            for: .syncing(progress: 17, remaining: 159_268), hasDaemonConnection: true)
        XCTAssertEqual(content, .syncing(progress: 17, remaining: 159_268))
        XCTAssertNotEqual(content, .synced)
    }

    func testLiveActivityShowsSyncedOnlyWhenSynced() {
        XCTAssertEqual(TrustedLocationSyncManager.liveActivityContent(for: .synced, hasDaemonConnection: true), .synced)
    }

    func testLiveActivityShowsConnectingOnlyWithoutANodeConnection() {
        typealias M = TrustedLocationSyncManager
        XCTAssertEqual(M.liveActivityContent(for: .connecting, hasDaemonConnection: false), .connecting)
        XCTAssertEqual(M.liveActivityContent(for: .idle, hasDaemonConnection: false), .connecting)
        // A wake on a connected wallet keeps the % or "Synced" it shows.
        XCTAssertNil(M.liveActivityContent(for: .connecting, hasDaemonConnection: true))
        XCTAssertNil(M.liveActivityContent(for: .idle, hasDaemonConnection: true))
        XCTAssertNil(M.liveActivityContent(for: .error("Node unreachable"), hasDaemonConnection: false))
    }

    // iPhone Duo, 1.1.1 (14): the blue location indicator stayed after
    // Trusted Locations was switched off. Sessions that earlier runs left
    // running were never taken over, so nothing could end them.

    func testLaunchWithTrustedLocationsOffEndsEveryLaunchSessionSoon() {
        let factory = FakeSessionFactory()
        let manager = TrustedLocationSyncManager(isEnabled: false, makeSession: factory.make)
        manager.resumeBackgroundSessionAtLaunch(count: 3, endDelay: 0.1)
        XCTAssertEqual(factory.made.count, 3, "one object per parked session")
        // Ended at once, an object never reached locationd.
        XCTAssertEqual(factory.made.map(\.invalidations), [0, 0, 0], "not at once")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(factory.made.map(\.invalidations), [1, 1, 1], "all ended after the delay")
    }

    func testLaunchWithTrustedLocationsOnKeepsOneSessionUntilSwitchedOff() {
        let factory = FakeSessionFactory()
        let manager = TrustedLocationSyncManager(isEnabled: true, makeSession: factory.make)
        manager.resumeBackgroundSessionAtLaunch(count: 3, endDelay: 0.1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(factory.made.map(\.invalidations), [0, 1, 1], "one kept while on")
        manager.setEnabled(false)
        XCTAssertEqual(factory.made.map(\.invalidations), [1, 1, 1], "switching off ends it")
    }

    func testSwitchedOffBeforeTheDelayEndsEachSessionOnce() {
        let factory = FakeSessionFactory()
        let manager = TrustedLocationSyncManager(isEnabled: true, makeSession: factory.make)
        manager.resumeBackgroundSessionAtLaunch(count: 2, endDelay: 0.1)
        manager.setEnabled(false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(factory.made.map(\.invalidations), [1, 1])
    }
}

@MainActor
private final class FakeSessionFactory {
    private(set) var made: [FakeBackgroundSession] = []
    func make() -> BackgroundActivitySession {
        let session = FakeBackgroundSession()
        made.append(session)
        return session
    }
}

private final class FakeBackgroundSession: BackgroundActivitySession {
    private(set) var invalidations = 0
    func invalidate() { invalidations += 1 }
}

// MARK: - Node Manager Regression Tests

@MainActor
final class NodeManagerRegressionTests: XCTestCase {

    override func setUp() async throws {
        UserDefaults.standard.set(false, forKey: "isTestnet")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "isTestnet")
        UserDefaults.standard.removeObject(forKey: "customNodes")
        UserDefaults.standard.removeObject(forKey: "selectedNodeURL")
    }

    func testDefaultNodesExist() {
        XCTAssertGreaterThanOrEqual(NodeManager.defaultNodes.count, 1)
    }

    func testAddAndRemoveCustomNode() {
        let manager = NodeManager()
        let initialCount = manager.customNodes.count

        manager.addCustomNode(name: "MyNode", url: "https://mynode.com:18081")
        XCTAssertEqual(manager.customNodes.count, initialCount + 1)

        if let node = manager.customNodes.last {
            manager.removeCustomNode(node)
        }
        XCTAssertEqual(manager.customNodes.count, initialCount)
    }

    func testSelectNodePersists() {
        let manager = NodeManager()
        guard let node = NodeManager.defaultNodes.last else { return }

        manager.selectNode(node)
        XCTAssertEqual(manager.selectedNode.url, node.url)

        // Create new manager — should load persisted selection
        let manager2 = NodeManager()
        XCTAssertEqual(manager2.selectedNode.url, node.url)
    }

    func testRemoveSelectedNodeFallsBackToDefault() {
        let manager = NodeManager()

        manager.addCustomNode(name: "Temp", url: "https://temp.com:18081")
        if let customNode = manager.customNodes.first {
            manager.selectNode(customNode)
            manager.removeCustomNode(customNode)
        }

        // Should fall back to a default
        XCTAssertFalse(manager.selectedNode.url.isEmpty)
    }

    func testCustomNodeWithCredentials() {
        let manager = NodeManager()
        manager.addCustomNode(name: "Auth Node", url: "https://auth.com:18081",
                              login: "user", password: "pass")

        let node = manager.customNodes.last
        XCTAssertEqual(node?.login, "user")
        XCTAssertEqual(node?.password, "pass")

        // Cleanup
        if let n = node { manager.removeCustomNode(n) }
    }
}

// MARK: - Transaction Model Regression Tests

final class TransactionModelRegressionTests: XCTestCase {

    func testTransactionEquality() {
        let tx1 = MoneroTransaction(
            id: "abc123", type: .incoming, amount: 1.5, fee: 0.001,
            address: "44AFF...", timestamp: Date(), confirmations: 10,
            status: .confirmed, memo: nil, blockHeight: nil
        )
        let tx2 = MoneroTransaction(
            id: "abc123", type: .outgoing, amount: 2.0, fee: 0.002,
            address: "888tN...", timestamp: Date(), confirmations: 5,
            status: .pending, memo: "test", blockHeight: nil
        )
        let tx3 = MoneroTransaction(
            id: "def456", type: .incoming, amount: 1.5, fee: 0.001,
            address: "44AFF...", timestamp: Date(), confirmations: 10,
            status: .confirmed, memo: nil, blockHeight: nil
        )

        // Same ID = equal
        XCTAssertEqual(tx1, tx2)
        // Different ID = not equal
        XCTAssertNotEqual(tx1, tx3)
    }

    func testTransactionHashing() {
        let tx1 = MoneroTransaction(
            id: "abc123", type: .incoming, amount: 1.5, fee: 0.001,
            address: "", timestamp: Date(), confirmations: 10,
            status: .confirmed, memo: nil, blockHeight: nil
        )
        let tx2 = MoneroTransaction(
            id: "abc123", type: .outgoing, amount: 99, fee: 0,
            address: "", timestamp: Date(), confirmations: 0,
            status: .pending, memo: nil, blockHeight: nil
        )

        // Same ID should produce same hash
        XCTAssertEqual(tx1.hashValue, tx2.hashValue)
    }

    /// The memberwise defaults keep every older construction site
    /// compiling and give a transaction with no destination data.
    func testTransactionDefaultsToNoDestinations() {
        let tx = MoneroTransaction(
            id: "abc123", type: .outgoing, amount: 1, fee: 0,
            address: "", timestamp: Date(), confirmations: nil,
            status: .pending, memo: nil, blockHeight: nil
        )
        XCTAssertEqual(tx.destinations, [])
        XCTAssertNil(tx.subaddressIndex)
    }

    // MARK: - Hardware tx snapshot format

    /// A snapshot written before `destinations` and `subaddressIndex`
    /// existed must still decode. A required field here once made every
    /// old snapshot undecodable and the hardware tx list came back empty.
    func testSnapshotDecodesOldFormatWithoutDestinations() throws {
        let json = """
        [{"id":"abc123","typeRaw":"outgoing","amount":1.5,"fee":0.001,"address":"","timestamp":700000000,"confirmations":3,"statusRaw":"confirmed","memo":null}]
        """
        let decoded = try JSONDecoder().decode([MoneroTransactionSnapshot].self, from: Data(json.utf8))
        let tx = try XCTUnwrap(decoded.first).toTransaction()
        XCTAssertEqual(tx.id, "abc123")
        XCTAssertEqual(tx.type, .outgoing)
        XCTAssertEqual(tx.status, .confirmed)
        XCTAssertEqual(tx.confirmations, 3)
        XCTAssertNil(tx.blockHeight)
        XCTAssertEqual(tx.destinations, [])
        XCTAssertNil(tx.subaddressIndex)
    }

    /// Destinations and the receiving subaddress index survive the trip
    /// through the on-disk snapshot.
    func testSnapshotRoundTripsDestinationsAndSubaddressIndex() throws {
        // Amounts exact in binary so the JSON number path cannot drift.
        let destinations = [
            MoneroTransactionDestination(address: "888tNkZrPN6JsEgekjMnABU4TBzc2Dt29EPAvkRxbANsAnjyPbb3iQ1YBRk1UXcdRsiKc9dhwMVgN5S9cQUiyoogDavup3H", amount: 1.25),
            MoneroTransactionDestination(address: "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A", amount: 0.125),
        ]
        let sent = MoneroTransaction(
            id: "out-1", type: .outgoing, amount: 1.375, fee: 0.0625,
            address: destinations[0].address,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            confirmations: 12, status: .confirmed, memo: nil, blockHeight: 3_000_000,
            destinations: destinations
        )
        let received = MoneroTransaction(
            id: "in-1", type: .incoming, amount: 0.5, fee: 0,
            address: "8BsubAddressOfThisWallet",
            timestamp: Date(timeIntervalSince1970: 1_700_000_500),
            confirmations: 4, status: .confirmed, memo: "rent", blockHeight: 3_000_010,
            subaddressIndex: 3
        )

        let data = try JSONEncoder().encode([sent, received].map { MoneroTransactionSnapshot(from: $0) })
        let back = try JSONDecoder().decode([MoneroTransactionSnapshot].self, from: data).map { $0.toTransaction() }

        XCTAssertEqual(back.count, 2)
        XCTAssertEqual(back[0].id, "out-1")
        XCTAssertEqual(back[0].destinations, destinations)
        XCTAssertEqual(back[0].address, destinations[0].address)
        XCTAssertNil(back[0].subaddressIndex)
        XCTAssertEqual(back[1].id, "in-1")
        XCTAssertEqual(back[1].destinations, [])
        XCTAssertEqual(back[1].subaddressIndex, 3)
        XCTAssertEqual(back[1].address, "8BsubAddressOfThisWallet")
    }

    func testTransactionTypes() {
        let incoming = MoneroTransaction.TransactionType.incoming
        let outgoing = MoneroTransaction.TransactionType.outgoing
        XCTAssertNotEqual(incoming, outgoing)
    }

    func testTransactionStatuses() {
        let pending = MoneroTransaction.TransactionStatus.pending
        let confirmed = MoneroTransaction.TransactionStatus.confirmed
        let failed = MoneroTransaction.TransactionStatus.failed
        XCTAssertNotEqual(pending, confirmed)
        XCTAssertNotEqual(confirmed, failed)
    }
}

// MARK: - Wallet Error Regression Tests

final class WalletErrorRegressionTests: XCTestCase {

    func testAllErrorsHaveDescriptions() {
        let errors: [WalletError] = [
            .invalidMnemonic, .invalidPin, .saveFailed,
            .notUnlocked, .biometricFailed, .seedMismatch
        ]

        for error in errors {
            XCTAssertNotNil(error.errorDescription, "\(error) should have a description")
            XCTAssertFalse(error.errorDescription!.isEmpty)
        }
    }

    func testKeychainErrorDescriptions() {
        let errors: [KeychainError] = [
            .saveFailed, .encryptionFailed, .notFound,
            .lockedOut(remainingSeconds: 30),
            .lockedOut(remainingSeconds: 120)
        ]

        for error in errors {
            XCTAssertNotNil(error.errorDescription)
            XCTAssertFalse(error.errorDescription!.isEmpty)
        }
    }

    func testLockoutErrorShowsMinutesAndSeconds() {
        let error = KeychainError.lockedOut(remainingSeconds: 90)
        let desc = error.errorDescription!
        XCTAssertTrue(desc.contains("1m"), "Should show minutes for 90s: got \(desc)")
    }

    func testLockoutErrorShowsOnlySeconds() {
        let error = KeychainError.lockedOut(remainingSeconds: 45)
        let desc = error.errorDescription!
        XCTAssertTrue(desc.contains("45s"), "Should show seconds only: got \(desc)")
    }
}

// MARK: - SeedType Detection Regression Tests

@MainActor
final class SeedTypeRegressionTests: XCTestCase {

    func testDetectPolyseed() {
        XCTAssertEqual(WalletManager.SeedType.detect(from: 16), .polyseed)
    }

    func testDetectBip39() {
        XCTAssertEqual(WalletManager.SeedType.detect(from: 24), .bip39)
    }

    func testDetectLegacy() {
        XCTAssertEqual(WalletManager.SeedType.detect(from: 25), .legacy)
    }

    func testDetectInvalidCounts() {
        for count in [0, 1, 12, 15, 17, 23, 26, 100] {
            XCTAssertNil(WalletManager.SeedType.detect(from: count),
                         "Word count \(count) should not match any seed type")
        }
    }

    func testWordCounts() {
        XCTAssertEqual(WalletManager.SeedType.polyseed.wordCount, 16)
        XCTAssertEqual(WalletManager.SeedType.bip39.wordCount, 24)
        XCTAssertEqual(WalletManager.SeedType.legacy.wordCount, 25)
    }

    func testAllSeedTypesInCaseIterable() {
        let types = WalletManager.SeedType.allCases
        XCTAssertEqual(types.count, 3)
        XCTAssertTrue(types.contains(.polyseed))
        XCTAssertTrue(types.contains(.bip39))
        XCTAssertTrue(types.contains(.legacy))
    }
}

// MARK: - Diagnostic Log Persistence
//
// The diagnostic log used to live only in memory, so any restart or
// background kill wiped exactly the history support needed. These tests
// pin the disk-backed behavior: lines land in a file, exports include the
// rotated previous generation, and clear() removes what was persisted.
final class DiagnosticLogPersistenceTests: XCTestCase {

    private var logDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DiagnosticLog", isDirectory: true)
    }

    /// export() runs queue.sync on the same serial queue log() appends on,
    /// so calling it flushes all pending writes.
    private func flush() {
        _ = DiagnosticLog.shared.export()
    }

    func testLogLineIsWrittenToDiskNotJustMemory() throws {
        let marker = "persistence-marker-\(UUID().uuidString)"
        DiagnosticLog.shared.log(marker)
        flush()

        let fileURL = logDirectory.appendingPathComponent("diagnostic.log")
        let onDisk = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(onDisk.contains(marker),
                      "Log line must be persisted to disk so it survives an app restart")
    }

    func testExportIncludesPreviousGeneration() throws {
        // A line planted in the rotated previous-generation file stands in
        // for history written before a restart or rotation.
        let marker = "previous-generation-\(UUID().uuidString)"
        try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        let previousURL = logDirectory.appendingPathComponent("diagnostic.previous.log")
        let existing = (try? String(contentsOf: previousURL, encoding: .utf8)) ?? ""
        try (existing + marker + "\n").write(to: previousURL, atomically: true, encoding: .utf8)

        XCTAssertTrue(DiagnosticLog.shared.export().contains(marker),
                      "Export must include the previous log generation, not just the current session")
    }

    func testClearRemovesPersistedHistory() throws {
        let marker = "cleared-marker-\(UUID().uuidString)"
        DiagnosticLog.shared.log(marker)
        flush()
        DiagnosticLog.shared.clear()

        XCTAssertFalse(DiagnosticLog.shared.export().contains(marker))
        let fileURL = logDirectory.appendingPathComponent("diagnostic.log")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testTimestampsCarryTheDate() throws {
        // Cross-session logs span days; a bare time is ambiguous in a report.
        DiagnosticLog.shared.log("date-format-probe")
        let export = DiagnosticLog.shared.export()
        let pattern = #"\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}\] "#
        XCTAssertNotNil(export.range(of: pattern, options: .regularExpression),
                        "Persisted log lines must carry a full date, not just a time of day")
    }
}


// MARK: - Diagnostic export sanitizer

/// The Settings diagnostic export now carries the on-device Trezor log.
/// These pin the two promises the export header makes: wire chatter and
/// nearby-device names are gone, and nothing that looks like an address
/// or a 64-hex key/hash survives.
final class DiagnosticExportSanitizerTests: XCTestCase {
    func testDropsWireChatterAndNearbyDevices() {
        let raw = """
        [2026-09-12T22:53:27.426Z] [BLE] Connected to Trezor Safe 7 (7A8A3BC4-1960-3FCC-C081-C1C4D9D109C8)
        [2026-09-12T22:53:31.033Z] [BLE] writeRawChunk: 244 bytes, hex=1c 7b 63 00 17 52 75 bd
        [2026-09-12T22:53:31.289Z] [BLE] Received 244 bytes from device
        [2026-09-12T22:53:31.290Z] [BLE] processRawChunk: 244 bytes, hex=28 7b 63 00 04 c6
        [2026-09-12T22:53:31.291Z] [THP] readTHPResponse: ACK (ctrl=20), continuing
        [2026-09-12T22:53:41.591Z] [BLE] Other device: name=[LG] webOS TV OLED77G5WUA, RSSI=-95, services=FEB9
        [2026-09-12T22:53:50.225Z] [Bridge] /call hex body length: 12 chars
        [2026-09-12T22:53:50.226Z] [Bridge] /call hex body: 000000000000
        [2026-09-12T22:55:10.380Z] [Session] FULL refresh FAILED: Sync failed. | wallet2: failed to get hashes
        [2026-09-12T23:17:24.370Z] [displayBalance] fallback (no snapshot) → raw=0.5
        """
        let out = TrezorLog.sanitize(raw)
        XCTAssertTrue(out.contains("Connected to Trezor Safe 7"))
        XCTAssertTrue(out.contains("FULL refresh FAILED"))
        XCTAssertFalse(out.contains("writeRawChunk"))
        XCTAssertFalse(out.contains("processRawChunk"))
        XCTAssertFalse(out.contains("Received 244 bytes"))
        XCTAssertFalse(out.contains("ACK (ctrl=20)"))
        XCTAssertFalse(out.contains("webOS"))
        XCTAssertFalse(out.contains("/call hex body"))
        XCTAssertFalse(out.contains("displayBalance"))
        XCTAssertEqual(out.split(separator: "\n").count, 2)
    }

    func testMasksAddressesAndHexKeys() {
        let standard = "4" + String(repeating: "A", count: 94)
        let sub = "8" + String(repeating: "B", count: 94)
        let integrated = "4" + String(repeating: "C", count: 105)
        let hex = String(repeating: "ab", count: 32)
        let raw = "[Pair] read address \(standard) and \(sub) and \(integrated) tx <\(hex)> id=7A8A3BC4-1960-3FCC-C081-C1C4D9D109C8"
        let out = TrezorLog.sanitize(raw)
        XCTAssertFalse(out.contains(standard))
        XCTAssertFalse(out.contains(sub))
        XCTAssertFalse(out.contains(integrated))
        XCTAssertFalse(out.contains(hex))
        XCTAssertEqual(out.components(separatedBy: "<address>").count - 1, 3)
        XCTAssertTrue(out.contains("<hex64>"))
        // Short identifiers (peripheral UUIDs, 32-hex wallet ids) are kept.
        XCTAssertTrue(out.contains("7A8A3BC4-1960-3FCC-C081-C1C4D9D109C8"))
        XCTAssertTrue(TrezorLog.sanitize("tempWalletId=43574c74b0a32d3ea9a10fbe0e95ae6d").contains("43574c74b0a32d3ea9a10fbe0e95ae6d"))
    }

    func testExportHeaderStatesTrezorScope() {
        let text = DiagnosticLog.shared.export()
        XCTAssertTrue(text.contains("Never contains:"))
        XCTAssertTrue(text.contains("wallet addresses, balances"))
    }
}

// MARK: - Send Complete Chime

final class SendCompleteSoundTests: XCTestCase {

    /// The chime ships as a data asset in the app catalog and must decode into
    /// a short player: two bell notes, well under two seconds.
    func testSendCompleteAssetLoadsAndIsShort() throws {
        let asset = try XCTUnwrap(
            NSDataAsset(name: "SendComplete", bundle: .main),
            "SendComplete data asset missing from the app bundle"
        )
        XCTAssertFalse(asset.data.isEmpty)

        let player = try AVAudioPlayer(data: asset.data)
        XCTAssertGreaterThan(player.duration, 0.5)
        XCTAssertLessThan(player.duration, 1.5)
    }
}

// MARK: - Transaction Screen Logic Tests

/// The pure functions behind the All Transactions list (filter, totals,
/// receiving-address options) and the transaction detail screen
/// (received-on label, sent-to rows, Copy All block).
final class TransactionScreenLogicTests: XCTestCase {

    private typealias FilterType = TransactionListView.FilterType

    private func tx(
        _ id: String,
        _ type: MoneroTransaction.TransactionType,
        amount: Decimal,
        fee: Decimal = 0,
        address: String = "",
        status: MoneroTransaction.TransactionStatus = .confirmed,
        confirmations: Int? = 12,
        memo: String? = nil,
        destinations: [MoneroTransactionDestination] = [],
        subaddressIndex: Int? = nil,
        timestamp: TimeInterval = 1_700_000_000
    ) -> MoneroTransaction {
        MoneroTransaction(
            id: id, type: type, amount: amount, fee: fee,
            address: address, timestamp: Date(timeIntervalSince1970: timestamp),
            confirmations: confirmations, status: status, memo: memo,
            blockHeight: nil, destinations: destinations,
            subaddressIndex: subaddressIndex
        )
    }

    private let primary = "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A"
    private let sub2 = "8Bsub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2sub2"
    private let sub3 = "8Bsub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3sub3"
    private let dest1 = "888tNkZrPN6JsEgekjMnABU4TBzc2Dt29EPAvkRxbANsAnjyPbb3iQ1YBRk1UXcdRsiKc9dhwMVgN5S9cQUiyoogDavup3H"
    private let dest2 = "42dest2dest2dest2dest2dest2dest2dest2dest2dest2dest2dest2dest2dest2dest2dest2dest2dest2dest2dest2d"

    private var subaddresses: [SubaddressSummary] {
        [
            SubaddressSummary(index: 0, address: primary, label: ""),
            SubaddressSummary(index: 1, address: "8Bsub1", label: "", transactionsCount: 0),
            SubaddressSummary(index: 2, address: sub2, label: "Work", transactionsCount: 0),
            SubaddressSummary(index: 3, address: sub3, label: "🎁 Gifts", transactionsCount: 2),
            SubaddressSummary(index: 4, address: "8Bsub4", label: "", transactionsCount: 0),
            SubaddressSummary(index: 5, address: "", label: "Ghost", transactionsCount: 9)
        ]
    }

    private var sample: [MoneroTransaction] {
        [
            tx("in-main", .incoming, amount: 1.0, address: primary, subaddressIndex: 0),
            tx("in-sub3", .incoming, amount: 0.5, address: sub3, memo: "Birthday", subaddressIndex: 3),
            tx("in-sub3-pending", .incoming, amount: 0.25, address: sub3, status: .pending, confirmations: 0, subaddressIndex: 3),
            tx("out-one", .outgoing, amount: 2.0, fee: 0.001, address: dest1,
               destinations: [MoneroTransactionDestination(address: dest1, amount: 2.0)]),
            tx("out-failed", .outgoing, amount: 9.0, fee: 0.5, status: .failed, confirmations: 0),
            tx("out-pending", .outgoing, amount: 0.1, fee: 0.002, status: .pending, confirmations: 0)
        ]
    }

    private func ids(_ type: FilterType = .all, receiving: Int? = nil, search: String = "") -> [String] {
        TransactionListLogic.filter(sample, type: type, receivingIndex: receiving, search: search).map(\.id)
    }

    // MARK: Filter predicate

    func testHistoryCutoffIsInclusiveAndResetRestoresEveryRecord() {
        let history = [
            tx("later", .incoming, amount: 1, timestamp: 300),
            tx("at-cutoff", .outgoing, amount: 0.5, fee: 0.01, timestamp: 200),
            tx("earlier", .incoming, amount: 2, timestamp: 100)
        ]
        let cutoff = Date(timeIntervalSince1970: 200)
        XCTAssertEqual(TransactionListLogic.through(cutoff, transactions: history).map(\.id), ["at-cutoff", "earlier"])
        XCTAssertEqual(TransactionListLogic.through(cutoff.addingTimeInterval(-0.001), transactions: history).map(\.id), ["earlier"])
        XCTAssertEqual(TransactionListLogic.through(nil, transactions: history), history)
        XCTAssertTrue(TransactionListLogic.through(Date(timeIntervalSince1970: 99), transactions: history).isEmpty)
        let filtered = TransactionListLogic.filter(history, type: .outgoing, receivingIndex: nil, search: "cutoff", asOf: cutoff)
        XCTAssertEqual(filtered, [history[1]], "Full details including fee survive the cutoff and other filters")
    }

    func testBalanceLedgerRetainsFullActivityIncludingRecordsThatDoNotMoveBalance() {
        let history = [
            tx("failed", .outgoing, amount: 3, status: .failed, timestamp: 300),
            tx("pending", .incoming, amount: 0.25, status: .pending, timestamp: 200),
            tx("received", .incoming, amount: 1, timestamp: 100)
        ]
        let ledger = BalanceLedger(balance: 1, transactions: history, countsPendingIncoming: false)
        XCTAssertEqual(ledger.transactions, history)
        XCTAssertEqual(ledger.changes.map(\.id), ["received"])
    }

    func testFilterDefaultsKeepEverything() {
        XCTAssertEqual(ids(), sample.map(\.id))
    }

    func testFilterByType() {
        XCTAssertEqual(ids(.incoming), ["in-main", "in-sub3", "in-sub3-pending"])
        XCTAssertEqual(ids(.outgoing), ["out-one", "out-failed", "out-pending"])
        XCTAssertEqual(ids(.pending), ["in-sub3-pending", "out-pending"])
    }

    func testLinksFilterKeepsPaymentLinkTransactionsOnly() {
        func link(_ role: EnvelopeRecord.Role, _ id: String, funding: String? = nil, settle: String? = nil) -> EnvelopeRecord {
            var record = EnvelopeRecord(id: id, role: role, words: nil, address: "addr", restoreHeight: 150,
                                        amount: 500_000_000_000, expiry: 0, createdAt: Date(), status: .pending)
            record.fundingTxid = funding
            record.settleTxid = settle
            return record
        }
        let records = [
            // Funding (out-one) and reclaim (in-sub3) of a link we made.
            link(.sent, "a", funding: "out-one", settle: "in-sub3"),
            // Claim: our sweep of a link sent to us.
            link(.received, "b", settle: "in-main"),
            // A settle txid never marks an outgoing row.
            link(.received, "c", settle: "out-pending")
        ]
        let links = TransactionListLogic.filter(sample, type: .links, receivingIndex: nil, search: "", linkRecords: records)
        XCTAssertEqual(links.map(\.id), ["in-main", "in-sub3", "out-one"])
        XCTAssertEqual(TransactionListLogic.filter(sample, type: .links, receivingIndex: nil, search: ""), [])
        XCTAssertEqual(TransactionListLogic.filter(sample, type: .links, receivingIndex: nil, search: "birthday", linkRecords: records).map(\.id), ["in-sub3"])
    }

    func testReceivingFilterKeepsIncomingOnThatIndexOnly() {
        XCTAssertEqual(ids(receiving: 3), ["in-sub3", "in-sub3-pending"])
        XCTAssertEqual(ids(receiving: 0), ["in-main"])
        XCTAssertEqual(ids(receiving: 7), [])
    }

    func testReceivingFilterComposesWithType() {
        XCTAssertEqual(ids(.pending, receiving: 3), ["in-sub3-pending"])
        XCTAssertEqual(ids(.incoming, receiving: 3), ["in-sub3", "in-sub3-pending"])
        // Sends are spent from the account, never from one subaddress.
        XCTAssertEqual(ids(.outgoing, receiving: 3), [])
    }

    func testSearchMatchesIdAddressAndMemoCaseInsensitively() {
        XCTAssertEqual(ids(search: "OUT-ONE"), ["out-one"])
        XCTAssertEqual(ids(search: "birthday"), ["in-sub3"])
        XCTAssertEqual(ids(search: String(dest1.prefix(12))), ["out-one"])
        XCTAssertEqual(ids(search: "no such thing"), [])
    }

    func testSearchComposesWithTypeAndReceivingFilter() {
        XCTAssertEqual(ids(.incoming, receiving: 3, search: "pending"), ["in-sub3-pending"])
        XCTAssertEqual(ids(.outgoing, search: "pending"), ["out-pending"])
        XCTAssertEqual(ids(.incoming, receiving: 0, search: "sub3"), [])
    }

    // MARK: Totals

    func testTotalsSumReceivedAndSentIncludingFee() {
        let totals = TransactionListLogic.totals(of: sample)
        XCTAssertEqual(totals.received, Decimal(string: "1.75"))
        // out-one 2.0 + 0.001, out-pending 0.1 + 0.002; out-failed skipped.
        XCTAssertEqual(totals.sent, Decimal(string: "2.103"))
        XCTAssertEqual(totals.count, 5)
    }

    func testTotalsExcludeFailedButIncludePending() {
        let failedOnly = TransactionListLogic.totals(of: [
            tx("f", .outgoing, amount: 3, fee: 1, status: .failed, confirmations: 0),
            tx("g", .incoming, amount: 3, status: .failed, confirmations: 0)
        ])
        XCTAssertEqual(failedOnly, .empty)

        let pending = TransactionListLogic.totals(of: [
            tx("p", .incoming, amount: 0.4, status: .pending, confirmations: 0),
            tx("q", .outgoing, amount: 0.6, fee: 0.01, status: .pending, confirmations: 0)
        ])
        XCTAssertEqual(pending.count, 2)
        XCTAssertEqual(pending.received, Decimal(string: "0.4"))
        XCTAssertEqual(pending.sent, Decimal(string: "0.61"))
    }

    func testTotalsOfFilteredSetFollowTheFilter() {
        let onSub3 = TransactionListLogic.filter(sample, type: .all, receivingIndex: 3, search: "")
        let totals = TransactionListLogic.totals(of: onSub3)
        XCTAssertEqual(totals.count, 2)
        XCTAssertEqual(totals.received, Decimal(string: "0.75"))
        XCTAssertEqual(totals.sent, 0)
    }

    // MARK: Fiat totals (Fiat Mode)

    func testFiatTotalsPriceEachTransactionOnItsOwnDate() {
        let day1: TimeInterval = 1_700_000_000
        let day2 = day1 + 86_400
        let prices: [TimeInterval: Double] = [day1: 100, day2: 200]
        let fiat = TransactionListLogic.fiatTotals(of: [
            tx("a", .incoming, amount: 1, timestamp: day1),
            tx("b", .incoming, amount: 0.5, timestamp: day2),
            tx("c", .outgoing, amount: 0.25, fee: 0.125, timestamp: day2),
            tx("f", .outgoing, amount: 9, fee: 1, status: .failed, confirmations: 0, timestamp: day1)
        ], priceAt: { prices[$0.timeIntervalSince1970] })
        // 1 x 100 + 0.5 x 200 received; (0.25 + 0.125) x 200 sent; the
        // failed send is skipped, as in `totals(of:)`.
        XCTAssertEqual(fiat, FiatTotals(received: 200, sent: 75))
    }

    func testFiatTotalsAreNilWhenACountedTransactionHasNoPrice() {
        let priced: TimeInterval = 1_700_000_000
        let priceAt: (Date) -> Double? = { $0.timeIntervalSince1970 == priced ? 150 : nil }
        XCTAssertNil(TransactionListLogic.fiatTotals(of: [
            tx("a", .incoming, amount: 1, timestamp: priced),
            tx("b", .incoming, amount: 1, timestamp: priced + 60)
        ], priceAt: priceAt))
        // A failed transaction moved nothing, so its missing price is fine.
        XCTAssertEqual(TransactionListLogic.fiatTotals(of: [
            tx("a", .incoming, amount: 1, timestamp: priced),
            tx("f", .incoming, amount: 1, status: .failed, confirmations: 0, timestamp: priced + 60)
        ], priceAt: priceAt), FiatTotals(received: 150, sent: 0))
    }

    // MARK: Row amount lines (Fiat Mode)

    func testRowAmountShowsXMRFirstByDefault() {
        let amount = TransactionAmountText(isIncoming: true, xmr: 1.5, fiatAtTime: "$150.00", fiatFirst: false, receivedOn: "Savings")
        XCTAssertEqual(amount.primary, "+1.5000")
        XCTAssertEqual(amount.secondary, "$150.00")
        XCTAssertFalse(amount.isFiatFirst)
        XCTAssertEqual(amount.spoken, "1.5000 XMR on Savings, worth $150.00 at the time")
    }

    func testRowAmountInFiatModeShowsFiatFirst() {
        let amount = TransactionAmountText(isIncoming: false, xmr: 1.5, fiatAtTime: "$150.00", fiatFirst: true, receivedOn: "Savings")
        XCTAssertEqual(amount.primary, "-$150.00")
        XCTAssertEqual(amount.secondary, "1.5000 XMR")
        XCTAssertTrue(amount.isFiatFirst)
        XCTAssertEqual(amount.spoken, "$150.00 at the time, 1.5000 XMR on Savings")
    }

    func testRowAmountInFiatModeShortensTheXMRCaption() {
        let amount = TransactionAmountText(isIncoming: true, xmr: Decimal(string: "0.000580526955")!, fiatAtTime: "$0.32", fiatFirst: true)
        XCTAssertEqual(amount.primary, "+$0.32")
        XCTAssertEqual(amount.secondary, "0.0005805 XMR")
        XCTAssertEqual(amount.spoken, "$0.32 at the time, 0.0005805 XMR")
    }

    func testRowAmountInFiatModeKeepsXMRFirstWithoutAPrice() {
        let amount = TransactionAmountText(isIncoming: true, xmr: 1.5, fiatAtTime: nil, fiatFirst: true)
        XCTAssertEqual(amount.primary, "+1.5000")
        XCTAssertNil(amount.secondary)
        XCTAssertFalse(amount.isFiatFirst)
        XCTAssertEqual(amount.spoken, "1.5000 XMR")
    }

    // MARK: Receiving-address options

    func testReceivingAddressOptionsSkipUnusedUnlabeledSpares() {
        let options = TransactionListLogic.receivingAddressOptions(subaddresses: subaddresses, transactions: [])
        XCTAssertEqual(options.map(\.index), [0, 2, 3])
        XCTAssertEqual(options.map(\.name), ["Main Address", "Work", "🎁 Gifts"])
    }

    func testReceivingAddressOptionsIncludeIndicesSeenInTransactions() {
        let options = TransactionListLogic.receivingAddressOptions(
            subaddresses: subaddresses,
            transactions: [tx("x", .incoming, amount: 1, subaddressIndex: 4)]
        )
        XCTAssertEqual(options.map(\.index), [0, 2, 3, 4])
        XCTAssertEqual(options.last?.name, "Subaddress #4")
    }

    func testReceivingAddressOptionsAlwaysStartWithMainAddress() {
        let options = TransactionListLogic.receivingAddressOptions(subaddresses: [], transactions: [])
        XCTAssertEqual(options.map(\.name), ["Main Address"])
    }

    // MARK: Summary title

    func testSummaryTitleWording() {
        XCTAssertEqual(TransactionListLogic.summaryTitle(count: 1, type: .all, receivingName: nil), "1 transaction")
        XCTAssertEqual(TransactionListLogic.summaryTitle(count: 12, type: .all, receivingName: nil), "12 transactions")
        XCTAssertEqual(TransactionListLogic.summaryTitle(count: 3, type: .incoming, receivingName: "Main Address"), "3 received transactions on Main Address")
        XCTAssertEqual(TransactionListLogic.summaryTitle(count: 0, type: .pending, receivingName: nil), "0 pending transactions")
        XCTAssertEqual(TransactionListLogic.summaryTitle(count: 2, type: .outgoing, receivingName: nil), "2 sent transactions")
        XCTAssertEqual(TransactionListLogic.summaryTitle(count: 1, type: .links, receivingName: nil), "1 link transaction")
        XCTAssertEqual(TransactionListLogic.summaryTitle(count: 4, type: .links, receivingName: nil), "4 link transactions")
    }

    // MARK: Subaddress naming

    func testReceiveNamesUseTheIndexNotTheListPosition() {
        // Index 2 is missing from the list. The picker used to name the
        // address at index 3 "Subaddress #2" (its position) while the
        // transaction screens called it "Subaddress #3".
        let list = [
            SubaddressSummary(index: 1, address: "a1", label: ""),
            SubaddressSummary(index: 3, address: "a3", label: ""),
            SubaddressSummary(index: 4, address: "a4", label: "🎁"),
        ]
        XCTAssertEqual(SubaddressName.display(index: 3, in: list), "Subaddress #3")
        // An emoji-only label keeps the number, the same on every screen.
        XCTAssertEqual(SubaddressName.display(index: 4, in: list), "🎁 Subaddress #4")
        // Selected before the kit lists it: still named by its index.
        XCTAssertEqual(SubaddressName.display(index: 7, in: list), "Subaddress #7")
        XCTAssertEqual(SubaddressName.display(index: 0, in: list), "Main Address")
    }

    func testSubaddressDisplayNameMatchesThePicker() {
        XCTAssertEqual(SubaddressName.display(index: 0, label: "ignored"), "Main Address")
        XCTAssertEqual(SubaddressName.display(index: 3, label: ""), "Subaddress #3")
        XCTAssertEqual(SubaddressName.display(index: 3, label: "Gifts"), "Gifts")
        XCTAssertEqual(SubaddressName.display(index: 3, label: "🎁 Gifts"), "🎁 Gifts")
        XCTAssertEqual(SubaddressName.display(index: 3, label: "🎁"), "🎁 Subaddress #3")
    }

    // MARK: Received-on label

    func testReceivedOnLabelUsesSubaddressIndexFirst() {
        func label(_ index: Int?, address: String = "") -> String? {
            TransactionDetailLogic.receivedOnLabel(
                subaddressIndex: index, address: address,
                primaryAddress: primary, subaddresses: subaddresses
            )
        }
        XCTAssertEqual(label(0), "Main Address")
        XCTAssertEqual(label(2), "Work")
        XCTAssertEqual(label(3), "🎁 Gifts")
        XCTAssertEqual(label(4), "Subaddress #4")
        XCTAssertEqual(label(42), "Subaddress #42")
        // The index wins over a stale address.
        XCTAssertEqual(label(2, address: primary), "Work")
    }

    func testReceivedOnLabelFallsBackToAddressMatch() {
        func label(_ address: String) -> String? {
            TransactionDetailLogic.receivedOnLabel(
                subaddressIndex: nil, address: address,
                primaryAddress: primary, subaddresses: subaddresses
            )
        }
        XCTAssertEqual(label(primary), "Main Address")
        XCTAssertEqual(label(sub2), "Work")
        XCTAssertEqual(label(sub3), "🎁 Gifts")
        XCTAssertEqual(label("8Bunknown"), "Subaddress")
        XCTAssertNil(label(""))
    }

    func testReceivedOnAddressResolvesFromIndexWhenRowHasNone() {
        func address(_ index: Int?, address: String = "") -> String? {
            TransactionDetailLogic.receivedOnAddress(
                subaddressIndex: index, address: address,
                primaryAddress: primary, subaddresses: subaddresses
            )
        }
        XCTAssertEqual(address(3, address: sub3), sub3)
        XCTAssertEqual(address(0), primary)
        XCTAssertEqual(address(2), sub2)
        XCTAssertNil(address(5))
        XCTAssertNil(address(nil))
    }

    // MARK: Sent-to rows

    func testSentToRowsPerDestination() {
        let single = TransactionDetailLogic.sentToRows(
            destinations: [MoneroTransactionDestination(address: dest1, amount: 2)],
            fallbackAddress: dest1
        )
        XCTAssertEqual(single, [SentToRow(label: "Sent to", amountLabel: nil, address: dest1)])

        let two = TransactionDetailLogic.sentToRows(
            destinations: [
                MoneroTransactionDestination(address: dest1, amount: 1),
                MoneroTransactionDestination(address: dest2, amount: 0.5)
            ],
            fallbackAddress: dest1
        )
        XCTAssertEqual(two.map(\.label), ["Sent to (1 of 2)", "Sent to (2 of 2)"])
        XCTAssertEqual(two.map(\.amountLabel), ["1.0000 XMR", "0.5000 XMR"])
        XCTAssertEqual(two.map(\.address), [dest1, dest2])
    }

    func testSentToRowsFallBackToAddressThenToNothing() {
        let legacy = TransactionDetailLogic.sentToRows(destinations: [], fallbackAddress: dest1)
        XCTAssertEqual(legacy, [SentToRow(label: "Sent to", amountLabel: nil, address: dest1)])
        XCTAssertTrue(TransactionDetailLogic.sentToRows(destinations: [], fallbackAddress: "").isEmpty)
    }

    // MARK: Copy All

    private func lines(
        _ transaction: MoneroTransaction,
        receivedOnLabel: String? = nil,
        receivedOnAddress: String? = nil,
        txKey: String? = nil,
        valueAtTime: String? = nil,
        valueToday: String? = nil
    ) -> [TransactionDetailLine] {
        TransactionDetailLogic.detailLines(
            transaction: transaction,
            dateText: "20 September 2026 at 10:00:00",
            receivedOnLabel: receivedOnLabel,
            receivedOnAddress: receivedOnAddress,
            sentTo: TransactionDetailLogic.sentToRows(
                destinations: transaction.destinations,
                fallbackAddress: transaction.type == .outgoing ? transaction.address : ""
            ),
            txKey: txKey,
            explorerURL: URL(string: "https://xmrchain.net/tx/\(transaction.id)"),
            valueAtTime: valueAtTime,
            valueToday: valueToday
        )
    }

    func testCopyAllIncludesFiatValuesWhenKnown() {
        let received = tx("in-fiat", .incoming, amount: 2, fee: 0, address: dest1)
        let result = lines(received, valueAtTime: "$1,000.00", valueToday: "$1,130.70")
        let labels = result.map(\.label)
        XCTAssertEqual(Array(labels.prefix(4)), ["Type", "Amount", "Value when received", "Value today"])
        XCTAssertEqual(result[2].value, "$1,000.00")
        XCTAssertEqual(result[3].value, "$1,130.70")

        let sent = tx("out-fiat", .outgoing, amount: 1, fee: 0.0001, address: dest1)
        XCTAssertEqual(lines(sent, valueAtTime: "€500.00").map(\.label).prefix(4).last, "Value when sent")

        // Unknown values leave no line behind.
        XCTAssertFalse(lines(received).map(\.label).contains { $0.hasPrefix("Value") })
    }

    func testCopyAllOutgoingOrderAndDestinations() {
        let sent = tx(
            "out-two", .outgoing, amount: 1.5, fee: 0.00001, address: dest1,
            memo: "Rent",
            destinations: [
                MoneroTransactionDestination(address: dest1, amount: 1),
                MoneroTransactionDestination(address: dest2, amount: 0.5)
            ]
        )
        let result = lines(sent, txKey: "deadbeef")
        XCTAssertEqual(result.map(\.label), [
            "Type", "Amount", "Fee", "Status", "Confirmations", "Date", "Memo",
            "Transaction ID",
            "Sent to (1 of 2), 1.0000 XMR", "Sent to (2 of 2), 0.5000 XMR",
            "Transaction Key", "Block Explorer"
        ])
        XCTAssertEqual(result[0].value, "Sent")
        XCTAssertEqual(result[1].value, "-1.5000 XMR")
        XCTAssertEqual(result[2].value, "0.00001 XMR")
        XCTAssertEqual(result[3].value, "Confirmed")
        XCTAssertEqual(result[4].value, "12")
        XCTAssertEqual(result[6].value, "Rent")
        XCTAssertEqual(result[8].value, dest1)
        XCTAssertEqual(result[9].value, dest2)
        XCTAssertEqual(result[10].value, "deadbeef")
        XCTAssertEqual(result[11].value, "https://xmrchain.net/tx/out-two")
        XCTAssertEqual(result.filter(\.isSecret).map(\.label), ["Transaction Key"])
    }

    func testCopyAllOmitsMissingFields() {
        let incoming = tx("in-x", .incoming, amount: 0.75, address: sub3, confirmations: nil, subaddressIndex: 3)
        let result = lines(incoming, receivedOnLabel: "🎁 Gifts", receivedOnAddress: sub3)
        XCTAssertEqual(result.map(\.label), [
            "Type", "Amount", "Date", "Transaction ID", "Received on (🎁 Gifts)", "Block Explorer"
        ])
        XCTAssertEqual(result[0].value, "Received")
        XCTAssertEqual(result[1].value, "+0.7500 XMR")
        XCTAssertEqual(result[4].value, sub3)
        XCTAssertFalse(result.contains(where: \.isSecret))
    }

    func testCopyAllRestoredOutgoingExplainsMissingRecipient() {
        let restored = tx("out-old", .outgoing, amount: 1, fee: 0.001)
        let result = lines(restored)
        XCTAssertEqual(result.map(\.label), [
            "Type", "Amount", "Fee", "Status", "Confirmations", "Date", "Transaction ID", "Recipient", "Block Explorer"
        ])
        XCTAssertEqual(result[7].value, "Not available for transactions sent before this wallet was restored")
    }

    /// MoneroKit stores 0 for a fee that wallet2 cannot compute (a
    /// pre-RingCT transaction with inputs from another wallet).
    func testCopyAllShowsUnknownFeeAsNotAvailable() {
        let unknown = lines(tx("out-v1", .outgoing, amount: 1, fee: 0))
        XCTAssertEqual(unknown.first { $0.label == "Fee" }?.value, "Not available")

        let known = lines(tx("out-fee", .outgoing, amount: 1, fee: 0.0001))
        XCTAssertEqual(known.first { $0.label == "Fee" }?.value, "0.0001 XMR")

        // A received transaction (a coinbase too, whose fee is 0) has no fee line.
        XCTAssertFalse(lines(tx("in-coinbase", .incoming, amount: 0.6, fee: 0)).contains { $0.label == "Fee" })
    }

    func testCopyAllTextIsOneLabelledLinePerField() {
        let text = TransactionDetailLogic.copyAllText([
            TransactionDetailLine(label: "Type", value: "Sent"),
            TransactionDetailLine(label: "Transaction ID", value: "abc")
        ])
        XCTAssertEqual(text, "Type: Sent\nTransaction ID: abc")
    }
}

// MARK: - New address limit

final class ReceiveAddressLogicTests: XCTestCase {

    private func row(_ index: Int, payments: Int = 0, label: String = "") -> ReceiveAddressRow {
        ReceiveAddressRow(
            index: index,
            address: "8addr\(index)",
            label: label,
            usage: ReceiveAddressUsage(payments: payments, received: Decimal(payments))
        )
    }

    func testRowsAreNewestFirstWithoutTheMainAddressOrEmptyEntries() {
        let summaries = [
            SubaddressSummary(index: 0, address: "4main", label: ""),
            SubaddressSummary(index: 1, address: "8a1", label: ""),
            SubaddressSummary(index: 3, address: "8a3", label: "Gifts"),
            SubaddressSummary(index: 2, address: "", label: ""),
            SubaddressSummary(index: 3, address: "8a3", label: "Gifts"),
        ]
        let rows = ReceiveAddressLogic.subaddressRows(
            summaries,
            usage: ["8a1": ReceiveAddressUsage(payments: 2, received: Decimal(string: "1.5")!)]
        )
        XCTAssertEqual(rows.map(\.index), [3, 1])
        XCTAssertEqual(rows.last?.usage, ReceiveAddressUsage(payments: 2, received: Decimal(string: "1.5")!))
        XCTAssertEqual(ReceiveAddressLogic.mainRow(primaryAddress: "4main", usage: [:])?.index, 0)
        XCTAssertNil(ReceiveAddressLogic.mainRow(primaryAddress: "", usage: [:]))
    }

    func testShortAddressKeepsEightAndEightCharacters() {
        let address = "8" + String(repeating: "a", count: 86) + "Z1kqWXYZ"
        XCTAssertEqual(ReceiveAddressLogic.shortAddress(address), "8aaaaaaa…Z1kqWXYZ")
        XCTAssertEqual(ReceiveAddressLogic.shortAddress("short"), "short")
    }

    func testAddressSearchFindsOlderLabelsNumbersAndFullAddressFragments() {
        let donations = ReceiveAddressRow(index: 12, address: "8BNm4Pq2Za7kW1xYZ1kq", label: "🎁 Café donations")
        XCTAssertTrue(ReceiveAddressLogic.matchesSearch(donations, query: "  CAFE  "))
        XCTAssertTrue(ReceiveAddressLogic.matchesSearch(donations, query: "donations"))
        XCTAssertTrue(ReceiveAddressLogic.matchesSearch(donations, query: "12"))
        XCTAssertTrue(ReceiveAddressLogic.matchesSearch(donations, query: "#12"))
        XCTAssertTrue(ReceiveAddressLogic.matchesSearch(donations, query: "Za7kW1"))
        XCTAssertTrue(ReceiveAddressLogic.matchesSearch(donations, query: " \n "))
        XCTAssertFalse(ReceiveAddressLogic.matchesSearch(donations, query: "#1"))
        XCTAssertFalse(ReceiveAddressLogic.matchesSearch(donations, query: "travel"))
        XCTAssertFalse(ReceiveAddressLogic.matchesSearch(row(123), query: "#12"))
        XCTAssertTrue(ReceiveAddressLogic.matchesSearch(row(0), query: "main"))
    }

    func testVoiceOverNamesTheNumberForALabelAndReadsTheTotal() {
        let gifts = ReceiveAddressRow(index: 12, address: "8BNm4Pq2Za7kW1xYZ1kq", label: "Gifts",
                                      usage: ReceiveAddressUsage(payments: 3, received: Decimal(string: "1.5")!))
        XCTAssertEqual(ReceiveAddressLogic.spokenRow(gifts), "Gifts, subaddress 12, received 1.5000 XMR, 3 payments")
        XCTAssertEqual(ReceiveAddressLogic.spokenRow(row(4)), "Subaddress #4, unused")
    }

    func testUsageSumsIncomingPaymentsPoolIncludedFailedExcluded() {
        func tx(_ type: MoneroTransaction.TransactionType, _ status: MoneroTransaction.TransactionStatus, _ address: String, _ amount: Decimal) -> MoneroTransaction {
            MoneroTransaction(id: UUID().uuidString, type: type, amount: amount, fee: 0, address: address, timestamp: Date(),
                              confirmations: nil, status: status, memo: nil, blockHeight: nil)
        }
        let usage = ReceiveAddressLogic.usage(transactions: [
            tx(.incoming, .confirmed, "8a", 1),
            tx(.incoming, .pending, "8a", Decimal(string: "0.5")!),
            tx(.incoming, .failed, "8a", 7),
            tx(.outgoing, .confirmed, "8a", 3),
            tx(.incoming, .confirmed, "", 2),
        ])
        XCTAssertEqual(usage, ["8a": ReceiveAddressUsage(payments: 2, received: Decimal(string: "1.5")!)])
    }

    func testUnusedAfterLastUsedCountsFromTheNewestPayment() {
        XCTAssertEqual(ReceiveAddressLogic.unusedAfterLastUsed([]), 0)
        // Nothing paid yet: counted from the main address.
        XCTAssertEqual(ReceiveAddressLogic.unusedAfterLastUsed([row(3), row(2), row(1)]), 3)
        // Gaps count: a seed restore looks across indices, not listed rows.
        XCTAssertEqual(ReceiveAddressLogic.unusedAfterLastUsed([row(9), row(5, payments: 1), row(2)]), 4)
        XCTAssertEqual(ReceiveAddressLogic.unusedAfterLastUsed([row(5, payments: 1)]), 0)
    }

    func testNewAddressWarnsAt150AndStopsAt190() {
        XCTAssertEqual(ReceiveAddressLogic.creationLimit(unusedAfterLastUsed: 149), .allowed)
        XCTAssertEqual(ReceiveAddressLogic.creationLimit(unusedAfterLastUsed: 150), .warn(unused: 150))
        XCTAssertEqual(ReceiveAddressLogic.creationLimit(unusedAfterLastUsed: 189), .warn(unused: 189))
        XCTAssertEqual(ReceiveAddressLogic.creationLimit(unusedAfterLastUsed: 190), .stop(unused: 190))
        XCTAssertEqual(ReceiveAddressLogic.creationLimit(unusedAfterLastUsed: 400), .stop(unused: 400))
        XCTAssertNil(ReceiveAddressLogic.limitText(.allowed))
        XCTAssertNotNil(ReceiveAddressLogic.limitText(.warn(unused: 150)))
        XCTAssertNotNil(ReceiveAddressLogic.limitText(.stop(unused: 190)))
        XCTAssertLessThan(ReceiveAddressLogic.unusedStopThreshold, ReceiveAddressLogic.seedRestoreLookahead)
    }

    func testUsageOfOneAddressAndHowVoiceOverSaysIt() {
        func tx(_ type: MoneroTransaction.TransactionType, _ status: MoneroTransaction.TransactionStatus, _ address: String, _ amount: Decimal) -> MoneroTransaction {
            MoneroTransaction(id: UUID().uuidString, type: type, amount: amount, fee: 0, address: address, timestamp: Date(),
                              confirmations: nil, status: status, memo: nil, blockHeight: nil)
        }
        let transactions = [
            tx(.incoming, .confirmed, "8a", 1),
            tx(.incoming, .pending, "8a", Decimal(string: "0.5")!),
            tx(.incoming, .failed, "8a", 7),
            tx(.outgoing, .confirmed, "8a", 3),
            tx(.incoming, .confirmed, "8b", 2),
        ]
        XCTAssertEqual(ReceiveAddressLogic.usage(of: "8a", transactions: transactions), ReceiveAddressUsage(payments: 2, received: Decimal(string: "1.5")!))
        XCTAssertEqual(ReceiveAddressLogic.usage(of: "8c", transactions: transactions), ReceiveAddressUsage())
        XCTAssertEqual(ReceiveAddressLogic.usage(of: "", transactions: transactions), ReceiveAddressUsage())
        XCTAssertEqual(ReceiveAddressLogic.paymentCount(1), "1 payment")
        XCTAssertEqual(ReceiveAddressLogic.paymentCount(3), "3 payments")
        XCTAssertEqual(ReceiveAddressLogic.spokenUsage(ReceiveAddressUsage()), "unused")
        XCTAssertEqual(
            ReceiveAddressLogic.spokenUsage(ReceiveAddressUsage(payments: 3, received: Decimal(string: "1.5")!)),
            "received 1.5000 XMR, 3 payments"
        )
    }

    func testWalletLimitCountsFromTheLastPaidAddress() {
        func wallet(_ count: Int) -> [SubaddressSummary] {
            (0...count).map { SubaddressSummary(index: $0, address: "8a\($0)", label: "") }
        }
        func paid(_ address: String) -> MoneroTransaction {
            MoneroTransaction(id: UUID().uuidString, type: .incoming, amount: 1, fee: 0, address: address, timestamp: Date(),
                              confirmations: nil, status: .confirmed, memo: nil, blockHeight: nil)
        }
        XCTAssertEqual(ReceiveAddressLogic.creationLimit(subaddresses: [], transactions: []), .allowed)
        XCTAssertEqual(ReceiveAddressLogic.creationLimit(subaddresses: wallet(149), transactions: []), .allowed)
        XCTAssertEqual(ReceiveAddressLogic.creationLimit(subaddresses: wallet(160), transactions: [paid("8a5")]), .warn(unused: 155))
        XCTAssertEqual(ReceiveAddressLogic.creationLimit(subaddresses: wallet(190), transactions: []), .stop(unused: 190))
        XCTAssertEqual(ReceiveAddressLogic.creationLimit(subaddresses: wallet(190), transactions: [paid("8a100")]), .allowed)
    }

    /// IK4: the transaction list keeps the newest 100. An address whose
    /// payments are all older read "Unused", and New stopped too early.
    /// The kit counts the payments of the whole history.
    func testAnAddressPaidBeforeTheNewest100TransactionsIsUsed() {
        let old = SubaddressSummary(index: 3, address: "8a3", label: "", transactionsCount: 2)
        let rows = ReceiveAddressLogic.subaddressRows([old], usage: [:])
        XCTAssertEqual(rows.first?.isUsed, true)
        XCTAssertEqual(rows.first?.usage.payments, 2)
        XCTAssertEqual(rows.first?.usage.totalIsKnown, false, "The list holds no amount for these payments")
        XCTAssertEqual(rows.first.map { ReceiveAddressLogic.spokenUsage($0.usage) }, ReceiveAddressLogic.paymentCount(2), "No total is read out")
        XCTAssertEqual(ReceiveAddressLogic.mainRow(primaryAddress: "4main", usage: [:], kitPayments: 1)?.isUsed, true)

        // The list holds every payment: its count and its total stay.
        let known = ReceiveAddressUsage(payments: 2, received: 3)
        XCTAssertEqual(known.merged(kitPayments: 2), known)
        XCTAssertEqual(known.merged(kitPayments: 0), known)
        XCTAssertEqual(known.merged(kitPayments: 5), ReceiveAddressUsage(payments: 5, received: 3, totalIsKnown: false))

        // 190 addresses, the highest one paid long ago: New stays on.
        let wallet = (0...190).map { SubaddressSummary(index: $0, address: "8a\($0)", label: "", transactionsCount: $0 == 190 ? 1 : 0) }
        XCTAssertEqual(ReceiveAddressLogic.creationLimit(subaddresses: wallet, transactions: []), .allowed)
    }

    /// IK2: with "Fresh Receive Address" on, the app made addresses past
    /// the stop limit of New.
    func testRotationMakesNoAddressAtTheStopLimitOfNew() {
        func wallet(_ count: Int) -> [SubaddressSummary] {
            (0...count).map { SubaddressSummary(index: $0, address: "8a\($0)", label: $0 == count ? "Customer" : "") }
        }
        let paid = MoneroTransaction(id: "p", type: .incoming, amount: 1, fee: 0, address: "8a100", timestamp: Date(),
                                     confirmations: nil, status: .confirmed, memo: nil, blockHeight: nil)
        XCTAssertTrue(WalletManager.rotationMayCreate(subaddresses: wallet(189), transactions: []))
        XCTAssertFalse(WalletManager.rotationMayCreate(subaddresses: wallet(190), transactions: []),
                       "190 unused addresses in a row: a restore from the seed would miss a payment to one more")
        XCTAssertTrue(WalletManager.rotationMayCreate(subaddresses: wallet(190), transactions: [paid]))
    }
}

// MARK: - Receive selection per wallet

final class ReceiveSelectionStoreTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ReceiveSelectionStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    /// The old app-wide pick, as it was stored.
    private struct LegacyBaseline: Codable {
        let walletId: UUID?
        let index: Int
        let transactionsCount: Int
    }

    func testEachWalletKeepsItsOwnSelection() {
        let store = ReceiveSelectionStore(defaults: defaults)
        let a = UUID(), b = UUID()
        store.setIndex(5, for: a)
        store.setIndex(9, for: b)
        store.setBaseline(.init(index: 5, transactionsCount: 2), for: a)

        XCTAssertEqual(store.index(for: a), 5)
        XCTAssertEqual(store.index(for: b), 9)
        XCTAssertEqual(store.baseline(for: a), .init(index: 5, transactionsCount: 2))
        XCTAssertNil(store.baseline(for: b), "a pick in one wallet is not a pick in the other")
        XCTAssertEqual(store.index(for: UUID()), 0, "a wallet with no pick starts on the main address")
    }

    func testOldAppWideValueMovesToTheActiveWalletOnce() throws {
        let store = ReceiveSelectionStore(defaults: defaults)
        let active = UUID(), owner = UUID()
        defaults.set(7, forKey: ReceiveSelectionStore.legacyIndexKey)
        let legacy = try JSONEncoder().encode(LegacyBaseline(walletId: owner, index: 3, transactionsCount: 1))
        defaults.set(legacy, forKey: ReceiveSelectionStore.legacyBaselineKey)

        store.migrateLegacy(activeWalletId: active)

        XCTAssertEqual(store.index(for: active), 7, "the index belonged to the wallet that was open")
        XCTAssertEqual(store.baseline(for: owner), .init(index: 3, transactionsCount: 1), "the pick names its own wallet")
        XCTAssertNil(defaults.object(forKey: ReceiveSelectionStore.legacyIndexKey))
        XCTAssertNil(defaults.object(forKey: ReceiveSelectionStore.legacyBaselineKey))

        // A later switch to another wallet finds nothing left to move.
        store.migrateLegacy(activeWalletId: owner)
        XCTAssertEqual(store.index(for: owner), 0)
        XCTAssertEqual(store.index(for: active), 7)
    }

    func testMigrationKeepsAWalletsOwnValue() {
        let store = ReceiveSelectionStore(defaults: defaults)
        let active = UUID()
        store.setIndex(3, for: active)
        defaults.set(7, forKey: ReceiveSelectionStore.legacyIndexKey)

        store.migrateLegacy(activeWalletId: active)

        XCTAssertEqual(store.index(for: active), 3)
        XCTAssertNil(defaults.object(forKey: ReceiveSelectionStore.legacyIndexKey))
    }

    func testDeletingAWalletForgetsItsSelection() {
        let store = ReceiveSelectionStore(defaults: defaults)
        let a = UUID(), b = UUID()
        store.setIndex(4, for: a)
        store.setBaseline(.init(index: 4, transactionsCount: 0), for: a)
        store.setIndex(6, for: b)

        store.removeAll(for: a)

        XCTAssertEqual(store.index(for: a), 0)
        XCTAssertNil(store.baseline(for: a))
        XCTAssertEqual(store.index(for: b), 6)
    }

    /// Switching wallets shows each wallet's own last address on Receive,
    /// and the pick in one wallet is no pick in the other.
    @MainActor
    func testSwitchingWalletsShowsEachWalletsOwnSelection() {
        let manager = WalletManager()
        let a = wallet("Spending"), b = wallet("Savings")
        let store = ReceiveSelectionStore(defaults: .standard)
        defer {
            store.removeAll(for: a.id)
            store.removeAll(for: b.id)
        }

        manager.activeWallet = a
        manager.noteManualReceiveSelection(index: 5)
        XCTAssertEqual(manager.selectedReceiveIndex, 5)
        XCTAssertTrue(manager.isManualReceiveSelection(index: 5))

        manager.activeWallet = b
        XCTAssertEqual(manager.selectedReceiveIndex, 0, "the other wallet starts on its own address")
        XCTAssertFalse(manager.isManualReceiveSelection(index: 5))
        manager.setReceiveSelection(9)

        manager.activeWallet = a
        XCTAssertEqual(manager.selectedReceiveIndex, 5)
        XCTAssertTrue(manager.isManualReceiveSelection(index: 5))

        manager.activeWallet = b
        XCTAssertEqual(manager.selectedReceiveIndex, 9)
    }

    private func wallet(_ name: String) -> WalletInfo {
        WalletInfo(
            id: UUID(), name: name, emoji: "💰", source: .seed(.polyseed), createdAt: Date(), restoreHeight: 0,
            syncResetCount: 0, userCreatedSubaddressIndices: [], cachedPrimaryAddress: "", cachedBalance: 0
        )
    }
}

// MARK: - App language

final class AppLanguageTests: XCTestCase {
    func testPickerListsEnglishAndTheFifteenTranslationsInTheirOwnNames() {
        XCTAssertEqual(AppLanguage.all.map(\.name), [
            "English", "Deutsch", "Español", "Français", "Italiano", "Nederlands", "Polski",
            "Português (Brasil)", "Română", "Türkçe", "Русский", "Українська",
            "简体中文", "繁體中文", "日本語", "한국어",
        ])
        let bundled = Set(Bundle.main.localizations.filter { $0 != "Base" })
        for language in AppLanguage.all {
            XCTAssertTrue(bundled.contains(language.code), "\(language.code) ships in the app")
        }
    }

    func testCodesMatchTheirLanguage() {
        XCTAssertEqual(AppLanguage.matching("de")?.name, "Deutsch")
        XCTAssertEqual(AppLanguage.matching("de-CH")?.name, "Deutsch")
        XCTAssertEqual(AppLanguage.matching("pt-BR")?.name, "Português (Brasil)")
        XCTAssertEqual(AppLanguage.matching("pt_BR")?.name, "Português (Brasil)")
        XCTAssertEqual(AppLanguage.matching("zh-Hans-US")?.name, "简体中文")
        XCTAssertEqual(AppLanguage.matching("zh-Hant")?.name, "繁體中文")
        XCTAssertEqual(AppLanguage.matching("en-GB")?.name, "English")
        XCTAssertNil(AppLanguage.matching("sv"))
    }

    /// The choice is the app's own `AppleLanguages`, the value iOS writes
    /// for its per-app language setting; System removes it.
    func testChoiceIsTheAppsOwnAppleLanguages() {
        let suiteName = "AppLanguageTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let setting = AppLanguageSetting(defaults: defaults, domainName: suiteName)

        XCTAssertNil(setting.choice, "System until the user picks a language")
        setting.set(AppLanguage.matching("ja"))
        XCTAssertEqual(setting.choice?.name, "日本語")
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"] as? [String], ["ja"])

        setting.set(nil)
        XCTAssertNil(setting.choice)
        XCTAssertNil(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"])
    }
}

// MARK: - Send Flow Navigation Tests

/// The send steps are pushes on a navigation stack, so the system back button
/// and the edge swipe go back one step. These pin the phase and path mapping.
final class SendFlowNavigationTests: XCTestCase {

    func testEachPhaseHasItsStackPath() {
        XCTAssertEqual(SendFlowPhase.address.stackPath, [])
        XCTAssertEqual(SendFlowPhase.amount.stackPath, [.amount])
        XCTAssertEqual(SendFlowPhase.review.stackPath, [.amount, .review])
        XCTAssertEqual(SendFlowPhase.sending.stackPath, [.amount, .review, .status])
        XCTAssertEqual(SendFlowPhase.success(txHash: "abc").stackPath, [.amount, .review, .status])
        XCTAssertEqual(SendFlowPhase.error(message: "failed").stackPath, [.amount, .review, .status])
    }

    func testPopGoesBackOneStep() {
        XCTAssertEqual(SendFlowPhase.amount.popped(to: []), .address)
        XCTAssertEqual(SendFlowPhase.review.popped(to: [.amount]), .amount)
        // A long press on the back button can pop more than one step.
        XCTAssertEqual(SendFlowPhase.review.popped(to: []), .address)
    }

    func testPathThatIsNotShorterKeepsThePhase() {
        XCTAssertEqual(SendFlowPhase.amount.popped(to: [.amount]), .amount)
        XCTAssertEqual(SendFlowPhase.sending.popped(to: [.amount, .review, .status]), .sending)
        XCTAssertEqual(SendFlowPhase.address.popped(to: [.amount]), .address)
    }
}

// MARK: - Send review fee

/// The normal Send review shows the fee of the transaction it built, and
/// Send broadcasts that same transaction. wallet2's estimate counts one
/// input, so a send that spends several outputs showed a fee lower than
/// the one it paid.
final class SendReviewFeeTests: XCTestCase {

    private let recipient = "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A"

    func testFeeIsShownInXMR() {
        XCTAssertEqual(SendReviewFee.xmr(30_660_000), Decimal(string: "0.00003066"))
        XCTAssertEqual(SendReviewFee.xmr(1_000_000_000_000), 1)
        XCTAssertEqual(SendReviewFee.xmr(0), 0)
    }

    /// Total is what leaves the wallet. A sweep's total is the unlocked
    /// balance, never the balance plus the fee.
    func testTotalIsAmountSentPlusFee() {
        XCTAssertEqual(SendReviewFee.total(sent: 300_000_000_000, fee: 61_380_000), Decimal(string: "0.30006138"))
        let unlocked: UInt64 = 1_234_567_890_000
        let sweepFee: UInt64 = 45_000_000
        XCTAssertEqual(SendReviewFee.total(sent: unlocked - sweepFee, fee: sweepFee), SendReviewFee.xmr(unlocked))
    }

    func testNotEnoughMoneyErrors() {
        XCTAssertTrue(SendReviewFee.isNotEnoughMoney(MoneroCoreError.insufficientFunds("0.5")))
        XCTAssertTrue(SendReviewFee.isNotEnoughMoney(MoneroCoreError.transactionSendFailed(
            "not enough money to transfer, available only 0.300000000000, transaction amount 0.300061380000 = 0.300000000000 + 0.000061380000 (fee)")))
        XCTAssertTrue(SendReviewFee.isNotEnoughMoney(MoneroCoreError.transactionSendFailed(
            "Not enough money to transfer, overall balance only 0.3, sent amount 0.3")))
        XCTAssertTrue(SendReviewFee.isNotEnoughMoney(MoneroCoreError.transactionSendFailed(
            "not enough unlocked money to transfer, available only 0.3, sent amount 0.3")))
        XCTAssertFalse(SendReviewFee.isNotEnoughMoney(MoneroCoreError.transactionSendFailed("failed to get random outputs to mix")))
        // A lack of decoys (the regtest chain) is a failed build, not over balance.
        XCTAssertFalse(SendReviewFee.isNotEnoughMoney(MoneroCoreError.transactionSendFailed("Not enough rct outputs")))
        XCTAssertFalse(SendReviewFee.isNotEnoughMoney(MoneroCoreError.transactionSendFailed(
            "not enough outputs for specified ring size")))
        XCTAssertFalse(SendReviewFee.isNotEnoughMoney(MoneroCoreError.transactionCommitFailed("not enough money")))
        XCTAssertFalse(SendReviewFee.isNotEnoughMoney(MoneroCoreError.walletNotInitialized))
        XCTAssertFalse(SendReviewFee.isNotEnoughMoney(WalletError.notUnlocked))
    }

    /// All Funds only when the amount fits the unlocked balance and the
    /// amount with its real fee does not.
    func testSweepOnlyWhenTheFeeDoesNotFit() {
        let notEnough = MoneroCoreError.transactionSendFailed("not enough money to transfer, available only 0.3")
        XCTAssertTrue(SendReviewFee.shouldSweep(after: notEnough, amount: 0.3, unlockedBalance: 0.3))
        XCTAssertTrue(SendReviewFee.shouldSweep(after: notEnough, amount: Decimal(string: "0.29999")!, unlockedBalance: 0.3))
        XCTAssertFalse(SendReviewFee.shouldSweep(after: notEnough, amount: Decimal(string: "0.31")!, unlockedBalance: 0.3))
        XCTAssertFalse(SendReviewFee.shouldSweep(after: notEnough, amount: 0, unlockedBalance: 0.3))
        XCTAssertFalse(SendReviewFee.shouldSweep(
            after: MoneroCoreError.transactionSendFailed("no connection to daemon"), amount: 0.1, unlockedBalance: 0.3))
    }

    /// Send broadcasts the review's transaction only when it is the
    /// payment on screen.
    func testPreparedTransactionMustMatchTheReview() {
        XCTAssertTrue(SendReviewFee.matches(preparedAddress: recipient, preparedAmount: 300_000_000_000, preparedFee: 61_380_000,
                                            recipient: recipient, amount: Decimal(string: "0.3")))
        // Another amount (edited after the review was built).
        XCTAssertFalse(SendReviewFee.matches(preparedAddress: recipient, preparedAmount: 300_000_000_000, preparedFee: 61_380_000,
                                             recipient: recipient, amount: Decimal(string: "0.300000000001")))
        // Another recipient.
        XCTAssertFalse(SendReviewFee.matches(preparedAddress: recipient, preparedAmount: 300_000_000_000, preparedFee: 61_380_000,
                                             recipient: String(recipient.dropLast()) + "4", amount: Decimal(string: "0.3")))
        // A sweep sends what its review showed.
        XCTAssertTrue(SendReviewFee.matches(preparedAddress: recipient, preparedAmount: 1_234_000_000_000, preparedFee: 45_000_000,
                                            recipient: recipient, amount: nil))
        // A transfer review never broadcasts a sweep (wallet2 reads 0 as all).
        XCTAssertFalse(SendReviewFee.matches(preparedAddress: recipient, preparedAmount: 1_234_000_000_000, preparedFee: 45_000_000,
                                             recipient: recipient, amount: 0))
        // Nothing to send, or no fee read.
        XCTAssertFalse(SendReviewFee.matches(preparedAddress: recipient, preparedAmount: 0, preparedFee: 45_000_000,
                                             recipient: recipient, amount: nil))
        XCTAssertFalse(SendReviewFee.matches(preparedAddress: recipient, preparedAmount: 300_000_000_000, preparedFee: 0,
                                             recipient: recipient, amount: Decimal(string: "0.3")))
    }

    func testPiconeroMatchesTheSendConversion() {
        XCTAssertEqual(MoneroWallet.piconero(Decimal(string: "0.3")!), 300_000_000_000)
        XCTAssertEqual(MoneroWallet.piconero(Decimal(string: "0.000000000001")!), 1)
        XCTAssertEqual(MoneroWallet.piconero(Decimal(string: "12.345678901234")!), 12_345_678_901_234)
    }
}

// MARK: - Restore Height Locale Regression Tests

/// Android crash data: devices on a Buddhist, Persian or Islamic calendar, or
/// with non-Latin digits, could not turn a date into a restore height. On
/// iOS the kit's lookup wrote its table keys in the device locale
/// ("2569-03-01", "۱۴۰۴-۱۲-۱۰"), matched no key and gave height 0 for every
/// date: a restore and a new wallet both scanned from block 0. Each test
/// sets the locale that `DateFormatter()` reads and expects the en_US heights.
@MainActor
final class RestoreHeightLocaleRegressionTests: XCTestCase {

    private static let locales = [
        "en_US", "th_TH", "fa_IR", "ar_EG", "ar_SA", "ja_JP@calendar=japanese", "he_IL", "my_MM",
    ]

    /// A picked day at noon UTC, as the restore date pickers hand it over.
    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    private var restoreDates: [Date] {
        [date(2016, 7, 4), date(2020, 2, 29), date(2023, 5, 15), date(2024, 12, 31), date(2025, 9, 15), date(2026, 3, 1)]
    }

    /// Guards the tests below: without the override they would pass on an
    /// en_US simulator whatever the kit does.
    func testOverrideReachesDateFormatter() {
        let expected: [String: Calendar.Identifier] = [
            "th_TH": .buddhist, "fa_IR": .persian, "ar_SA": .islamicUmmAlQura,
            "ja_JP@calendar=japanese": .japanese, "en_US": .gregorian,
        ]
        for (identifier, calendar) in expected {
            DeviceLocale.with(identifier) {
                let formatter = DateFormatter()
                XCTAssertEqual(formatter.locale.identifier, identifier)
                XCTAssertEqual(formatter.calendar.identifier, calendar, identifier)
            }
        }
    }

    func testRestoreHeightsMatchAcrossLocales() {
        let baseline = DeviceLocale.with("en_US") { restoreDates.map { RestoreHeight.getHeight(date: $0) } }
        XCTAssertTrue(baseline.allSatisfy { $0 > 3 * 720 * 365 }, "en_US heights: \(baseline)")

        for identifier in Self.locales {
            let heights = DeviceLocale.with(identifier) { restoreDates.map { RestoreHeight.getHeight(date: $0) } }
            XCTAssertEqual(heights, baseline, identifier)
        }
    }

    /// Pair Trezor with "I don't know the date" starts at Trezor's Monero
    /// support. A Thai or Persian calendar must not move that height.
    func testTrezorSupportHeightMatchesAcrossLocales() {
        let baseline = DeviceLocale.with("en_US") { MoneroWallet.trezorRestoreHeight() }
        XCTAssertGreaterThan(baseline, 1_600_000, "en_US height: \(baseline)")

        for identifier in Self.locales {
            DeviceLocale.with(identifier) {
                XCTAssertEqual(MoneroWallet.trezorRestoreHeight(), baseline, identifier)
            }
        }
    }

    /// Create Wallet and the sync-height estimate read the height for now.
    /// Height 0 there made a brand-new wallet scan the whole chain.
    func testNewWalletHeightMatchesAcrossLocales() {
        let now = Date()
        let baseline = DeviceLocale.with("en_US") { RestoreHeight.getHeight(date: now) }
        let maximum = DeviceLocale.with("en_US") { RestoreHeight.maximumEstimatedHeight() }
        XCTAssertGreaterThan(baseline, 3_490_175, "Past the last table entry (2025-09-01)")

        for identifier in Self.locales {
            DeviceLocale.with(identifier) {
                XCTAssertEqual(RestoreHeight.getHeight(date: now), baseline, identifier)
                XCTAssertEqual(MoneroWallet.restoreHeight(for: now), UInt64(baseline), identifier)
                XCTAssertEqual(RestoreHeight.maximumEstimatedHeight(), maximum, identifier)
            }
        }
    }
}

// MARK: - Stored History At Open Regression Tests

/// Support mail 10-19: the history said there were no transactions while the
/// balance showed. A wallet open loaded the stored balance but not the stored
/// history, and the kit sends its list only after a refresh, which a slow or
/// stuck node holds off. Here the node is a closed local port, so no refresh
/// ever runs.
@MainActor
final class StoredHistoryAtOpenRegressionTests: XCTestCase {

    private let closedNode = MoneroKit.Node(url: URL(string: "http://localhost:1")!, isTrusted: false)
    private var walletIds: [String] = []

    override func tearDown() async throws {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        for id in walletIds {
            let dir = support.appendingPathComponent("MoneroKit/\(id)")
            try? FileManager.default.removeItem(at: dir)
            KeychainStorage().deleteWalletFilePassword(cacheId: id, folder: dir)
        }
    }

    func testStoredHistoryShowsAtOpenBeforeAnyRefresh() async throws {
        let seed = WalletManager().generateNewWallet()
        XCTAssertEqual(seed.count, 16)
        let walletId = "stored-history-test-\(UUID().uuidString)"
        walletIds.append(walletId)
        try storeAnEarlierRun(walletId: walletId, seed: seed)

        let wallet = MoneroWallet()
        try await wallet.create(seed: seed, node: closedNode, cacheIdOverride: walletId)

        XCTAssertEqual(wallet.balance, Decimal(string: "1.5"), "The stored balance shows")
        XCTAssertEqual(wallet.transactions.map(\.id), ["newer", "older"], "The stored history shows with it, newest first")
        XCTAssertEqual(wallet.transactions.map(\.type), [.outgoing, .incoming])
        XCTAssertEqual(wallet.transactions.last?.amount, 2)
        XCTAssertNotEqual(wallet.syncState, .synced, "No refresh ran")

        await wallet.stopAsync()
    }

    /// The kit database of `walletId` as an earlier run left it: a balance of
    /// 1.5 XMR and two transactions. A kit that never starts makes the
    /// database with the kit's own schema; the rows go in with SQLite.
    private func storeAnEarlierRun(walletId: String, seed: [String]) throws {
        _ = try MoneroKit.Kit(
            wallet: MoneroWallet.kitCredentials(for: seed),
            account: 0,
            walletId: walletId,
            walletPassword: try KeychainStorage().walletFilePassword(cacheId: walletId),
            node: closedNode,
            networkType: .mainnet,
            reachabilityManager: ReachabilityManager(),
            logger: nil,
            moneroCoreLogLevel: 0
        )
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let path = support
            .appendingPathComponent("MoneroKit/\(walletId)/network_\(MoneroKit.NetworkType.mainnet.rawValue)/storage").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            INSERT INTO transactions (uid, hash, type, blockHeight, amount, fee, isPending, isFailed, timestamp)
            VALUES ('u1', 'older', 1, 3000000, 2000000000000, 0, 0, 0, 1700000000),
                   ('u2', 'newer', 2, 3100000, 500000000000, 30000000, 0, 0, 1750000000);
            INSERT INTO Balance (id, "all", unlocked) VALUES ('single-row-id', 1500000000000, 1500000000000);
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }
}

/// Makes `+[NSLocale currentLocale]` and `+[NSLocale autoupdatingCurrentLocale]`
/// return another locale while a closure runs. `DateFormatter()` takes its
/// locale and calendar from there, so this stands in for a device set to that
/// region. Swift's `Locale.current` keeps its own cache and does not change.
private enum DeviceLocale {
    static var override = Locale(identifier: "en_US")

    static func with<T>(_ identifier: String, _ body: () throws -> T) rethrows -> T {
        override = Locale(identifier: identifier)
        let replacement = method_getImplementation(
            class_getClassMethod(DeviceLocaleHook.self, #selector(DeviceLocaleHook.overriddenLocale))!
        )
        let methods = [#selector(getter: NSLocale.current), #selector(getter: NSLocale.autoupdatingCurrent)]
            .compactMap { class_getClassMethod(NSLocale.self, $0) }
        let originals = methods.map { method_setImplementation($0, replacement) }
        defer { zip(methods, originals).forEach { method_setImplementation($0, $1) } }
        return try body()
    }
}

private final class DeviceLocaleHook: NSObject {
    @objc class func overriddenLocale() -> Locale { DeviceLocale.override }
}

// MARK: - Send: why Continue is off

/// Continue on the Send amount stays gray when the amount is more than
/// Available. One line under the amount says why: more than the wallet has,
/// or funds that are still locked (and when they unlock, when known).
@MainActor
final class SendBlockedReasonTests: XCTestCase {

    private func reason(_ amount: String?, unlocked: Decimal, balance: Decimal, minutes: Int? = nil) -> SendAmountStep.BlockedReason? {
        SendAmountStep.blockedReason(amount: amount.flatMap { Decimal(string: $0) }, unlocked: unlocked, balance: balance, unlockMinutes: minutes)
    }

    private func tx(_ id: String, confirmations: Int?, height: UInt64?, status: MoneroTransaction.TransactionStatus = .confirmed) -> MoneroTransaction {
        MoneroTransaction(id: id, type: .incoming, amount: 1, fee: 0, address: "", timestamp: Date(),
                          confirmations: confirmations, status: status, memo: nil, blockHeight: height)
    }

    func testNoLineWhileTheAmountCanGo() {
        XCTAssertNil(reason(nil, unlocked: 2, balance: 3))
        XCTAssertNil(reason("", unlocked: 2, balance: 3))
        XCTAssertNil(reason("0", unlocked: 2, balance: 3))
        XCTAssertNil(reason("1.5", unlocked: 2, balance: 3))
        XCTAssertNil(reason("2", unlocked: 2, balance: 3), "All of Available can go")
        XCTAssertNil(reason("0", unlocked: 0, balance: 0))
    }

    func testAmountAboveTheBalance() {
        XCTAssertEqual(reason("3.01", unlocked: 2, balance: 3), .aboveAvailable)
        XCTAssertEqual(reason("1", unlocked: 0, balance: 0), .aboveAvailable)
        XCTAssertEqual(reason("2.5", unlocked: 2, balance: 2), .aboveAvailable, "Nothing is locked")
    }

    func testAmountThatWaitsOnLockedFunds() {
        XCTAssertEqual(reason("2.5", unlocked: 2, balance: 3), .locked(minutes: nil))
        XCTAssertEqual(reason("3", unlocked: 2, balance: 3, minutes: 14), .locked(minutes: 14))
        XCTAssertEqual(reason("0.5", unlocked: 0, balance: 1, minutes: 20), .locked(minutes: 20), "All funds locked")
    }

    /// A hardware wallet's balance can read lower than Available for a
    /// moment; the amount is then more than the wallet has.
    func testBalanceBelowAvailableCountsAsAvailable() {
        XCTAssertEqual(reason("2.5", unlocked: 2, balance: 1), .aboveAvailable)
    }

    func testUnlockMinutesFromTheLastLockedTransaction() {
        let daemonHeight: UInt64 = 1_000
        let transactions = [
            tx("old", confirmations: 500, height: 500),
            tx("seven", confirmations: 7, height: 993),
            tx("three", confirmations: 3, height: 997),
        ]
        XCTAssertEqual(SendAmountStep.unlockMinutes(for: transactions, daemonHeight: daemonHeight), 14, "7 blocks at about 2 minutes")
    }

    func testUnlockMinutesCountsNewBlocks() {
        // The kit reported 3 confirmations; the daemon is 5 blocks further.
        let transactions = [tx("a", confirmations: 3, height: 995)]
        XCTAssertEqual(SendAmountStep.unlockMinutes(for: transactions, daemonHeight: 1_000), 10)
    }

    func testPendingTransactionUnlocksInAbout20Minutes() {
        let transactions = [tx("pool", confirmations: 0, height: nil, status: .pending)]
        XCTAssertEqual(SendAmountStep.unlockMinutes(for: transactions, daemonHeight: 1_000), 20)
    }

    func testNoMinutesWithoutALockedTransaction() {
        XCTAssertNil(SendAmountStep.unlockMinutes(for: [], daemonHeight: 1_000))
        XCTAssertNil(SendAmountStep.unlockMinutes(for: [tx("done", confirmations: 10, height: 990)], daemonHeight: 1_000))
        XCTAssertNil(SendAmountStep.unlockMinutes(for: [tx("loading", confirmations: nil, height: nil)], daemonHeight: 1_000))
        XCTAssertNil(SendAmountStep.unlockMinutes(for: [tx("failed", confirmations: 0, height: nil, status: .failed)], daemonHeight: 1_000))
    }
}

/// A send that fails after it may have reached the network says its status
/// is unknown and never offers a retry: a second send could pay twice
/// (Android regression 2026-11-10, "Send during an abort").
@MainActor
final class SendStatusUnknownTests: XCTestCase {
    func testALostNodeAnswerIsStatusUnknown() {
        let lost = MoneroCoreError.transactionCommitFailed("no connection to daemon. Please make sure daemon is running.")
        XCTAssertFalse(WalletManager.sendLeftNothingOnNetwork(lost))
        XCTAssertEqual(WalletManager.hardwareSendFailureMessage(lost, walletError: ""), WalletManager.sendStatusUnknownMessage)
        let partial = MoneroCoreError.transactionCommitFailed("1 of 2 transactions went out, then the send stopped")
        XCTAssertFalse(WalletManager.sendLeftNothingOnNetwork(partial), "Part of a multi-transaction send went out")
    }

    /// The node's "double spend" answer: the outputs are already spent,
    /// maybe by an earlier try of this payment whose answer was lost. Same
    /// as Android (`SendOutcome.mayHaveGoneOut`).
    func testADoubleSpendAnswerIsStatusUnknown() {
        let message = "transaction abc was rejected by daemon with status: Failed. Reason:  double spend"
        let doubleSpend = MoneroCoreError.transactionCommitFailed(message)
        XCTAssertFalse(WalletManager.broadcastWasRefused(message))
        XCTAssertFalse(WalletManager.sendLeftNothingOnNetwork(doubleSpend))
        XCTAssertEqual(WalletManager.hardwareSendFailureMessage(doubleSpend, walletError: ""), WalletManager.sendStatusUnknownMessage)
        XCTAssertTrue(WalletManager.broadcastWasRefused("transaction abc was rejected by daemon with status: Failed. Reason:  fee too low"),
                      "Other refusals sent nothing")
    }

    /// MoneroKit's commit error when some transactions of a several-
    /// transaction send went out and the node refused the rest: the same
    /// screen as any send that may have gone out (no retry), and a text that
    /// says a part went out (IG3).
    func testASeveralTransactionSendThatStopsPartwaySaysAPartWasSent() {
        for message in ["1 of 2 transactions went out, then the send stopped",
                        "2 of 3 transactions went out, then the send stopped"] {
            let partial = MoneroCoreError.transactionCommitFailed(message)
            XCTAssertFalse(WalletManager.sendLeftNothingOnNetwork(partial), message)
            XCTAssertEqual(WalletManager.sendMayHaveSentMessage(partial), WalletManager.sendPartlySentMessage)
            XCTAssertEqual(WalletManager.hardwareSendFailureMessage(partial, walletError: message), WalletManager.sendPartlySentMessage)
        }
        XCTAssertNotEqual(WalletManager.sendPartlySentMessage, WalletManager.sendStatusUnknownMessage)
        let lost = MoneroCoreError.transactionCommitFailed("no connection to daemon. Please make sure daemon is running.")
        XCTAssertEqual(WalletManager.sendMayHaveSentMessage(lost), WalletManager.sendStatusUnknownMessage)
        XCTAssertEqual(WalletManager.sendMayHaveSentMessage(URLError(.timedOut)), WalletManager.sendStatusUnknownMessage)

        // Send, after the hardware sheet closed: the sheet's text when it
        // says a part went out, else the status-unknown text.
        XCTAssertEqual(WalletManager.sendMayHaveSentMessage(sheetMessage: WalletManager.sendPartlySentMessage), WalletManager.sendPartlySentMessage)
        XCTAssertEqual(WalletManager.sendMayHaveSentMessage(sheetMessage: "Send failed: x"), WalletManager.sendStatusUnknownMessage)

        let partlySent = SendFlowPhase.error(message: WalletManager.sendPartlySentMessage, mayHaveSent: true)
        XCTAssertFalse(SendStatusStep.offersRetry(partlySent, canRetry: true), "A second send could pay the sent part twice")
    }

    /// R-IE8: a part went out, and then the answer for the next transaction
    /// was lost (or was "double spend", or any error but a refusal). That
    /// transaction may have gone out too, so "Part of this payment was
    /// sent" could lead to a second payment of the rest. The status-unknown
    /// text shows, with no retry.
    func testAPartialSendWithALostAnswerIsStatusUnknown() {
        let message = "1 of 2 transactions went out, then the node did not confirm the rest"
        let partial = MoneroCoreError.transactionCommitFailed(message)
        XCTAssertTrue(partial.isPartialCommit)
        XCTAssertFalse(WalletManager.sendLeftNothingOnNetwork(partial), "no retry")
        XCTAssertEqual(WalletManager.sendMayHaveSentMessage(partial), WalletManager.sendStatusUnknownMessage)
        let sheetMessage = WalletManager.hardwareSendFailureMessage(partial, walletError: "no connection to daemon. Please make sure daemon is running.")
        XCTAssertEqual(sheetMessage, WalletManager.sendStatusUnknownMessage)
        XCTAssertEqual(WalletManager.sendMayHaveSentMessage(sheetMessage: sheetMessage), WalletManager.sendStatusUnknownMessage)
        let unknown = SendFlowPhase.error(message: WalletManager.sendStatusUnknownMessage, mayHaveSent: true)
        XCTAssertFalse(SendStatusStep.offersRetry(unknown, canRetry: true))
    }

    func testThePartlySentTextIsInEveryAppLanguage() throws {
        let key = "Part of this payment was sent. Check your transactions before you send again."
        for language in ["de", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt-BR", "ro", "ru", "tr", "uk", "zh-Hans", "zh-Hant"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"), language)
            let text = try XCTUnwrap(Bundle(path: path)).localizedString(forKey: key, value: nil, table: nil)
            XCTAssertNotEqual(text, key, language)
            XCTAssertFalse(text.isEmpty, language)
        }
    }

    func testARefusedSendIsAFailureWithRetry() {
        let refused = MoneroCoreError.transactionCommitFailed("transaction abc was rejected by daemon with status: Failed")
        XCTAssertTrue(WalletManager.sendLeftNothingOnNetwork(refused))
        XCTAssertNotEqual(WalletManager.hardwareSendFailureMessage(refused, walletError: ""), WalletManager.sendStatusUnknownMessage)
        XCTAssertTrue(WalletManager.sendLeftNothingOnNetwork(MoneroCoreError.walletNotInitialized),
                      "A stop before the commit sends nothing")
    }

    func testStatusUnknownOffersNoRetry() {
        let unknown = SendFlowPhase.error(message: WalletManager.sendStatusUnknownMessage, mayHaveSent: true)
        XCTAssertFalse(SendStatusStep.offersRetry(unknown, canRetry: true))
        XCTAssertTrue(SendStatusStep.offersRetry(.error(message: "Not enough unlocked funds"), canRetry: true))
        XCTAssertFalse(SendStatusStep.offersRetry(.error(message: "x"), canRetry: false), "A payment link has one attempt")
        XCTAssertEqual(unknown.stackPath, [.amount, .review, .status])
    }

    /// Status unknown is a caution, not a failure: the yellow triangle and a
    /// title in the label color. A failure keeps the red mark and title.
    func testStatusUnknownShowsACautionTriangle() {
        let unknown = SendStatusStep.errorLook(mayHaveSent: true)
        XCTAssertEqual(unknown.symbol, "exclamationmark.triangle.fill")
        XCTAssertEqual(unknown.tint, .yellow)
        XCTAssertEqual(unknown.titleColor, .primary)
        let failed = SendStatusStep.errorLook(mayHaveSent: false)
        XCTAssertEqual(failed.symbol, "xmark.circle.fill")
        XCTAssertEqual(failed.tint, .red)
        XCTAssertEqual(failed.titleColor, .red)
    }

    func testTheHardwareSheetOffersNoTryAgainAfterAMayHaveSentFailure() {
        XCTAssertTrue(HardwareSessionSheet.failureMayHaveSent(.failed(message: "m", mayHaveSent: true)))
        XCTAssertFalse(HardwareSessionSheet.failureMayHaveSent(.failed(message: "m")))
        XCTAssertFalse(HardwareSessionSheet.failureMayHaveSent(.sentTransaction(txId: "t")))
        XCTAssertFalse(HardwareSessionSheet.failureMayHaveSent(nil))
    }

    func testSendsInFlightWaitsForTheLastSend() async {
        let sends = SendsInFlight()
        XCTAssertTrue(sends.isIdle)
        sends.begin()
        sends.begin()
        sends.end()
        let idleWhileOneRuns = await sends.waitUntilIdle(timeout: .milliseconds(150))
        XCTAssertFalse(idleWhileOneRuns, "One send still runs: the wait times out")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            sends.end()
        }
        let ended = await sends.waitUntilIdle(timeout: .seconds(2))
        XCTAssertTrue(ended)
        sends.end()
        XCTAssertEqual(sends.count, 0, "An extra end never goes below zero")
    }
}
