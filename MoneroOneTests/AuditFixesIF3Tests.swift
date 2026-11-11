import Security
import XCTest
@testable import MoneroOne

/// The 1.1.1 audit fixes of phase iF3 (AUDIT-FIXES.md): Confirm Sends in
/// the Keychain (H1(c)) and the Unlock countdown on the lock clock.
@MainActor
final class AuditFixesIF3Tests: XCTestCase {

    private let keychain = KeychainStorage()
    private let suiteName = "AuditFixesIF3Tests"
    private var defaults: UserDefaults!

    override func setUp() async throws {
        UserDefaults.standard.set(false, forKey: "isTestnet")
        UserDefaults().removePersistentDomain(forName: suiteName)
        defaults = UserDefaults(suiteName: suiteName)
        keychain.deleteConfirmSendsForTesting()
    }

    override func tearDown() async throws {
        KeychainStorage.failWriteForTesting = nil
        KeychainStorage.confirmSendsReadStatusForTesting = nil
        keychain.deleteConfirmSendsForTesting()
        keychain.resetFailedAttempts()
        UserDefaults().removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: "isTestnet")
    }

    private var legacyKey: String { KeychainStorage.legacyConfirmSendsKey }
    private var movedKey: String { KeychainStorage.confirmSendsMovedKey }

    /// The next launch of the app, as `MoneroOneApp.init` runs it.
    private func launch() {
        keychain.migrateConfirmSendsIfNeeded(defaults: defaults)
    }

    // MARK: - H1(c) the move at launch

    func testANewInstallStartsWithConfirmSendsOn() {
        launch()
        XCTAssertEqual(keychain.readConfirmSends(), .on)
        XCTAssertTrue(keychain.confirmSendsIsOn)
        XCTAssertTrue(defaults.bool(forKey: movedKey))
    }

    func testA110UserWithConfirmSendsOffKeepsItOff() {
        defaults.set(false, forKey: legacyKey)
        launch()
        XCTAssertEqual(keychain.readConfirmSends(), .off)
        XCTAssertFalse(keychain.confirmSendsIsOn)
        XCTAssertNil(defaults.object(forKey: legacyKey), "The old key goes after the move")
        XCTAssertTrue(defaults.bool(forKey: movedKey))
    }

    func testA110UserWithConfirmSendsOnKeepsItOn() {
        defaults.set(true, forKey: legacyKey)
        launch()
        XCTAssertEqual(keychain.readConfirmSends(), .on)
        XCTAssertNil(defaults.object(forKey: legacyKey))
    }

    func testTheMoveRunsOnce() {
        defaults.set(false, forKey: legacyKey)
        launch()
        // The old key set again later changes nothing, either way.
        defaults.set(true, forKey: legacyKey)
        launch()
        XCTAssertEqual(keychain.readConfirmSends(), .off)
        XCTAssertNil(defaults.object(forKey: legacyKey))
    }

    func testUserDefaultsCannotTurnConfirmSendsOff() {
        launch()
        XCTAssertEqual(keychain.readConfirmSends(), .on)

        // A writer of the app's files sets the old key.
        defaults.set(false, forKey: legacyKey)
        launch()
        XCTAssertTrue(keychain.confirmSendsIsOn)

        // It also removes the moved flag: the item resets to on.
        defaults.set(false, forKey: legacyKey)
        defaults.removeObject(forKey: movedKey)
        launch()
        XCTAssertEqual(keychain.readConfirmSends(), .on)
        XCTAssertNil(defaults.object(forKey: legacyKey))
    }

    func testAnItemFromAnEarlierInstallStartsOn() {
        // iOS keeps Keychain items when the app is deleted. The new
        // install has no UserDefaults: it starts with Confirm Sends on.
        XCTAssertTrue(keychain.setConfirmSends(false))
        launch()
        XCTAssertEqual(keychain.readConfirmSends(), .on)
        XCTAssertTrue(defaults.bool(forKey: movedKey))
    }

    func testALockedKeychainReadsOnAndMovesAtTheNextLaunch() {
        defaults.set(false, forKey: legacyKey)
        KeychainStorage.confirmSendsReadStatusForTesting = errSecInteractionNotAllowed
        XCTAssertEqual(keychain.readConfirmSends(), .unreadable)
        XCTAssertTrue(keychain.confirmSendsIsOn, "Unreadable means on")

        launch()
        XCTAssertEqual(defaults.object(forKey: legacyKey) as? Bool, false, "Nothing moves while the Keychain is locked")
        XCTAssertFalse(defaults.bool(forKey: movedKey))

        KeychainStorage.confirmSendsReadStatusForTesting = nil
        launch()
        XCTAssertEqual(keychain.readConfirmSends(), .off)
        XCTAssertNil(defaults.object(forKey: legacyKey))
    }

    func testALockedKeychainHidesAnOffItem() {
        XCTAssertTrue(keychain.setConfirmSends(false))
        KeychainStorage.confirmSendsReadStatusForTesting = errSecInteractionNotAllowed
        XCTAssertTrue(keychain.confirmSendsIsOn)
        KeychainStorage.confirmSendsReadStatusForTesting = errSecAuthFailed
        XCTAssertTrue(keychain.confirmSendsIsOn)
    }

    func testAMissingItemReadsOn() {
        XCTAssertEqual(keychain.readConfirmSends(), .missing)
        XCTAssertTrue(keychain.confirmSendsIsOn)
    }

    func testOnlyTheExactOffValueTurnsItOff() {
        for value in ["", "OFF", "Off", "0", "false", "no", "off ", "maybe"] {
            keychain.setConfirmSendsRawForTesting(value)
            XCTAssertEqual(keychain.readConfirmSends(), .unreadable, value)
            XCTAssertTrue(keychain.confirmSendsIsOn, value)
        }
        keychain.setConfirmSendsRawForTesting("off")
        XCTAssertFalse(keychain.confirmSendsIsOn)
    }

    func testAFailedMoveKeepsTheOldKeyForTheNextLaunch() {
        defaults.set(false, forKey: legacyKey)
        KeychainStorage.failWriteForTesting = { _ in true }
        launch()
        XCTAssertTrue(keychain.confirmSendsIsOn, "No item: on")
        XCTAssertNotNil(defaults.object(forKey: legacyKey))
        XCTAssertFalse(defaults.bool(forKey: movedKey))

        KeychainStorage.failWriteForTesting = nil
        launch()
        XCTAssertEqual(keychain.readConfirmSends(), .off)
    }

    func testAFailedResetOfAnEarlierInstallsItemStillReadsOn() {
        XCTAssertTrue(keychain.setConfirmSends(false))
        KeychainStorage.failWriteForTesting = { _ in true }
        launch()
        XCTAssertTrue(keychain.confirmSendsIsOn, "The item goes when the write fails")
    }

    // MARK: - H1(c) writes

    func testTheItemStaysOnThisPhoneAndOpensAfterTheFirstUnlock() throws {
        XCTAssertTrue(keychain.setConfirmSends(false))
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "one.monero.MoneroOne.settings",
            kSecAttrAccount as String: "one.monero.MoneroOne.requireAuthForSend",
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let attributes = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    func testOnAndOffRoundTrip() {
        XCTAssertTrue(keychain.setConfirmSends(false))
        XCTAssertEqual(keychain.readConfirmSends(), .off)
        XCTAssertTrue(keychain.setConfirmSends(true))
        XCTAssertEqual(keychain.readConfirmSends(), .on)
    }

    func testAFailedWriteToOffLeavesItOn() {
        XCTAssertTrue(keychain.setConfirmSends(true))
        KeychainStorage.failWriteForTesting = { _ in true }
        XCTAssertFalse(keychain.setConfirmSends(false))
        XCTAssertTrue(keychain.confirmSendsIsOn)
    }

    func testAFailedWriteToOnStillReadsOn() {
        XCTAssertTrue(keychain.setConfirmSends(false))
        KeychainStorage.failWriteForTesting = { _ in true }
        XCTAssertTrue(keychain.setConfirmSends(true))
        XCTAssertEqual(keychain.readConfirmSends(), .missing)
        XCTAssertTrue(keychain.confirmSendsIsOn)
    }

    func testRemoveAllWalletsKeepsTheSetting() {
        // As in 1.1.0: Confirm Sends is a setting, not a wallet item.
        XCTAssertTrue(keychain.setConfirmSends(false))
        keychain.deleteAll()
        XCTAssertEqual(keychain.readConfirmSends(), .off)
    }

    func testRemoveAllTurnsConfirmSendsBackOn() {
        // Remove All is the full wipe: the next wallet starts with
        // Confirm Sends on, as a new install does.
        XCTAssertTrue(keychain.setConfirmSends(false))
        WalletManager().deleteAllWallets()
        XCTAssertEqual(keychain.readConfirmSends(), .on)
    }

    // MARK: - H1(c) turning it off still needs I2's approval

    func testTurningOffNeedsTheApproval() async {
        XCTAssertTrue(keychain.setConfirmSends(true))
        let refused = await ConfirmSendsSetting.turnOff(keychain: keychain) { false }
        XCTAssertFalse(refused)
        XCTAssertTrue(keychain.confirmSendsIsOn)

        let approved = await ConfirmSendsSetting.turnOff(keychain: keychain) { true }
        XCTAssertTrue(approved)
        XCTAssertEqual(keychain.readConfirmSends(), .off)
    }

    func testTurningOffThroughTheSendApprovalGate() async {
        XCTAssertTrue(keychain.setConfirmSends(true))
        let manager = WalletManager()
        let gate = PINApprovalGate()

        gate.biometricStep = { _, _ in .cancelled }
        let cancelled = await ConfirmSendsSetting.turnOff(keychain: keychain) {
            await gate.approve(reason: "Confirm Sends", walletManager: manager)
        }
        XCTAssertFalse(cancelled)
        XCTAssertTrue(keychain.confirmSendsIsOn)

        gate.biometricStep = { _, _ in .approved }
        let approved = await ConfirmSendsSetting.turnOff(keychain: keychain) {
            await gate.approve(reason: "Confirm Sends", walletManager: manager)
        }
        XCTAssertTrue(approved)
        XCTAssertFalse(keychain.confirmSendsIsOn)
    }

    func testAFailedWriteAfterTheApprovalLeavesItOn() async {
        XCTAssertTrue(keychain.setConfirmSends(true))
        KeychainStorage.failWriteForTesting = { _ in true }
        let off = await ConfirmSendsSetting.turnOff(keychain: keychain) { true }
        XCTAssertFalse(off)
        XCTAssertTrue(keychain.confirmSendsIsOn)
    }

    func testNoScreenReadsConfirmSendsFromUserDefaults() throws {
        let send = try String(contentsOf: AuditFixesIF2Tests.appSource("Features/Send/SendFlowView.swift"), encoding: .utf8)
        XCTAssertFalse(send.contains("@AppStorage(\"requireAuthForSend\")"))
        XCTAssertTrue(send.contains("KeychainStorage().confirmSendsIsOn"))
        let security = try String(contentsOf: AuditFixesIF2Tests.appSource("Features/Settings/SecurityView.swift"), encoding: .utf8)
        XCTAssertFalse(security.contains("@AppStorage(\"requireAuthForSend\")"))
        XCTAssertTrue(security.contains("ConfirmSendsSetting.turnOff"))
        XCTAssertTrue(security.contains("approvalGate.approve(reason: String(localized: \"Confirm Sends\")"))
        let app = try String(contentsOf: AuditFixesIF2Tests.appSource("MoneroOneApp.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("KeychainStorage().migrateConfirmSendsIfNeeded()"))
    }

    // MARK: - The Unlock countdown

    func testTheCountdownRunsOnTheLockClock() {
        let countdown = LockoutCountdown(remainingSeconds: 120, now: 1000)
        XCTAssertEqual(countdown.end, 1120)
        XCTAssertEqual(countdown.secondsLeft(now: 1000), 120)
        XCTAssertEqual(countdown.secondsLeft(now: 1059.5), 60)
        XCTAssertEqual(countdown.secondsLeft(now: 1119.9), 0)
        XCTAssertEqual(countdown.secondsLeft(now: 1120), 0)
        XCTAssertEqual(countdown.secondsLeft(now: 5000), 0)
    }

    func testTheCountdownShowsTheKeychainWait() {
        keychain.lockoutForTesting = PINLockout(bootID: LockClock.bootID(), start: LockClock.now(), duration: 120)
        let remaining = keychain.lockoutRemainingSeconds
        XCTAssertEqual(remaining, 120, accuracy: 1)
        let countdown = LockoutCountdown(remainingSeconds: remaining)
        XCTAssertEqual(countdown.secondsLeft(), remaining, accuracy: 1)
        // Both count on the same clock: the end is the Keychain's end.
        XCTAssertEqual(countdown.end, LockClock.now() + Double(keychain.lockoutRemainingSeconds), accuracy: 1.5)
    }

    func testTheUnlockCountdownNoLongerReadsTheWallClock() throws {
        let unlock = try String(contentsOf: AuditFixesIF2Tests.appSource("Features/Onboarding/UnlockView.swift"), encoding: .utf8)
        XCTAssertFalse(unlock.contains("lockoutEndDate"))
        XCTAssertFalse(unlock.contains("timeIntervalSinceNow"))
        XCTAssertFalse(unlock.contains("Date().addingTimeInterval"))
        XCTAssertTrue(unlock.contains("LockoutCountdown(remainingSeconds: remainingSeconds)"))
        XCTAssertTrue(unlock.contains("countdown.secondsLeft()"))
        let clock = try String(contentsOf: AuditFixesIF2Tests.appSource("Core/Services/LockClock.swift"), encoding: .utf8)
        let start = try XCTUnwrap(clock.range(of: "struct LockoutCountdown"))
        let end = try XCTUnwrap(clock.range(of: "struct PINLockout"))
        XCTAssertFalse(clock[start.lowerBound..<end.lowerBound].contains("Date("))
    }
}
