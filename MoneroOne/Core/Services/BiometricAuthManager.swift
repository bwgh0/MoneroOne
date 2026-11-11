import Foundation
import LocalAuthentication

/// Face ID's own prompt makes the scene inactive. While it is up, the app
/// switcher cover stays off, so the screen behind the prompt shows as it
/// is. The scene goes active again after the prompt closes: the flag stays
/// until then, for at most 1 s.
@MainActor
enum BiometricPrompt {
    private(set) static var isUp = false
    private static var endTask: Task<Void, Never>?

    /// Runs `body`, which shows a Face ID prompt.
    static func around<T>(_ body: () async throws -> T) async rethrows -> T {
        begin()
        defer { end() }
        return try await body()
    }

    /// For a Keychain read that shows the prompt (it blocks until done).
    static func around<T>(_ body: () throws -> T) rethrows -> T {
        begin()
        defer { end() }
        return try body()
    }

    /// The scene is active again: the prompt is closed.
    static func sceneBecameActive() {
        guard let endTask else { return }
        endTask.cancel()
        self.endTask = nil
        isUp = false
    }

    private static func begin() {
        endTask?.cancel()
        endTask = nil
        isUp = true
    }

    private static func end() {
        endTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            isUp = false
            endTask = nil
        }
    }
}

@MainActor
class BiometricAuthManager: ObservableObject {
    @Published var biometricType: BiometricType = .none
    @Published var isBiometricEnabled: Bool = false

    enum BiometricType {
        case none
        case touchID
        case faceID

        var displayName: String {
            switch self {
            case .none: return String(localized: "None", comment: "No biometric sensor")
            case .touchID: return String(localized: "Touch ID")
            case .faceID: return String(localized: "Face ID")
            }
        }

        var iconName: String {
            switch self {
            case .none: return "lock"
            case .touchID: return "touchid"
            case .faceID: return "faceid"
            }
        }
    }

    private let biometricEnabledKey = "biometricEnabled"

    init() {
        checkBiometricType()
        loadBiometricSetting()
    }

    private func checkBiometricType() {
        let context = LAContext()
        var error: NSError?

        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            biometricType = .none
            return
        }

        switch context.biometryType {
        case .faceID:
            biometricType = .faceID
        case .touchID:
            biometricType = .touchID
        case .opticID:
            biometricType = .faceID // Treat as Face ID for UI purposes
        default:
            biometricType = .none
        }
    }

    private func loadBiometricSetting() {
        isBiometricEnabled = UserDefaults.standard.bool(forKey: biometricEnabledKey)
    }

    func setBiometricEnabled(_ enabled: Bool) {
        isBiometricEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: biometricEnabledKey)
    }

    // MARK: - Approval: Face ID, else the app PIN

    /// What the Face ID step of an approval gave.
    enum BiometricApproval: Equatable {
        case approved
        case cancelled
        /// Ask for the app PIN: Face ID is not set up, locked out or failed,
        /// a face or finger was added since the unlock, or the user tapped
        /// Use PIN.
        case usePIN
    }

    /// The biometric enrollment of this device, as an opaque value that
    /// changes when a face or finger is added or removed. Nil when Face ID
    /// and Touch ID are not set up.
    nonisolated static func currentBiometryState() -> Data? {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else { return nil }
        return biometryState(of: context)
    }

    nonisolated private static func biometryState(of context: LAContext) -> Data? {
        if #available(iOS 18.0, *) {
            return context.domainState.biometry.stateHash
        }
        return context.evaluatedPolicyDomainState
    }

    /// Face ID (or Touch ID) before a send or a change that weakens the
    /// lock. Never the device passcode: whoever saw it must not get past
    /// this gate (anyone holding an unlocked phone could otherwise empty
    /// the wallet in the auto-lock window). The fallback is the app PIN,
    /// which the caller asks for on `.usePIN`.
    ///
    /// `enrolledAtUnlock` is the enrollment from when the user last
    /// unlocked the app with the PIN or with Face ID unlock. A face added
    /// since then (anyone with the device passcode can add one) gets the
    /// PIN, not Face ID.
    static func approveWithBiometrics(reason: String, enrolledAtUnlock: Data?) async -> BiometricApproval {
        let context = LAContext()
        // The Face ID alert after a failed scan shows "Try Face ID Again"
        // and its cancel button, but on iOS 27 no fallback button. So the
        // cancel button is "Use PIN" (as on Unlock), and the fallback
        // button stays hidden. Cancel on the PIN sheet stops the approval.
        context.localizedCancelTitle = String(localized: "Use PIN")
        context.localizedFallbackTitle = ""
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            return .usePIN
        }
        guard let enrolledAtUnlock, biometryState(of: context) == enrolledAtUnlock else {
            return .usePIN
        }
        do {
            let ok = try await BiometricPrompt.around {
                try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
            }
            return ok ? .approved : .usePIN
        } catch {
            return approval(after: error)
        }
    }

    /// The app or the system closing the prompt stops the approval. Every
    /// other Face ID error (the "Use PIN" button, no match, locked out, not
    /// set up) asks for the app PIN.
    nonisolated static func approval(after error: Error) -> BiometricApproval {
        switch (error as? LAError)?.code {
        case .systemCancel, .appCancel:
            return .cancelled
        default:
            return .usePIN
        }
    }

    func authenticate(reason: String = String(localized: "Unlock your wallet")) async -> Bool {
        guard biometricType != .none else { return false }

        let context = LAContext()
        context.localizedCancelTitle = String(localized: "Use PIN")

        do {
            let success = try await BiometricPrompt.around {
                try await context.evaluatePolicy(
                    .deviceOwnerAuthenticationWithBiometrics,
                    localizedReason: reason
                )
            }
            return success
        } catch {
            return false
        }
    }

    var canUseBiometrics: Bool {
        biometricType != .none
    }
}

/// Approval before a send, and before Confirm Sends turns off or Auto-Lock
/// gets longer: Face ID, else the app PIN in `PINApprovalSheet`. Never the
/// device passcode.
@MainActor
final class PINApprovalGate: ObservableObject {
    /// The PIN sheet on screen: the line it shows and the PIN length.
    struct Request: Identifiable, Equatable {
        let id = UUID()
        let reason: String
        let pinLength: Int
    }

    @Published private(set) var request: Request?
    @Published var pin = ""
    @Published private(set) var errorMessage: String?

    /// Tests replace the Face ID step.
    var biometricStep: (String, Data?) async -> BiometricAuthManager.BiometricApproval = { reason, enrolled in
        await BiometricAuthManager.approveWithBiometrics(reason: reason, enrolledAtUnlock: enrolled)
    }

    private var inFlight = false
    private var continuation: CheckedContinuation<Bool, Never>?
    private weak var walletManager: WalletManager?

    /// True when the user approved with Face ID or the app PIN. False on
    /// Cancel, and while another approval runs.
    func approve(reason: String, walletManager: WalletManager) async -> Bool {
        guard !inFlight else { return false }
        inFlight = true
        defer { inFlight = false }

        switch await biometricStep(reason, walletManager.biometryStateAtUnlock) {
        case .approved: return true
        case .cancelled: return false
        case .usePIN: break
        }

        self.walletManager = walletManager
        let length = Self.pinLength()
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            pin = ""
            errorMessage = nil
            request = Request(reason: reason, pinLength: length)
        }
    }

    /// Checks the PIN typed in the sheet. A wrong PIN counts toward the
    /// lockout, as on the unlock screen.
    func submit() {
        guard request != nil, let walletManager else { return }
        do {
            if try walletManager.verifyPin(pin) {
                walletManager.noteBiometryProven()
                finish(true)
            } else {
                pin = ""
                errorMessage = String(localized: "Invalid PIN")
            }
        } catch {
            pin = ""
            errorMessage = error.localizedDescription
        }
    }

    func cancel() {
        finish(false)
    }

    private func finish(_ approved: Bool) {
        pin = ""
        errorMessage = nil
        request = nil
        walletManager = nil
        continuation?.resume(returning: approved)
        continuation = nil
    }

    /// The stored PIN length, as the unlock screen reads it.
    private static func pinLength() -> Int {
        if UserDefaults.standard.object(forKey: "preferredPINLength") != nil {
            return UserDefaults.standard.integer(forKey: "preferredPINLength")
        }
        return KeychainStorage().getPinLength() ?? 6
    }
}
