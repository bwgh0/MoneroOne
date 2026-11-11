import LocalAuthentication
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
        WalletManager().deleteAllWallets()
        keychain.resetFailedAttempts()
    }

    override func tearDown() async throws {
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

    func testOnlyCancelStopsTheApprovalEveryOtherFaceIDErrorAsksForThePIN() {
        let pinCodes: [LAError.Code] = [.userFallback, .biometryLockout, .biometryNotEnrolled, .biometryNotAvailable, .authenticationFailed, .passcodeNotSet, .invalidContext, .notInteractive]
        for code in pinCodes {
            XCTAssertEqual(BiometricAuthManager.approval(after: LAError(code)), .usePIN, "\(code.rawValue)")
        }
        for code in [LAError.Code.userCancel, .systemCancel, .appCancel] {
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
