import SwiftUI
import LocalAuthentication
import MoneroKit

struct CreateWalletView: View {
    @EnvironmentObject var walletManager: WalletManager
    @Environment(\.dismiss) var dismiss
    @AppStorage("preferredPINLength") private var preferredPINLength = 6

    // Multi-wallet parameters
    var isAddingWallet: Bool = false
    var existingPin: String? = nil

    @State private var walletName: String = ""
    @State private var walletEmoji: String = "\u{1F4B0}"

    /// The words the user writes down.
    @State private var mnemonic: [String] = []
    /// With a passphrase: the wallet's own seed (`SeedPassphraseDerivation`).
    @State private var walletMnemonic: [String]?
    @State private var usePassphrase = false
    @State private var passphrase = ""
    @State private var confirmPassphrase = ""
    @State private var showSeedPhrase = false
    @State private var confirmed = false
    @State private var pin = ""
    @State private var confirmPin = ""
    @State private var step: Step = .seedType
    @State private var errorMessage: String?
    @State private var showErrorAlert = false
    /// The wallet a try of the create steps saved. Try Again after a later
    /// step failed keeps it and its words: no second wallet, no new words.
    @State private var savedWalletId: UUID?
    @State private var selectedSeedType: WalletManager.SeedType = .polyseed
    /// New PINs are 6 digits. Existing 4-digit PINs still unlock: UnlockView
    /// reads the stored length.
    private let selectedPINLength = 6
    @State private var copiedSeed = false
    @FocusState private var focusedField: PINField?

    // Biometrics
    @State private var biometricsAvailable = false
    @State private var biometricType: LABiometryType = .none
    @State private var enableBiometrics = false

    enum PINField {
        case pin
        case confirmPin
    }

    enum Step {
        case seedType
        case setPIN
        case biometricSetup
        case showSeed
        case nameWallet
        case creating
    }

    private var biometricIcon: String {
        switch biometricType {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        @unknown default: return "lock.fill"
        }
    }

    private var biometricName: String {
        switch biometricType {
        case .faceID: return String(localized: "Face ID")
        case .touchID: return String(localized: "Touch ID")
        case .opticID: return String(localized: "Optic ID")
        @unknown default: return String(localized: "Biometrics")
        }
    }

    var body: some View {
        VStack(spacing: 24) {
            switch step {
            case .seedType:
                seedTypeView
            case .setPIN:
                setPINView
            case .biometricSetup:
                biometricSetupView
            case .showSeed:
                showSeedView
            case .nameWallet:
                nameWalletView
            case .creating:
                creatingView
            }
        }
        .padding()
        .phoneColumn()
        .navigationTitle("Create Wallet")
        .navigationBarTitleDisplayMode(.inline)
        // New words were never written down: "I have written down my seed
        // phrase" turns off for them (Try Again makes new words).
        .onChange(of: mnemonic) { _, _ in
            confirmed = false
        }
        .alert("Error Creating Wallet", isPresented: $showErrorAlert) {
            Button("Try Again") {
                if savedWalletId != nil {
                    // Saved, words shown and written down: try the steps
                    // that failed, with the same wallet.
                    createWallet()
                } else {
                    confirmed = false
                    step = .seedType
                }
            }
        } message: {
            Text(errorMessage ?? String(localized: "An unknown error occurred. Please try again."))
        }
    }

    private var seedTypeView: some View {
        ScrollView {
        VStack(spacing: 24) {
            Text("Choose Seed Format")
                .font(.headline)

            VStack(spacing: 12) {
                SelectableOptionCard(
                    id: WalletManager.SeedType.polyseed,
                    selection: $selectedSeedType,
                    title: "Polyseed",
                    badge: "Recommended",
                    subtitle: "16 words with embedded wallet birthday",
                    detail: "Faster restoration, same security."
                )
                SelectableOptionCard(
                    id: WalletManager.SeedType.bip39,
                    selection: $selectedSeedType,
                    title: "Standard",
                    subtitle: "24 words (BIP39 format)",
                    detail: "Compatible with more wallets."
                )
            }
            .padding(.horizontal, 4)

            PassphraseSection(
                isOn: $usePassphrase,
                passphrase: $passphrase,
                confirmation: $confirmPassphrase,
                idPrefix: "create"
            )
            .padding(.horizontal, 4)

            Button {
                guard makeSeed() else { return }
                if isAddingWallet, let existingPin = existingPin {
                    pin = existingPin
                    step = .showSeed
                } else {
                    step = .setPIN
                }
            } label: {
                HStack(spacing: 8) {
                    Text("Continue")
                        .font(.callout.weight(.semibold))
                    Image(systemName: "arrow.right")
                        .font(.callout.weight(.semibold))
                }
                .foregroundStyle(canContinueSeedType ? Color.brand : Color.gray)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            }
            .glassButtonStyle()
            .disabled(!canContinueSeedType)
            .accessibilityLabel("Continue")
            .accessibilityHint("Double tap to proceed with \(selectedSeedType == .polyseed ? "Polyseed" : String(localized: "Standard", comment: "Seed format: 24-word BIP39")) seed format")
            .accessibilityIdentifier("create.seedType.continueButton")
            .padding(.horizontal)
        }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
    }

    /// Without a passphrase, always. With one: typed twice the same, under
    /// the cap.
    private var canContinueSeedType: Bool {
        guard usePassphrase else { return true }
        return !passphrase.isEmpty && passphrase == confirmPassphrase
            && !SeedPassphraseDerivation.isTooLong(passphrase)
    }

    /// Makes the words. With a passphrase, the user writes down the words
    /// `SeedPassphraseDerivation.create` gives and the wallet is its seed.
    private func makeSeed() -> Bool {
        let words = walletManager.generateNewWallet(type: selectedSeedType)
        // A failed generation gives no words or bad ones: show the error,
        // never an empty grid or a wallet made from it.
        guard WalletManager.isUsableNewSeed(words, type: selectedSeedType) else {
            errorMessage = nil
            showErrorAlert = true
            return false
        }
        guard usePassphrase else {
            mnemonic = words
            walletMnemonic = nil
            return true
        }
        do {
            let created = try SeedPassphraseDerivation.create(words: words, passphrase: passphrase)
            mnemonic = created.displayWords
            walletMnemonic = created.walletWords
            // Never kept: the user holds it from here on.
            passphrase = ""
            confirmPassphrase = ""
            return true
        } catch {
            errorMessage = nil
            showErrorAlert = true
            return false
        }
    }

    private var setPINView: some View {
        VStack(spacing: 24) {
            Text("Set a PIN to secure your wallet")
                .font(.headline)
                .multilineTextAlignment(.center)
                // Longer languages need two lines; with the keyboard up the
                // column is short and the prompt was cut to one ("…schüt…").
                .fixedSize(horizontal: false, vertical: true)

            // PIN Entry
            PINEntryFieldView(
                pin: $pin,
                length: selectedPINLength,
                label: "Enter PIN",
                field: PINField.pin,
                focusedField: $focusedField,
                accessibilityID: "create.pinEntry",
                onComplete: {
                    focusedField = .confirmPin
                }
            )

            PINEntryFieldView(
                pin: $confirmPin,
                length: selectedPINLength,
                label: "Confirm PIN",
                field: PINField.confirmPin,
                focusedField: $focusedField,
                accessibilityID: "create.confirmPinEntry",
                onComplete: {
                    if canProceed {
                        // Save the selected PIN length preference
                        preferredPINLength = selectedPINLength
                        proceedAfterPIN()
                    }
                }
            )

            if pin.count == selectedPINLength && confirmPin.count == selectedPINLength && pin != confirmPin {
                Text("PINs don't match")
                    .foregroundColor(.red)
                    .font(.caption)
                    .accessibilityLabel("PINs don't match")
                    .accessibilityIdentifier("create.pinMismatchError")
            }

            Button {
                // Save the selected PIN length preference
                preferredPINLength = selectedPINLength
                proceedAfterPIN()
            } label: {
                HStack(spacing: 8) {
                    Text("Continue")
                        .font(.callout.weight(.semibold))
                    Image(systemName: "arrow.right")
                        .font(.callout.weight(.semibold))
                }
                .foregroundStyle(canProceed ? Color.brand : Color.gray)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            }
            .glassButtonStyle()
            .disabled(!canProceed)
            .accessibilityLabel("Continue")
            .accessibilityHint(canProceed ? "Double tap to proceed" : "Enter and confirm your PIN to continue")
            .accessibilityIdentifier("create.pin.continueButton")
            .padding(.horizontal)

            Spacer()
        }
        .onAppear {
            focusedField = .pin
        }
    }

    private var biometricSetupView: some View {
        VStack(spacing: 32) {
            Spacer()

            Image(systemName: biometricIcon)
                .font(.system(size: 80))
                .foregroundColor(.brand)
                .accessibilityHidden(true)

            Text("Enable \(biometricName)?")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            Text("Unlock your wallet quickly and securely with \(biometricName) instead of entering your PIN.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            VStack(spacing: 12) {
                Button {
                    authenticateBiometrics()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: biometricIcon)
                            .font(.callout.weight(.semibold))
                        Text("Enable \(biometricName)")
                            .font(.callout.weight(.semibold))
                    }
                    .foregroundStyle(Color.brand)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                }
                .glassButtonStyle()
                .accessibilityLabel("Enable \(biometricName)")
                .accessibilityHint("Double tap to enable \(biometricName) for quick unlock")

                Button {
                    enableBiometrics = false
                    step = .showSeed
                } label: {
                    Text("Skip for Now")
                        .font(.callout.weight(.medium))
                        .foregroundColor(.secondary)
                        .padding(.vertical, 12)
                }
                .accessibilityLabel("Skip for Now")
                .accessibilityHint("Double tap to skip biometric setup")
            }
            .padding(.horizontal)

            Spacer()
        }
    }

    private var showSeedView: some View {
        VStack(spacing: 24) {
            Text("Write down your seed phrase")
                .font(.headline)

            Text("This is the ONLY way to recover your wallet. Store it safely offline.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            SeedPhraseView(words: mnemonic)
                .padding()

            if walletMnemonic != nil {
                Text("This wallet also needs its passphrase.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            Button {
                // Expiring, device-local copy: this screen had no clear task
                // at all, so the seed used to sit on the clipboard until
                // something else overwrote it — and synced to every device on
                // the same Apple ID.
                SecureClipboard.copySecret(mnemonic.joined(separator: " "))
                HapticFeedback.shared.softTick()
                copiedSeed = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    copiedSeed = false
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: copiedSeed ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                    Text(copiedSeed ? "Copied" : "Copy to Clipboard")
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(.brand)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.brand.opacity(0.15))
                .clipShape(Capsule())
            }
            .accessibilityLabel(copiedSeed ? "Seed phrase copied" : "Copy seed phrase to clipboard")

            Toggle("I have written down my seed phrase", isOn: $confirmed)
                .accessibilityLabel("I have written down my seed phrase")
                .accessibilityHint("Toggle to confirm you have saved your seed phrase")
                .accessibilityIdentifier("create.confirmToggle")
                .padding(.horizontal)

            Button {
                step = .nameWallet
            } label: {
                HStack(spacing: 8) {
                    Text("Continue")
                        .font(.callout.weight(.semibold))
                    Image(systemName: "arrow.right")
                        .font(.callout.weight(.semibold))
                }
                .foregroundStyle(confirmed ? Color.brand : Color.gray)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            }
            .glassButtonStyle()
            .disabled(!confirmed)
            .accessibilityLabel("Continue")
            .accessibilityHint(confirmed ? "Double tap to create your wallet" : "Confirm you have written down your seed phrase to continue")
            .accessibilityIdentifier("create.seed.continueButton")
            .padding(.horizontal)
        }
    }

    private var nameWalletView: some View {
        VStack(spacing: 24) {
            Spacer()

            EmojiPickerCircle(emoji: $walletEmoji, size: 80, fontSize: 44)

            TextField("Wallet name", text: $walletName)
                .font(.title3.weight(.medium))
                .multilineTextAlignment(.center)
                .submitLabel(.done)
                .padding(12)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(12)
                .padding(.horizontal, 40)

            Text("You can change this later")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            Button {
                step = .creating
            } label: {
                HStack(spacing: 8) {
                    Text("Continue")
                        .font(.callout.weight(.semibold))
                    Image(systemName: "arrow.right")
                        .font(.callout.weight(.semibold))
                }
                .foregroundStyle(Color.brand)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            }
            .glassButtonStyle()
            .padding(.horizontal)
        }
        .onAppear {
            if walletName.isEmpty {
                walletName = WalletStore().nextWalletName(existing: walletManager.wallets)
            }
        }
    }

    private var creatingView: some View {
        VStack(spacing: 24) {
            Text("Creating your wallet...")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            ProgressView()
                .scaleEffect(1.5)
                .accessibilityLabel("Creating wallet in progress")

            Spacer()
        }
        .onAppear {
            createWallet()
        }
    }

    private var canProceed: Bool {
        pin.count == selectedPINLength && pin == confirmPin
    }

    private func checkBiometrics() {
        let context = LAContext()
        var error: NSError?

        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            biometricsAvailable = true
            biometricType = context.biometryType
        } else {
            biometricsAvailable = false
            biometricType = .none
        }
    }

    private func proceedAfterPIN() {
        if isAddingWallet {
            step = .showSeed
            return
        }
        checkBiometrics()
        if biometricsAvailable {
            step = .biometricSetup
        } else {
            step = .showSeed
        }
    }

    private func authenticateBiometrics() {
        let context = LAContext()
        context.localizedCancelTitle = String(localized: "Cancel")

        Task {
            do {
                let success = try await BiometricPrompt.around {
                    try await context.evaluatePolicy(
                        .deviceOwnerAuthenticationWithBiometrics,
                        localizedReason: String(localized: "Verify \(biometricName) to enable quick unlock", comment: "Face ID or Touch ID")
                    )
                }
                await MainActor.run {
                    if success {
                        enableBiometrics = true
                        step = .showSeed
                    }
                }
            } catch {
                // User cancelled or biometrics failed - stay on this screen
                // They can try again or skip
            }
        }
    }

    private func createWallet() {
        Task {
            do {
                // For new wallets, fetch current chain height so we skip scanning
                // (no transactions can exist before the wallet was created)
                let chainHeight = await fetchCurrentChainHeight()

                let name = walletName.trimmingCharacters(in: .whitespaces).isEmpty ? WalletStore().nextWalletName(existing: walletManager.wallets) : walletName.trimmingCharacters(in: .whitespaces)
                let emoji = walletEmoji
                let isNew = savedWalletId == nil
                let walletId = try walletManager.saveCreatedWallet(
                    savedId: savedWalletId,
                    name: name,
                    emoji: emoji,
                    mnemonic: walletMnemonic ?? mnemonic,
                    pin: pin,
                    restoreHeight: chainHeight,
                    displayMnemonic: walletMnemonic == nil ? nil : mnemonic
                )
                savedWalletId = walletId
                // A new wallet: its first payment gets the bigger Money arrives.
                if isNew {
                    MoneyArrivalStore().markFirstPaymentEligible(walletId: walletId)
                }

                if !isAddingWallet {
                    KeychainStorage().savePinLength(selectedPINLength)
                }

                // Enable biometrics if user opted in (only for first wallet)
                if enableBiometrics && !isAddingWallet {
                    try walletManager.enableBiometricUnlock(pin: pin)
                }

                try await walletManager.unlock(pin: pin)

                if isAddingWallet {
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showErrorAlert = true
                }
            }
        }
    }

    /// Fetch current chain height for instant sync of new wallets
    /// Uses date-based height estimation (works offline)
    private func fetchCurrentChainHeight() async -> UInt64? {
        // Use date-based height estimation
        // This gives us a block height close to "now" so new wallets don't scan history
        return UInt64(RestoreHeight.getHeight(date: Date()))
    }
}

#Preview {
    NavigationStack {
        CreateWalletView()
            .environmentObject(WalletManager())
    }
}
