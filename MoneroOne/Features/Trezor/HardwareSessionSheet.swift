import SwiftUI
import MoneroKit

/// Sheet that drives a hardware session and renders progress.
///
/// Lifecycle:
/// 1. User taps Sync banner / pill / Send-Confirm → sheet presents.
/// 2. Sheet observes `walletManager.trezorManager` for BLE state. When
///    state hits `.bridgeRunning` (after pair / handshake / pairing-code),
///    sheet kicks off `walletManager.runHardware{Sync,Send}Session`.
/// 3. Sheet observes `walletManager.hardwareSessionState` for the
///    open-FULL → refresh → coldKeyImageSync → (send) → snapshot →
///    teardown lifecycle. Renders the right copy/spinner per phase.
/// 4. On `.complete`/`.failed`, sheet shows result + Done button.
///    Dismiss calls `walletManager.resetHardwareSessionState()`.
struct HardwareSessionSheet: View {
    enum Intent: Identifiable, Equatable {
        case syncSentTransactions
        case send(to: String, amount: Decimal, memo: String?)
        case sendAll(to: String, memo: String?)

        var id: String {
            switch self {
            case .syncSentTransactions: return "sync"
            case .send(let to, let amount, _): return "send-\(to)-\(amount)"
            case .sendAll(let to, _): return "sendAll-\(to)"
            }
        }
    }

    @EnvironmentObject var walletManager: WalletManager
    @Environment(\.dismiss) var dismiss

    let intent: Intent

    /// Direct subscription to the long-lived `WalletManager.trezorManager`.
    /// Same observation gotcha that bit PairTrezorView — a computed
    /// property off the env object would silently miss every state
    /// change. Inject + observe explicitly.
    @ObservedObject var trezorManager: TrezorManager

    @State private var pairingCodeInput: String = ""
    @State private var pairingCodeSubmitted: Bool = false
    @FocusState private var pairingCodeFocused: Bool

    /// Set once we transition the WalletManager session driver from
    /// `.idle` to a real run, so a SwiftUI rebuild doesn't fire it twice.
    @State private var sessionStarted: Bool = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer().frame(height: 8)
                content
                Spacer()
                bottomActions
            }
            .padding()
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .horizontalBarsOnDuo()
            // Keep dismiss disabled across the whole lifecycle. When
            // we toggled this on `.complete`, SwiftUI tore down the
            // hosting view + represented a fresh sheet instance,
            // which fired `onAppear` → `evaluateBleState` → spawned
            // a duplicate session Task that ran the moment the
            // first one set state back to `.idle`. Locking it true
            // pins the sheet through the entire session including
            // the success view; the user dismisses via Done/Cancel.
            .interactiveDismissDisabled(true)
            .onAppear { startBleIfNeeded() }
            .onChange(of: trezorManager.state) { _, _ in
                evaluateBleState()
            }
            .onChange(of: walletManager.hardwareSessionState) { _, newState in
                handleSessionStateChange(newState)
            }
            .onDisappear {
                // If the user ditched mid-session, drop BLE so the
                // session cleans up. After a successful session we
                // keep the connection alive for the warm window so a
                // follow-up Sync/Send can fast-path through BLE
                // bringup — WalletManager's `scheduleWarmConnectionDisconnect`
                // takes care of eventual teardown.
                if isInProgress {
                    walletManager.disconnectHardwareDevice()
                }
                // Don't `resetHardwareSessionState()` here. SwiftUI
                // fires `.onDisappear` not just on real user dismiss
                // but during view-graph teardown that races with the
                // `.complete` transition (the modal sheet auto-tears
                // when `interactiveDismissDisabled` flips false on
                // `.complete`). Resetting state to `.idle` from here
                // let the duplicate `runHardwareSession` Task — the
                // one queued behind T1 on @MainActor — pass the
                // idle-only guard and tear down the warm window.
                // Terminal states get cleared at the start of the
                // next sync/send instead (see WalletManager
                // `clearTerminalSessionState`).
            }
        }
    }

    // MARK: - Content router

    private var navTitle: String {
        switch intent {
        case .syncSentTransactions: return String(localized: "Sync Sent Transactions")
        case .send, .sendAll: return String(localized: "Sign with Trezor")
        }
    }

    private var isInProgress: Bool {
        switch walletManager.hardwareSessionState {
        case .complete, .failed, .idle: return false
        default: return true
        }
    }

    @ViewBuilder
    private var content: some View {
        switch walletManager.hardwareSessionState {
        case .idle:
            // Pre-session: drive BLE bringup ourselves.
            bleBringupContent
        case .connecting:
            simpleProgress(title: "Preparing session…", subtitle: nil)
        case .openingFull:
            simpleProgress(
                title: "Opening device wallet…",
                subtitle: "Confirm prompts on your Trezor as they appear."
            )
        case .syncingFull(let progress, let blocksRemaining):
            syncingProgress(progress: progress, blocksRemaining: blocksRemaining)
        case .syncingKeyImages:
            simpleProgress(
                title: "Reading transactions from Trezor…",
                subtitle: "Confirm the key-image sync prompt on your device."
            )
        case .signing:
            simpleProgress(
                title: "Confirm on your Trezor",
                subtitle: "Review the transaction details on the device screen."
            )
        case .broadcasting:
            simpleProgress(title: "Broadcasting…", subtitle: nil)
        case .tearingDown:
            simpleProgress(title: "Restoring wallet…", subtitle: nil)
        case .complete(let message):
            successContent(message: message)
        case .failed(let message):
            failureContent(message: message)
        }
    }

    @ViewBuilder
    private var bleBringupContent: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 48))
                .foregroundStyle(.brand)

            switch trezorManager.state {
            case .idle, .scanning:
                Text("Searching for your Trezor…")
                    .font(.headline)
                Text("Make sure the device is unlocked and Bluetooth is on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if !trezorManager.discoveredDevices.isEmpty {
                    deviceList
                } else {
                    ProgressView().padding(.top, 4)
                }
            case .connecting:
                progressLabel("Connecting…")
            case .connected, .allocatingTHP, .handshaking:
                progressLabel("Setting up encrypted channel…")
            case .pairing:
                if trezorManager.pairingCodeRequired {
                    pairingCodeEntry
                } else {
                    progressLabel("Verifying pairing code…")
                }
            case .bridgeRunning:
                progressLabel("Ready, starting session…")
            case .error(let msg):
                inlineError(msg)
            }
        }
    }

    private var deviceList: some View {
        VStack(spacing: 8) {
            ForEach(trezorManager.discoveredDevices) { device in
                Button {
                    trezorManager.connect(to: device)
                } label: {
                    HStack {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .foregroundStyle(.brand)
                        Text(device.name)
                            .font(.body.weight(.medium))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var pairingCodeEntry: some View {
        VStack(spacing: 16) {
            Text("Enter the 6-digit code shown on your Trezor.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            TextField("000000", text: $pairingCodeInput)
                .keyboardType(.numberPad)
                .font(.system(size: 32, weight: .bold, design: .monospaced))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 200)
                .padding()
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                .focused($pairingCodeFocused)
                .onChange(of: pairingCodeInput) { _, newValue in
                    let trimmed = String(newValue.prefix(6))
                    if trimmed != newValue {
                        pairingCodeInput = trimmed
                    }
                    if trimmed.count == 6, !pairingCodeSubmitted {
                        pairingCodeSubmitted = true
                        trezorManager.submitPairingCode(trimmed)
                    }
                }
            if pairingCodeSubmitted {
                Text("Verifying…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                pairingCodeFocused = true
            }
        }
    }

    private func progressLabel(_ text: LocalizedStringResource) -> some View {
        VStack(spacing: 12) {
            ProgressView().scaleEffect(1.2)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private func simpleProgress(title: LocalizedStringResource, subtitle: LocalizedStringResource?) -> some View {
        VStack(spacing: 16) {
            ProgressView().scaleEffect(1.4).padding(.bottom, 4)
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
            if let subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
        }
    }

    private func syncingProgress(progress: Double, blocksRemaining: Int?) -> some View {
        VStack(spacing: 16) {
            ProgressView(value: progress / 100)
                .progressViewStyle(.linear)
                .tint(.brand)
                .padding(.horizontal, 24)
            Text("Syncing device wallet")
                .font(.headline)
            if let blocksRemaining, blocksRemaining > 0 {
                Text("\(Int(progress))% — \(blocksRemaining) blocks remaining")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("\(Int(progress))% synced")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("First-time sync can take a few minutes.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
    }

    private func successContent(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 56))
                .foregroundStyle(.green)
            Text("Done")
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
        }
    }

    private func failureContent(message: String) -> some View {
        VStack(spacing: 16) {
            // A send that may have gone out: its outcome is unknown, so a
            // yellow caution triangle in place of the red error circle.
            Image(systemName: failureMayHaveSent ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 48))
                .foregroundStyle(failureMayHaveSent ? Color.yellow : Color.red)
            Text(failureMayHaveSent ? WalletManager.sendStatusUnknownTitle : String(localized: "Couldn't complete"))
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
        }
    }

    private func inlineError(_ message: String) -> some View {
        VStack(spacing: 12) {
            Text("Couldn't connect")
                .font(.headline)
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
        }
    }

    @ViewBuilder
    private var bottomActions: some View {
        switch walletManager.hardwareSessionState {
        case .complete:
            Button {
                walletManager.resetHardwareSessionState()
                dismiss()
            } label: {
                Text("Done")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.brand)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            }
            .glassButtonStyle()
        case .failed where !failureOffersTryAgain:
            // A payment link's funding has one attempt, and a send that
            // reached the network, or may have, could pay twice: no Try Again.
            Button {
                walletManager.resetHardwareSessionState()
                dismiss()
            } label: {
                Text(failureMayHaveSent || failureCameAfterSend ? String(localized: "Close") : String(localized: "Cancel"))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            }
            .glassButtonStyle()
        case .failed:
            HStack(spacing: 12) {
                // Pairs are equal: Cancel takes the same glass capsule as
                // Try Again, in the label color because it dismisses.
                Button {
                    walletManager.resetHardwareSessionState()
                    dismiss()
                } label: {
                    Text("Cancel")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                .glassButtonStyle()
                Button {
                    walletManager.resetHardwareSessionState()
                    sessionStarted = false
                    pairingCodeSubmitted = false
                    startBleIfNeeded()
                } label: {
                    Text("Try Again")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.brand)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                .glassButtonStyle()
            }
        default:
            // Once the Trezor signed, the send goes out whatever the sheet
            // does: no Cancel then, as on the software Sending step. The
            // button keeps its place so the sheet does not jump.
            let offersCancel = Self.offersCancel(state: walletManager.hardwareSessionState)
            Button(role: .cancel) {
                cancelAndDismiss()
            } label: {
                Text("Cancel")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .opacity(offersCancel ? 1 : 0)
            .disabled(!offersCancel)
            .accessibilityHidden(!offersCancel)
        }
    }

    /// Cancel can still stop the session: every running state before the
    /// broadcast. In `.broadcasting` the node gets the transaction, and in
    /// `.tearingDown` the session already ends.
    nonisolated static func offersCancel(state: WalletManager.HardwareSessionState) -> Bool {
        switch state {
        case .idle, .connecting, .openingFull, .syncingFull, .syncingKeyImages, .signing:
            return true
        case .broadcasting, .tearingDown, .complete, .failed:
            return false
        }
    }

    /// The failed send may have reached the network.
    private var failureMayHaveSent: Bool {
        Self.failureMayHaveSent(walletManager.lastHardwareSessionOutcome)
    }

    nonisolated static func failureMayHaveSent(_ outcome: WalletManager.HardwareSessionOutcome?) -> Bool {
        if case .failed(_, true) = outcome { return true }
        return false
    }

    /// The run failed after its send went out (the view wallet did not
    /// start again).
    private var failureCameAfterSend: Bool {
        Self.failureCameAfterSend(walletManager.lastHardwareSessionOutcome)
    }

    nonisolated static func failureCameAfterSend(_ outcome: WalletManager.HardwareSessionOutcome?) -> Bool {
        if case .sentTransaction = outcome { return true }
        return false
    }

    private var failureOffersTryAgain: Bool {
        Self.failureOffersTryAgain(outcome: walletManager.lastHardwareSessionOutcome, intent: intent,
                                   linkFundingAddress: walletManager.pendingBroadcastStep?.address)
    }

    /// A failed run offers Try Again only when a second run cannot pay
    /// twice: the send did not go out, it is not in doubt, and it is not a
    /// payment link's one funding attempt.
    nonisolated static func failureOffersTryAgain(outcome: WalletManager.HardwareSessionOutcome?, intent: Intent,
                                                  linkFundingAddress: String?) -> Bool {
        offersTryAgain(intent: intent, linkFundingAddress: linkFundingAddress)
            && !failureMayHaveSent(outcome) && !failureCameAfterSend(outcome)
    }

    /// A failed run offers Try Again, except for a payment link's funding
    /// (a send to `linkFundingAddress`, the envelope): it has one attempt,
    /// and a second run could pay the link twice.
    nonisolated static func offersTryAgain(intent: Intent, linkFundingAddress: String?) -> Bool {
        guard let linkFundingAddress else { return true }
        switch intent {
        case .syncSentTransactions: return true
        case .send(let to, _, _), .sendAll(let to, _): return to != linkFundingAddress
        }
    }

    // MARK: - Lifecycle

    private func startBleIfNeeded() {
        if case .bridgeRunning = trezorManager.state {
            evaluateBleState()
            return
        }
        trezorManager.startScanning()
    }

    /// When BLE reaches `.bridgeRunning`, kick off the WalletManager
    /// session driver. Guarded by `sessionStarted` so a re-render
    /// doesn't fire it twice.
    private func evaluateBleState() {
        guard !sessionStarted else { return }
        guard case .bridgeRunning = trezorManager.state else { return }
        sessionStarted = true
        Task { await runIntent() }
    }

    @MainActor
    private func runIntent() async {
        switch intent {
        case .syncSentTransactions:
            await walletManager.runHardwareSyncSession()
        case .send(let to, let amount, let memo):
            _ = await walletManager.runHardwareSendSession(to: to, amount: amount, memo: memo)
        case .sendAll(let to, let memo):
            _ = await walletManager.runHardwareSendAllSession(to: to, memo: memo)
        }
        // After the session driver returns, `hardwareSessionState`
        // is `.complete` or `.failed`. The view re-renders via the
        // onChange observer; nothing more to do here.
    }

    private func handleSessionStateChange(_ state: WalletManager.HardwareSessionState) {
        // Don't drop BLE on failure. The previous "clean slate"
        // behavior dropped the link on .failed and the user had to
        // re-discover/reconnect from scratch — even when the failure
        // was wallet-side (insufficient funds, daemon timeout, etc.)
        // and BLE was perfectly healthy. With skip-pair working, we
        // can safely keep the warm window alive across failures so
        // a Try Again retry fast-paths through bringup. The
        // warm-window timer on WalletManager handles eventual
        // teardown either way.

        // Auto-dismiss on a successful broadcast so the parent
        // SendFlow's `.success` view (with the confetti animation
        // every other send gets) becomes visible — the HW sheet's
        // own "Sent" view would otherwise sit on top of it. For a
        // pure Sync Sent run (no broadcast) keep the sheet up with
        // its Done button so the user has explicit confirmation
        // the sync ran.
        //
        // Important: defer to the next runloop. Running the
        // dismiss action synchronously from inside an `.onChange`
        // closure puts SwiftUI mid-update, and the surrounding
        // state writes (state→.idle) end up firing the BLE-state
        // onChange + onAppear sequence on what looks like a fresh
        // sheet instance — which spawns a duplicate
        // `runHardwareSession`. Pushing the dismiss to a fresh
        // tick lets SwiftUI finish processing the .complete
        // transition before the view-graph teardown begins.
        // Also: don't touch hardwareSessionState here. The state
        // gets cleared at the next user-initiated session start
        // (via `clearTerminalSessionState` at the tap site), and
        // resetting it from inside an onChange closure was part
        // of what was tripping the dup-fire.
        if case .complete = state,
           case .sentTransaction = walletManager.lastHardwareSessionOutcome {
            DispatchQueue.main.async {
                dismiss()
            }
        }
    }

    private func cancelAndDismiss() {
        // A tap that lands as the broadcast starts, before the button is
        // gone: too late to cancel, so the sheet stays for the result.
        guard Self.offersCancel(state: walletManager.hardwareSessionState) else { return }
        // Stops the session itself, not only the sheet: FULL stops and the
        // view wallet starts again.
        walletManager.cancelHardwareSession()
        walletManager.disconnectHardwareDevice()
        dismiss()
    }
}
