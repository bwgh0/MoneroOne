import LocalAuthentication
import SwiftUI
import XCTest
@testable import MoneroOne

/// The 1.1.1 audit fixes of phase iF2 (AUDIT-FIXES.md I2-I4, S1, S2, the
/// F4 second wallet, the Change PIN message and the Send All amount).
@MainActor
final class AuditFixesIF2Tests: XCTestCase {

    private let pin = "123456"
    private let keychain = KeychainStorage()

    override func setUp() async throws {
        UserDefaults.standard.set(false, forKey: "isTestnet")
        keychain.deleteSeed()
        WalletManager().deleteAllWallets()
        keychain.resetFailedAttempts()
    }

    override func tearDown() async throws {
        keychain.deleteSeed()
        WalletManager().deleteAllWallets()
        keychain.resetFailedAttempts()
        UserDefaults.standard.removeObject(forKey: "isTestnet")
    }

    // MARK: - I2 Send approval

    func testAutoLockLongerOrder() {
        XCTAssertTrue(AutoLockSetting.isLonger(1, than: 0))
        XCTAssertTrue(AutoLockSetting.isLonger(15, than: 5))
        XCTAssertTrue(AutoLockSetting.isLonger(AutoLockSetting.never, than: 15))
        XCTAssertTrue(AutoLockSetting.isLonger(AutoLockSetting.never, than: 0))
        XCTAssertFalse(AutoLockSetting.isLonger(0, than: 5), "Shorter needs no approval")
        XCTAssertFalse(AutoLockSetting.isLonger(15, than: AutoLockSetting.never), "Never to 15 minutes is shorter")
        XCTAssertFalse(AutoLockSetting.isLonger(5, than: 5))
    }

    func testOnlyASystemCancelStopsTheApprovalEveryOtherFaceIDErrorAsksForThePIN() {
        // userCancel is the alert's "Use PIN" button.
        let pinCodes: [LAError.Code] = [.userCancel, .userFallback, .biometryLockout, .biometryNotEnrolled, .biometryNotAvailable, .authenticationFailed, .passcodeNotSet, .invalidContext, .notInteractive]
        for code in pinCodes {
            XCTAssertEqual(BiometricAuthManager.approval(after: LAError(code)), .usePIN, "\(code.rawValue)")
        }
        for code in [LAError.Code.systemCancel, .appCancel] {
            XCTAssertEqual(BiometricAuthManager.approval(after: LAError(code)), .cancelled, "\(code.rawValue)")
        }
        XCTAssertEqual(BiometricAuthManager.approval(after: NSError(domain: "other", code: 1)), .usePIN)
    }

    func testNoEnrollmentFromTheUnlockMeansThePIN() async {
        // A face added since the unlock, or no Face ID at the unlock: the PIN.
        let outcome = await BiometricAuthManager.approveWithBiometrics(reason: "Test", enrolledAtUnlock: nil)
        XCTAssertEqual(outcome, .usePIN)
    }

    func testTheSendGateNeverUsesTheDevicePasscode() throws {
        // `.deviceOwnerAuthentication` takes the device passcode. The send
        // gate must take Face ID or the app PIN only.
        let source = try String(contentsOf: Self.appSource("Core/Services/BiometricAuthManager.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains(".deviceOwnerAuthentication,"))
        XCTAssertFalse(source.contains(".deviceOwnerAuthentication)"))
        let send = try String(contentsOf: Self.appSource("Features/Send/SendFlowView.swift"), encoding: .utf8)
        XCTAssertFalse(send.contains("authenticateForTransaction"))
        XCTAssertFalse(send.contains("deviceOwnerAuthentication"))
    }

    private func managerWithWallet() throws -> WalletManager {
        let manager = WalletManager()
        try manager.addWallet(name: "Main", mnemonic: manager.generatePolyseed(), pin: pin)
        return manager
    }

    func testFaceIDApprovalNeedsNoPIN() async throws {
        let manager = try managerWithWallet()
        let gate = PINApprovalGate()
        gate.biometricStep = { _, _ in .approved }
        let approved = await gate.approve(reason: "Confirm Sends", walletManager: manager)
        XCTAssertTrue(approved)
        XCTAssertNil(gate.request)
    }

    func testCancelOnFaceIDSendsNothing() async throws {
        let manager = try managerWithWallet()
        let gate = PINApprovalGate()
        gate.biometricStep = { _, _ in .cancelled }
        let approved = await gate.approve(reason: "Confirm Sends", walletManager: manager)
        XCTAssertFalse(approved)
        XCTAssertNil(gate.request, "Cancel shows no PIN sheet")
    }

    func testFallbackAsksForTheAppPINAndTakesOnlyTheRightOne() async throws {
        let manager = try managerWithWallet()
        let gate = PINApprovalGate()
        var enrollmentSeen: Data?? = .none
        gate.biometricStep = { _, enrolled in
            enrollmentSeen = .some(enrolled)
            return .usePIN
        }
        let result = Task { await gate.approve(reason: "Confirm sending 1 XMR", walletManager: manager) }
        try await waitFor { gate.request != nil }
        XCTAssertEqual(gate.request?.reason, "Confirm sending 1 XMR")
        XCTAssertEqual(gate.request?.pinLength, 6)
        XCTAssertEqual(enrollmentSeen, .some(manager.biometryStateAtUnlock))

        gate.pin = "000000"
        gate.submit()
        XCTAssertNotNil(gate.request, "A wrong PIN keeps the sheet")
        XCTAssertEqual(gate.errorMessage, String(localized: "Invalid PIN"))
        XCTAssertEqual(gate.pin, "", "A wrong PIN is cleared")

        gate.pin = pin
        gate.submit()
        let approved = await result.value
        XCTAssertTrue(approved)
        XCTAssertNil(gate.request)
        XCTAssertEqual(gate.pin, "", "The PIN does not stay in the gate")
        XCTAssertFalse(keychain.isLockedOut)
    }

    func testPINSheetCancelSendsNothing() async throws {
        let manager = try managerWithWallet()
        let gate = PINApprovalGate()
        gate.biometricStep = { _, _ in .usePIN }
        let result = Task { await gate.approve(reason: "Auto-Lock", walletManager: manager) }
        try await waitFor { gate.request != nil }
        gate.cancel()
        let approved = await result.value
        XCTAssertFalse(approved)
        XCTAssertNil(gate.request)
    }

    func testWrongPINsAtTheGateCountTowardTheLockout() async throws {
        let manager = try managerWithWallet()
        let gate = PINApprovalGate()
        gate.biometricStep = { _, _ in .usePIN }
        let result = Task { await gate.approve(reason: "Auto-Lock", walletManager: manager) }
        try await waitFor { gate.request != nil }
        for _ in 0..<5 {
            gate.pin = "000000"
            gate.submit()
        }
        XCTAssertTrue(keychain.isLockedOut, "Five wrong PINs start the lockout, as on the unlock screen")
        gate.pin = pin
        gate.submit()
        XCTAssertNotNil(gate.request, "During the lockout even the right PIN does not pass")
        XCTAssertNotEqual(gate.errorMessage, String(localized: "Invalid PIN"), "The sheet shows the lockout")
        gate.cancel()
        let approved = await result.value
        XCTAssertFalse(approved)
    }

    func testOneApprovalAtATime() async throws {
        let manager = try managerWithWallet()
        let gate = PINApprovalGate()
        gate.biometricStep = { _, _ in .usePIN }
        let first = Task { await gate.approve(reason: "Auto-Lock", walletManager: manager) }
        try await waitFor { gate.request != nil }
        let second = await gate.approve(reason: "Confirm Sends", walletManager: manager)
        XCTAssertFalse(second)
        XCTAssertEqual(gate.request?.reason, "Auto-Lock")
        gate.cancel()
        _ = await first.value
    }

    func testLockClearsTheEnrollmentFromTheUnlock() throws {
        let manager = try managerWithWallet()
        manager.noteBiometryProven()
        manager.lock()
        XCTAssertNil(manager.biometryStateAtUnlock)
    }

    // MARK: - I3 Clock-proof lock

    func testLockClockRunsForwardAndNamesTheBoot() {
        let a = LockClock.now()
        let b = LockClock.now()
        XCTAssertGreaterThan(a, 0)
        XCTAssertGreaterThanOrEqual(b, a)
        XCTAssertFalse(LockClock.bootID().isEmpty)
        XCTAssertNotEqual(LockClock.bootID(), "unknown")
        XCTAssertEqual(LockClock.bootID(), LockClock.bootID(), "One boot, one name")
    }

    func testAutoLockDelays() {
        XCTAssertEqual(AutoLockPolicy.delay(autoLockMinutes: 0, addWalletOpen: false), 0)
        XCTAssertEqual(AutoLockPolicy.delay(autoLockMinutes: 5, addWalletOpen: false), 300)
        XCTAssertNil(AutoLockPolicy.delay(autoLockMinutes: AutoLockSetting.never, addWalletOpen: false))
        XCTAssertNil(AutoLockPolicy.delay(autoLockMinutes: AutoLockSetting.never, addWalletOpen: true))
        // Add Wallet open: the lock waits, for at most 15 minutes.
        XCTAssertEqual(AutoLockPolicy.addWalletLimit, 15 * 60)
        XCTAssertEqual(AutoLockPolicy.delay(autoLockMinutes: 0, addWalletOpen: true), 900)
        XCTAssertEqual(AutoLockPolicy.delay(autoLockMinutes: 5, addWalletOpen: true), 900)
        XCTAssertEqual(AutoLockPolicy.delay(autoLockMinutes: 15, addWalletOpen: true), 900)
    }

    func testAutoLockCountsOnTheLockClock() {
        let bg: TimeInterval = 10_000
        XCTAssertFalse(AutoLockPolicy.shouldLock(background: bg, now: bg + 299, autoLockMinutes: 5, addWalletOpen: false))
        XCTAssertTrue(AutoLockPolicy.shouldLock(background: bg, now: bg + 300, autoLockMinutes: 5, addWalletOpen: false))
        XCTAssertTrue(AutoLockPolicy.shouldLock(background: bg, now: bg + 1, autoLockMinutes: 0, addWalletOpen: false))
        // A gap below 0 (a clock that went back) locks.
        XCTAssertTrue(AutoLockPolicy.shouldLock(background: bg, now: bg - 3600, autoLockMinutes: 15, addWalletOpen: false))
        XCTAssertFalse(AutoLockPolicy.shouldLock(background: bg, now: bg + 86_400, autoLockMinutes: AutoLockSetting.never, addWalletOpen: false))
        // The Add Wallet sheet holds the lock for 15 minutes, then it locks.
        XCTAssertFalse(AutoLockPolicy.shouldLock(background: bg, now: bg + 899, autoLockMinutes: 0, addWalletOpen: true))
        XCTAssertTrue(AutoLockPolicy.shouldLock(background: bg, now: bg + 900, autoLockMinutes: 0, addWalletOpen: true))
        XCTAssertTrue(AutoLockPolicy.shouldLock(background: bg, now: bg + 86_400, autoLockMinutes: 1, addWalletOpen: true))
    }

    func testTheAppLockNoLongerReadsTheWallClock() throws {
        let app = try String(contentsOf: Self.appSource("MoneroOneApp.swift"), encoding: .utf8)
        XCTAssertFalse(app.contains("backgroundTime = Date()"))
        XCTAssertFalse(app.contains("Date().timeIntervalSince(bgTime)"))
        XCTAssertTrue(app.contains("backgroundTime = LockClock.now()"))
    }

    func testPINLockoutStoredForm() {
        let lockout = PINLockout(bootID: "A-B", start: 1234.5, duration: 120)
        XCTAssertEqual(PINLockout(stored: lockout.stored), lockout)
        XCTAssertNil(PINLockout(stored: "1793410426.3"), "The 1.1.0 wall-clock form is not this form")
        XCTAssertNil(PINLockout(stored: "v2;A;x;120"))
        XCTAssertNil(PINLockout(stored: "v2;A;1;-5"))
        XCTAssertNil(PINLockout(stored: ""))
    }

    func testPINLockoutRemaining() {
        let lockout = PINLockout(bootID: "boot1", start: 1000, duration: 120)
        XCTAssertEqual(lockout.remaining(now: 1000, bootID: "boot1"), 120)
        XCTAssertEqual(lockout.remaining(now: 1100, bootID: "boot1"), 20)
        XCTAssertEqual(lockout.remaining(now: 5000, bootID: "boot1"), 0)
        XCTAssertNil(lockout.remaining(now: 1100, bootID: "boot2"), "Another boot: start again")
        XCTAssertNil(lockout.remaining(now: 10, bootID: "boot1"), "A clock below the start: start again")
    }

    private func failFivePINs() throws {
        try keychain.saveSeed("test seed phrase", pin: pin)
        for _ in 0..<5 {
            _ = try? keychain.getSeed(pin: "000000")
        }
    }

    func testFiveWrongPINsStartALockoutOnTheLockClock() throws {
        try failFivePINs()
        XCTAssertTrue(keychain.isLockedOut)
        let stored = try XCTUnwrap(keychain.lockoutForTesting)
        XCTAssertEqual(stored.bootID, LockClock.bootID())
        XCTAssertEqual(stored.duration, 60)
        XCTAssertEqual(stored.start, LockClock.now(), accuracy: 30)
        XCTAssertThrowsError(try keychain.getSeed(pin: pin)) { error in
            guard case KeychainError.lockedOut = error else { return XCTFail("\(error)") }
        }
    }

    func testTheWaitEndsOnlyWhenTheLockClockSaysSo() throws {
        let now = LockClock.now()
        keychain.lockoutForTesting = PINLockout(bootID: LockClock.bootID(), start: now - 30, duration: 60)
        XCTAssertTrue(keychain.isLockedOut)
        XCTAssertEqual(Double(keychain.lockoutRemainingSeconds), 30, accuracy: 3)

        keychain.lockoutForTesting = PINLockout(bootID: LockClock.bootID(), start: now - 61, duration: 60)
        XCTAssertFalse(keychain.isLockedOut)
        XCTAssertNil(keychain.lockoutForTesting, "A wait that ended in this boot is gone: a reboot cannot start it again")
    }

    func testARebootStartsTheWaitAgainInFull() throws {
        keychain.lockoutForTesting = PINLockout(bootID: "an-earlier-boot", start: 5, duration: 480)
        XCTAssertTrue(keychain.isLockedOut)
        XCTAssertEqual(Double(keychain.lockoutRemainingSeconds), 480, accuracy: 3)
        let moved = try XCTUnwrap(keychain.lockoutForTesting)
        XCTAssertEqual(moved.bootID, LockClock.bootID(), "The wait now counts in this boot")
        XCTAssertEqual(moved.duration, 480)
    }

    func testA110LockoutKeepsWhatWasLeft() throws {
        keychain.setLegacyLockoutUntilForTesting(Date().timeIntervalSince1970 + 90)
        XCTAssertTrue(keychain.isLockedOut)
        XCTAssertEqual(Double(keychain.lockoutRemainingSeconds), 90, accuracy: 3)
        let moved = try XCTUnwrap(keychain.lockoutForTesting, "Moved to the lock clock")
        XCTAssertEqual(moved.bootID, LockClock.bootID())
        // Read again: from the lock clock now, not from the wall clock.
        XCTAssertEqual(Double(keychain.lockoutRemainingSeconds), 90, accuracy: 3)
    }

    func testA110LockoutIsCappedAtAnHour() throws {
        keychain.setLegacyLockoutUntilForTesting(Date().timeIntervalSince1970 + 30 * 86_400)
        XCTAssertLessThanOrEqual(keychain.lockoutRemainingSeconds, 3600)
        XCTAssertTrue(keychain.isLockedOut)
    }

    func testUpgradeWithNoLockoutIsNotLockedOut() throws {
        // A 1.1.0 user with no lockout (or one that ended) upgrades.
        keychain.setLegacyLockoutUntilForTesting(Date().timeIntervalSince1970 - 10)
        XCTAssertFalse(keychain.isLockedOut)
        XCTAssertNil(keychain.lockoutForTesting)
        keychain.resetFailedAttempts()
        XCTAssertFalse(keychain.isLockedOut)
        try keychain.saveSeed("test seed phrase", pin: pin)
        XCTAssertEqual(try keychain.getSeed(pin: pin), "test seed phrase")
    }

    func testTheRightPINAfterTheWaitClearsIt() throws {
        try failFivePINs()
        keychain.lockoutForTesting = PINLockout(bootID: LockClock.bootID(), start: LockClock.now() - 61, duration: 60)
        XCTAssertEqual(try keychain.getSeed(pin: pin), "test seed phrase")
        XCTAssertNil(keychain.lockoutForTesting)
        XCTAssertFalse(keychain.isLockedOut)
    }

    // MARK: - F4 Try Again keeps the saved wallet

    func testTryAgainAfterALaterStepKeepsTheSavedWalletAndWords() throws {
        let manager = WalletManager()
        let words = manager.generatePolyseed()
        let first = try manager.saveCreatedWallet(savedId: nil, name: "Wallet 1", emoji: "A", mnemonic: words, pin: pin, restoreHeight: nil, displayMnemonic: nil)
        XCTAssertEqual(manager.wallets.count, 1)

        // A later step (Face ID item, unlock) failed. Try Again, even with
        // other words in hand, keeps the saved wallet and its words.
        let again = try manager.saveCreatedWallet(savedId: first, name: "Wallet 1", emoji: "A", mnemonic: manager.generatePolyseed(), pin: pin, restoreHeight: nil, displayMnemonic: nil)
        XCTAssertEqual(again, first)
        XCTAssertEqual(manager.wallets.count, 1, "No second wallet")
        XCTAssertEqual(manager.activeWallet?.id, first)
        XCTAssertEqual(try keychain.getSeed(pin: pin, walletId: first), words.joined(separator: " "), "The words the user wrote down")
    }

    func testTryAgainMakesTheSavedWalletActiveAgain() throws {
        let manager = WalletManager()
        let first = try manager.saveCreatedWallet(savedId: nil, name: "Wallet 1", emoji: "A", mnemonic: manager.generatePolyseed(), pin: pin, restoreHeight: nil, displayMnemonic: nil)
        try manager.addWallet(name: "Other", mnemonic: manager.generatePolyseed(), pin: pin)
        XCTAssertNotEqual(manager.activeWallet?.id, first)
        let again = try manager.saveCreatedWallet(savedId: first, name: "Wallet 1", emoji: "A", mnemonic: [], pin: pin, restoreHeight: nil, displayMnemonic: nil)
        XCTAssertEqual(again, first)
        XCTAssertEqual(manager.activeWallet?.id, first)
        XCTAssertEqual(WalletStore().activeWalletId, first)
        XCTAssertEqual(manager.wallets.count, 2)
    }

    func testAFirstTryThatSavedNothingSavesOnce() throws {
        let manager = WalletManager()
        XCTAssertThrowsError(try manager.saveCreatedWallet(savedId: nil, name: "W", emoji: "A", mnemonic: [], pin: pin, restoreHeight: nil, displayMnemonic: nil))
        XCTAssertTrue(manager.wallets.isEmpty)
        let words = manager.generatePolyseed()
        let id = try manager.saveCreatedWallet(savedId: nil, name: "W", emoji: "A", mnemonic: words, pin: pin, restoreHeight: nil, displayMnemonic: nil)
        XCTAssertEqual(manager.wallets.map(\.id), [id])
    }

    // MARK: - Change PIN message

    func testChangePINReportsSuccessWhenOnlyTheFaceIDItemFails() throws {
        let manager = try managerWithWallet()
        let id = try XCTUnwrap(manager.activeWallet?.id)
        let words = try XCTUnwrap(try keychain.getSeed(pin: pin, walletId: id))
        // The sim may refuse the item (no passcode set); the rule holds either way.
        let hadFaceID = (try? keychain.savePinForBiometrics(pin)) != nil
        KeychainStorage.failWriteForTesting = { $0.hasSuffix(".biometricpin") }
        defer { KeychainStorage.failWriteForTesting = nil }

        XCTAssertNoThrow(try manager.changePIN(from: pin, to: "654321"), "The PIN changed: no \"Failed to change PIN\"")
        XCTAssertEqual(try keychain.getSeed(pin: "654321", walletId: id), words)
        XCTAssertFalse(keychain.hasBiometricPin(), "Face ID unlock is off, never left with the old PIN (had it: \(hadFaceID))")
        XCTAssertEqual(keychain.getPinLength(), 6)
        keychain.resetFailedAttempts()
    }

    func testChangePINWithTheWrongPINChangesNothing() throws {
        let manager = try managerWithWallet()
        let id = try XCTUnwrap(manager.activeWallet?.id)
        XCTAssertThrowsError(try manager.changePIN(from: "000000", to: "654321"))
        keychain.resetFailedAttempts()
        XCTAssertNotNil(try keychain.getSeed(pin: pin, walletId: id))
    }

    func testChangePINViewNoLongerSaysFailedAfterTheWalletsChanged() throws {
        let view = try String(contentsOf: Self.appSource("Features/Settings/SecurityView.swift"), encoding: .utf8)
        let body = try XCTUnwrap(view.range(of: "private func changePIN()").map { String(view[$0.lowerBound...].prefix(900)) })
        XCTAssertTrue(body.contains("walletManager.changePIN(from: currentPIN, to: newPIN)"))
        XCTAssertFalse(body.contains("enableBiometricUnlock"), "The Face ID item can no longer turn a done change into an error")
    }

    // MARK: - Send All amount while Sending

    func testSendingAfterSendAllShowsWhatTheSignedTransactionPays() {
        // The field holds the balance; the transaction pays it less the fee.
        let prepared = SendReviewFee.xmr(8_493_784_000_000)
        XCTAssertEqual(SentAmount.text(typed: "8.4963832", isSendingAll: true, sent: prepared), "8.493784")
        XCTAssertEqual(SentAmount.text(typed: "1.5", isSendingAll: false, sent: prepared), "1.5",
                       "A typed amount shows as typed")
    }

    func testTheSendingStepReadsTheSignedAmount() throws {
        let view = try String(contentsOf: Self.appSource("Features/Send/SendFlowView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("sent: sentAmount ?? signedAmount"))
        let body = try XCTUnwrap(view.range(of: "private var signedAmount: Decimal?").map { String(view[$0.lowerBound...].prefix(400)) })
        XCTAssertTrue(body.contains("walletManager.hardwareSentAmount"), "Trezor: what the device signed")
        XCTAssertTrue(body.contains("preparedSend.map { SendReviewFee.xmr($0.amount) }"), "Software: what the review built")
    }

    func testANewHardwareRunDropsTheLastSignedAmount() {
        let manager = WalletManager()
        manager.setHardwareSentAmountForTesting(Decimal(string: "2.5"))
        XCTAssertEqual(manager.hardwareSessionState, .idle)
        manager.clearTerminalSessionState()
        XCTAssertNil(manager.hardwareSentAmount, "Sending must not show the amount of an earlier run")
    }

    // MARK: - S1 Widget file with the widget off

    func testWidgetOffWritesNoBalanceAndNoTransactions() {
        let tx = WidgetTransaction(id: "t1", isIncoming: true, amount: 2, amountFormatted: "2.0000",
                                   timestamp: Date(), isConfirmed: true)
        var data = WidgetData(balance: 7, balanceFormatted: "7.0000", fiatBalance: "$1,400",
                              syncStatus: .synced, lastUpdated: .distantPast, recentTransactions: [tx],
                              isEnabled: true, currentPrice: 200, priceCurrency: "usd")

        WalletManager.setWidgetWallet(&data, enabled: false, balance: 7, balanceFormatted: "7.0000",
                                      syncStatus: .synced, transactions: [tx], isTestnet: false)
        XCTAssertFalse(data.isEnabled)
        XCTAssertEqual(data.balance, 0)
        XCTAssertEqual(data.balanceFormatted, "0.0000")
        XCTAssertNil(data.fiatBalance)
        XCTAssertTrue(data.recentTransactions.isEmpty)
        XCTAssertEqual(data.syncStatus, .offline)
        XCTAssertEqual(data.currentPrice, 200, "The Price widget keeps its price")

        WalletManager.setWidgetWallet(&data, enabled: true, balance: 7, balanceFormatted: "7.0000",
                                      syncStatus: .synced, transactions: [tx], isTestnet: false)
        XCTAssertTrue(data.isEnabled)
        XCTAssertEqual(data.balance, 7)
        XCTAssertEqual(data.recentTransactions.map(\.id), ["t1"])
    }

    // MARK: - S2 Hardware snapshots out of backups

    func testHardwareSnapshotFoldersAreExcludedFromBackup() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("S2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["HardwareTxSnapshots", "HardwareBalanceSnapshots"] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            WalletManager.prepareSnapshotFolder(folder)
            // A second save (the folder is there) keeps it excluded.
            WalletManager.prepareSnapshotFolder(folder)
            let values = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey, .isDirectoryKey])
            XCTAssertEqual(values.isDirectory, true, name)
            XCTAssertEqual(values.isExcludedFromBackup, true, name)
            // A file written into it the way the snapshots are.
            try Data("[]".utf8).write(to: folder.appendingPathComponent("w.json"), options: .atomic)
            XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, name)
        }
        let source = try String(contentsOf: Self.appSource("Core/Wallet/WalletManager.swift"), encoding: .utf8)
        XCTAssertEqual(source.components(separatedBy: "Self.prepareSnapshotFolder(url.deletingLastPathComponent())").count - 1, 2,
                       "Both snapshot saves use it")
    }

    // MARK: - I4a App switcher cover

    func testTheCoverShowsWheneverTheSceneIsNotActive() {
        XCTAssertTrue(AppSwitcherCover.covers(.inactive, biometricPromptUp: false))
        XCTAssertTrue(AppSwitcherCover.covers(.background, biometricPromptUp: false))
        XCTAssertTrue(AppSwitcherCover.covers(.background, biometricPromptUp: true), "The app switcher during Face ID")
        XCTAssertFalse(AppSwitcherCover.covers(.inactive, biometricPromptUp: true), "Face ID's own prompt")
        XCTAssertFalse(AppSwitcherCover.covers(.active, biometricPromptUp: false))
    }

    func testTheCoverIsAWindowAboveEverySheet() throws {
        defer { AppSwitcherCover.hide() }
        AppSwitcherCover.show(style: .dark)
        XCTAssertTrue(AppSwitcherCover.isShown)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let cover = try XCTUnwrap(scene.windows.first { $0.windowLevel > .alert && !$0.isHidden })
        XCTAssertNil(cover.rootViewController, "It must not set the orientation")
        XCTAssertEqual(cover.overrideUserInterfaceStyle, .dark)
        XCTAssertEqual(cover.backgroundColor, .systemBackground, "The launch screen's color")
        XCTAssertTrue(cover.subviews.isEmpty, "Nothing of the app shows on it")

        AppSwitcherCover.show(style: .light)
        XCTAssertEqual(scene.windows.filter { $0.windowLevel > .alert && !$0.isHidden }.count, 1, "One cover per scene")
        AppSwitcherCover.hide()
        XCTAssertFalse(AppSwitcherCover.isShown)
    }

    func testTheFaceIDFlagStaysUpUntilTheSceneIsActiveAgain() async {
        BiometricPrompt.sceneBecameActive()
        let during = BiometricPrompt.around { BiometricPrompt.isUp }
        XCTAssertTrue(during)
        XCTAssertTrue(BiometricPrompt.isUp, "The inactive phase comes after the prompt returns")
        BiometricPrompt.sceneBecameActive()
        XCTAssertFalse(BiometricPrompt.isUp)

        _ = await BiometricPrompt.around { () async -> Bool in true }
        XCTAssertTrue(BiometricPrompt.isUp)
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertFalse(BiometricPrompt.isUp, "At most 1 s when the scene never left active")
    }

    func testEveryFaceIDPromptRaisesTheFlag() throws {
        let files = ["Core/Services/BiometricAuthManager.swift", "Features/Onboarding/CreateWalletView.swift",
                     "Features/Onboarding/RestoreWalletView.swift"]
        for file in files {
            let source = try String(contentsOf: Self.appSource(file), encoding: .utf8)
            let prompts = source.components(separatedBy: "context.evaluatePolicy(").count - 1
            let wrapped = source.components(separatedBy: "BiometricPrompt.around {").count - 1
            XCTAssertGreaterThan(prompts, 0, file)
            XCTAssertEqual(prompts, wrapped, file)
        }
        let manager = try String(contentsOf: Self.appSource("Core/Wallet/WalletManager.swift"), encoding: .utf8)
        XCTAssertTrue(manager.contains("BiometricPrompt.around({ keychain.getPinWithBiometrics() })"))
    }

    // MARK: - I4b Seed cells take the system keyboard only

    func testOnlyASeedCellRefusesKeyboardsFromOtherApps() throws {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.windows.first)
        let seed1 = SeedWordTextField(), seed2 = SeedWordTextField(), other = UITextField()
        [seed1, seed2, other].forEach(window.addSubview)
        defer { [seed1, seed2, other].forEach { $0.resignFirstResponder(); $0.removeFromSuperview() } }

        XCTAssertTrue(SeedKeyboardGuard.allows(.keyboard))
        XCTAssertTrue(seed1.becomeFirstResponder())
        XCTAssertFalse(SeedKeyboardGuard.allows(.keyboard))
        // Focus moves to the next cell: the first one resigns inside.
        XCTAssertTrue(seed2.becomeFirstResponder())
        XCTAssertFalse(SeedKeyboardGuard.allows(.keyboard))
        XCTAssertTrue(other.becomeFirstResponder())
        XCTAssertTrue(SeedKeyboardGuard.allows(.keyboard), "Other fields keep the user's keyboards")
        XCTAssertTrue(seed1.becomeFirstResponder())
        XCTAssertTrue(seed1.resignFirstResponder())
        XCTAssertTrue(SeedKeyboardGuard.allows(.keyboard))
    }

    // MARK: - Helpers

    private func waitFor(_ condition: @escaping () -> Bool, timeout: TimeInterval = 5) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < end else {
                XCTFail("Timed out")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// A file of the app sources, found from this test file.
    static func appSource(_ path: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("MoneroOne")
            .appendingPathComponent(path)
    }
}
