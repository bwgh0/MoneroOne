import SwiftUI

struct BackupView: View {
    @EnvironmentObject var walletManager: WalletManager
    @Environment(\.dismiss) private var dismiss
    @AppStorage("preferredPINLength") private var preferredPINLength = 6
    @State private var pin = ""
    @State private var isUnlocked = false
    @State private var seedPhrase: [String] = []
    @State private var errorMessage: String?
    @State private var showCopiedFeedback = false
    @State private var showCopiedAlert = false
    @State private var clipboardClearTask: DispatchWorkItem?
    @State private var legacySeed: [String]?
    @State private var polyseedWords: [String]?
    @State private var selectedFormat = 0  // 0 = original, 1 = alternate
    /// True when the seed shown is the one the user wrote down for a
    /// passphrase wallet. Those words open the wallet only with the
    /// passphrase, which the app never stores.
    @State private var needsPassphrase = false
    /// Wallet this screen was opened for. Captured at `.onAppear` so a
    /// mid-session wallet switch can't redirect the seed read to another
    /// wallet — if the active wallet ID diverges from this, dismiss.
    @State private var boundWalletId: UUID?

    /// Seed stays on the clipboard only long enough to paste into a password
    /// manager. Five minutes was ample time for any app with pasteboard access
    /// (or a keyboard extension with full access) to harvest it.
    private let clipboardClearDelay: TimeInterval = SecureClipboard.secretLifetime

    private var alternateFormats: [(label: String, words: [String])] {
        var formats: [(String, [String])] = []
        if let poly = polyseedWords, poly != seedPhrase {
            formats.append((String(localized: "Polyseed (\(poly.count) words)"), poly))
        }
        if let legacy = legacySeed, legacy != seedPhrase {
            formats.append((String(localized: "Legacy (\(legacy.count) words)"), legacy))
        }
        return formats
    }

    private var displayedSeed: [String] {
        if selectedFormat > 0, selectedFormat <= alternateFormats.count {
            return alternateFormats[selectedFormat - 1].words
        }
        return seedPhrase
    }

    var body: some View {
        VStack(spacing: 24) {
            if isUnlocked {
                unlockedView
            } else {
                lockedView
            }
        }
        .padding()
        .navigationTitle("Backup")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if boundWalletId == nil {
                boundWalletId = walletManager.activeWallet?.id
            }
            if UserDefaults.standard.object(forKey: "preferredPINLength") == nil {
                let length = await Task.detached { KeychainStorage().getPinLength() }.value
                if let length { preferredPINLength = length }
            }
        }
        .onChange(of: walletManager.activeWallet?.id) { _, newId in
            // Active wallet switched out from under us — any seed we might
            // still show belongs to a different wallet than the one the
            // user opened this screen for. Dismiss before leaking it.
            if let bound = boundWalletId, bound != newId {
                dismiss()
            }
        }
    }

    private var lockedView: some View {
        VStack(spacing: 24) {
            Image(systemName: "lock.fill")
                .font(.system(size: 60))
                .foregroundColor(.brand)

            Text("Enter PIN to view seed phrase")
                .font(.headline)

            PINEntryView(
                pin: $pin,
                length: preferredPINLength,
                label: "",
                autoFocus: true,
                onComplete: {
                    unlockSeed()
                }
            )

            if let error = errorMessage {
                Text(error)
                    .foregroundColor(.red)
                    .font(.caption)
            }

            Button {
                unlockSeed()
            } label: {
                Text("Unlock")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(pin.count >= preferredPINLength ? Color.brand : Color.gray)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            }
            .glassButtonStyle()
            .disabled(pin.count < preferredPINLength)
            .padding(.horizontal)

            Spacer()
        }
    }

    private var unlockedView: some View {
        VStack(spacing: 24) {
            Text("Your Seed Phrase")
                .font(.headline)

            Text("Write it down and never share it.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            if needsPassphrase {
                Text("This wallet also needs its passphrase.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if !alternateFormats.isEmpty {
                Picker("Format", selection: $selectedFormat) {
                    Text("Original (\(seedPhrase.count) words)").tag(0)
                    ForEach(Array(alternateFormats.enumerated()), id: \.offset) { index, format in
                        Text(format.label).tag(index + 1)
                    }
                }
                .pickerStyle(.segmented)
            }

            Text("\(displayedSeed.count) words")
                .font(.caption)
                .foregroundStyle(.secondary)

            SeedPhraseView(words: displayedSeed)
                .padding()
                .background(Color(.secondarySystemBackground))
                .cornerRadius(16)

            Button {
                copyToClipboard()
            } label: {
                HStack {
                    Image(systemName: showCopiedFeedback ? "checkmark" : "doc.on.doc")
                    Text(showCopiedFeedback ? "Copied!" : "Copy Seed Phrase")
                }
                .font(.callout.weight(.semibold))
                .foregroundStyle(.brand)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            }
            .glassButtonStyle()
            .padding(.horizontal)

            Spacer()

            Text("Anyone with these words can take your funds.")
                .font(.caption)
                .foregroundColor(.red)
                .multilineTextAlignment(.center)
        }
        .alert("Seed Copied", isPresented: $showCopiedAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The clipboard clears in \(Duration.seconds(clipboardClearDelay).formatted(.units(allowed: [.minutes, .seconds], width: .wide))).")
        }
        .onDisappear {
            clipboardClearTask?.cancel()
        }
    }

    private func copyToClipboard() {
        let fullPhrase = displayedSeed.joined(separator: " ")

        // Cancel any existing clear task
        clipboardClearTask?.cancel()

        // Copy to clipboard with an OS-enforced expiry (the in-app clear task
        // below dies if the process does) and no Universal Clipboard sync.
        SecureClipboard.copySecret(fullPhrase, lifetime: clipboardClearDelay)

        // Haptic feedback
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)

        // Show feedback
        showCopiedFeedback = true
        showCopiedAlert = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            showCopiedFeedback = false
        }

        // Schedule clipboard clear after delay
        let clearTask = DispatchWorkItem { [fullPhrase] in
            SecureClipboard.clearIfHolding(fullPhrase)
        }
        clipboardClearTask = clearTask
        DispatchQueue.main.asyncAfter(deadline: .now() + clipboardClearDelay, execute: clearTask)
    }

    private func unlockSeed() {
        guard let boundId = boundWalletId ?? walletManager.activeWallet?.id else {
            errorMessage = String(localized: "No wallet")
            return
        }
        do {
            if let seed = try walletManager.getSeedPhrase(pin: pin, expectedWalletId: boundId) {
                // A passphrase wallet stores the words the user wrote down
                // apart from the words that open it. Show the written-down
                // words, and no alternate formats: those come from the
                // effective key and would restore without the passphrase.
                let written = walletManager.activeWallet?.hasPassphrase == true
                    ? try walletManager.getDisplaySeedPhrase(pin: pin, expectedWalletId: boundId)
                    : nil
                // The stored words are not always the backup: see
                // `SeedPassphraseDerivation.backupWords`.
                guard let backup = SeedPassphraseDerivation.backupWords(stored: seed, written: written) else {
                    errorMessage = WalletError.invalidMnemonic.localizedDescription
                    return
                }
                seedPhrase = backup.words
                legacySeed = backup.offersOtherFormats ? walletManager.getLegacySeed() : nil
                polyseedWords = backup.offersOtherFormats ? walletManager.getPolyseed() : nil
                needsPassphrase = backup.needsPassphrase
                isUnlocked = true
                errorMessage = nil
            } else {
                errorMessage = String(localized: "Invalid PIN")
            }
        } catch WalletError.walletMismatch {
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

#Preview {
    NavigationStack {
        BackupView()
            .environmentObject(WalletManager())
    }
}
