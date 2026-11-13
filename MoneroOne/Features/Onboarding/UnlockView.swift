import SwiftUI

struct UnlockView: View {
    @EnvironmentObject var walletManager: WalletManager
    @StateObject private var biometricAuth = BiometricAuthManager()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("preferredPINLength") private var preferredPINLength = 6

    @State private var pin = ""
    @State private var errorMessage: String?
    @State private var isUnlocking = false
    @State private var attempts = 0
    @State private var lastBiometricAttempt: Date?
    @State private var showForgotPINConfirmation = false
    /// Second step of Forgot PIN: removing every wallet is permanent.
    @State private var showRemoveAllConfirmation = false
    @State private var lockoutTimer: Timer?
    /// The lockout wait on `LockClock`, as the Keychain check counts it.
    @State private var lockoutCountdown: LockoutCountdown?
    /// Short screens (iPhone Duo cover, SE, landscape): smaller logo, tighter stack.
    @State private var isSquat = false

    var body: some View {
        VStack(spacing: isSquat ? 20 : 32) {
            Spacer()

            // App Logo
            AnimatedMoneroLogo(size: isSquat ? 88 : 120)
                .accessibilityHidden(true)

            Text("Monero One")
                .font(.title)
                .fontWeight(.bold)
                .accessibilityLabel("Monero One")
                .accessibilityAddTraits(.isHeader)

            // PIN Entry with dots
            VStack(spacing: 20) {
                PINEntryView(
                    pin: $pin,
                    length: preferredPINLength,
                    label: "Enter your PIN to unlock",
                    autoFocus: true,
                    accessibilityID: "unlock.pinEntry",
                    onComplete: {
                        unlockWithPIN()
                    }
                )
                .disabled(isUnlocking)

                if let error = errorMessage {
                    Text(error)
                        .foregroundColor(.red)
                        .font(.caption)
                        .transition(.opacity)
                        .accessibilityLabel(error)
                        .accessibilityAddTraits(.isStaticText)
                        .accessibilityIdentifier("unlock.errorMessage")
                }

                Button {
                    unlockWithPIN()
                } label: {
                    HStack(spacing: 8) {
                        if isUnlocking {
                            ProgressView()
                                .tint(pin.count >= 4 ? Color.brand : Color.gray)
                        } else {
                            Image(systemName: "lock.open.fill")
                                .font(.callout.weight(.semibold))
                            Text("Unlock")
                                .font(.callout.weight(.semibold))
                        }
                    }
                    .foregroundStyle(pin.count >= 4 ? Color.brand : Color.gray)
                    .frame(width: 200)
                    .padding(.vertical, 12)
                }
                .glassButtonStyle()
                .accessibilityLabel(isUnlocking ? "Unlocking" : "Unlock")
                .accessibilityHint("Double tap to unlock with your PIN")
                .accessibilityIdentifier("unlock.unlockButton")
                .disabled(pin.count < 4 || isUnlocking)
            }

            // Biometric Button
            if biometricAuth.canUseBiometrics && walletManager.hasBiometricPinStored {
                Button {
                    unlockWithBiometrics()
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: biometricAuth.biometricType.iconName)
                            .font(.system(size: 32))
                        Text("Use \(biometricAuth.biometricType.displayName)")
                            .font(.callout.weight(.semibold))
                    }
                    .foregroundStyle(Color.brand)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                }
                .glassButtonStyle()
                .accessibilityLabel("Unlock with \(biometricAuth.biometricType.displayName)")
                .accessibilityHint("Double tap to authenticate with \(biometricAuth.biometricType.displayName)")
                .disabled(isUnlocking)
            }

            // Forgot PIN option
            Button {
                showForgotPINConfirmation = true
            } label: {
                Text("Forgot PIN?")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel("Forgot PIN")
            .accessibilityHint("Double tap to reset your wallet and start over")
            .padding(.top, 16)
            // On the button, not the stack: SwiftUI shows one alert per view.
            .alert(
                Text(String(localized: "Remove \(walletManager.wallets.count) wallets? This is permanent.", comment: "Confirm: remove every wallet from this iPhone")),
                isPresented: $showRemoveAllConfirmation
            ) {
                Button("Cancel", role: .cancel) { }
                Button("Remove All", role: .destructive) {
                    walletManager.deleteAllWallets()
                }
            }

            Spacer()
        }
        .padding()
        .readableColumn()
        .detectSquatScreen($isSquat)
        .alert("Forgot Your PIN?", isPresented: $showForgotPINConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Remove All", role: .destructive) {
                showRemoveAllConfirmation = true
            }
        } message: {
            Text(verbatim: forgotPINMessage)
        }
        .onAppear {
            // Keys can go missing while the app is closed (device backup,
            // Quick Start). ContentView shows the restore screen when none
            // are left.
            walletManager.refreshWalletsNeedingRestore()
            triggerBiometricsIfAvailable()
        }
        .task {
            // Recover PIN length from keychain off main thread if UserDefaults was reset
            if UserDefaults.standard.object(forKey: "preferredPINLength") == nil {
                let length = await Task.detached { KeychainStorage().getPinLength() }.value
                if let length { preferredPINLength = length }
            }
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                walletManager.refreshWalletsNeedingRestore()
                triggerBiometricsIfAvailable()
            }
        }
    }

    /// The PIN cannot be reset: every wallet goes, and each comes back with
    /// its recovery phrase. Lists the wallets so the user knows which
    /// phrases they need.
    private var forgotPINMessage: String {
        let wallets = walletManager.wallets
        let body = String(localized: "Monero One cannot reset your PIN. To use the app again, remove all \(wallets.count) wallets from this iPhone. Then restore them with their recovery phrases.", comment: "Forgot PIN alert; followed by the list of wallets")
        let list = wallets.map { "\($0.emoji) \($0.name)" }.joined(separator: "\n")
        return body + "\n\n" + list
    }

    private func triggerBiometricsIfAvailable() {
        // Debounce: don't retry within 2 seconds
        if let last = lastBiometricAttempt, Date().timeIntervalSince(last) < 2 {
            return
        }
        guard !isUnlocking else { return }

        if biometricAuth.canUseBiometrics && walletManager.hasBiometricPinStored {
            lastBiometricAttempt = Date()
            // Small delay to let the UI settle
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                unlockWithBiometrics()
            }
        }
        // autoFocus on PINEntryView handles keyboard focus
    }

    private func unlockWithPIN() {
        isUnlocking = true
        errorMessage = nil

        Task {
            do {
                try await walletManager.unlock(pin: pin)
                // Success - ContentView will show MainTabView
            } catch KeychainError.lockedOut(let remainingSeconds) {
                lockoutCountdown = LockoutCountdown(remainingSeconds: remainingSeconds)
                updateLockoutMessage()
                startLockoutTimer()
                pin = ""
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            } catch WalletError.keysMissing {
                // Not a wrong PIN: the keys are not on this iPhone. With no
                // wallet left to unlock, ContentView shows the restore screen.
                errorMessage = WalletError.keysMissing.localizedDescription
                pin = ""
            } catch {
                attempts += 1
                errorMessage = Self.unlockFailureMessage(error)
                pin = ""
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
            isUnlocking = false
        }
    }

    /// The text under the PIN field after a failed unlock. Only a wrong PIN
    /// reads "Invalid PIN" (the Keychain layer gives no seed and no view
    /// key for it, which `unlock` reports as `invalidPin`). An unlock that
    /// failed after the PIN passed its check, for example a wallet file
    /// that did not open, gets the general text.
    nonisolated static func unlockFailureMessage(_ error: Error) -> String {
        if let walletError = error as? WalletError, walletError == .invalidPin {
            return String(localized: "Invalid PIN")
        }
        return String(localized: "An unknown error occurred. Please try again.")
    }

    private func updateLockoutMessage() {
        guard let countdown = lockoutCountdown else { return }
        let remaining = countdown.secondsLeft()
        if remaining <= 0 {
            errorMessage = nil
            lockoutCountdown = nil
            lockoutTimer?.invalidate()
            lockoutTimer = nil
        } else {
            let minutes = remaining / 60
            let seconds = remaining % 60
            if minutes > 0 {
                errorMessage = String(localized: "Too many attempts. Try again in \(minutes)m \(seconds)s", comment: "Lockout: minutes and seconds left, e.g. 4m 30s")
            } else {
                errorMessage = String(localized: "Too many attempts. Try again in \(seconds)s", comment: "Lockout: seconds left, e.g. 30s")
            }
        }
    }

    private func startLockoutTimer() {
        lockoutTimer?.invalidate()
        lockoutTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            DispatchQueue.main.async {
                updateLockoutMessage()
            }
        }
    }

    private func unlockWithBiometrics() {
        isUnlocking = true
        errorMessage = nil

        Task {
            do {
                try await walletManager.unlockWithBiometrics()
                // Success
            } catch {
                // Biometric failed or was cancelled - user can try PIN
                errorMessage = nil
            }
            isUnlocking = false
        }
    }
}

#Preview {
    UnlockView()
        .environmentObject(WalletManager())
}
