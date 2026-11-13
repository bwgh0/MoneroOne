import Foundation
import SwiftUI
import Combine
import QuartzCore
import HdWalletKit
import MoneroKit
import CMonero
import WidgetKit
import os

@MainActor
class WalletManager: ObservableObject {
    // MARK: - Published State
    @Published var wallets: [WalletInfo] = []

    /// The ids of the wallets on this device, as payment link records keep them.
    var walletIds: Set<String> { Set(wallets.map(\.id.uuidString)) }
    @Published var activeWallet: WalletInfo? {
        didSet {
            if let id = activeWallet?.id {
                lastHardwareSentSyncAt = loadLastHardwareSyncAt(for: id)
            } else {
                lastHardwareSentSyncAt = nil
            }
            if activeWallet?.id != oldValue?.id {
                loadReceiveSelection()
            }
        }
    }
    var hasWallet: Bool { !wallets.isEmpty }

    /// Wallets whose keys are not in this iPhone's keychain. A device backup
    /// or Quick Start brings the wallet list (UserDefaults) to a new iPhone
    /// without the ThisDeviceOnly keychain items, so no PIN can unlock these
    /// wallets until they are restored with their recovery phrase. Read
    /// before the PIN screen (see `refreshWalletsNeedingRestore`).
    @Published private(set) var walletsNeedingRestore: Set<UUID> = []

    /// Every wallet needs restore: `ContentView` shows the restore screen in
    /// place of the PIN screen, which no PIN could pass.
    var allWalletsNeedRestore: Bool {
        !wallets.isEmpty && wallets.allSatisfy { walletsNeedingRestore.contains($0.id) }
    }

    func needsRestore(_ walletId: UUID) -> Bool {
        walletsNeedingRestore.contains(walletId)
    }

    /// The wallet2 files of a wallet that needs restore are still on this
    /// iPhone. The kit keeps them out of device backups (FileHandler), so
    /// files left here mean the keys went missing on this same iPhone, for
    /// example after a developer team transfer, not on a new iPhone set up
    /// from a backup. The restore screen then names no cause.
    var needsRestoreWalletFilesRemain: Bool {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return false
        }
        let moneroKitDir = appSupport.appendingPathComponent("MoneroKit")
        return wallets.contains { wallet in
            walletsNeedingRestore.contains(wallet.id)
                && [wallet.derivedWalletId, wallet.deviceWalletId].compactMap { $0 }.contains {
                    FileManager.default.fileExists(atPath: moneroKitDir.appendingPathComponent($0).path)
                }
        }
    }

    @Published var isUnlocked: Bool = false
    @Published var balance: Decimal = 0
    @Published var unlockedBalance: Decimal = 0
    @Published var address: String = ""
    @Published var primaryAddress: String = ""
    @Published var syncState: SyncState = .idle { didSet { endOnionRetriesAfterSuccess() } }
    @Published var transactions: [MoneroTransaction] = []
    @Published var subaddresses: [MoneroKit.SubAddress] = []
    @Published var userCreatedSubaddressIndices: Set<Int> = []
    /// True when the active wallet was opened from an address + view key and
    /// has no spend key on-device. Drives `SendFlow` disable + UI badges.
    /// Derived from `activeWallet?.source` in the start paths; a hardware
    /// wallet variant later flips this to `false` too via the same property.
    @Published private(set) var isViewOnly: Bool = false

    // MARK: - Hardware-wallet awareness
    //
    // `isViewOnly` stays `true` for hardware wallets — the iPhone-side
    // wallet2 instance genuinely is a SOFTWARE/watch_only file. The
    // hardware-specific behaviors (Send button enabled, Trezor pill,
    // sent-tx sync banner, send routes through device session) are
    // gated on these derived flags instead.

    /// True when the active wallet's keys live on an external signer.
    var isHardwareWallet: Bool {
        if case .hardware = activeWallet?.source { return true }
        return false
    }

    /// True when sending requires bringing a hardware device online.
    /// Mirrors `WalletInfo.requiresHardwareSession` for convenience.
    var requiresHardwareSession: Bool { isHardwareWallet }

    /// Display name for the active hardware wallet ("Trezor Safe 7"),
    /// or nil for non-hardware wallets.
    var hardwareDisplayName: String? {
        guard case .hardware(let hw) = activeWallet?.source else { return nil }
        switch hw {
        case .trezor(let binding): return binding.model
        }
    }

    /// `WalletInfo.deviceWalletId` for the active wallet — drives the
    /// sidecar cache path during reconnect / send sessions.
    var activeDeviceWalletId: String? {
        activeWallet?.deviceWalletId
    }

    /// Timestamp of the last successful hardware key-image sync for the
    /// active wallet. Drives the "Last synced X ago" copy on the
    /// BalanceCard sync banner. Persisted per-wallet in UserDefaults
    /// so it survives app restarts.
    @Published private(set) var lastHardwareSentSyncAt: Date?

    private static let lastHardwareSyncKeyPrefix = "one.monero.lastHardwareSyncAt."

    /// Read the persisted last-sync timestamp for `walletId` from
    /// UserDefaults. Used by callers that need to refresh the published
    /// `lastHardwareSentSyncAt` after a session completes or after the
    /// active wallet changes.
    func loadLastHardwareSyncAt(for walletId: UUID) -> Date? {
        let raw = UserDefaults.standard.double(forKey: Self.lastHardwareSyncKeyPrefix + walletId.uuidString)
        return raw == 0 ? nil : Date(timeIntervalSince1970: raw)
    }

    /// Stamp the active hardware wallet's last-sync time and publish it
    /// to the UI. Called when a hardware session completes successfully.
    func markHardwareSentSyncCompleted() {
        guard let walletId = activeWallet?.id else { return }
        let now = Date()
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastHardwareSyncKeyPrefix + walletId.uuidString)
        lastHardwareSentSyncAt = now
    }

    // MARK: - Hardware session state machine
    //
    // When a Trezor-paired wallet needs to surface outgoing transactions
    // or sign a send, we briefly swap the running VIEW (SOFTWARE/watch_only)
    // wallet for a FULL (TREZOR-bound) wallet that has the spend-key
    // bound to the device. After the FULL wallet does its work
    // (refresh + cold_key_image_sync, optionally followed by send), we
    // snapshot its transaction list to disk and swap back to VIEW.

    enum HardwareSessionState: Equatable {
        case idle
        case connecting
        case openingFull
        case syncingFull(progress: Double, blocksRemaining: Int?)
        case syncingKeyImages
        case signing
        case broadcasting
        case tearingDown
        case complete(message: String)
        case failed(message: String)

        /// True while a session runs. The session closes the view-only
        /// wallet, opens the device wallet in its place, and reopens the
        /// view-only wallet before it ends.
        var holdsWallet: Bool {
            switch self {
            case .idle, .complete, .failed:
                return false
            case .connecting, .openingFull, .syncingFull, .syncingKeyImages, .signing, .broadcasting, .tearingDown:
                return true
            }
        }
    }

    /// Outcome of the most-recent hardware session — used by send
    /// flow's parent sheet to decide whether to auto-dismiss after
    /// the hardware sheet closes. `success` only when broadcast
    /// confirmed; `failure` covers both bridge errors and wallet2
    /// rejections (insufficient funds, etc.). Cleared at session
    /// start so a fresh run isn't biased by the prior outcome.
    enum HardwareSessionOutcome: Equatable {
        /// `amount`: what the transaction paid the recipient, in XMR (the
        /// signed transaction's amount, without the fee). Sent shows it after
        /// Send All, where the amount field held the balance.
        case sentTransaction(txId: String, amount: Decimal? = nil)
        case syncedOnly
        /// The error the sheet showed. `mayHaveSent`: the failure came at
        /// the send, so the transaction may have reached the network.
        case failed(message: String, mayHaveSent: Bool = false)
    }

    /// A send error on the list of errors that come before any broadcast:
    /// the wallet was not ready or could not send, or wallet2 never built
    /// the transaction. Any other error (a failed relay, a wallet2 status
    /// error, an unknown kind) may have reached the node.
    nonisolated static func sendLeftNothingOnNetwork(_ error: Error) -> Bool {
        switch error {
        case WalletError.notUnlocked, WalletError.viewOnlyCannotSend, WalletError.hardwareSessionRequired:
            return true
        case MoneroCoreError.walletNotInitialized, MoneroCoreError.insufficientFunds,
             MoneroCoreError.transactionEstimationFailed, MoneroCoreError.transactionSendFailed:
            return true
        case is MoneroWallet.BroadcastCancelled:
            return true
        case MoneroCoreError.transactionCommitFailed(let message):
            return broadcastWasRefused(message)
        default:
            return false
        }
    }

    /// The send screen's title and text after a send that may have reached
    /// the network although it failed (``sendLeftNothingOnNetwork(_:)`` is
    /// false). It offers no retry: a second send could pay twice.
    nonisolated static var sendStatusUnknownTitle: String {
        String(localized: "Transaction Status Unknown",
               comment: "Send flow: title after a send that failed but may have reached the network")
    }
    nonisolated static var sendStatusUnknownMessage: String {
        String(localized: "The node did not confirm this transaction. It may have gone through. Check History before you send it again.",
               comment: "Send flow: a send that failed but may have reached the network. History = the wallet's transaction list")
    }

    /// The text after a send of several transactions that stopped after a
    /// part of them went out. Same screen as status unknown: no retry.
    nonisolated static var sendPartlySentMessage: String {
        String(localized: "Part of this payment was sent. Check your transactions before you send again.",
               comment: "Send flow: a payment that needed several transactions, and only some of them went out before the send failed")
    }

    /// The text for a failed send that may have reached the network
    /// (``sendLeftNothingOnNetwork(_:)`` is false). "Partly sent" only when
    /// the node refused the rest of a split send. When the answer for the
    /// rest was lost, the rest may have gone out too: status unknown.
    nonisolated static func sendMayHaveSentMessage(_ error: Error) -> String {
        if let coreError = error as? MoneroCoreError, coreError.isPartialCommit, coreError.partialCommitWasRefused {
            return sendPartlySentMessage
        }
        return sendStatusUnknownMessage
    }

    /// The same for Send after the hardware sheet closed: the sheet's text
    /// when it says a part went out, else the status-unknown text.
    nonisolated static func sendMayHaveSentMessage(sheetMessage: String) -> String {
        sheetMessage == sendPartlySentMessage ? sheetMessage : sendStatusUnknownMessage
    }

    /// wallet2's commit error for a transaction the node answered and
    /// refused (`tx_rejected` or `daemon_busy`): nothing went out. A lost
    /// connection or an unknown error may hide a broadcast that went
    /// through. So may a "double spend" refusal: the outputs are already
    /// spent, maybe by an earlier try of this payment whose answer was lost
    /// (Android: `SendOutcome.mayHaveGoneOut`).
    nonisolated static func broadcastWasRefused(_ message: String) -> Bool {
        let text = message.lowercased()
        if text.contains("double spend") { return false }
        return text.contains("was rejected by daemon") || text.contains("daemon is busy")
    }

    /// A payment link's step between signing and broadcast on a hardware
    /// wallet: the Send flow sets it before the session sheet opens and
    /// clears it when the sheet closes. The session runs it for a send to
    /// `address` (the link's envelope). It stays for every run of the
    /// sheet, so a second signed funding meets the link's one attempt
    /// (``PaymentLinkFunder/saveAttempt(id:txids:store:)``) and is never
    /// broadcast.
    struct PendingBroadcastStep {
        let address: String
        let run: MoneroWallet.BeforeBroadcast
        /// Runs in the session as soon as the node took the send, with its
        /// txid: the link reads funded before the view wallet starts again.
        /// That start rebuilds the screens (`walletSessionId`), so the Send
        /// flow's sheet-dismiss handler can come too late or not at all.
        var didBroadcast: (@MainActor (String) -> Void)? = nil
    }
    var pendingBroadcastStep: PendingBroadcastStep?

    /// The pending step when it belongs to a send to `address`. It stays
    /// pending.
    nonisolated static func broadcastStep(_ step: PendingBroadcastStep?, for address: String) -> MoneroWallet.BeforeBroadcast? {
        guard let step, step.address == address else { return nil }
        return step.run
    }

    /// The pending step's after-broadcast action, for a send to `address`.
    nonisolated static func broadcastDone(_ step: PendingBroadcastStep?, for address: String) -> (@MainActor (String) -> Void)? {
        guard let step, step.address == address else { return nil }
        return step.didBroadcast
    }
    @Published private(set) var lastHardwareSessionOutcome: HardwareSessionOutcome?
    /// The amount of the transaction the running hardware session signed,
    /// for `HardwareSessionOutcome.sentTransaction`. Send's Sending step
    /// shows it after Send All. Nil from the start of the next run.
    @Published private(set) var hardwareSentAmount: Decimal?

    /// A hardware session runs, from its start until the view wallet is
    /// back. The state can read idle meanwhile (Cancel resets it), so this
    /// flag, not the state, keeps a second session and the payment-link
    /// checks out of MoneroKit's one wallet slot.
    @Published private(set) var hardwareSessionRunning = false
    /// The sheet's Cancel: the session stops at its next step.
    private var hardwareSessionCancelled = false
    private var hardwareSessionRun: Task<Void, Never>?
    /// The running session's send reached the broadcast step: the Trezor
    /// signed, and the node gets the transaction. From here the send goes
    /// on whatever the sheet does. False from the start of the next session.
    private var hardwareSendReachedBroadcast = false

    /// A send that reached the broadcast step still runs. Its sheet offers
    /// no Cancel, and Send waits for its result (`waitForHardwareSession`).
    var hardwareSendInFlight: Bool {
        Self.hardwareSendInFlight(running: hardwareSessionRunning, reachedBroadcast: hardwareSendReachedBroadcast)
    }

    nonisolated static func hardwareSendInFlight(running: Bool, reachedBroadcast: Bool) -> Bool {
        running && reachedBroadcast
    }

    /// Returns when the running hardware session has ended, with its
    /// outcome in `lastHardwareSessionOutcome`. At once with no session.
    func waitForHardwareSession() async {
        await hardwareSessionRun?.value
    }

    /// The outcome when the view wallet does not start again at the end of
    /// a session. A send that went out before it stays a sent transaction:
    /// read as a failure, it would offer a second send of the same payment.
    nonisolated static func outcomeAfterViewRestoreFailure(sentTxId: String?, amount: Decimal?, message: String) -> HardwareSessionOutcome {
        if let sentTxId { return .sentTransaction(txId: sentTxId, amount: amount) }
        return .failed(message: message)
    }

    /// What a new hardware session does, given the one before it.
    enum HardwareSessionStart: Equatable {
        case start
        /// A cancelled session still winds down: wait for it, then start.
        case waitForCancelled
        /// A session runs, or a finished one's result is still on screen
        /// (a fresh sheet instance asks again after `.complete`).
        case reject
    }

    nonisolated static func hardwareSessionStart(running: Bool, cancelled: Bool, state: HardwareSessionState) -> HardwareSessionStart {
        if running { return cancelled ? .waitForCancelled : .reject }
        guard case .idle = state else { return .reject }
        return .start
    }

    // MARK: The connected Trezor must hold this wallet's keys

    /// True when the FULL wallet that the connected device opened or made
    /// is the wallet on screen: its primary address is the address the
    /// wallet entry keeps. An empty address never matches.
    nonisolated static func deviceMatchesWallet(deviceAddress: String, walletAddress: String) -> Bool {
        !deviceAddress.isEmpty && deviceAddress == walletAddress
    }

    /// wallet2's open error up to its "Device address:" part. The mismatch
    /// text ends with two full addresses, and this text goes on screen and
    /// into the diagnostic log, which never holds a wallet address.
    nonisolated static func deviceOpenErrorWithoutAddresses(_ openError: String) -> String {
        guard let marker = openError.range(of: "Device address:", options: .caseInsensitive) else { return openError }
        return String(openError[..<marker.lowerBound]).trimmingCharacters(in: .whitespaces)
    }

    /// wallet2 refuses a device wallet's file when the connected device
    /// gives another address: "Device wallet does not match wallet address.
    /// ... Device address: <device>, wallet address: <file>".
    /// The device address in that text. Nil when `openError` is another
    /// error. Empty when the text names no device address.
    nonisolated static func deviceAddress(inMismatch openError: String) -> String? {
        guard openError.range(of: "does not match wallet address", options: .caseInsensitive) != nil else { return nil }
        guard let marker = openError.range(of: "Device address:", options: .caseInsensitive) else { return "" }
        return String(openError[marker.upperBound...]
            .drop { $0.isWhitespace }
            .prefix { !$0.isWhitespace && $0 != "," })
    }

    /// What the error of a hardware open says about the connected device.
    /// `.otherWallet`: the device holds other keys than this wallet's. The
    /// heal must not run then: it would delete this wallet's FULL file (and
    /// the tx keys of its past sends) and make the other wallet in its place.
    /// `.otherFile`: the device is this wallet's, so the file on disk is
    /// another wallet's. `.openFailed`: every other error.
    nonisolated static func deviceCheck(afterOpenError openError: String, walletAddress: String) -> DeviceWalletCheck {
        guard let device = deviceAddress(inMismatch: openError) else { return .openFailed(error: openError) }
        return deviceMatchesWallet(deviceAddress: device, walletAddress: walletAddress) ? .otherFile : .otherWallet
    }

    /// True when `openError` is wallet2's mismatch text and the device in it
    /// is not this wallet's.
    nonisolated static func deviceHoldsOtherWallet(openError: String, walletAddress: String) -> Bool {
        deviceCheck(afterOpenError: openError, walletAddress: walletAddress) == .otherWallet
    }

    /// The heal deletes this wallet's FULL folder and makes it again from
    /// the connected device. It does not run after an open that failed at
    /// the device (no connection, no address from it): the file is not at
    /// fault then, and nothing says that the device holds this wallet's
    /// keys. A folder that this session made holds nothing to lose.
    ///
    /// The heal is for a file that the node refuses. So after an open that
    /// worked, it runs only when the node answered (`reachedNode`: the FULL
    /// wallet got a chain height from it). A sync that failed with no
    /// answer (no route while tor starts, a dead node, no network) says
    /// nothing about the file. After an open that failed at the file there
    /// is no wallet to ask the node, so `reachedNode` does not count.
    nonisolated static func healAllowed(after check: DeviceWalletCheck, sessionMadeFolder: Bool, reachedNode: Bool) -> Bool {
        guard !sessionMadeFolder else { return true }
        guard case .openFailed(let error) = check else { return reachedNode }
        return error.range(of: "device", options: .caseInsensitive) == nil
    }

    /// How the wait for the FULL wallet's own address ended.
    enum DeviceWalletCheck: Equatable {
        /// The device opened or made this wallet.
        case matches
        /// The device holds other keys than this wallet's.
        case otherWallet
        /// The device holds this wallet's keys, and the file on disk is
        /// another wallet's (an older session with another Trezor made it).
        case otherFile
        /// The open failed for another reason: `error` is wallet2's text.
        case openFailed(error: String)
        /// No address and no error in time.
        case noAnswer
        case cancelled
    }

    /// The longest wait for the FULL wallet's address. A first open makes
    /// the wallet from the device, and the user confirms that on the Trezor.
    static let deviceAddressWait: TimeInterval = 600

    /// Waits until the FULL wallet opened, then compares its address with
    /// the wallet entry's. Runs after `createFromDevice` and before the
    /// session syncs, signs or saves anything.
    private func checkDeviceWallet(_ fullWallet: MoneroWallet, walletAddress: String) async -> DeviceWalletCheck {
        let deadline = Date().addingTimeInterval(Self.deviceAddressWait)
        while true {
            if hardwareSessionCancelled { return .cancelled }
            // The error first: after a failed open the wallet can still
            // list the file's address, which says nothing about the device.
            let openError = fullWallet.deviceOpenError
            if !openError.isEmpty {
                return Self.deviceCheck(afterOpenError: openError, walletAddress: walletAddress)
            }
            let address = fullWallet.openedPrimaryAddress
            if !address.isEmpty {
                return Self.deviceMatchesWallet(deviceAddress: address, walletAddress: walletAddress) ? .matches : .otherWallet
            }
            // The open threw: wallet2 kept no wallet, so no address comes.
            if case .error(let message) = fullWallet.syncState { return .openFailed(error: message) }
            if Date() >= deadline { return .noAnswer }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// The sheet's Cancel. The session stops at its next step: the FULL
    /// wallet stops (also while it waits for MoneroKit's slot) and the view
    /// wallet starts again on the screen the user is on. A send the Trezor
    /// already signed still goes out.
    func cancelHardwareSession() {
        if hardwareSessionRunning {
            TrezorLog.log("[Session] cancel requested (state=%@)", String(describing: hardwareSessionState))
            hardwareSessionCancelled = true
        }
        hardwareSessionState = .idle
    }

    @Published private(set) var hardwareSessionState: HardwareSessionState = .idle {
        didSet {
            #if DEBUG
            TrezorLog.log("[State] %@ → %@",
                          String(describing: oldValue),
                          String(describing: hardwareSessionState))
            #endif
        }
    }

    /// True when the Trezor bridge is up and the device is connected.
    /// UI uses this to show a "Trezor Connected" pill so the user
    /// knows whether the next sync/send will fast-path through BLE.
    @Published private(set) var isHardwareDeviceWarm: Bool = false

    /// How long after the most recent hardware session we keep the
    /// BLE/THP connection alive. Within this window, a follow-up
    /// session reuses the running bridge instead of redoing the
    /// scan / connect / handshake / pairing-code dance — which the
    /// device currently asks for on every fresh BLE session because
    /// the THP credential isn't being presented across reconnects
    /// (separate fix). Disconnect after the timeout fires to spare
    /// the device's battery.
    private static let warmConnectionWindow: TimeInterval = 300

    private var warmConnectionTask: Task<Void, Never>?

    /// Cancel any pending warm-window disconnect — called at the
    /// start of a session so the device stays online while we work.
    private func cancelWarmConnectionDisconnect() {
        warmConnectionTask?.cancel()
        warmConnectionTask = nil
    }

    /// Schedule a disconnect after `warmConnectionWindow` so the
    /// device doesn't stay paired forever. Cancellable — if the user
    /// kicks off another session within the window, we cancel and
    /// reuse the existing connection.
    private func scheduleWarmConnectionDisconnect() {
        warmConnectionTask?.cancel()
        warmConnectionTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(Self.warmConnectionWindow * 1_000_000_000))
            } catch {
                return // cancelled
            }
            guard let self else { return }
            await MainActor.run {
                TrezorLog.log("[Session] warm window expired, disconnecting Trezor")
                self.trezorManager.disconnect()
                self.isHardwareDeviceWarm = false
            }
        }
    }

    /// Disconnect immediately. UI calls this when the user explicitly
    /// taps "Disconnect Trezor" or when we want to drop the device
    /// after a non-recoverable session failure.
    func disconnectHardwareDevice() {
        warmConnectionTask?.cancel()
        warmConnectionTask = nil
        trezorManager.disconnect()
        isHardwareDeviceWarm = false
    }

    /// Run a sync-only session: open FULL → refresh → cold_key_image_sync
    /// → snapshot tx list → swap back to VIEW.
    func runHardwareSyncSession() async {
        await runHardwareSession(send: nil)
    }

    /// Run a sync + send session. Returns the broadcast tx id, or nil
    /// on failure. UI observes `hardwareSessionState` for progress.
    @discardableResult
    func runHardwareSendSession(to address: String, amount: Decimal, memo: String?) async -> String? {
        var resultTxId: String?
        await runHardwareSession(send: .single(to: address, amount: amount, memo: memo)) { txId in
            resultTxId = txId
        }
        return resultTxId
    }

    @discardableResult
    func runHardwareSendAllSession(to address: String, memo: String?) async -> String? {
        var resultTxId: String?
        await runHardwareSession(send: .all(to: address, memo: memo)) { txId in
            resultTxId = txId
        }
        return resultTxId
    }

    /// Clear a leftover terminal state when the hardware sheet
    /// re-presents. Without this, tapping Sync Sent right after a
    /// previous run shows the stale `.complete` success view; user
    /// has to dismiss it manually before the next session can fire.
    /// Safe to call from sheet `onAppear` — only touches `.idle`
    /// when the prior state is `.complete` or `.failed`, so an
    /// in-flight session (`.connecting`, `.signing`, etc.) is left
    /// alone and the duplicate-call guard in `runHardwareSession`
    /// still does its job.
    func clearTerminalSessionState() {
        switch hardwareSessionState {
        case .complete, .failed:
            hardwareSessionState = .idle
            lastHardwareSessionOutcome = nil
            hardwareSentAmount = nil
        case .idle:
            // State was already reset (e.g. by `resetHardwareSessionState`
            // when the user dismissed the previous run) but the outcome may
            // still be set. It describes the PREVIOUS session, so a new run
            // must not be able to read it — otherwise cancelling this session
            // makes the send flow report the earlier session's txid as a fresh
            // success, showing a real-looking hash for a transaction that was
            // never broadcast.
            lastHardwareSessionOutcome = nil
            hardwareSentAmount = nil
        default:
            break
        }
    }

    /// Reset session state to idle. Called by the sheet on dismiss
    /// once the user has seen the .complete or .failed state.
    ///
    /// Deliberately does NOT clear `lastHardwareSessionOutcome`: the sheet
    /// calls this immediately before `dismiss()`, and the send flow reads the
    /// outcome afterwards in `handleHardwareSheetDismiss()` to decide between
    /// success and retry. Clearing here would strand a successful send on the
    /// `.sending` step. The outcome is cleared when the NEXT session starts
    /// (`clearTerminalSessionState`).
    func resetHardwareSessionState() {
        hardwareSessionState = .idle
    }

    private enum HardwareSendIntent {
        case single(to: String, amount: Decimal, memo: String?)
        case all(to: String, memo: String?)
    }

    private func runHardwareSession(
        send: HardwareSendIntent? = nil,
        onSent: ((String) -> Void)? = nil
    ) async {
        // Reject duplicate calls. The HardwareSessionSheet's
        // `@State sessionStarted` guard turned out to be racy — when
        // `evaluateBleState()` fires twice in quick succession (e.g.
        // onAppear + onChange both seeing state == .bridgeRunning),
        // both calls spawn a Task before the @State write becomes
        // visible to the second read. Both Tasks then `await
        // runHardwareSyncSession()` and the second one tears down
        // the bridge mid-warm-window, ending the just-completed
        // session with a "Sync failed" and forcing a re-pair.
        // `hardwareSessionRunning` dedupes at the source: Cancel sets the
        // state back to idle while the session still winds down.
        switch Self.hardwareSessionStart(running: hardwareSessionRunning, cancelled: hardwareSessionCancelled, state: hardwareSessionState) {
        case .start:
            break
        case .waitForCancelled:
            TrezorLog.log("[Session] waiting for the cancelled session to end")
            await hardwareSessionRun?.value
            guard !hardwareSessionRunning else {
                TrezorLog.log("[Session] rejected duplicate runHardwareSession (another session started)")
                return
            }
            // The cancelled session's sheet is gone: nothing reads its result.
            hardwareSessionState = .idle
            lastHardwareSessionOutcome = nil
        case .reject:
            TrezorLog.log("[Session] rejected duplicate runHardwareSession (state=%@)", String(describing: hardwareSessionState))
            return
        }
        guard let active = activeWallet, isHardwareWallet else {
            hardwareSessionState = .failed(message: String(localized: "Active wallet is not hardware-backed."))
            return
        }
        guard let deviceWalletId = active.deviceWalletId else {
            hardwareSessionState = .failed(message: String(localized: "Wallet missing device cache identifier — re-pair to fix."))
            return
        }
        guard let pin = currentPin else {
            hardwareSessionState = .failed(message: String(localized: "Wallet is locked."))
            return
        }
        guard let viewKeys = try? keychain.getViewOnly(pin: pin, walletId: active.id) else {
            hardwareSessionState = .failed(message: String(localized: "Couldn't read wallet keys."))
            return
        }

        hardwareSessionRunning = true
        hardwareSessionCancelled = false
        hardwareSendReachedBroadcast = false
        // Its own task: the sheet's task ending cannot cut a send or the
        // view wallet's restart short.
        let run = Task { @MainActor in
            // The view wallet that the session's end opens again is this
            // wallet's: it shows only while this wallet is the open one.
            await self.runHardwareSessionSteps(send: send, onSent: onSent, active: active, deviceWalletId: deviceWalletId,
                                               viewKeys: (active.id, viewKeys.address, viewKeys.viewKey))
        }
        hardwareSessionRun = run
        await run.value
    }

    private func runHardwareSessionSteps(
        send: HardwareSendIntent?,
        onSent: ((String) -> Void)?,
        active: WalletInfo,
        deviceWalletId: String,
        viewKeys: (walletId: UUID, address: String, viewKey: String)
    ) async {
        defer {
            hardwareSessionRunning = false
            hardwareSessionCancelled = false
            hardwareSendReachedBroadcast = false
            hardwareSessionRun = nil
            EnvelopeRuntime.shared.endHardwareSession()
        }
        // A lock during the session leaves VIEW closed. The next unlock opens it.
        let openLockCount = lockCount
        TrezorLog.log("[Session] starting hardware session (send=%@, deviceWalletId=%@)", send == nil ? "no" : "yes", deviceWalletId)
        DiagnosticLog.shared.log("Trezor session started (send=\(send == nil ? "no" : "yes"))")

        // The session might be starting from a warm connection (the
        // device is already paired+bridge-running from a prior
        // session within the window). Cancel any pending disconnect
        // timer so the connection stays alive while we work.
        cancelWarmConnectionDisconnect()

        hardwareSessionState = .connecting

        // A node or proxy change can still be reopening VIEW. Cancel that
        // restart and wait for it, so FULL never runs next to a second wallet.
        await finishPendingRestart()

        // Capture VIEW's balance before we tear it down — used as
        // the baseline for the snapshot's "new income since" delta.
        // VIEW can keep seeing incoming deposits while the device is
        // disconnected (no key images needed for that), so the
        // delta between this baseline and VIEW's current value at
        // display time is exactly "fresh incoming the device hasn't
        // counted yet" — which we add to FULL's true spendable to
        // keep the home screen current between hardware sessions.
        let viewBaselineBalance = balance
        let viewBaselineUnlocked = unlockedBalance

        // 0. A payment-link check stops first: its envelope wallet would
        //    hold MoneroKit's one slot, and FULL would wait behind it with
        //    the device never asked.
        await EnvelopeRuntime.shared.beginHardwareSession()

        // 1. Stop VIEW so KitManager has a free slot for FULL.
        cancellables.removeAll()
        if let oldWallet = moneroWallet {
            moneroWallet = nil
            await oldWallet.stopAsync()
        }
        balance = 0
        unlockedBalance = 0
        primaryAddress = ""
        syncState = .idle
        transactions = []
        subaddresses = []
        if hardwareSessionCancelled {
            await endCancelledSession(viewKeys: viewKeys, lockCount: openLockCount)
            return
        }

        // 2/3. Open FULL via createFromDevice (uses openWallet under
        //    the hood when the cache exists) and wait for its refresh,
        //    healing a poisoned cache at most once. hwdev.connect requires
        //    the bridge be running — the sheet brings it up before
        //    invoking this.
        //
        //    The heal exists because a FULL cache can carry a corrupt
        //    hashchain (seen in the field: a cache whose short chain
        //    history didn't terminate at genesis, so the daemon answered
        //    every /gethashes.bin with status "Failed" and refresh died
        //    with wallet2's "failed to get hashes" — the session never
        //    reached key-image sync and past sends rendered as received
        //    change, forever). While the device is connected the cache is
        //    rebuildable: wipe it, restore_from_device recreates it, and
        //    this session's cold key-image sync re-imports spent status.
        //    Cost: a rescan from the wallet's restore height, and the
        //    per-tx keys of past device sends stored only in that cache.
        var fullWallet = MoneroWallet()
        var healedFullCache = false
        // A FULL folder that is on disk before this session holds the tx
        // keys of past sends: the session deletes it only in the heal.
        var sessionMadeFullFolder = !Self.walletCacheExists(walletId: deviceWalletId)
        var deviceCheck = DeviceWalletCheck.noAnswer
        #if DEBUG
        let openFullForTesting = openFullWalletForTesting
        let fullSyncTimeout = fullSyncTimeoutForTesting ?? 600
        #else
        let openFullForTesting: (@MainActor (String) async throws -> MoneroWallet)? = nil
        let fullSyncTimeout: TimeInterval = 600
        #endif
        while true {
            hardwareSessionState = .openingFull
            do {
                if let openFullForTesting {
                    fullWallet = try await openFullForTesting(deviceWalletId)
                } else {
                    try await fullWallet.createFromDevice(
                        deviceName: "Trezor",
                        walletId: deviceWalletId,
                        restoreHeight: active.restoreHeight,
                        networkType: networkType
                    )
                }
            } catch {
                TrezorLog.log("[Session] FULL open FAILED: %@", error.localizedDescription)
                await fullWallet.stopAsync()
                await failSessionAndRestoreView(message: String(localized: "Couldn't open device wallet: \(error.localizedDescription)"), viewKeys: viewKeys, lockCount: openLockCount)
                return
            }

            // The connected Trezor must hold this wallet's keys before the
            // session syncs, signs or saves anything. A Trezor with other
            // keys (a new seed, a second Trezor) would sign from its own
            // wallet and put that wallet's balance and history under this
            // wallet's name.
            deviceCheck = await checkDeviceWallet(fullWallet, walletAddress: viewKeys.address)
            switch deviceCheck {
            case .matches, .openFailed:
                // After an open that failed for another reason the session
                // goes on as before (when the sync fails, the heal makes the
                // wallet again, and this check runs on the new wallet).
                break
            case .otherFile:
                // The file is not this wallet's: this wallet's Trezor makes
                // it again, once.
                TrezorLog.log("[Session] the FULL file on disk is another wallet's (healed before: %@)", healedFullCache ? "yes" : "no")
                let openError = Self.deviceOpenErrorWithoutAddresses(fullWallet.deviceOpenError)
                await fullWallet.stopAsync()
                guard !healedFullCache else {
                    await failSessionAndRestoreView(message: String(localized: "Couldn't open device wallet: \(openError)"), viewKeys: viewKeys, lockCount: openLockCount)
                    return
                }
                healedFullCache = true
                wipeWalletCache(walletId: deviceWalletId)
                sessionMadeFullFolder = true
                fullWallet = MoneroWallet()
                continue
            case .cancelled:
                await fullWallet.stopAsync()
                await endCancelledSession(viewKeys: viewKeys, lockCount: openLockCount)
                return
            case .otherWallet:
                TrezorLog.log("[Session] the connected device holds another wallet than this wallet entry (made the folder: %@)", sessionMadeFullFolder ? "yes" : "no")
                await fullWallet.stopAsync()
                // The folder this session made holds the other wallet: it
                // goes. A folder from before stays as it is.
                if sessionMadeFullFolder { wipeWalletCache(walletId: deviceWalletId) }
                await failSessionAndRestoreView(message: String(localized: "This Trezor holds a different wallet."), viewKeys: viewKeys, lockCount: openLockCount)
                return
            case .noAnswer:
                TrezorLog.log("[Session] FULL wallet gave no address in time")
                await fullWallet.stopAsync()
                await failSessionAndRestoreView(message: String(localized: "Trezor didn't respond. Reconnect and try again."), viewKeys: viewKeys, lockCount: openLockCount)
                return
            }
            hardwareSessionState = .syncingFull(progress: 0, blocksRemaining: nil)
            bindFullWalletSyncProgress(fullWallet)

            // Force a real chain refresh. wallet2 reports `.synced` from
            // its cached state immediately on open — m_synchronized was
            // set true at the previous close, walletHeight matches the
            // last-stored height, so a naive `waitForSyncedOrThrow`
            // returns instantly even though the daemon has advanced
            // since. `startSync()` calls `MONERO_Wallet_startRefresh`
            // which kicks the refresh thread to actually fetch new
            // blocks, plus restarts the state-manager poll loop so we
            // see the daemonHeight update.
            fullWallet.startSync()

            do {
                try await waitForSyncedOrThrow(fullWallet, timeout: fullSyncTimeout)
                break
            } catch {
                // Cancel: stop FULL (it may still wait for the kit slot) and
                // keep its cache. Not a failed refresh.
                if hardwareSessionCancelled {
                    await fullWallet.stopAsync()
                    await endCancelledSession(viewKeys: viewKeys, lockCount: openLockCount)
                    return
                }
                let walletError = fullWallet.latestErrorString
                // Read before the stop: a height from the node in this
                // session means the node answered this wallet. The heights
                // that an earlier session stored do not count.
                let reachedNode = fullWallet.nodeAnswered
                TrezorLog.log("[Session] FULL refresh FAILED: %@ | wallet2: %@",
                              error.localizedDescription, walletError)
                await fullWallet.stopAsync()

                // No heal for a Trezor that holds other keys: this wallet's
                // FULL file and the tx keys of its past sends stay.
                if [error.localizedDescription, walletError].contains(where: {
                    Self.deviceHoldsOtherWallet(openError: $0, walletAddress: viewKeys.address)
                }) {
                    TrezorLog.log("[Session] no heal: the connected device holds another wallet")
                    await failSessionAndRestoreView(message: String(localized: "This Trezor holds a different wallet."), viewKeys: viewKeys, lockCount: openLockCount)
                    return
                }

                // A scan that still moved when the wait's own time ran out
                // says nothing against the file, and its progress is on
                // disk: the next session goes on from it. A stall and the
                // error throw (code -10) still heal.
                let waitError = error as NSError
                let slowScan = waitError.domain == "HardwareSession" && waitError.code == -11
                    && (waitError.userInfo[Self.fullScanMovedKey] as? Bool ?? false)
                let mayHeal = !slowScan && Self.healAllowed(after: deviceCheck, sessionMadeFolder: sessionMadeFullFolder, reachedNode: reachedNode)
                if !mayHeal {
                    var why = "the node never answered"
                    if case .openFailed = deviceCheck { why = "the open failed at the device" }
                    if slowScan { why = "the scan moved until the time ran out" }
                    TrezorLog.log("[Session] no heal: %@, the FULL file stays", why)
                }
                if !healedFullCache, mayHeal {
                    healedFullCache = true
                    TrezorLog.log("[Session] wiping FULL cache %@ and re-restoring from device", deviceWalletId)
                    wipeWalletCache(walletId: deviceWalletId)
                    sessionMadeFullFolder = true
                    fullWallet = MoneroWallet()
                    continue
                }

                await failSessionAndRestoreView(message: String(localized: "Device wallet sync failed: \(error.localizedDescription)"), viewKeys: viewKeys, lockCount: openLockCount)
                return
            }
        }

        // An open that failed and then synced all the same: the address
        // check is still owed before a key image or a signature is asked.
        if case .openFailed(let openError) = deviceCheck,
           !Self.deviceMatchesWallet(deviceAddress: fullWallet.openedPrimaryAddress, walletAddress: viewKeys.address) {
            TrezorLog.log("[Session] FULL synced after a failed open, and its address is %@",
                          fullWallet.openedPrimaryAddress.isEmpty ? "empty" : "another wallet's")
            await fullWallet.stopAsync()
            await failSessionAndRestoreView(message: String(localized: "Couldn't open device wallet: \(Self.deviceOpenErrorWithoutAddresses(openError))"), viewKeys: viewKeys, lockCount: openLockCount)
            return
        }

        // 4. Cold key image sync — but skip if we did one very
        //    recently. The cold sync is the slow part of every
        //    Sync Sent / Send run (device round-trip per output);
        //    if the user just synced minutes ago and now wants
        //    to send, the key images on file are still current —
        //    we're the only signer for this wallet, so nothing
        //    can have spent our outputs in the meantime. New
        //    incoming UTXOs that haven't been KI'd yet just get
        //    skipped by wallet2 when picking inputs (they're not
        //    usable without key images anyway), so the user just
        //    loses access to *unconfirmed-since-last-sync* funds
        //    on this send, not a correctness problem.
        //    The 300s window matches the BLE warm-window — same
        //    "recent enough to skip the slow path" semantics.
        if hardwareSessionCancelled {
            await fullWallet.stopAsync()
            await endCancelledSession(viewKeys: viewKeys, lockCount: openLockCount)
            return
        }
        let recentKICutoff: TimeInterval = 300
        let lastKISync = loadHardwareBalanceSnapshot(walletId: active.id)?.savedAt
        let skipKI = lastKISync.map { Date().timeIntervalSince($0) < recentKICutoff } ?? false
        if skipKI {
            TrezorLog.log("[Session] skipping coldKeyImageSync (last sync %.1fs ago)",
                          Date().timeIntervalSince(lastKISync!))
        } else {
            hardwareSessionState = .syncingKeyImages
            let kiOK = await fullWallet.coldKeyImageSync()
            if !kiOK, hardwareSessionCancelled {
                await fullWallet.stopAsync()
                await endCancelledSession(viewKeys: viewKeys, lockCount: openLockCount)
                return
            }
            if !kiOK {
                // wallet2 throws (no status set) when the device doesn't
                // finish the export — most often the confirmation on the
                // Trezor wasn't given in time — so the string is empty.
                let raw = fullWallet.latestErrorString
                let err = raw.isEmpty ? String(localized: "Trezor didn't complete the key-image export. Confirm the prompt on the device and try again.") : raw
                TrezorLog.log("[Session] coldKeyImageSync FAILED: %@", err)
                await fullWallet.stopAsync()
                await failSessionAndRestoreView(message: String(localized: "Key image sync failed: \(err)"), viewKeys: viewKeys, lockCount: openLockCount)
                return
            }
        }

        // 5. Optional send. After a Cancel nothing is signed.
        if send != nil, hardwareSessionCancelled {
            await fullWallet.stopAsync()
            await endCancelledSession(viewKeys: viewKeys, lockCount: openLockCount)
            return
        }
        var sentTxId: String?
        hardwareSentAmount = nil
        switch send {
        case .none: break
        case .single(let to, let amount, let memo):
            hardwareSessionState = .signing
            do {
                let txId = try await fullWallet.send(to: to, amount: amount, memo: memo, beforeBroadcast: broadcastingStep(for: to))
                Self.broadcastDone(pendingBroadcastStep, for: to)?(txId)
                hardwareSessionState = .broadcasting
                sentTxId = txId
            } catch {
                let walletErr = fullWallet.latestErrorString
                TrezorLog.log("[Session] send FAILED: error=%@ type=%@ wallet2Status=%@",
                              String(describing: error),
                              String(describing: type(of: error)),
                              walletErr)
                await fullWallet.stopAsync()
                await failSessionAndRestoreView(message: Self.hardwareSendFailureMessage(error, walletError: walletErr), viewKeys: viewKeys,
                                                lockCount: openLockCount, mayHaveSent: !Self.sendLeftNothingOnNetwork(error))
                return
            }
        case .all(let to, let memo):
            hardwareSessionState = .signing
            do {
                let txId = try await fullWallet.sendAll(to: to, memo: memo, beforeBroadcast: broadcastingStep(for: to))
                Self.broadcastDone(pendingBroadcastStep, for: to)?(txId)
                hardwareSessionState = .broadcasting
                sentTxId = txId
            } catch {
                let walletErr = fullWallet.latestErrorString
                TrezorLog.log("[Session] sendAll FAILED: error=%@ type=%@ wallet2Status=%@",
                              String(describing: error),
                              String(describing: type(of: error)),
                              walletErr)
                await fullWallet.stopAsync()
                await failSessionAndRestoreView(message: Self.hardwareSendFailureMessage(error, walletError: walletErr), viewKeys: viewKeys,
                                                lockCount: openLockCount, mayHaveSent: !Self.sendLeftNothingOnNetwork(error))
                return
            }
        }

        // 6. Snapshot FULL's tx list before tearing it down. Read
        //    directly from MoneroKit's GRDB-backed list rather than
        //    relying on the @Published `transactions` mirror — that
        //    mirror updates via Task.detached + main hop after a
        //    fetch, so a freshly-broadcast tx may not have surfaced
        //    yet on the published property when we snapshot. The
        //    direct kit read is synchronous and includes the new
        //    pending tx wallet2 just committed.
        let snapshotTxs = await fullWallet.fetchTransactionsBlocking()
        saveHardwareTxSnapshot(snapshotTxs, walletId: active.id)
        TrezorLog.log("[Session] snapshot saved (%d txs)", snapshotTxs.count)

        // Capture FULL's balance too. VIEW alone can't tell which
        // outputs are spent (no key images), so its `balance` is
        // the running sum of all received UTXOs and inflates
        // monotonically — past sends never subtract. FULL with
        // device-derived key images sees the truth. Persist that
        // truth so the home screen shows what's actually
        // spendable, not VIEW's lifetime-received total.
        let fullBalance = fullWallet.balance
        let fullUnlocked = fullWallet.unlockedBalance
        saveHardwareBalanceSnapshot(
            walletId: active.id,
            balance: fullBalance,
            unlocked: fullUnlocked,
            viewBaseline: viewBaselineBalance,
            viewUnlockedBaseline: viewBaselineUnlocked
        )
        TrezorLog.log("[Session] balance snapshot saved")

        // 7. Tear down FULL.
        hardwareSessionState = .tearingDown
        await fullWallet.stopAsync()

        // 8. Reopen VIEW, unless the app locked during the session.
        do {
            try await restartViewWallet(viewKeys, lockCount: openLockCount)
        } catch _ where lockCount != openLockCount {
            TrezorLog.log("[Session] app locked during the session; VIEW opens at the next unlock")
        } catch WalletError.walletMismatch {
            TrezorLog.log("[Session] another wallet is open now; VIEW stays closed")
        } catch {
            TrezorLog.log("[Session] VIEW restore FAILED: %@", error.localizedDescription)
            let message = String(localized: "Couldn't restore view-only wallet — relaunch the app.")
            // The send, if any, went out before this failure. The outcome
            // says so: the sheet then offers no Try Again, and Send shows
            // Sent, not Review with Confirm live.
            lastHardwareSessionOutcome = Self.outcomeAfterViewRestoreFailure(
                sentTxId: sentTxId, amount: hardwareSentAmount, message: message)
            if let sentTxId { onSent?(sentTxId) }
            hardwareSessionState = .failed(message: message)
            return
        }

        markHardwareSentSyncCompleted()

        // Keep BLE + bridge alive for the warm window so the user
        // can run a follow-up session (e.g. tap Send right after
        // tapping Sync) without redoing the BLE/THP handshake.
        isHardwareDeviceWarm = true
        scheduleWarmConnectionDisconnect()

        if let txId = sentTxId {
            lastHardwareSessionOutcome = .sentTransaction(txId: txId, amount: hardwareSentAmount)
            onSent?(txId)
            hardwareSessionState = .complete(message: String(localized: "Transaction broadcast."))
        } else {
            lastHardwareSessionOutcome = .syncedOnly
            hardwareSessionState = .complete(message: String(localized: "Sent transactions are up to date."))
        }
        // Cancelled late (the key images were in, or the Trezor signed):
        // the sheet is gone, so no result stays on screen.
        if hardwareSessionCancelled { hardwareSessionState = .idle }
        TrezorLog.log("[Session] session complete (warm window started)")
        DiagnosticLog.shared.log("Trezor session complete")
    }

    private func waitForSyncedOrThrow(_ wallet: MoneroWallet, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        let startedAt = Date()

        // Track whether we've actually observed a fresh sync cycle.
        // Without this, `.synced` from wallet2's stale cache state
        // (m_synchronized=true persisted from prior close) returns
        // immediately and FULL never scans new blocks → the send
        // sees a stale UTXO set and reports the wrong "available"
        // balance. We require either:
        //   a) a `.syncing` transition during this call (proves the
        //      refresh thread did work), OR
        //   b) `walletHeight >= daemonHeight` confirmed via a real
        //      daemon poll (daemonHeight > 0 AND the wallet has had
        //      enough time to settle on a fresh poll).
        var observedScanProgress = false
        let minSettleTime: TimeInterval = 3.0

        // A single failed status poll must not end a multi-minute FULL
        // scan. MoneroKit flips to `.error` on the first poll whose
        // wallet2 status is non-zero — one get_info failure surfaces as
        // "daemon error" (seen mid-scan on 2026-09-12) — and recovers by
        // itself on the next clean poll while wallet2's refresh thread
        // keeps scanning. Only give up when the error persists past
        // `errorGrace` with no wallet-height progress.
        let errorGrace: TimeInterval = 45.0
        var errorSince: Date?
        var heightAtError: UInt64 = 0
        // The first wallet height of this wait after the node answered (so
        // never the height an earlier session stored). When the time runs
        // out, a height above it tells a slow scan from a stall.
        var firstHeight: UInt64 = 0

        while Date() < deadline {
            if hardwareSessionCancelled { throw CancellationError() }
            let walletH = wallet.walletHeight
            if firstHeight == 0, wallet.nodeAnswered { firstHeight = walletH }
            let daemonH = wallet.daemonHeight
            let elapsed = Date().timeIntervalSince(startedAt)

            switch wallet.syncState {
            case .synced:
                errorSince = nil
                // Stale-cache trap: wallet2 says .synced but we
                // haven't heard a single byte from the daemon yet.
                // Hold off until either we've seen a scan happen or
                // we've genuinely caught up to a polled daemon
                // height past the settle window.
                if observedScanProgress {
                    return
                }
                if daemonH > 0 && walletH >= daemonH && elapsed >= minSettleTime {
                    return
                }
                // else: keep waiting for a genuine poll
            case .syncing(let p, let remaining):
                errorSince = nil
                observedScanProgress = true
                hardwareSessionState = .syncingFull(progress: p, blocksRemaining: remaining)
            case .error(let msg):
                if let since = errorSince {
                    if walletH > heightAtError {
                        // Still scanning — the error was transient.
                        // Restart the clock so a later real stall
                        // still times out.
                        errorSince = Date()
                        heightAtError = walletH
                    } else if Date().timeIntervalSince(since) > errorGrace {
                        throw NSError(domain: "HardwareSession", code: -10, userInfo: [NSLocalizedDescriptionKey: msg])
                    }
                } else {
                    errorSince = Date()
                    heightAtError = walletH
                    TrezorLog.log("[Session] FULL sync reported '%@' at height %llu — holding %.0fs for recovery", msg, walletH, errorGrace)
                }
            case .idle, .connecting:
                break
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        let scanMoved = firstHeight > 0 && wallet.walletHeight > firstHeight
        throw NSError(domain: "HardwareSession", code: -11, userInfo: [
            NSLocalizedDescriptionKey: String(localized: "Timed out waiting for device wallet to sync."),
            Self.fullScanMovedKey: scanMoved,
        ])
    }

    /// In the wait's timeout error (code -11): true when the wallet height
    /// rose during the wait.
    private static let fullScanMovedKey = "fullScanMoved"

    private func bindFullWalletSyncProgress(_ wallet: MoneroWallet) {
        wallet.$syncState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                if case .syncingFull = self.hardwareSessionState {
                    if case .syncing(let p, let remaining) = state {
                        self.hardwareSessionState = .syncingFull(progress: p, blocksRemaining: remaining)
                    }
                }
            }
            .store(in: &cancellables)
    }

    /// The hardware sheet's text for a failed send: the status-unknown text
    /// (or the text for a part that went out) when the send may have
    /// reached the network.
    nonisolated static func hardwareSendFailureMessage(_ error: Error, walletError: String) -> String {
        guard sendLeftNothingOnNetwork(error) else { return sendMayHaveSentMessage(error) }
        return String(localized: "Send failed: \(walletError.isEmpty ? error.localizedDescription : walletError)")
    }

    private func failSessionAndRestoreView(message: String, viewKeys: (walletId: UUID, address: String, viewKey: String),
                                           lockCount openLockCount: Int, mayHaveSent: Bool = false) async {
        DiagnosticLog.shared.log("Trezor session failed: \(message)")
        hardwareSessionState = .tearingDown
        do {
            try await restartViewWallet(viewKeys, lockCount: openLockCount)
        } catch {
            TrezorLog.log("[Session] could not restore VIEW after failure: %@", error.localizedDescription)
        }
        lastHardwareSessionOutcome = .failed(message: message, mayHaveSent: mayHaveSent)
        hardwareSessionState = hardwareSessionCancelled ? .idle : .failed(message: message)
    }

    /// The sheet's Cancel took effect and FULL is stopped: the view wallet
    /// starts again. The state stays idle, since the sheet is gone.
    private func endCancelledSession(viewKeys: (walletId: UUID, address: String, viewKey: String), lockCount openLockCount: Int) async {
        TrezorLog.log("[Session] cancelled, restoring VIEW")
        DiagnosticLog.shared.log("Trezor session cancelled")
        hardwareSessionState = .tearingDown
        do {
            try await restartViewWallet(viewKeys, lockCount: openLockCount)
        } catch {
            TrezorLog.log("[Session] could not restore VIEW after cancel: %@", error.localizedDescription)
        }
        hardwareSessionState = .idle
    }

    /// Starts the view wallet at the end of a session. After a Cancel the
    /// user is back on the screen the sheet came from, so the screens are
    /// not rebuilt (`walletSessionId` stays).
    private func restartViewWallet(_ viewKeys: (walletId: UUID, address: String, viewKey: String), lockCount openLockCount: Int) async throws {
        let keepScreens = hardwareSessionCancelled
        if keepScreens { sessionBumpedForSwitch = true }
        // A wallet switch that began meanwhile owns the flag until it ends.
        defer { if keepScreens, !isSwitchingWallet { sessionBumpedForSwitch = false } }
        try await startWalletFromViewKey(address: viewKeys.address, viewKey: viewKeys.viewKey,
                                         walletId: viewKeys.walletId, lockCount: openLockCount)
    }

    /// The step a hardware send runs once the Trezor signed, before the
    /// broadcast: a link funding's step (`pendingBroadcastStep`), then the
    /// sheet shows Broadcasting while the node takes the transaction.
    private func broadcastingStep(for address: String) -> MoneroWallet.BeforeBroadcast {
        let linkStep = Self.broadcastStep(pendingBroadcastStep, for: address)
        return { [weak self] prepared in
            // Cancel while the Trezor signed: nothing goes out.
            if self?.hardwareSessionCancelled == true { throw CancellationError() }
            try await linkStep?(prepared)
            // The same for a Cancel during the link's step. This is the
            // last point where Cancel stops the send.
            if self?.hardwareSessionCancelled == true { throw CancellationError() }
            self?.hardwareSentAmount = SendReviewFee.xmr(prepared.amount)
            self?.hardwareSendReachedBroadcast = true
            self?.hardwareSessionState = .broadcasting
        }
    }

    // MARK: - Hardware tx snapshot

    /// Makes a hardware snapshot folder and keeps it out of device backups,
    /// as MoneroKit does with its wallet folder: the files hold a wallet's
    /// balance and transactions. The flag is on the folder, so the atomic
    /// writes that replace the files inside do not drop it. Best effort: a
    /// snapshot must still save when the flag cannot be set.
    nonisolated static func prepareSnapshotFolder(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var folder = folder
        try? folder.setResourceValues(values)
    }

    private func hardwareTxSnapshotURL(for walletId: UUID) -> URL? {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return appSupport
            .appendingPathComponent("MoneroOne", isDirectory: true)
            .appendingPathComponent("HardwareTxSnapshots", isDirectory: true)
            .appendingPathComponent("\(walletId.uuidString).json")
    }

    private func saveHardwareTxSnapshot(_ txs: [MoneroTransaction], walletId: UUID) {
        guard let url = hardwareTxSnapshotURL(for: walletId) else { return }
        Self.prepareSnapshotFolder(url.deletingLastPathComponent())
        let codable = txs.map { MoneroTransactionSnapshot(from: $0) }
        if let data = try? JSONEncoder().encode(codable) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func loadHardwareTxSnapshot(walletId: UUID) -> [MoneroTransaction] {
        guard let url = hardwareTxSnapshotURL(for: walletId),
              FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([MoneroTransactionSnapshot].self, from: data) else {
            return []
        }
        return decoded.map { $0.toTransaction() }
    }

    #if DEBUG
    /// Tests: what a hardware session saves for `walletId`.
    func saveHardwareSnapshotsForTesting(walletId: UUID, balance: Decimal, transactions: [MoneroTransaction]) {
        saveHardwareBalanceSnapshot(walletId: walletId, balance: balance, unlocked: balance, viewBaseline: 0, viewUnlockedBaseline: 0)
        saveHardwareTxSnapshot(transactions, walletId: walletId)
    }
    #endif

    /// VIEW's live tx merged with the hardware snapshot's tx list.
    /// Snapshot entries override VIEW entries by tx hash. Sorted
    /// by timestamp descending. Used by transaction-list UI for
    /// hardware wallets so outgoing tx survive between sessions.
    ///
    /// Self-send wrinkle: wallet2 returns *both* the outgoing and
    /// the incoming (change UTXO) records for the same tx hash —
    /// a self-send shows up twice in `get_transfers`. A naive
    /// last-write-wins by hash silently kept whichever record
    /// happened to come last in the source array, so the change
    /// UTXO would mask the actual send and the row rendered as
    /// "Received +0.0001" instead of "Sent -0.001". Prefer
    /// outgoing on collision so the user sees the send.
    var mergedTransactions: [MoneroTransaction] {
        guard isHardwareWallet, let walletId = activeWallet?.id else {
            return transactions
        }
        let snapshot = loadHardwareTxSnapshot(walletId: walletId)
        if snapshot.isEmpty { return transactions }

        // Build a quick lookup of VIEW's view of each hash so we
        // can rescue a blockHeight that's missing on the snapshot
        // side. When a send is broadcast, its snapshot row is
        // captured before the tx confirms — `info.blockHeight` is
        // 0 / nil at that moment, so the snapshot can't compute
        // live confirmations and the row stays at 0 forever (until
        // the next hardware session re-snapshots with the
        // now-confirmed block height). But VIEW *can* see the
        // change UTXO from the same tx with a real blockHeight
        // once it's mined, and that's the same on-chain block.
        // Borrow it.
        var viewBlockHeightByHash: [String: UInt64] = [:]
        for tx in transactions {
            if let height = tx.blockHeight, height > 0 {
                viewBlockHeightByHash[tx.id] = height
            }
        }

        // Recompute confirmations against the live daemon height
        // for any snapshot row that has (or can borrow) a
        // `blockHeight`. VIEW's incoming rows are already kept
        // current by the live `transactions` publisher, so they
        // don't need this treatment.
        let liveDaemonHeight = daemonHeight
        let refreshedSnapshot: [MoneroTransaction] = snapshot.map { tx in
            let effectiveHeight = tx.blockHeight ?? viewBlockHeightByHash[tx.id]
            guard let blockHeight = effectiveHeight,
                  liveDaemonHeight >= blockHeight else {
                return tx
            }
            let confirmations = Int(liveDaemonHeight - blockHeight) + 1
            return MoneroTransaction(
                id: tx.id,
                type: tx.type,
                amount: tx.amount,
                fee: tx.fee,
                address: tx.address,
                timestamp: tx.timestamp,
                confirmations: confirmations,
                status: tx.status,
                memo: tx.memo,
                blockHeight: blockHeight,
                destinations: tx.destinations,
                subaddressIndex: tx.subaddressIndex
            )
        }

        return Self.mergedByHash(transactions, refreshedSnapshot)
    }

    /// VIEW's transactions and the snapshot's as one list, one record
    /// per hash, newest first.
    static func mergedByHash(_ view: [MoneroTransaction], _ snapshot: [MoneroTransaction]) -> [MoneroTransaction] {
        var byHash: [String: MoneroTransaction] = [:]
        for tx in view + snapshot {
            if let existing = byHash[tx.id] {
                // Outgoing wins over incoming for the same hash —
                // it's the same on-chain transaction, and the
                // outgoing entry is the one that reflects what
                // the user actually did.
                if existing.type == .outgoing { continue }
                if tx.type == .outgoing { byHash[tx.id] = tx; continue }
            }
            byHash[tx.id] = tx
        }
        return byHash.values.sorted { $0.timestamp > $1.timestamp }
    }

    // MARK: - Balance history

    /// Balance history from the transactions already in memory. Those
    /// are only the newest 100, so a longer history is known back to the
    /// oldest of them; `balanceLedger()` loads the rest.
    var recentBalanceLedger: BalanceLedger {
        let hardware = isHardwareWallet
        var snapshot: [MoneroTransaction] = []
        if hardware, let walletId = activeWallet?.id {
            snapshot = loadHardwareTxSnapshot(walletId: walletId)
        }
        return BalanceLedger(
            balance: displayBalance,
            transactions: hardware ? Self.mergedByHash(transactions, snapshot) : transactions,
            countsPendingIncoming: hardware,
            knownSince: [transactions, snapshot].compactMap { Self.coverageStart(of: $0) }.max()
        )
    }

    /// Balance history from every transaction the wallet has, for the
    /// portfolio chart.
    func balanceLedger() async -> BalanceLedger {
        guard let wallet = moneroWallet else { return recentBalanceLedger }
        let all = await wallet.fetchAllTransactions()
        // A wallet switch while loading: the list belongs to the old one.
        guard moneroWallet === wallet else { return recentBalanceLedger }
        guard isHardwareWallet, let walletId = activeWallet?.id else {
            return BalanceLedger(balance: displayBalance, transactions: all, countsPendingIncoming: false)
        }
        // The sends live in the snapshot, which keeps only the newest ones.
        let snapshot = loadHardwareTxSnapshot(walletId: walletId)
        return BalanceLedger(
            balance: displayBalance,
            transactions: Self.mergedByHash(all, snapshot),
            countsPendingIncoming: true,
            knownSince: Self.coverageStart(of: snapshot)
        )
    }

    /// Where a newest-first list stops being complete: its oldest entry
    /// when it holds as many as the fetch limit, else nil.
    private static func coverageStart(of list: [MoneroTransaction]) -> Date? {
        guard list.count >= MoneroWallet.recentTransactionLimit else { return nil }
        return list.map(\.timestamp).min()
    }

    // MARK: - Hardware balance snapshot

    private struct HardwareBalanceSnapshot: Codable {
        let balance: Decimal           // FULL's true spendable at snapshot time
        let unlocked: Decimal          // FULL's unlocked at snapshot time
        // Optional so snapshots saved before these fields existed
        // still decode — without optional, a missing field would
        // throw at decode and `loadHardwareBalanceSnapshot` would
        // return nil, which is what was flipping the balance back
        // to VIEW's inflated raw value.
        let viewBaseline: Decimal?     // VIEW's balance at session start
        let viewUnlockedBaseline: Decimal?  // VIEW's unlocked at session start
        let savedAt: Date
    }

    private func hardwareBalanceSnapshotURL(for walletId: UUID) -> URL? {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return appSupport
            .appendingPathComponent("MoneroOne", isDirectory: true)
            .appendingPathComponent("HardwareBalanceSnapshots", isDirectory: true)
            .appendingPathComponent("\(walletId.uuidString).json")
    }

    private func saveHardwareBalanceSnapshot(
        walletId: UUID,
        balance: Decimal,
        unlocked: Decimal,
        viewBaseline: Decimal,
        viewUnlockedBaseline: Decimal
    ) {
        guard let url = hardwareBalanceSnapshotURL(for: walletId) else { return }
        Self.prepareSnapshotFolder(url.deletingLastPathComponent())
        let snap = HardwareBalanceSnapshot(
            balance: balance,
            unlocked: unlocked,
            viewBaseline: viewBaseline,
            viewUnlockedBaseline: viewUnlockedBaseline,
            savedAt: Date()
        )
        if let data = try? JSONEncoder().encode(snap) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func loadHardwareBalanceSnapshot(walletId: UUID) -> HardwareBalanceSnapshot? {
        guard let url = hardwareBalanceSnapshotURL(for: walletId),
              FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(HardwareBalanceSnapshot.self, from: data)
    }

    /// Display balance for the active wallet. For hardware wallets
    /// this prefers the FULL-cache snapshot (true spendable after
    /// key-image sync) over VIEW's value (lifetime received,
    /// monotonically inflating because watch-only can't see spends).
    ///
    /// To show fresh deposits between hardware sessions, we add the
    /// amount of any VIEW-detected incoming tx whose hash is NOT in
    /// the snapshot's tx list. The hash filter is critical for
    /// self-sends: the change UTXO from an outgoing tx is the same
    /// on-chain transaction as the send (same hash), so VIEW
    /// reports it as type=incoming with the snapshot's outgoing
    /// hash — filtering by hash naturally excludes it (it's
    /// already accounted for in snap.balance, which FULL computed
    /// after the send). Only truly new incoming from an external
    /// sender shows up with a hash not in the snapshot.
    ///
    /// The previous baseline-delta approach (`current - baseline`)
    /// double-counted the change UTXO and produced VIEW-inflated
    /// numbers after a self-send.
    var displayBalance: Decimal {
        hardwareAwareBalance(viewBalance: balance, viewTransactions: transactions)
    }

    /// `displayBalance` from the given values of the view wallet. The saved
    /// balance of the wallet list reads the live wallet through this, not
    /// the manager's mirrors.
    private func hardwareAwareBalance(viewBalance balance: Decimal, viewTransactions transactions: [MoneroTransaction]) -> Decimal {
        guard isHardwareWallet else { return balance }
        guard let walletId = activeWallet?.id else {
            #if DEBUG
            TrezorLog.log("[displayBalance] fallback (no activeWallet) → raw=%@", "\(balance)")
            #endif
            return balance
        }
        guard let snap = loadHardwareBalanceSnapshot(walletId: walletId) else {
            #if DEBUG
            TrezorLog.log("[displayBalance] fallback (no snapshot for %@) → raw=%@", walletId.uuidString, "\(balance)")
            #endif
            return balance
        }
        let snapshotHashes = Set(loadHardwareTxSnapshot(walletId: walletId).map { $0.id })
        let newIncoming = transactions
            .filter { $0.type == .incoming && !snapshotHashes.contains($0.id) }
            .reduce(Decimal(0)) { $0 + $1.amount }
        return snap.balance + newIncoming
    }

    var displayUnlockedBalance: Decimal {
        guard isHardwareWallet else { return unlockedBalance }
        guard let walletId = activeWallet?.id,
              let snap = loadHardwareBalanceSnapshot(walletId: walletId) else {
            return unlockedBalance
        }
        let snapshotHashes = Set(loadHardwareTxSnapshot(walletId: walletId).map { $0.id })
        // For unlocked, only count new-incoming txs that are
        // confirmed enough to be spendable. Conservative cutoff:
        // 10 confirmations (wallet2's default unlock window for
        // recent outputs). Anything fewer stays in "locked" until
        // the chain confirms it.
        let liveHeight = daemonHeight
        let confirmedNewIncoming = transactions
            .filter { tx in
                guard tx.type == .incoming, !snapshotHashes.contains(tx.id) else { return false }
                guard let blockHeight = tx.blockHeight, blockHeight > 0, liveHeight >= blockHeight else { return false }
                return Int(liveHeight - blockHeight) >= 9  // 10 confirmations including the block
            }
            .reduce(Decimal(0)) { $0 + $1.amount }
        return snap.unlocked + confirmedNewIncoming
    }

    /// A new session means a wallet just started (unlock, switch, or the add
    /// flow finishing). `ContentView` rebuilds its tree on this id, so the Add
    /// Wallet cover's `onDismiss` never runs in that case; reset its path here
    /// or the next "Add Wallet" would open straight on the last step.
    @Published private(set) var walletSessionId = UUID() {
        didSet { addWalletPath = [] }
    }
    /// True from phase 1 of a wallet switch until phase 2 finishes. The
    /// switcher ignores row taps meanwhile: a second switch on top of one
    /// still starting rebuilt the tree again and the list flickered open
    /// and shut.
    @Published private(set) var isSwitchingWallet = false
    /// The target of the newest switch that phase 1 started. Phase 2 of an
    /// older switch leaves `isSwitchingWallet` on.
    private var newestSwitchTargetId: UUID?
    /// Phase 1 of a switch already rebuilt the tree for the target wallet;
    /// the start path that follows must not rebuild it a second time.
    private var sessionBumpedForSwitch = false
    /// Set while the active wallet starts again after a payment-link check:
    /// its history stays on screen until the restarted wallet loads it.
    private var historyHeldForWalletId: UUID?
    /// Set while the active wallet starts again after a payment-link check
    /// that found it synced. "Synced" stays on screen until the restarted
    /// wallet is synced again, fails, or a minute passes: each check stops
    /// and starts the wallet, and its connection steps are not news.
    private var syncedHeldForWalletId: UUID?
    private var syncedHoldTimeout: Task<Void, Never>?
    private var isHoldingSynced: Bool {
        syncedHeldForWalletId != nil && syncedHeldForWalletId == activeWallet?.id && syncState == .synced
    }

    private func bumpSessionUnlessSwitching() {
        if sessionBumpedForSwitch {
            sessionBumpedForSwitch = false
        } else {
            walletSessionId = UUID()
        }
    }

    /// True while the Add Wallet sheet is presented over an unlocked session.
    /// The scenePhase handler consults this to skip auto-lock when the user
    /// briefly leaves the app to copy a seed or view key from a password
    /// manager — otherwise the lock dismisses the whole sheet tree and the
    /// user loses any partially-entered input.
    @Published var addWalletSheetPresented: Bool = false

    /// Navigation path for the Add Wallet flow. Hoisted out of `AddWalletView`
    /// because iOS tears down the sheet's view tree when snapshotting for the
    /// app switcher, which wipes any local NavigationStack path and kicks the
    /// user back to the first step. Reset to empty when the sheet dismisses
    /// for real (via `onDismiss`), not on the snapshot rebuild.
    @Published var addWalletPath: [AddWalletDestination] = []

    /// Persistent TrezorManager — outlives PairTrezorView and any
    /// TrezorSession reconnect. SwiftUI rebuilds the navigation stack
    /// during sheet snapshots / app-switcher previews; a per-view
    /// `@StateObject` here would tear down the bridge HTTP server
    /// every rebuild and the next instantiation would fail to bind
    /// port 21325 because the prior `NWListener` hadn't released
    /// the address. Hoisting it here also lets TrezorSession reuse
    /// the same connection state for reconnect flows without a
    /// fresh BLE scan.
    lazy var trezorManager: TrezorManager = {
        let manager = TrezorManager()
        // Drive the BalanceCard "connected" pill from raw BLE/THP
        // state so the indicator lights up any time we have a live
        // link to the device — including during the pair-only flow
        // and during the active session itself, not only inside the
        // 300s warm-window that follows a successful session.
        manager.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                let warm: Bool
                switch state {
                case .connected, .allocatingTHP, .handshaking, .pairing, .bridgeRunning:
                    warm = true
                case .idle, .scanning, .connecting, .error:
                    warm = false
                }
                if self.isHardwareDeviceWarm != warm {
                    TrezorLog.log("[WM] warm pill → %@ (state=%@)",
                                  warm ? "LIVE" : "idle",
                                  String(describing: state))
                }
                self.isHardwareDeviceWarm = warm
            }
            .store(in: &self.trezorStateCancellables)
        return manager
    }()

    /// Lifetime-scoped subscription bag for `trezorManager.$state`.
    /// Kept separate from `cancellables` because that set gets
    /// `removeAll()`'d on every wallet swap / hardware session
    /// boundary — wiping it would silently disable the connection
    /// indicator after the first session.
    private var trezorStateCancellables = Set<AnyCancellable>()

    enum AddWalletDestination: Hashable {
        case createWallet
        case restorePicker
        case restoreSeed
        case restoreViewKey
        case pairTrezor
    }

    // Send prefill properties (for donation flow)
    @Published var prefillSendAddress: String?
    @Published var prefillSendAmount: String?
    @Published var shouldShowSendView: Bool = false

    /// A `monero:` link another app opened us with, held until Send is done
    /// with it. `lock()` keeps it, so a link that wakes a locked app opens
    /// Send once the PIN is in. See `openPaymentLink(_:)`.
    @Published var pendingPaymentRequest: PaymentRequest?
    /// Why the last `monero:` link was refused; the app root shows it, or
    /// Send while Send is open.
    @Published var paymentLinkError: String?
    /// True while Send is on screen. The root then leaves a refused link's
    /// alert to Send: presenting it from the root closes the Send sheet.
    @Published var isSendFlowPresented = false

    // Connection progress tracking
    @Published var connectionStage: ConnectionStage = .noNetwork
    @Published var daemonHeight: UInt64 = 0
    @Published var walletHeight: UInt64 = 0 { didSet { endOnionRetriesAfterSuccess() } }
    @Published var restoreHeight: UInt64 = 0
    @Published var connectionElapsedSeconds: Int = 0
    private var nodeReachable: Bool? = nil  // nil = not tested, true/false = result
    private var networkMonitorCancellable: AnyCancellable?
    private var connectionTimer: Timer?
    private var connectionStartTime: Date?
    private var reachabilityRetryTask: Task<Void, Never>?
    private(set) var restartTask: Task<Void, Never>?
    /// A node, login or proxy change came in during a wallet switch. The
    /// switch restarts the wallet when it ends.
    private var restartAfterSwitch = false
    /// Goes up at each lock. An unlock, a wallet switch and a Trezor session
    /// read it before they open a wallet. If it changed during the open, a
    /// lock came in: the open stops its wallet and the app stays locked.
    private var lockCount = 0
    /// Wallet opens that have not ended. An unlock waits for them. An open
    /// that a lock ended can still be stopping a kit of the same wallet,
    /// which shares that wallet's GRDB store. And KitManager keeps only one
    /// waiting kit: a second one makes the first obsolete, and that wallet
    /// then stays on "Connecting".
    private var opensInFlight = 0
    private var openWaiters: [CheckedContinuation<Void, Never>] = []
    #if DEBUG
    /// Tests set this so a restart opens a wallet without wallet2 or a node.
    var openRestartedWalletForTesting: (@MainActor (RestartKeys) async throws -> MoneroWallet)?
    /// Tests set this so an unlock, a switch or a Trezor session opens a
    /// wallet without wallet2 or a node. It gets the ID of the wallet.
    var openWalletForTesting: (@MainActor (UUID?) async throws -> MoneroWallet)?
    /// Tests set this so a Trezor session opens its FULL wallet without
    /// wallet2 or a device. It gets the FULL wallet's cache id.
    var openFullWalletForTesting: (@MainActor (String) async throws -> MoneroWallet)?
    /// Tests set this so a Trezor session's FULL sync wait ends in seconds.
    var fullSyncTimeoutForTesting: TimeInterval?
    #endif
    private var reachabilityRetryCount: Int = 0
    private var currentReachabilityTask: URLSessionDataTask?
    private var lastSyncPublish: Double = 0
    private var lastHeightPublish: Double = 0
    private var errorDebounceTask: Task<Void, Never>?

    /// URLSession that accepts all certificates (matches NodeManager behavior)
    /// Nodes with self-signed certs pass the settings latency test, so the wallet
    /// reachability test must also accept them to avoid a stuck "Reaching node..." state.
    /// Both sessions follow the Tor setting.
    private let reachabilitySession = TorURLSession(configuration: {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        return config
    }, delegate: AllCertsTrustDelegate.shared)

    /// URLSession with standard TLS validation — used for diagnostic comparison.
    /// If this fails but reachabilitySession succeeds, the node has a cert issue
    /// that wallet2 C++ will also fail on.
    private let strictTLSSession = TorURLSession(configuration: {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        return config
    })

    enum SyncState: Equatable {
        case idle
        case connecting
        case syncing(progress: Double, remaining: Int?)
        case synced
        case error(String)
    }


    /// Seed type for wallet creation/restoration
    enum SeedType: String, CaseIterable {
        case polyseed = "polyseed"  // 16 words with embedded birthday
        case bip39 = "bip39"        // 24 words (standard)
        case legacy = "legacy"      // 25 words (old Monero format)

        var wordCount: Int {
            switch self {
            case .polyseed: return 16
            case .bip39: return 24
            case .legacy: return 25
            }
        }

        /// Detect seed type from word count
        static func detect(from wordCount: Int) -> SeedType? {
            switch wordCount {
            case 16: return .polyseed
            case 24: return .bip39
            case 25: return .legacy
            default: return nil
            }
        }
    }

    // MARK: - Network Type
    var isTestnet: Bool {
        UserDefaults.standard.bool(forKey: "isTestnet")
    }

    var networkType: MoneroKit.NetworkType {
        isTestnet ? .testnet : .mainnet
    }

    /// Network-specific prefix for UserDefaults keys to keep testnet/mainnet data separate
    private var networkPrefix: String {
        isTestnet ? "testnet_" : "mainnet_"
    }

    // MARK: - Private
    private let keychain = KeychainStorage()
    private let walletStore = WalletStore()
    /// Internal access only — exposed via `internal` so the
    /// `HardwareSessionSheet` (sibling app target) can read the running
    /// wallet for blob export during sidecar swaps. Setters stay
    /// privileged to this type.
    internal private(set) var moneroWallet: MoneroWallet? {
        didSet {
            // A wallet that opened while the Tor route changed restarts on
            // the new route.
            if moneroWallet != nil {
                Task { @MainActor [weak self] in self?.restartIfTorRouteChanged() }
            }
        }
    }
    /// Watches the Tor route; see `restartIfTorRouteChanged`.
    private var torRouteObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()
    /// The seed in memory, with the wallet it was read for.
    private var heldSeed: (walletId: UUID, words: [String])?
    /// The open wallet's seed. Nil when the seed in memory is another
    /// wallet's: Add Wallet makes the new wallet the open one before its
    /// own seed is read, and a restart or a Reset Sync Data in that time
    /// must not open the previous wallet under the new one.
    private var currentSeed: [String]? {
        heldSeed?.walletId == activeWallet?.id ? heldSeed?.words : nil
    }
    /// The wallet that `moneroWallet` was opened for.
    private var liveWalletId: UUID?
    /// The running wallet when it is the open wallet's own. The seed and
    /// key readers use it, so they never give another wallet's words or
    /// view key under the open wallet's name.
    private var openWalletsLiveWallet: MoneroWallet? {
        liveWalletId == activeWallet?.id ? moneroWallet : nil
    }
    /// Cached PIN for the active session. Internal so the hardware
    /// session sheet can re-unlock the primary wallet after a sidecar
    /// teardown without prompting the user again — the user already
    /// authenticated when they unlocked the app.
    internal private(set) var currentPin: String?
    #if DEBUG
    /// Tests set the session PIN without the Keychain.
    func setCurrentPinForTesting(_ pin: String?) {
        currentPin = pin
    }

    /// Tests hold a widget save here: it has left the main thread and has
    /// not written the file yet.
    var widgetSaveHoldForTesting: (@Sendable () -> Void)?
    /// Tests set what a hardware session signed.
    func setHardwareSentAmountForTesting(_ amount: Decimal?) {
        hardwareSentAmount = amount
    }
    #endif
    private var isRefreshing = false
    private var widgetReloadTask: Task<Void, Never>?
    /// Counts the removals of the widgets' wallet, for any thread. A widget
    /// save compares it before it writes.
    private let widgetWalletRemovals = OSAllocatedUnfairLock(initialState: 0)
    /// Index of the subaddress that receive-address rotation or New Address
    /// just derived and selected; cleared once the kit lists it. See
    /// `reconcileReceiveAddress`.
    private var pendingRotatedIndex: Int?

    /// The gate that the wallet saves ask. Tests replace it.
    var saveGate: ProtectedData = .shared

    /// No wallet is saved while the stores are not confirmed readable (the
    /// process started before the first unlock after a restart). The list
    /// in memory can then be empty while wallets are stored: a save would
    /// add a wallet a second time, or replace the stored list. The gate is
    /// asked once more first; when it opens, the stored list loads. Stored
    /// list data that does not decode stops the save too. So does a stored
    /// list that loads at this ask: the flow began on Welcome while the
    /// phone held wallets.
    private func requireReadableStores() throws {
        let listWasEmpty = wallets.isEmpty
        saveGate.recheck()
        guard saveGate.isAvailable, walletStore.canSaveList else { throw WalletError.saveFailed }
        if listWasEmpty, !wallets.isEmpty { throw WalletError.saveFailed }
    }

    // MARK: - Init

    init() {
        checkForExistingWallet()
        // A save of a wallet's keys that a process kill cut off finishes
        // before the wallets that need a restore are listed. (Before the
        // first unlock it waits for `whenAvailable` below.)
        keychain.settlePinChange()
        refreshWalletsNeedingRestore()
        // The sweep and the re-key pass wait while the phone was not
        // unlocked since its restart: the wallet list then reads as empty
        // and the Keychain is shut (`ProtectedData`). On a normal launch
        // they run here, at once.
        ProtectedData.shared.whenAvailable { [weak self] late in
            guard let self else { return }
            // A Change PIN that a process kill cut off: finish it before
            // the lock screen asks for a PIN.
            self.keychain.settlePinChange()
            if late { self.reloadWalletListAfterFirstUnlock() }
            self.cleanOrphanedWalletCaches()
            // After the sweep: re-key the wallet files that are left, in the
            // background (`WalletFileRekeyPass`).
            WalletFileRekeyPass.shared.start(first: self.activeWallet?.derivedWalletId)
        }
        observeTorRoute()
    }

    /// The process started before the first unlock after a restart, so the
    /// wallet list read as empty. Reads it again now that it can be read.
    /// Internal for tests.
    func reloadWalletListAfterFirstUnlock() {
        guard wallets.isEmpty, !isUnlocked else { return }
        checkForExistingWallet()
        refreshWalletsNeedingRestore()
        // Welcome showed meanwhile, and a PIN step of Create or Restore can
        // have set the lock screen's PIN length. The stored wallets keep the
        // length of their own PIN (`UnlockView`).
        if !wallets.isEmpty, let length = keychain.getPinLength() {
            UserDefaults.standard.set(length, forKey: "preferredPINLength")
        }
    }

    // MARK: - Tor route

    /// Restarts the running wallet after each Tor route change: the Tor
    /// switch, built-in tor becoming ready, and tor stopping. So the wallet
    /// never keeps a connection of the old route.
    private func observeTorRoute() {
        let seen = SeenProxyText(TorNetwork.proxyText())
        torRouteObserver = TorNetwork.observeRouteInputs { [weak self] in
            // Most changes are other UserDefaults writes: only a new route
            // goes to the main actor.
            guard seen.update(TorNetwork.proxyText()) else { return }
            Task { @MainActor in self?.restartIfTorRouteChanged() }
        }
    }

    /// Restarts the wallet when it connects with another proxy than the
    /// Tor route gives now. Internal for tests.
    func restartIfTorRouteChanged() {
        guard let used = moneroWallet?.proxyText else { return }
        let now = TorNetwork.proxyText()
        guard used != now else { return }
        let state = now.isEmpty ? "Tor off" : (now == TorNetwork.notReadyProxyText ? "tor not ready" : "tor ready")
        DiagnosticLog.shared.log("Tor route changed (\(state)), restarting the wallet")
        restartForNodeChange()
    }

    private final class SeenProxyText: @unchecked Sendable {
        private let lock = NSLock()
        private var text: String
        init(_ text: String) { self.text = text }
        /// True when `new` differs from the last text.
        func update(_ new: String) -> Bool {
            lock.withLock {
                defer { text = new }
                return text != new
            }
        }
    }

    // MARK: - Wallets needing restore

    /// Re-reads which wallets lack their keychain items: a few attribute-only
    /// keychain queries per wallet, no secrets read. While locked, a wallet
    /// that still has its keys becomes active in place of one that does not,
    /// so the PIN screen unlocks as usual and the others show "Needs restore".
    func refreshWalletsNeedingRestore() {
        let missing = Set(wallets.filter {
            keychain.walletKeysMissing(walletId: $0.id, holdsSeed: !$0.isViewOnly)
        }.map(\.id))
        if missing != walletsNeedingRestore {
            walletsNeedingRestore = missing
        }
        guard !isUnlocked,
              let active = activeWallet, missing.contains(active.id),
              let usable = wallets.first(where: { !missing.contains($0.id) })
        else { return }
        activeWallet = usable
        walletStore.setActiveWalletId(usable.id)
    }

    /// Sweep wallet2 cache directories that don't match any registered
    /// `WalletInfo`. Two main sources of orphans:
    ///   - Cancelled Trezor pair attempts leave a transient TREZOR-bound
    ///     sidecar at `MoneroKit/<tempWalletId>/...` with no WalletInfo.
    ///   - `deleteWallet(id:)` removes the WalletInfo + keychain entry
    ///     but doesn't yet remove the on-disk cache.
    /// Either way, the rule is the same: any subdir under
    /// `Application Support/MoneroKit/` whose name doesn't match a
    /// known `derivedWalletId` or `deviceWalletId` is dead weight and
    /// gets removed at app launch.
    /// Delete the on-disk MoneroKit cache directory for one wallet id.
    /// Only for caches that are rebuildable at the call site (a device-bound
    /// FULL cache with the device connected) — for seeded wallets this
    /// destroys per-tx keys that a rescan cannot recover.
    private func wipeWalletCache(walletId: String) {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let dir = appSupport.appendingPathComponent("MoneroKit").appendingPathComponent(walletId)
        try? fm.removeItem(at: dir)
        keychain.deleteWalletFilePassword(cacheId: walletId, folder: dir)
    }

    /// True when a MoneroKit cache folder is on disk for this wallet id.
    nonisolated static func walletCacheExists(walletId: String) -> Bool {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return true }
        return FileManager.default.fileExists(atPath: appSupport.appendingPathComponent("MoneroKit").appendingPathComponent(walletId).path)
    }

    private func cleanOrphanedWalletCaches() {
        guard let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let knownIds: Set<String> = Set(wallets.flatMap { wallet -> [String] in
            [wallet.derivedWalletId, wallet.deviceWalletId].compactMap { $0 }
        })
        let allIdsKnown = wallets.allSatisfy { $0.derivedWalletId != nil || $0.deviceWalletId != nil }
        let keychain = self.keychain
        Self.sweepOrphanedWalletCaches(
            in: appSupportURL.appendingPathComponent("MoneroKit"),
            knownIds: knownIds,
            allWalletIdsKnown: allIdsKnown,
            allowed: Self.launchSweepAllowed(
                protectedDataAvailable: ProtectedData.shared.isAvailable,
                walletCount: wallets.count,
                savedListIsEmpty: walletStore.savedListIsEmpty
            ),
            deletePassword: { keychain.deleteWalletFilePassword(cacheId: $0, folder: $1) }
        )
    }

    /// May the launch sweep delete folders at all?
    /// - Never while protected data is not available (the phone was not
    ///   unlocked since its restart): the wallet list then reads as empty,
    ///   and every folder would look like an orphan.
    /// - With no wallet in the list, only when the saved list itself reads
    ///   back as empty (the user removed the last wallet, or ran Remove
    ///   All). A list that is not saved or does not read also loads as
    ///   empty, and then the folders may belong to live wallets.
    nonisolated static func launchSweepAllowed(protectedDataAvailable: Bool, walletCount: Int, savedListIsEmpty: Bool) -> Bool {
        guard protectedDataAvailable else { return false }
        return walletCount > 0 || savedListIsEmpty
    }

    /// The launch sweep on `moneroKitDir`. Deletes each orphan folder and
    /// its wallet-file password, and returns the names. With `allowed`
    /// false it touches nothing.
    @discardableResult
    nonisolated static func sweepOrphanedWalletCaches(
        in moneroKitDir: URL,
        knownIds: Set<String>,
        allWalletIdsKnown: Bool,
        allowed: Bool,
        deletePassword: (_ cacheId: String, _ folder: URL) -> Void
    ) -> [String] {
        guard allowed else { return [] }
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: moneroKitDir.path),
              let entries = try? fileManager.contentsOfDirectory(at: moneroKitDir, includingPropertiesForKeys: nil) else { return [] }
        let doomed = orphanedCacheDirNames(
            entries: entries.map(\.lastPathComponent),
            knownIds: knownIds,
            allWalletIdsKnown: allWalletIdsKnown
        )
        for name in doomed {
            let dir = moneroKitDir.appendingPathComponent(name)
            try? fileManager.removeItem(at: dir)
            deletePassword(name, dir)
        }
        return doomed
    }

    /// Pure decision core of the launch-time cache sweep, extracted so unit
    /// tests can pin its behavior. Returns directory names safe to delete.
    ///
    /// Rules, each protecting a real failure mode:
    /// - `allWalletIdsKnown == false` → sweep nothing. A legacy WalletInfo
    ///   without ids (populated lazily at first unlock, AFTER this sweep)
    ///   has a live cache dir we can't recognize; deleting it forces a full
    ///   re-sync and permanently destroys its wallet2-cached tx keys.
    /// - Names in `knownIds` are live wallets — keep.
    /// - Only 32-char hex names are candidates: dotfiles and future format
    ///   changes (e.g. shared metadata dirs) must survive.
    nonisolated static func orphanedCacheDirNames(entries: [String], knownIds: Set<String>, allWalletIdsKnown: Bool) -> [String] {
        guard allWalletIdsKnown else { return [] }
        return entries.filter { name in
            guard !knownIds.contains(name) else { return false }
            guard name.count == 32, name.allSatisfy({ $0.isHexDigit }) else { return false }
            return true
        }
    }

    private func checkForExistingWallet() {
        var loaded = walletStore.loadWallets()

        // Migration: single-wallet → multi-wallet. Not while the Keychain
        // and UserDefaults cannot be read (`ProtectedData`).
        if loaded.isEmpty && ProtectedData.shared.isAvailable && keychain.hasSeed() {
            loaded = migrateFromSingleWallet()
        }

        // One-time scrub of legacy global keychain entries for installs that
        // migrated before the wipe-on-migrate fix shipped. Idempotent and
        // guarded by its own flag so it runs exactly once per install.
        if !loaded.isEmpty && !UserDefaults.standard.bool(forKey: "one.monero.legacyKeychainWiped") {
            keychain.wipeLegacyGlobalSeedEntries()
            UserDefaults.standard.set(true, forKey: "one.monero.legacyKeychainWiped")
        }

        self.wallets = loaded

        if let activeId = walletStore.activeWalletId,
           let active = loaded.first(where: { $0.id == activeId }) {
            self.activeWallet = active
        } else if let first = loaded.first {
            self.activeWallet = first
            walletStore.setActiveWalletId(first.id)
        }
    }

    /// One-time migration from legacy single-wallet storage to multi-wallet
    private func migrateFromSingleWallet() -> [WalletInfo] {
        let seedTypeRaw = UserDefaults.standard.string(forKey: "\(networkPrefix)seedType") ?? "polyseed"
        let restoreH = UInt64(UserDefaults.standard.integer(forKey: "\(networkPrefix)restoreHeight"))
        let resetCount = UserDefaults.standard.integer(forKey: "\(networkPrefix)syncResetCount")
        let subaddrIndices = UserDefaults.standard.array(forKey: "\(networkPrefix)userCreatedSubaddressIndices") as? [Int] ?? []

        let source = (try? WalletSource(rawString: seedTypeRaw)) ?? .seed(.polyseed)

        let walletId = UUID()
        let info = WalletInfo(
            id: walletId,
            name: String(localized: "Personal Wallet", comment: "Default name of a wallet migrated from an older version"),
            source: source,
            createdAt: Date(),
            restoreHeight: restoreH,
            syncResetCount: resetCount,
            userCreatedSubaddressIndices: subaddrIndices,
            cachedPrimaryAddress: nil,
            cachedBalance: nil
        )

        // Copy keychain data from legacy keys to wallet-ID-scoped keys
        let legacyPrefix = "one.monero.MoneroOne.\(isTestnet ? "testnet" : "mainnet")"
        let newPrefix = info.keychainPrefix
        keychain.copyKeychainData(fromAccount: "\(legacyPrefix).seed", toAccount: "\(newPrefix).seed")
        keychain.copyKeychainData(fromAccount: "\(legacyPrefix).pinhash", toAccount: "\(newPrefix).pinhash")
        keychain.copyKeychainData(fromAccount: "\(legacyPrefix).salt", toAccount: "\(newPrefix).salt")

        // Wipe the originals — leaving them in place means the legacy seed
        // is still readable from the global slot and the fallback unlock
        // path could silently hand it to a future install with a corrupted
        // WalletInfo list. Wipe both networks since the active one could
        // change before the opposite network's migration runs.
        keychain.wipeLegacyGlobalSeedEntries()
        UserDefaults.standard.set(true, forKey: "one.monero.legacyKeychainWiped")

        walletStore.saveWallets([info])
        walletStore.setActiveWalletId(walletId)
        UserDefaults.standard.set(true, forKey: "one.monero.walletStore.migrated")

        return [info]
    }

    // MARK: - Wallet Creation

    /// Generate a new 16-word Polyseed mnemonic using MoneroKit's native polyseed support
    /// Polyseed includes an embedded wallet birthday for faster restoration
    func generatePolyseed() -> [String] {
        guard let seedPtr = MONERO_Wallet_createPolyseed("English") else {
            #if DEBUG
            print("Polyseed generation failed: null pointer returned")
            #endif
            return []
        }
        let seedString = String(cString: seedPtr)
        // The C shim hands back a heap buffer holding the freshly generated
        // seed phrase in plaintext. It was never freed, so every new wallet
        // left a permanent copy of its own seed in the process heap for a
        // debugger or memory-dump to find. Zero it, then free it.
        let mutableSeedPtr = UnsafeMutablePointer(mutating: seedPtr)
        mutableSeedPtr.update(repeating: 0, count: strlen(seedPtr))
        MONERO_free(mutableSeedPtr)

        let words = seedString.split(separator: " ").map(String.init)

        // Polyseed should always be 16 words
        guard words.count == 16 else {
            #if DEBUG
            print("Polyseed generation failed: expected 16 words, got \(words.count)")
            #endif
            return []
        }

        return words
    }

    /// Generate a new 24-word BIP39 mnemonic using HdWalletKit
    /// This is the standard format, kept for backward compatibility
    func generateBip39Seed() -> [String] {
        do {
            let mnemonic = try Mnemonic.generate(wordCount: .twentyFour, language: .english)
            return mnemonic
        } catch {
            #if DEBUG
            print("BIP39 mnemonic generation failed: \(error)")
            #endif
            return []
        }
    }

    /// Generate a new wallet seed (defaults to Polyseed for new wallets)
    /// - Parameter type: The seed type to generate (defaults to polyseed)
    /// - Returns: Array of seed words
    func generateNewWallet(type: SeedType = .polyseed) -> [String] {
        switch type {
        case .polyseed:
            return generatePolyseed()
        case .bip39, .legacy:
            return generateBip39Seed()
        }
    }

    /// True when `words` are a whole new seed of `type`: 16 Polyseed words
    /// or 24 BIP39 words (what `generateNewWallet` makes for each type),
    /// every word on the list and the checksum right. Create shows and saves
    /// only such words: an empty or broken list would make a wallet that
    /// other phones share (PBKDF2 of "") or that no paper can restore.
    nonisolated static func isUsableNewSeed(_ words: [String], type: SeedType) -> Bool {
        let format: SeedFormat = type == .polyseed ? .polyseed : .bip39
        guard words.count == format.wordCount,
              case .valid(let phrase) = SeedPhraseValidator.validate(words, format: format) else { return false }
        return phrase.words == words
    }

    /// `mnemonic` opens the wallet. `displayMnemonic`: for a wallet with a
    /// passphrase, the words the user wrote down (`mnemonic` is then the
    /// passphrase seed from `SeedPassphraseDerivation.create`).
    func addWallet(name: String, emoji: String = "\u{1F4B0}", mnemonic: [String], pin: String, restoreHeight: UInt64? = nil, displayMnemonic: [String]? = nil) throws {
        // No words, or a blank word, never make a wallet (the kit refuses
        // them too).
        guard !mnemonic.isEmpty, !mnemonic.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw WalletError.invalidMnemonic
        }
        if let displayMnemonic,
           displayMnemonic.isEmpty || displayMnemonic.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            throw WalletError.invalidMnemonic
        }
        try requireReadableStores()
        let seedPhrase = mnemonic.joined(separator: " ")

        // Dedupe on the on-disk wallet ID (SHA-256 of seed+network) rather
        // than the previous PIN-dependent seed comparison. Two wallets with
        // the same seed map to the same wallet2 `.keys` cache file, so we
        // must reject before save to prevent two WalletInfo entries from
        // both pointing at the same on-disk wallet (which would corrupt
        // restore-height, sync state, and make delete-one nuke-both).
        let candidateDerivedId = derivedWalletId(seedPhrase: seedPhrase, syncResetCount: 0)
        try checkForDuplicateSeed(seedPhrase: seedPhrase, derivedId: candidateDerivedId, pin: pin)

        // Persist the currently-active wallet's in-memory balance/address
        // before we swap active to the new wallet. Otherwise the multi-
        // wallet switcher shows a stale (or nil → 0) cachedBalance for
        // the previous wallet until the user locks or switches to and
        // from it. cachedBalance is only written in `lock` and
        // `prepareSwitchToWallet` today, neither of which fires during
        // addWallet.
        cacheActiveWalletData()

        let walletId = UUID()
        let info = WalletInfo(
            id: walletId,
            name: name,
            emoji: emoji,
            source: .seeded(wordCount: mnemonic.count),
            createdAt: Date(),
            restoreHeight: restoreHeight ?? 0,
            syncResetCount: 0,
            userCreatedSubaddressIndices: [],
            cachedPrimaryAddress: nil,
            cachedBalance: nil,
            derivedWalletId: candidateDerivedId,
            hasPassphrase: displayMnemonic != nil
        )

        try keychain.saveSeed(seedPhrase, pin: pin, walletId: walletId, displaySeed: displayMnemonic?.joined(separator: " "))
        walletStore.addWallet(info)
        walletStore.setActiveWalletId(walletId)

        wallets = walletStore.loadWallets()
        activeWallet = info
        currentPin = pin
    }

    /// Create's save, safe to try again. A wallet an earlier try saved
    /// (`savedId`) is kept with its words and made active again: Try Again
    /// after a later step failed never saves a second wallet. Returns the
    /// wallet's id.
    func saveCreatedWallet(savedId: UUID?, name: String, emoji: String, mnemonic: [String], pin: String, restoreHeight: UInt64?, displayMnemonic: [String]?) throws -> UUID {
        if let savedId, let info = wallets.first(where: { $0.id == savedId }) {
            if activeWallet?.id != savedId {
                walletStore.setActiveWalletId(savedId)
                activeWallet = info
            }
            return savedId
        }
        try addWallet(name: name, emoji: emoji, mnemonic: mnemonic, pin: pin, restoreHeight: restoreHeight, displayMnemonic: displayMnemonic)
        guard let id = activeWallet?.id else { throw WalletError.saveFailed }
        return id
    }

    /// Legacy overload preserved for ChangePIN and the test suite.
    /// - When no active wallet exists, behaves like `addWallet` so single-
    ///   wallet flows (and the integration tests written against them)
    ///   continue to work unchanged.
    /// - When an active wallet exists, re-encrypts that wallet's seed
    ///   under the new PIN and optionally bumps its restore height.
    func saveWallet(mnemonic: [String], pin: String, restoreHeight: UInt64? = nil) throws {
        if activeWallet == nil {
            let name = walletStore.nextWalletName(existing: wallets)
            try addWallet(name: name, mnemonic: mnemonic, pin: pin, restoreHeight: restoreHeight)
            return
        }
        guard let active = activeWallet else { throw WalletError.saveFailed }
        let seedPhrase = mnemonic.joined(separator: " ")
        // No app screen calls this. It keeps no passphrase words: a wallet
        // with a passphrase re-encrypts through `reencryptAllWallets`.
        try keychain.saveSeed(seedPhrase, pin: pin, walletId: active.id)
        currentPin = pin
        if let h = restoreHeight {
            updateRestoreHeight(h)
        }
    }

    /// `displayMnemonic`: for a restore with a passphrase, the words the
    /// user typed; `typedMnemonic` is then the passphrase seed from
    /// `SeedPassphraseDerivation.restore`. `birthdayPolyseed`: that
    /// result's `birthdayPolyseed`, for a Polyseed with a passphrase. The
    /// scan starts at `MoneroWallet.polyseedRestoreHeight(seed:)` of it,
    /// saved here as the wallet's restore height: the 25-word seed of a
    /// plain Polyseed with a passphrase carries no birthday. A Polyseed with
    /// no passphrase saves height 0, and `MoneroWallet.create` runs the same
    /// function on the seed itself.
    func restoreWallet(name: String, emoji: String = "\u{1F4B0}", mnemonic typedMnemonic: [String], pin: String, restoreDate: Date? = nil, displayMnemonic: [String]? = nil, birthdayPolyseed: [String]? = nil) async throws {
        // Same validator as the entry screen. Save the list words it
        // resolves to, never the typed text: a BIP39 prefix such as "aban"
        // would otherwise derive a different wallet.
        guard let mnemonic = canonicalMnemonic(typedMnemonic) else {
            throw WalletError.invalidMnemonic
        }
        try requireReadableStores()

        let seedPhrase = mnemonic.joined(separator: " ")

        let candidateDerivedId = derivedWalletId(seedPhrase: seedPhrase, syncResetCount: 0)
        try await checkForDuplicateRestore(seedPhrase: seedPhrase, derivedId: candidateDerivedId, pin: pin)
        // The keychain reads ran off the main actor, so a second restore of
        // this phrase can have saved in the meantime. Check the IDs again;
        // from here to the save there is no suspension point.
        try checkDerivedWalletIds(candidateDerivedId)

        // See `addWallet` — snapshot prior active so its balance doesn't
        // read as 0 in the switcher after the restore swaps active.
        cacheActiveWalletData()

        var height: UInt64 = 0
        if let birthdayPolyseed {
            // `create` uses a height above 0 as is: one margin, never 0.
            guard let start = MoneroWallet.polyseedRestoreHeight(seed: birthdayPolyseed), start > 0 else {
                throw WalletError.invalidMnemonic
            }
            height = start
        } else if let date = restoreDate {
            height = UInt64(RestoreHeight.getHeight(date: date))
        }

        let walletId = UUID()
        let info = WalletInfo(
            id: walletId,
            name: name,
            emoji: emoji,
            source: .seeded(wordCount: mnemonic.count),
            createdAt: Date(),
            restoreHeight: height,
            syncResetCount: 0,
            userCreatedSubaddressIndices: [],
            cachedPrimaryAddress: nil,
            cachedBalance: nil,
            derivedWalletId: candidateDerivedId,
            hasPassphrase: displayMnemonic != nil
        )

        try keychain.saveSeed(seedPhrase, pin: pin, walletId: walletId, displaySeed: displayMnemonic?.joined(separator: " "))
        walletStore.addWallet(info)
        walletStore.setActiveWalletId(walletId)

        wallets = walletStore.loadWallets()
        activeWallet = info
        currentPin = pin
    }

    /// Legacy restoreWallet without name parameter (used by existing callers during transition)
    func restoreWallet(mnemonic: [String], pin: String, restoreDate: Date? = nil) async throws {
        let name = walletStore.nextWalletName(existing: wallets)
        try await restoreWallet(name: name, mnemonic: mnemonic, pin: pin, restoreDate: restoreDate)
    }

    // MARK: - Restore a wallet that needs restore

    /// A recovery phrase matched to a wallet that needs restore. Made by
    /// `matchWalletNeedingRestore`, used by `restoreWalletNeedingRestore`.
    struct NeedsRestoreMatch: Equatable {
        let walletId: UUID
        /// The wallet2 cache id `create()` derives from the phrase. It equals
        /// the wallet's stored `derivedWalletId` unless the phrase is the
        /// same wallet in another format (for example the 25-word form of a
        /// Polyseed wallet).
        let derivedWalletId: String
    }

    /// Finds the wallet needing restore that `mnemonic` belongs to. With
    /// `walletId`, only that wallet may match. Only seed wallets can match,
    /// and the phrase must prove it is the wallet's: it hashes to the
    /// wallet's stored cache id (the phrase it was created with), or it
    /// opens to the wallet's last known primary address.
    func matchWalletNeedingRestore(mnemonic: [String], walletId: UUID? = nil) async throws -> NeedsRestoreMatch {
        guard validateMnemonic(mnemonic) else { throw WalletError.invalidMnemonic }

        let noMatch: WalletError = walletId
            .flatMap { id in wallets.first { $0.id == id } }
            .map { WalletError.phraseMismatch(walletName: $0.name) } ?? .phraseMatchesNoWallet
        let candidates = wallets.filter {
            walletsNeedingRestore.contains($0.id) && !$0.isViewOnly && (walletId == nil || $0.id == walletId)
        }
        guard !candidates.isEmpty else { throw noMatch }

        let seedPhrase = mnemonic.joined(separator: " ")
        let cacheId = { (wallet: WalletInfo) in
            self.derivedWalletId(seedPhrase: seedPhrase, syncResetCount: wallet.syncResetCount)
        }

        // A wallet that still has its keys already holds this phrase.
        if let existing = wallets.first(where: { !walletsNeedingRestore.contains($0.id) && $0.derivedWalletId == cacheId($0) }) {
            throw WalletError.duplicateWallet(existingName: existing.name)
        }

        // The phrase the wallet was created with: no wallet2 needed.
        if let exact = candidates.first(where: { $0.derivedWalletId == cacheId($0) }) {
            return NeedsRestoreMatch(walletId: exact.id, derivedWalletId: cacheId(exact))
        }

        // The same wallet in another phrase format: compare addresses.
        let withAddress = candidates.filter { !($0.cachedPrimaryAddress ?? "").isEmpty }
        guard !withAddress.isEmpty else { throw noMatch }
        let address = try await primaryAddress(of: mnemonic)
        guard let match = withAddress.first(where: { $0.cachedPrimaryAddress == address }) else { throw noMatch }
        return NeedsRestoreMatch(walletId: match.id, derivedWalletId: cacheId(match))
    }

    /// Saves the phrase's keys for the matched wallet under `pin` and makes
    /// it active. The wallet keeps its id, place in the list, restore
    /// height, subaddresses and sync state, and its stored cache id stays
    /// the one `create()` derives, so wallet2 files still on this iPhone open
    /// as before. Call `unlock(pin:)` next, as after any restore.
    func restoreWalletNeedingRestore(_ match: NeedsRestoreMatch, mnemonic: [String], pin: String, name: String, emoji: String, displayMnemonic: [String]? = nil) throws {
        guard let wallet = wallets.first(where: { $0.id == match.walletId }),
              walletsNeedingRestore.contains(wallet.id), !wallet.isViewOnly else {
            throw WalletError.saveFailed
        }
        let seedPhrase = mnemonic.joined(separator: " ")
        // walletId lockstep: a stored id that differs from the one `create()`
        // derives makes the launch sweep delete the live cache.
        let cacheId = derivedWalletId(seedPhrase: seedPhrase, syncResetCount: wallet.syncResetCount)
        guard cacheId == match.derivedWalletId else {
            throw WalletError.phraseMismatch(walletName: wallet.name)
        }

        // See `addWallet`: keep the running wallet's balance for the switcher.
        // Only with a live wallet: while locked, the manager's mirrors are
        // empty and would overwrite the active wallet's cached address.
        if moneroWallet != nil {
            cacheActiveWalletData()
        }

        let restored = WalletInfo(
            id: wallet.id,
            name: name,
            emoji: emoji,
            // The phrase's own format: the wallet may come back as its
            // 25-word form.
            source: .seeded(wordCount: mnemonic.count),
            createdAt: wallet.createdAt,
            restoreHeight: wallet.restoreHeight,
            syncResetCount: wallet.syncResetCount,
            userCreatedSubaddressIndices: wallet.userCreatedSubaddressIndices,
            cachedPrimaryAddress: wallet.cachedPrimaryAddress,
            cachedBalance: wallet.cachedBalance,
            derivedWalletId: cacheId,
            deviceWalletId: wallet.deviceWalletId,
            hasPassphrase: displayMnemonic != nil
        )

        try keychain.saveSeed(seedPhrase, pin: pin, walletId: wallet.id, displaySeed: displayMnemonic?.joined(separator: " "))
        walletStore.updateWallet(restored)
        walletStore.setActiveWalletId(wallet.id)

        wallets = walletStore.loadWallets()
        walletsNeedingRestore.remove(wallet.id)
        activeWallet = restored
        currentPin = pin
    }

    /// The primary address `mnemonic` opens to, read from a throwaway
    /// wallet2. wallet2 runs one wallet at a time, so a running wallet stops
    /// for the check and starts again after it.
    private func primaryAddress(of mnemonic: [String]) async throws -> String {
        // A restart in flight (a node or Tor route change) ends first, with
        // no cancel: during it `moneroWallet` is nil, and its wallet would
        // open beside the throwaway wallet. Its wallet then stops and
        // starts again here like any running wallet.
        var waited: Task<Void, Never>?
        while let restart = restartTask, restart != waited {
            waited = restart
            await restart.value
        }
        let wasRunning = moneroWallet != nil
        if wasRunning {
            await suspendActiveWalletForPairing()
        }
        let address: String
        do {
            address = try await MoneroWallet().probePrimaryAddress(seed: mnemonic, networkType: networkType)
        } catch {
            if wasRunning { await resumeActiveWalletAfterProbe() }
            throw WalletError.invalidMnemonic
        }
        if wasRunning { await resumeActiveWalletAfterProbe() }
        guard !address.isEmpty else { throw WalletError.invalidMnemonic }
        return address
    }

    /// Starts the active wallet again after `primaryAddress(of:)` stopped it,
    /// without a new session id: the restore flow is still on screen, and a
    /// new id rebuilds the view tree under it.
    private func resumeActiveWalletAfterProbe() async {
        guard let pin = currentPin else { return }
        sessionBumpedForSwitch = true
        defer { sessionBumpedForSwitch = false }
        try? await unlock(pin: pin)
        // Sync was paused while the check ran (the app went to the
        // background, or a trusted-location block). The open started sync,
        // so pause it again, as after a restart.
        if isSyncBlocked, moneroWallet != nil { pauseSync() }
    }

    /// Restore a view-only wallet from an address + private view key pair.
    /// Skips mnemonic validation (no seed) and checks for an address
    /// collision instead of a seed collision. Async so we can run a
    /// pre-flight wallet2 validation that proves the view key actually
    /// matches the address before persisting anything — wallet2's
    /// `generate_from_keys` compares `privViewKey * G` against the
    /// address's embedded public view key and throws on mismatch.
    func restoreViewOnlyWallet(
        name: String,
        emoji: String = "\u{1F441}",
        address: String,
        viewKey: String,
        pin: String,
        restoreDate: Date? = nil,
        source: WalletSource = .viewOnly,
        deviceWalletId: String? = nil
    ) async throws {
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedViewKey = viewKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        guard MoneroWallet.isValidAddress(trimmedAddress, networkType: networkType) else {
            throw WalletError.invalidMnemonic
        }
        // View keys are 64 lowercase hex characters
        let viewKeyRegex = try? NSRegularExpression(pattern: "^[0-9a-f]{64}$", options: [])
        let viewKeyRange = NSRange(location: 0, length: trimmedViewKey.utf16.count)
        guard viewKeyRegex?.firstMatch(in: trimmedViewKey, options: [], range: viewKeyRange) != nil else {
            throw WalletError.invalidMnemonic
        }
        try requireReadableStores()

        // Reject if an existing wallet already tracks this address
        if let existing = wallets.first(where: { $0.cachedPrimaryAddress == trimmedAddress }) {
            throw WalletError.duplicateAddress(existingName: existing.name)
        }

        let candidateDerivedId = MoneroWallet.viewOnlyCacheId(address: trimmedAddress, viewKey: trimmedViewKey, networkType: networkType)
        // Belt-and-braces collision check against a previously restored
        // view-only wallet that didn't have `cachedPrimaryAddress` populated.
        if let existing = wallets.first(where: { $0.derivedWalletId == candidateDerivedId }) {
            throw WalletError.duplicateAddress(existingName: existing.name)
        }

        var height: UInt64 = 0
        if let date = restoreDate {
            height = UInt64(RestoreHeight.getHeight(date: date))
        } else if case .hardware = source {
            // "I don't know the date": no Trezor account predates its
            // Monero support, so scan from there, not from block 0.
            height = MoneroWallet.trezorRestoreHeight()
        }

        // Prove the view key belongs to the address, so a wrong key fails
        // here instead of producing an empty wallet that reads as lost funds.
        // This is key arithmetic, not a wallet: the throwaway validator
        // wallet it replaces started a second kit, and MoneroKit runs one kit
        // at a time. With another wallet open that kit waited for it to
        // stop, which only happens after this restore, so Add Wallet sat on
        // "Restoring wallet…" for good. It also never caught a wrong key:
        // wallet2 reports that on the kit's queue, not to the caller.
        guard MoneroWallet.isValidViewKey(trimmedViewKey, for: trimmedAddress, networkType: networkType) else {
            throw WalletError.invalidViewKey
        }

        // MoneroKit reopens an existing cache as-is, and wallet2's stored
        // refresh height wins over the one passed in (a Trezor view wallet
        // paired at 3759455 once rescanned from genesis that way). A cache
        // left under this id by an earlier attempt goes, so unlock starts
        // from a clean, correctly keyed one.
        wipeWalletCache(walletId: candidateDerivedId)

        // See `addWallet` — snapshot prior active so its balance doesn't
        // read as 0 in the switcher after the restore swaps active.
        cacheActiveWalletData()

        let walletId = UUID()
        let info = WalletInfo(
            id: walletId,
            name: name,
            emoji: emoji,
            source: source,
            createdAt: Date(),
            restoreHeight: height,
            syncResetCount: 0,
            userCreatedSubaddressIndices: [],
            cachedPrimaryAddress: trimmedAddress,
            cachedBalance: nil,
            derivedWalletId: candidateDerivedId,
            deviceWalletId: deviceWalletId
        )

        try keychain.saveViewOnly(address: trimmedAddress, viewKey: trimmedViewKey, pin: pin, walletId: walletId)
        walletStore.addWallet(info)
        walletStore.setActiveWalletId(walletId)

        wallets = walletStore.loadWallets()
        activeWallet = info
        currentPin = pin
    }

    /// Tear down the currently-running wallet2 instance so a transient
    /// Kit (e.g. the pair-attempt sidecar that reads watch-key from a
    /// connected Trezor) can take the KitManager slot. wallet2's Kit
    /// registry is a singleton — exactly one running Kit at a time —
    /// so a second Kit's `_start()` would otherwise busy-wait on a 1s
    /// poll and the bridge would never hear from wallet2.
    ///
    /// CRITICAL: keep `isUnlocked = true` throughout. Flipping it
    /// false here causes ContentView to swap WalletView → UnlockView
    /// while the AddWalletView sheet is still presented over it,
    /// which auto-fires a Face ID prompt mid-pair, disrupts the
    /// sheet's lifecycle, and the user never reaches the name /
    /// confirm screens. The view tree must stay logically unlocked
    /// for the pair flow to complete.
    ///
    /// Idempotent: no-op if there's no active wallet running. The
    /// `WalletInfo` for the previously-active wallet stays in
    /// `wallets`; only the runtime instance goes away. The end of
    /// the pair flow calls `unlock(pin:)` to bring the newly-paired
    /// wallet up on the freed slot.
    func suspendActiveWalletForPairing() async {
        cancellables.removeAll()
        if let oldWallet = moneroWallet {
            moneroWallet = nil
            await oldWallet.stopAsync()
        }
        // `isUnlocked` stays true on purpose — see doc comment.
        balance = 0
        unlockedBalance = 0
        address = ""
        primaryAddress = ""
        syncState = .idle
        transactions = []
        subaddresses = []
    }

    // MARK: - Payment links (envelope wallets)

    /// Stops the active wallet so a payment-link envelope wallet can run in
    /// its place: MoneroKit runs one wallet at a time. Unlike the pairing
    /// suspend it keeps the published balance and address, so the dashboard
    /// and the widget keep their last values meanwhile. `isUnlocked` stays
    /// true. Returns false when a hardware session holds the wallet.
    ///
    /// A restart in flight (a node or Tor route change) ends first: during
    /// it `moneroWallet` is nil, and its wallet would open later, beside
    /// the envelope wallet. So does an open in flight (the open of a seed
    /// Reset Sync Data), and the stop below then stops its wallet. The
    /// wallet comes back through `resumeActiveWalletAfterEnvelope`.
    func suspendActiveWalletForEnvelope() async -> Bool {
        guard isUnlocked, !hardwareSessionRunning, case .idle = hardwareSessionState else { return false }
        await finishPendingRestart()
        await finishOpensInFlight()
        guard isUnlocked, !hardwareSessionRunning, case .idle = hardwareSessionState else { return false }
        cancellables.removeAll()
        if let oldWallet = moneroWallet {
            moneroWallet = nil
            await oldWallet.stopAsync()
        }
        return true
    }

    /// Starts the active wallet again after an envelope wallet ran in its
    /// place. Same start path as unlock, without rebuilding the view tree,
    /// so the screen the user is on stays.
    func resumeActiveWalletAfterEnvelope() async throws {
        guard isUnlocked, moneroWallet == nil, let pin = currentPin else { return }
        historyHeldForWalletId = activeWallet?.id
        if syncState == .synced { holdSyncedThroughRestart() }
        sessionBumpedForSwitch = true
        // A wallet switch that began meanwhile owns the flag until it ends.
        defer { if !isSwitchingWallet { sessionBumpedForSwitch = false } }
        do {
            try await unlock(pin: pin)
        } catch WalletError.walletMismatch {
            // A wallet switch made another wallet the open one during this
            // restart. The switch opens it: no error, and no lock.
        } catch {
            if syncedHeldForWalletId != nil {
                endSyncedHold()
                syncState = .connecting
            }
            throw error
        }
    }

    private func holdSyncedThroughRestart() {
        syncedHeldForWalletId = activeWallet?.id
        syncedHoldTimeout?.cancel()
        syncedHoldTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard let self, !Task.isCancelled else { return }
            let wasHolding = self.isHoldingSynced
            self.endSyncedHold()
            guard wasHolding else { return }
            // Not synced again after a minute: show where the wallet is.
            self.syncState = self.moneroWallet.map { Self.syncState(from: $0.syncState) } ?? .connecting
            self.updateConnectionStage()
        }
    }

    private func endSyncedHold() {
        syncedHeldForWalletId = nil
        syncedHoldTimeout?.cancel()
        syncedHoldTimeout = nil
    }

    private static func syncState(from state: MoneroWallet.SyncState) -> SyncState {
        switch state {
        case .idle: return .idle
        case .connecting: return .connecting
        case .syncing(let progress, let remaining): return .syncing(progress: progress, remaining: remaining)
        case .synced: return .synced
        case .error(let msg): return .error(msg)
        }
    }

    /// Pair a Trezor and create the corresponding hardware-backed wallet
    /// on this device. The caller has already brought the device online
    /// over BLE/THP and pulled the watch key (address + view key) via
    /// `MoneroGetWatchKey` — this method just wraps `restoreViewOnlyWallet`
    /// with the `.hardware(.trezor(...))` source set and a stable
    /// `deviceWalletId` derived from the THP device id so the future
    /// reconnect sidecar can find its sibling cache on disk.
    func pairTrezorWallet(
        name: String,
        emoji: String = "\u{1F510}",
        address: String,
        viewKey: String,
        pin: String,
        model: String,
        deviceId: String,
        peripheralUUID: String?,
        restoreDate: Date? = nil
    ) async throws {
        let networkSuffix = networkType == .testnet ? "_testnet" : ""
        let deviceWalletId = MoneroWallet.stableWalletId(for: "trezor:\(deviceId)\(networkSuffix)")
        let binding = TrezorBinding(
            model: model,
            deviceId: deviceId,
            peripheralUUID: peripheralUUID
        )
        try await restoreViewOnlyWallet(
            name: name,
            emoji: emoji,
            address: address,
            viewKey: viewKey,
            pin: pin,
            restoreDate: restoreDate,
            source: .hardware(.trezor(binding)),
            deviceWalletId: deviceWalletId
        )
    }

    /// 16 words (Polyseed), 24 (BIP39) or 25 (legacy), checked the way the
    /// native library will read them: word lists, checksum, feature bits.
    func validateMnemonic(_ mnemonic: [String]) -> Bool {
        canonicalMnemonic(mnemonic) != nil
    }

    /// The list words a valid mnemonic resolves to, or nil when the native
    /// restore would reject it (or, for a Polyseed, it needs a passphrase).
    func canonicalMnemonic(_ mnemonic: [String]) -> [String]? {
        Self.canonicalWords(mnemonic)
    }

    /// `canonicalMnemonic` for code off the main actor.
    nonisolated static func canonicalWords(_ mnemonic: [String]) -> [String]? {
        guard let format = SeedFormat(wordCount: mnemonic.count),
              case .valid(let phrase) = SeedPhraseValidator.validate(mnemonic, format: format) else {
            return nil
        }
        return phrase.words
    }

    // MARK: - Wallet Unlock

    func unlock(pin: String) async throws {
        try await unlock(pin: pin, retryOnMissingKeys: true)
        noteBiometryProven()
    }

    /// The Face ID enrollment at the last proof of the PIN in this session
    /// (unlock with the PIN, Face ID unlock, or the PIN at a send). Send
    /// approval takes Face ID only while the enrollment is the same: a face
    /// added since needs the PIN. Nil while locked.
    private(set) var biometryStateAtUnlock: Data?

    /// The user just proved the app PIN, or unlocked with the Face ID item
    /// (which a new face voids): take the enrollment of this moment.
    func noteBiometryProven() {
        biometryStateAtUnlock = BiometricAuthManager.currentBiometryState()
    }

    private func unlock(pin: String, retryOnMissingKeys: Bool) async throws {
        // No fallback to the legacy global-keychain seed path: migration
        // runs in `checkForExistingWallet()` and produces a `WalletInfo`;
        // reaching here with `activeWallet == nil` means there is no
        // wallet on this device — surface invalidPin so the onboarding
        // flow takes over instead of silently unlocking legacy data.
        guard let active = activeWallet else {
            throw WalletError.invalidPin
        }
        let openLockCount = lockCount

        // A restart from before the lock can still be stopping the old wallet.
        await finishPendingRestart()
        // An open that the lock stopped can still be stopping its wallet.
        await finishOpensInFlight()

        // Keys gone (device backup, Quick Start): the restore screen and the
        // "Needs restore" rows handle these wallets. Never a wrong PIN.
        if walletsNeedingRestore.contains(active.id) {
            throw WalletError.keysMissing
        }

        currentPin = pin

        do {
            // Dispatch on the wallet's origin type. Hardware wallets share the
            // view-only startup path on iPhone — the on-device wallet2 instance
            // is always watch-only; the spend key only comes into play during
            // a transient device session, handled out-of-band.
            switch active.source {
            case .seed:
                let seedResult = try await Task.detached {
                    try self.keychain.getSeed(pin: pin, walletId: active.id)
                }.value
                guard let seedPhrase = seedResult else {
                    throw WalletError.invalidPin
                }
                // A lock or a wallet switch came in during the Keychain
                // read: keep no seed in memory for it.
                guard lockCount == openLockCount else { throw WalletError.notUnlocked }
                guard isOpenWallet(active.id) else { throw WalletError.walletMismatch }
                let mnemonic = seedPhrase.split(separator: " ").map(String.init)
                heldSeed = (active.id, mnemonic)
                try await startWalletFromSeed(mnemonic, walletId: active.id, lockCount: openLockCount)

                // Populate derivedWalletId lazily for wallets created before the
                // field existed, so future duplicate-seed checks catch them.
                populateDerivedWalletIdIfMissing(for: active.id, seedPhrase: seedPhrase)

            case .viewOnly, .hardware:
                let viewKeys = try await Task.detached {
                    try self.keychain.getViewOnly(pin: pin, walletId: active.id)
                }.value
                guard let keys = viewKeys else {
                    throw WalletError.invalidPin
                }
                guard lockCount == openLockCount else { throw WalletError.notUnlocked }
                guard isOpenWallet(active.id) else { throw WalletError.walletMismatch }
                heldSeed = nil
                try await startWalletFromViewKey(address: keys.address, viewKey: keys.viewKey, walletId: active.id, lockCount: openLockCount)

                populateDerivedWalletIdIfMissing(for: active.id, viewOnlyAddress: keys.address, viewKey: keys.viewKey)
            }
        } catch KeychainError.keysMissing {
            // The launch check missed it (for example, the keychain was not
            // readable yet). Flag the wallet now. While another wallet still
            // has its keys, it becomes active: unlock it with the same PIN.
            currentPin = nil
            refreshWalletsNeedingRestore()
            if retryOnMissingKeys, let next = activeWallet, next.id != active.id,
               !walletsNeedingRestore.contains(next.id) {
                try await unlock(pin: pin, retryOnMissingKeys: false)
                return
            }
            throw WalletError.keysMissing
        }
    }

    /// The on-disk wallet2 cache id `MoneroWallet.create` derives for a
    /// seeded wallet in its current state. Must stay in lockstep with the
    /// walletId derivation inside `MoneroWallet.create` — the launch-time
    /// orphan sweep trusts the value persisted from here, and a mismatch
    /// makes the sweep delete the live cache on every launch (full re-sync,
    /// tx keys gone).
    private func derivedWalletId(seedPhrase: String, syncResetCount: Int) -> String {
        MoneroWallet.walletCacheId(
            seedPhrase: seedPhrase,
            resetSuffix: syncResetCount > 0 ? "\(syncResetCount)" : nil,
            networkType: networkType
        )
    }

    /// Fill in `derivedWalletId` on a legacy WalletInfo once we've unlocked
    /// its secret material. Idempotent — a no-op if already populated.
    private func populateDerivedWalletIdIfMissing(for walletId: UUID, seedPhrase: String) {
        guard var info = wallets.first(where: { $0.id == walletId }), info.derivedWalletId == nil else { return }
        info.derivedWalletId = derivedWalletId(seedPhrase: seedPhrase, syncResetCount: info.syncResetCount)
        walletStore.updateWallet(info)
        if let idx = wallets.firstIndex(where: { $0.id == walletId }) {
            wallets[idx] = info
        }
        if activeWallet?.id == walletId { activeWallet = info }
    }

    private func populateDerivedWalletIdIfMissing(for walletId: UUID, viewOnlyAddress: String, viewKey: String) {
        guard var info = wallets.first(where: { $0.id == walletId }), info.derivedWalletId == nil else { return }
        info.derivedWalletId = MoneroWallet.viewOnlyCacheId(address: viewOnlyAddress, viewKey: viewKey, networkType: networkType)
        walletStore.updateWallet(info)
        if let idx = wallets.firstIndex(where: { $0.id == walletId }) {
            wallets[idx] = info
        }
        if activeWallet?.id == walletId { activeWallet = info }
    }

    /// True while `walletId` is the open wallet and still in the wallet list.
    /// An open shows its wallet only then: Delete Wallet can remove the
    /// wallet that still opens and make the next wallet the open one.
    private func isOpenWallet(_ walletId: UUID) -> Bool {
        activeWallet?.id == walletId && wallets.contains { $0.id == walletId }
    }

    /// Common wallet start logic used by unlock and switchToWallet.
    /// `walletId` is the wallet the caller read the keys for.
    /// `openLockCount` is `lockCount` from before the caller's first await.
    private func startWalletFromSeed(_ mnemonic: [String], walletId: UUID, lockCount openLockCount: Int) async throws {
        beginOpen()
        defer { endOpen() }
        // A lock came in before this open. Touch nothing: the wallet that
        // the next unlock opens can already run.
        guard lockCount == openLockCount else { throw WalletError.notUnlocked }
        // Another wallet is the open wallet now. Touch nothing: its own
        // open can already run or show.
        guard isOpenWallet(walletId) else { throw WalletError.walletMismatch }

        // Tear down existing wallet if running (e.g. adding a wallet while unlocked)
        cancellables.removeAll()
        if let oldWallet = moneroWallet {
            moneroWallet = nil
            // Await full C++ teardown — `Kit.stop()` is fire-and-forget on
            // a background dispatch queue, and starting a new wallet before
            // wallet2's refresh thread has joined leaves two wallets
            // touching the same process-global C++ state, which crashes
            // SIGSEGV on the bg refresh thread.
            await oldWallet.stopAsync()
            guard isOpenWallet(walletId) else { throw WalletError.walletMismatch }
        }

        // Intentionally skip @Published resets here: firing 7 back-to-back
        // mutations during a sheet-collapse transition races SwiftUI's
        // AttributeGraph teardown on iOS 26 and crashes (EXC_BAD_ACCESS in
        // AttributeInvalidatingSubscriber). The new wallet populates these
        // fields once it loads.
        //
        // syncState is also set to .connecting in `prepareSwitchToWallet`
        // (the synchronous Phase 1). `@Published` fires the publisher even
        // when the value hasn't changed, so re-assigning here would deliver
        // a notification 400ms into Phase 2 — exactly when the wallet
        // switcher sheet's AttributeGraph nodes are being torn down,
        // tripping the same crash. Guard with an equality check so the
        // publisher only fires when the state genuinely transitioned (i.e.
        // we entered through `unlock`, not `switchToWallet`).
        if syncState != .connecting, !isHoldingSynced {
            syncState = .connecting
        }

        let walletRestoreHeight = activeWallet?.restoreHeight ?? 0
        let resetCount = activeWallet?.syncResetCount ?? 0
        let resetSuffix: String? = resetCount > 0 ? "\(resetCount)" : nil

        #if DEBUG
        let openForTesting = openWalletForTesting
        #else
        let openForTesting: (@MainActor (UUID?) async throws -> MoneroWallet)? = nil
        #endif
        let wallet: MoneroWallet
        do {
            if let openForTesting {
                wallet = try await openForTesting(walletId)
            } else {
                wallet = MoneroWallet()
                try await wallet.create(seed: mnemonic, restoreHeight: walletRestoreHeight, resetSuffix: resetSuffix, networkType: networkType)
            }
        } catch {
            throw WalletError.invalidMnemonic
        }

        // A lock came in while the wallet opened. Stop it before it shows.
        guard lockCount == openLockCount else {
            DiagnosticLog.shared.log("Locked during a wallet open: stopped the new wallet")
            await wallet.stopAsync()
            throw WalletError.notUnlocked
        }
        // The wallet was deleted while it opened, and another wallet is
        // the open wallet now. Stop this one before it shows: its address,
        // balance, history and restore height must not show or be saved
        // under the other wallet.
        guard isOpenWallet(walletId) else {
            DiagnosticLog.shared.log("Open wallet changed during a wallet open: stopped the new wallet")
            await wallet.stopAsync()
            throw WalletError.walletMismatch
        }

        let runtimeAddress = wallet.primaryAddress
        if !runtimeAddress.isEmpty {
            self.primaryAddress = runtimeAddress
        }

        moneroWallet = wallet
        bindToWallet(wallet)
        // Publish the cached balance right away instead of waiting for the
        // first full sync; the widget otherwise shows 0 after every relaunch.
        saveWidgetDataIfEnabled()

        loadUserCreatedSubaddresses()

        restoreHeight = walletRestoreHeight
        startConnectionTracking()

        isViewOnly = false
        isUnlocked = true
        bumpSessionUnlessSwitching()
    }

    /// Open a view-only wallet from a primary address + private view key.
    /// Mirrors `startWalletFromSeed` but routes through `MoneroWallet.createWatchOnly`.
    private func startWalletFromViewKey(address: String, viewKey: String, walletId: UUID, lockCount openLockCount: Int) async throws {
        beginOpen()
        defer { endOpen() }
        // See `startWalletFromSeed`.
        guard lockCount == openLockCount else { throw WalletError.notUnlocked }
        guard isOpenWallet(walletId) else { throw WalletError.walletMismatch }

        cancellables.removeAll()
        if let oldWallet = moneroWallet {
            moneroWallet = nil
            // See `startWalletFromSeed` — must await C++ teardown before
            // creating the new (view-only) wallet to avoid a wallet2 race.
            await oldWallet.stopAsync()
            guard isOpenWallet(walletId) else { throw WalletError.walletMismatch }
        }

        // Same rationale as `startWalletFromSeed`: skip the batch of 7
        // @Published resets and only nudge `syncState` if it actually
        // changed, otherwise the redundant publisher fire races the
        // collapsing wallet-switcher sheet's AttributeGraph teardown.
        if syncState != .connecting, !isHoldingSynced {
            syncState = .connecting
        }

        let walletRestoreHeight = activeWallet?.restoreHeight ?? 0

        #if DEBUG
        let openForTesting = openWalletForTesting
        #else
        let openForTesting: (@MainActor (UUID?) async throws -> MoneroWallet)? = nil
        #endif
        let wallet: MoneroWallet
        do {
            if let openForTesting {
                wallet = try await openForTesting(walletId)
            } else {
                wallet = MoneroWallet()
                try await wallet.createWatchOnly(
                    address: address,
                    viewKey: viewKey,
                    restoreHeight: walletRestoreHeight,
                    networkType: networkType
                )
            }
        } catch {
            throw WalletError.saveFailed
        }

        guard lockCount == openLockCount else {
            DiagnosticLog.shared.log("Locked during a wallet open: stopped the new wallet")
            await wallet.stopAsync()
            throw WalletError.notUnlocked
        }
        // See `startWalletFromSeed`.
        guard isOpenWallet(walletId) else {
            DiagnosticLog.shared.log("Open wallet changed during a wallet open: stopped the new wallet")
            await wallet.stopAsync()
            throw WalletError.walletMismatch
        }

        // View-only wallets get their primary address directly from the user —
        // wallet2's runtime address may be empty until first refresh for certain
        // network configurations, so prefer the supplied address as a fallback.
        let runtimeAddress = wallet.primaryAddress
        self.primaryAddress = runtimeAddress.isEmpty ? address : runtimeAddress

        moneroWallet = wallet
        bindToWallet(wallet)
        // Publish the cached balance right away instead of waiting for the
        // first full sync; the widget otherwise shows 0 after every relaunch.
        saveWidgetDataIfEnabled()

        loadUserCreatedSubaddresses()

        restoreHeight = walletRestoreHeight
        startConnectionTracking()

        isViewOnly = true
        isUnlocked = true
        bumpSessionUnlessSwitching()
    }

    private func bindToWallet(_ wallet: MoneroWallet) {
        pendingRotatedIndex = nil

        // Everything this wallet sends belongs to the wallet that was active
        // at the bind. A switch makes the next wallet active before it
        // cancels these bindings, and a balance, address, state, height or
        // history this wallet sends in that gap must not show under the next
        // one, or be saved to its WalletInfo.
        let boundWalletId = activeWallet?.id
        liveWalletId = boundWalletId

        // Bind wallet state to manager state with widget updates
        wallet.$balance
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newBalance in
                guard let self = self, self.activeWallet?.id == boundWalletId else { return }
                self.balance = newBalance
                self.saveWidgetDataIfEnabled()
            }
            .store(in: &cancellables)

        wallet.$unlockedBalance
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newUnlocked in
                guard let self = self, self.activeWallet?.id == boundWalletId else { return }
                self.unlockedBalance = newUnlocked
            }
            .store(in: &cancellables)

        wallet.$address
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newAddress in
                guard let self = self, self.activeWallet?.id == boundWalletId else { return }
                self.address = newAddress
            }
            .store(in: &cancellables)

        wallet.$syncState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self = self, self.activeWallet?.id == boundWalletId else { return }

                // When sync is blocked, ignore state updates from the engine
                // (wallet2 may fire trailing callbacks after pauseRefresh)
                if self.isSyncBlocked { return }

                let newState = Self.syncState(from: state)

                #if DEBUG
                NSLog("[WalletManager] wallet2 syncState: %@ (current: %@)", "\(state)", "\(self.syncState)")
                #endif
                DiagnosticLog.shared.log("Sync: \(state)")

                // The wallet starting again after a payment-link check:
                // "Synced" stays until it is synced again or fails.
                if self.syncedHeldForWalletId != nil {
                    switch newState {
                    case .idle, .connecting, .syncing:
                        if self.isHoldingSynced { return }
                    case .synced, .error:
                        break
                    }
                    self.endSyncedHold()
                }

                // Don't let the wallet's initial .idle publish regress from .connecting
                // during a restart — restartWallet() sets .connecting manually before
                // the new wallet is created, so the first .idle from wallet2 is stale.
                if case .idle = newState, case .connecting = self.syncState {
                    return
                }

                // Throttle rapid syncing progress updates to prevent SwiftUI
                // view re-renders from swallowing NavigationLink taps.
                // State transitions (idle/connecting/synced/error) pass immediately.
                if case .syncing = newState, case .syncing = self.syncState {
                    let now = CACurrentMediaTime()
                    if now - self.lastSyncPublish < 0.25 { return }
                    self.lastSyncPublish = now
                }

                // Debounce error states — wallet2 fires transient .notSynced
                // between refresh cycles that would cause UI to oscillate between
                // "Sync failed" and "Connecting". Only surface errors that persist.
                if case .error(let msg) = newState {
                    #if DEBUG
                    NSLog("[WalletManager] Error received, debouncing 3s: %@", msg)
                    #endif
                    DiagnosticLog.shared.log("wallet2 error: \(msg)")
                    self.errorDebounceTask?.cancel()
                    self.errorDebounceTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 3_000_000_000) // 3s
                        guard let self = self, !Task.isCancelled, self.activeWallet?.id == boundWalletId else { return }
                        #if DEBUG
                        NSLog("[WalletManager] Error persisted 3s, surfacing: %@", msg)
                        #endif
                        self.syncState = newState
                        self.updateConnectionStage()
                    }
                    return
                }

                // Non-error state arrived — cancel any pending error debounce
                if self.errorDebounceTask != nil {
                    #if DEBUG
                    NSLog("[WalletManager] Non-error state cancelled pending error debounce")
                    #endif
                }
                self.errorDebounceTask?.cancel()
                self.errorDebounceTask = nil

                self.syncState = newState

                // wallet2 C++ is connecting — cancel HTTP reachability checks
                // since wallet2 handles TLS/connection independently
                if case .connecting = newState {
                    self.reachabilityRetryTask?.cancel()
                    self.reachabilityRetryTask = nil
                    self.currentReachabilityTask?.cancel()
                    self.currentReachabilityTask = nil
                }

                // Update connection stage based on sync state
                self.updateConnectionStage()

                // Update widget when sync completes
                if case .synced = newState {
                    self.saveWidgetDataIfEnabled()
                }
            }
            .store(in: &cancellables)

        // Track block heights for connection progress (throttled to reduce main thread churn)
        wallet.$daemonHeight
            .receive(on: DispatchQueue.main)
            .sink { [weak self] height in
                guard let self = self, self.activeWallet?.id == boundWalletId else { return }
                let oldHeight = self.daemonHeight
                self.daemonHeight = height
                if oldHeight == 0 && height > 0 {
                    DiagnosticLog.shared.log("Daemon connected: height=\(height)")
                }
                let now = CACurrentMediaTime()
                guard now - self.lastHeightPublish >= 0.5 else { return }
                self.lastHeightPublish = now
                self.updateConnectionStage()
            }
            .store(in: &cancellables)

        wallet.$walletHeight
            .receive(on: DispatchQueue.main)
            .sink { [weak self] height in
                guard let self = self, self.activeWallet?.id == boundWalletId else { return }
                self.walletHeight = height
                let now = CACurrentMediaTime()
                guard now - self.lastHeightPublish >= 0.5 else { return }
                self.lastHeightPublish = now
                self.updateConnectionStage()
            }
            .store(in: &cancellables)

        wallet.$transactions
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newTransactions in
                guard let self = self, self.activeWallet?.id == boundWalletId else { return }
                // The same wallet starting again after a payment-link check
                // publishes an empty history before it loads its own; keep
                // the one on screen.
                if let heldId = self.historyHeldForWalletId {
                    if newTransactions.isEmpty, heldId == self.activeWallet?.id { return }
                    self.historyHeldForWalletId = nil
                }
                self.transactions = newTransactions
                self.saveWidgetDataIfEnabled()
                self.reconcileReceiveAddress()
            }
            .store(in: &cancellables)

        wallet.$subaddresses
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newSubaddresses in
                guard let self = self, self.activeWallet?.id == boundWalletId else { return }
                self.subaddresses = newSubaddresses
                let hasValidIdx0 = newSubaddresses.contains { $0.index == 0 && !$0.address.isEmpty }
                #if DEBUG
                NSLog("[WalletManager] $subaddresses: count=%d hasValidIdx0=%d primaryAddr.empty=%d", newSubaddresses.count, hasValidIdx0 ? 1 : 0, self.primaryAddress.isEmpty ? 1 : 0)
                #endif
                // Update primaryAddress when subaddresses change (polyseed case - addresses populate after wallet opens)
                // The kit lists only addresses wallet2 derived (or, before the
                // open, the one the Keychain keeps), so its index 0 wins.
                if let primary = newSubaddresses.first(where: { $0.index == 0 && !$0.address.isEmpty }) {
                    if self.primaryAddress != primary.address {
                        #if DEBUG
                        NSLog("[WalletManager] SETTING primaryAddress from subaddresses sink")
                        #endif
                        self.primaryAddress = primary.address
                    }
                }
                self.reconcileReceiveAddress()
            }
            .store(in: &cancellables)

        // Set primary address immediately if available
        primaryAddress = wallet.primaryAddress

        // Also update primaryAddress when sync state changes (kit may not be ready initially)
        wallet.$syncState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self, self.activeWallet?.id == boundWalletId else { return }
                let addr = wallet.primaryAddress
                if !addr.isEmpty && self.primaryAddress != addr {
                    self.primaryAddress = addr
                }
            }
            .store(in: &cancellables)

        // When the C++ library reports a different restore height (e.g. Polyseed birthday),
        // persist it so Settings and progress calculations use the correct value.
        wallet.$actualRestoreHeight
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] height in
                guard let self = self, self.activeWallet?.id == boundWalletId else { return }
                if height > 0 && height != self.restoreHeight {
                    #if DEBUG
                    NSLog("[WalletManager] Persisting C++ restore height: %llu (was %llu)", height, self.restoreHeight)
                    #endif
                    self.restoreHeight = height
                    self.updateRestoreHeight(height)
                }
            }
            .store(in: &cancellables)
    }

    func lock() {
        // Cache current wallet data before locking
        cacheActiveWalletData()

        // Cancel Combine subscriptions FIRST — they hold strong refs to the old wallet
        cancellables.removeAll()

        // A restart in flight must not open a wallet after the lock. Unlock
        // waits for it to end.
        restartTask?.cancel()
        // An open in flight sees the new count, stops its wallet and leaves
        // the app locked. Unlock waits for it to end.
        lockCount += 1

        // Capture old wallet so its deallocation (Kit.deinit → C++ close)
        // happens off the main thread.
        let oldWallet = moneroWallet
        moneroWallet = nil
        // Ask for the stop now: a send's commit in flight then ends on its
        // own connection, and the wallet opens no new one (MoneroKit's
        // CommitGate) and starts no sync after it.
        oldWallet?.stop()
        Task.detached { [oldWallet] in let _ = oldWallet }
        // The wallet closes: a launch re-key that met an open wallet can
        // finish the other files now.
        WalletFileRekeyPass.shared.start(first: activeWallet?.derivedWalletId, after: 5)

        heldSeed = nil
        currentPin = nil
        biometryStateAtUnlock = nil
        isUnlocked = false
        balance = 0
        unlockedBalance = 0
        address = ""
        primaryAddress = ""

        // Drop any queued send prefill. It survived lock/unlock before, and
        // `handlePrefill` jumps straight to the review step — so a prefill left
        // over from an earlier session (e.g. the donation flow, which sets one
        // and is a no-op on iPad's layout) put the user one tap from sending to
        // an address they hadn't just chosen.
        prefillSendAddress = nil
        prefillSendAmount = nil
        shouldShowSendView = false

        // Keep the last known balance in the widget while locked (deleting the
        // file here left the price refresher rebuilding it from a zeroed
        // placeholder, so the widget read "0.0000 XMR" until the next unlock
        // and full sync). Only stop a pending write so a late save cannot
        // publish the zeroed post-lock state.
        widgetReloadTask?.cancel()
        widgetReloadTask = nil
        syncState = .idle
        transactions = []
        subaddresses = []

        // Reset connection progress tracking
        connectionStage = .noNetwork
        daemonHeight = 0
        walletHeight = 0
        nodeReachable = nil
        reachabilityRetryCount = 0
        reachabilityRetryTask?.cancel()
        reachabilityRetryTask = nil
        networkMonitorCancellable?.cancel()
        networkMonitorCancellable = nil
    }

    /// Cache balance and address into WalletInfo for switcher display
    private func cacheActiveWalletData() {
        guard var info = activeWallet else { return }
        // Read from the live wallet instance rather than from this manager's
        // mirrored @Published state. The mirrors can momentarily hold another
        // wallet's values if a stale subscription fires during a switch, and
        // persisting those mirrors into info.cachedBalance/cachedPrimaryAddress
        // rots the on-disk cache for this wallet — the switcher then keeps
        // rendering that wallet with the wrong balance/address even after the
        // app restarts, until some later action overwrites the cache.
        if let wallet = moneroWallet {
            info.cachedBalance = hardwareAwareBalance(viewBalance: wallet.balance, viewTransactions: wallet.transactions)
            let addr = wallet.primaryAddress
            info.cachedPrimaryAddress = addr.isEmpty ? nil : addr
        } else if !primaryAddress.isEmpty {
            info.cachedBalance = displayBalance
            info.cachedPrimaryAddress = primaryAddress
        }
        // Else a stop (the address check of a phrase) or a lock blanked the
        // shown values: the stored address and balance stay.
        info.userCreatedSubaddressIndices = Array(userCreatedSubaddressIndices)
        walletStore.updateWallet(info)
        activeWallet = info
        if let idx = wallets.firstIndex(where: { $0.id == info.id }) {
            wallets[idx] = info
        }
    }

    // MARK: - Connection Stage

    /// Update connection stage based on REAL detection, not timers
    /// Called when sync state, heights, or network status change
    private func updateConnectionStage() {
        let oldStage = connectionStage
        defer {
            if connectionStage != oldStage {
                DiagnosticLog.shared.log("Stage: \(oldStage) → \(connectionStage) (daemon=\(daemonHeight), wallet=\(walletHeight), nodeReachable=\(String(describing: nodeReachable)))")
                #if DEBUG
                NSLog("[WalletManager] connectionStage: %@ → %@", "\(oldStage)", "\(connectionStage)")
                #endif
            }
        }

        // Stage 6: Synced
        if case .synced = syncState {
            connectionStage = .synced
            return
        }

        // Stage 5: Syncing
        if case .syncing = syncState {
            connectionStage = .syncing
            return
        }

        // Stage 4: Got daemon height, loading blocks - show wallet height climbing
        if daemonHeight > 0 {
            // If wallet has caught up to daemon, show syncing (waiting for C++ synchronized flag)
            if walletHeight >= daemonHeight {
                connectionStage = .syncing
            } else {
                connectionStage = .loadingBlocks(wallet: walletHeight, daemon: daemonHeight)
            }
            return
        }

        // Stage 3b: MoneroKit reports actively connecting - trust it over HTTP test
        if case .connecting = syncState {
            #if DEBUG
            NSLog("[WalletManager] MoneroKit reports .connecting — overriding reachability (nodeReachable=%@)", String(describing: nodeReachable))
            #endif
            connectionStage = .connecting
            return
        }

        // Stage 3: Node reachable but daemon not yet responding
        if nodeReachable == true {
            connectionStage = .connecting
            return
        }

        // Stage 2: Node not reachable — schedule retry
        if nodeReachable == false {
            connectionStage = .reachingNode
            scheduleReachabilityRetry()
            return
        }

        // Stage 1: Network check
        if !NetworkMonitor.shared.isConnected {
            connectionStage = .noNetwork
            return
        }

        // Default: trying to reach node
        connectionStage = .reachingNode
        testNodeReachability()
    }

    /// Start connection stage tracking when wallet unlocks
    private func startConnectionTracking() {
        // Load restore height for stage calculation
        restoreHeight = activeWallet?.restoreHeight ?? 0

        // Reset node reachability and retry state
        nodeReachable = nil
        reachabilityRetryCount = 0
        reachabilityRetryTask?.cancel()
        reachabilityRetryTask = nil
        currentReachabilityTask?.cancel()
        currentReachabilityTask = nil

        // Subscribe to network connectivity changes
        networkMonitorCancellable = NetworkMonitor.shared.$isConnected
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isConnected in
                guard let self = self else { return }
                #if DEBUG
                NSLog("[WalletManager] Network connectivity changed: %@", isConnected ? "connected" : "disconnected")
                #endif
                if !isConnected {
                    self.nodeReachable = nil
                }
                self.updateConnectionStage()
            }

        // Initial stage update
        updateConnectionStage()
    }

    /// Test if the node is reachable via HTTP GET to /get_info
    private func testNodeReachability() {
        // Get node URL from UserDefaults
        #if DEBUG
        let defaultURL = isTestnet ? "http://testnet.xmr-tw.org:28081" : "https://node.monero.one:443"
        #else
        let defaultURL = "https://node.monero.one:443"
        #endif
        let nodeURLString = UserDefaults.standard.string(forKey: isTestnet ? "selectedTestnetNodeURL" : "selectedNodeURL")
            ?? defaultURL

        guard let baseURL = URL(string: nodeURLString) else {
            nodeReachable = false
            updateConnectionStage()
            return
        }

        let infoURL = baseURL.appendingPathComponent("get_info")
        DiagnosticLog.shared.log("Reachability check: \(nodeURLString)")
        var request = URLRequest(url: infoURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10

        // Cancel any in-flight reachability check to avoid stale results
        currentReachabilityTask?.cancel()

        let task = reachabilitySession.dataTask(with: request) { [weak self] data, response, error in
            Task { @MainActor [weak self] in
                guard let self = self else { return }

                // Ignore cancelled requests (stale checks from previous node)
                if let urlError = error as? URLError, urlError.code == .cancelled {
                    #if DEBUG
                    NSLog("[WalletManager] Reachability check cancelled (stale), ignoring")
                    #endif
                    return
                }

                if let httpResponse = response as? HTTPURLResponse,
                   (200...299).contains(httpResponse.statusCode),
                   let data = data,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   json["height"] != nil || json["status"] != nil {
                    #if DEBUG
                    NSLog("[WalletManager] Node reachable: %@", nodeURLString)
                    #endif
                    DiagnosticLog.shared.log("Node reachable: \(nodeURLString)")
                    // Run strict TLS check for diagnostics — tells us if wallet2 will have cert issues
                    self.runStrictTLSCheck(url: infoURL, nodeURLString: nodeURLString)
                    self.nodeReachable = true
                    self.reachabilityRetryCount = 0
                    self.reachabilityRetryTask?.cancel()
                    self.reachabilityRetryTask = nil
                } else {
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    let errMsg = error?.localizedDescription ?? "no error"
                    DiagnosticLog.shared.log("Node unreachable: \(nodeURLString) (HTTP \(code), \(errMsg))")
                    #if DEBUG
                    NSLog("[WalletManager] Node unreachable: %@ (HTTP %d)", nodeURLString, code)
                    #endif
                    self.nodeReachable = false
                }
                self.updateConnectionStage()
            }
        }
        currentReachabilityTask = task
    }

    /// Diagnostic-only: test the node with standard TLS validation (no cert bypass).
    /// If this fails, wallet2 C++ will likely fail too since it uses its own OpenSSL.
    private func runStrictTLSCheck(url: URL, nodeURLString: String) {
        guard nodeURLString.hasPrefix("https") else { return } // Only relevant for HTTPS nodes

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10

        strictTLSSession.dataTask(with: request) { data, response, error in
            if let error = error {
                DiagnosticLog.shared.log("TLS STRICT FAILED: \(nodeURLString) — \(error.localizedDescription)")
                DiagnosticLog.shared.log("⚠ Node cert may be invalid — wallet2 C++ will likely also fail")
            } else if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                DiagnosticLog.shared.log("TLS strict: OK (\(nodeURLString))")
            } else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                DiagnosticLog.shared.log("TLS strict: HTTP \(code) (\(nodeURLString))")
            }
        }
    }

    /// Retry reachability test with exponential backoff (5s, 10s, 20s)
    private func scheduleReachabilityRetry() {
        // Don't schedule if already retrying or max attempts reached
        guard reachabilityRetryTask == nil, reachabilityRetryCount < 3 else { return }

        let delay: UInt64 = switch reachabilityRetryCount {
        case 0: 5_000_000_000   // 5s
        case 1: 10_000_000_000  // 10s
        default: 20_000_000_000 // 20s
        }

        reachabilityRetryCount += 1
        #if DEBUG
        NSLog("[WalletManager] Scheduling reachability retry %d/3 in %ds", reachabilityRetryCount, delay / 1_000_000_000)
        #endif

        reachabilityRetryTask = Task {
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            self.reachabilityRetryTask = nil
            self.testNodeReachability()
        }
    }

    // MARK: - Widget Data

    /// Save current wallet data for home screen widget.
    /// Captures state on main, then does all formatting/IO on a background queue.
    func saveWidgetData(enabled: Bool? = nil, completion: (() -> Void)? = nil) {
        // Snapshot only — fast reads, then immediately hand off
        let isEnabled = enabled ?? UserDefaults.standard.bool(forKey: "widgetEnabled")
        // A hardware wallet's view wallet cannot see spends: its balance is
        // too high and a send reads as a payment in. The widgets take the
        // values that the app's screens show.
        let snapBalance = displayBalance
        let snapSyncState = syncState
        let snapTransactions = isEnabled ? mergedTransactions : []
        let snapIsTestnet = isTestnet
        let removals = widgetWalletRemovals
        let snapRemovals = removals.withLock { $0 }
        #if DEBUG
        let holdForTesting = widgetSaveHoldForTesting
        #else
        let holdForTesting: (@Sendable () -> Void)? = nil
        #endif

        DispatchQueue.global(qos: .utility).async {
            holdForTesting?()
            let formatter = NumberFormatter()
            formatter.locale = .numbers
            formatter.numberStyle = .decimal
            formatter.minimumFractionDigits = 4
            formatter.maximumFractionDigits = 4

            let balanceFormatted = formatter.string(from: snapBalance as NSDecimalNumber) ?? "0.0000"

            let widgetSyncStatus: WidgetData.SyncStatus
            switch snapSyncState {
            case .synced: widgetSyncStatus = .synced
            case .syncing: widgetSyncStatus = .syncing
            case .connecting: widgetSyncStatus = .connecting
            case .idle, .error: widgetSyncStatus = .offline
            }

            let recentTransactions = Self.widgetTransactions(from: snapTransactions, formatter: formatter)

            WidgetDataManager.shared.update { widgetData in
                // The wallet was removed after this save left the main
                // thread: its balance and transactions stay out.
                guard removals.withLock({ $0 }) == snapRemovals else { return }
                Self.setWidgetWallet(
                    &widgetData,
                    enabled: isEnabled,
                    balance: snapBalance,
                    balanceFormatted: balanceFormatted,
                    syncStatus: widgetSyncStatus,
                    transactions: recentTransactions,
                    isTestnet: snapIsTestnet
                )
            }
            if let completion {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }

    /// Writes the wallet fields of the widget file. With the widget's
    /// balance and transactions off, the App Group file keeps none of them:
    /// the placeholder values go in. The price fields stay (the Price widget
    /// works without this setting).
    nonisolated static func setWidgetWallet(
        _ widgetData: inout WidgetData,
        enabled: Bool,
        balance: Decimal,
        balanceFormatted: String,
        syncStatus: WidgetData.SyncStatus,
        transactions: [WidgetTransaction],
        isTestnet: Bool,
        now: Date = Date()
    ) {
        let placeholder = WidgetDataManager.placeholder
        widgetData.balance = enabled ? balance : placeholder.balance
        widgetData.balanceFormatted = enabled ? balanceFormatted : placeholder.balanceFormatted
        widgetData.fiatBalance = enabled ? widgetData.fiatBalance : nil
        widgetData.syncStatus = enabled ? syncStatus : placeholder.syncStatus
        widgetData.recentTransactions = enabled ? transactions : []
        widgetData.lastUpdated = now
        widgetData.isTestnet = isTestnet
        widgetData.isEnabled = enabled
    }

    /// The rows of the Transactions widget: the newest 5 transactions that
    /// did not fail. A widget row has no failed state, so a failed send read
    /// "Sent" and "Pending" there. The app's history shows it as Failed.
    nonisolated static func widgetTransactions(from transactions: [MoneroTransaction], formatter: NumberFormatter) -> [WidgetTransaction] {
        transactions.lazy.filter { $0.status != .failed }.prefix(5).map { tx in
            WidgetTransaction(
                id: tx.id,
                isIncoming: tx.type == .incoming,
                amount: tx.amount,
                amountFormatted: formatter.string(from: tx.amount as NSDecimalNumber) ?? "0.0000",
                timestamp: tx.timestamp,
                isConfirmed: (tx.confirmations ?? 0) >= 10
            )
        }
    }

    /// Takes the wallet out of the widget file: the placeholder values go
    /// in, as with the widget setting off. The price fields stay.
    nonisolated static func clearWidgetWallet(_ widgetData: inout WidgetData) {
        let placeholder = WidgetDataManager.placeholder
        setWidgetWallet(&widgetData, enabled: false, balance: placeholder.balance,
                        balanceFormatted: placeholder.balanceFormatted, syncStatus: placeholder.syncStatus,
                        transactions: [], isTestnet: placeholder.isTestnet)
    }

    /// The widgets show the active wallet. When it is removed, its balance
    /// and transactions leave the App Group file at once, and a save that
    /// still waits is dropped. A wallet that opens next writes its own.
    private func removeWalletFromWidgets() {
        widgetReloadTask?.cancel()
        widgetReloadTask = nil
        // Before the clear: a save in flight that writes after it sees the
        // new count.
        widgetWalletRemovals.withLock { $0 += 1 }
        WidgetDataManager.shared.update { Self.clearWidgetWallet(&$0) }
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Save widget data if widget is enabled - called during sync cycles
    /// Debounced: batches rapid updates into a single save + reload after 1 second
    private func saveWidgetDataIfEnabled() {
        guard UserDefaults.standard.bool(forKey: "widgetEnabled") else { return }

        // Debounce: cancel any pending save and schedule a new one.
        // Run ENTIRELY off main — saveWidgetData does formatting, fiat conversion,
        // and file I/O that can block main for 100s of ms on device.
        widgetReloadTask?.cancel()
        widgetReloadTask = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second
            // A lock during the debounce window zeroes `balance`; never let
            // that state reach the widget.
            guard !Task.isCancelled, self.isUnlocked else { return }
            // Reload only after the file is written; reloading first let the
            // widget read the previous (often zeroed) contents.
            self.saveWidgetData {
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }

    // MARK: - Send

    /// Whether sends are blocked for the active wallet. Distinguishes
    /// pure view-only (no spend key anywhere) from hardware wallets
    /// (spend key on device — needs a session, not blocked outright).
    var canSend: Bool {
        if isHardwareWallet { return true }
        return !isViewOnly
    }

    /// Send's review waits here before it builds the transaction. Takes the
    /// active wallet back from a payment-link check at once, then waits
    /// until the wallet runs and wallet2 reports it synced. Throws only
    /// when cancelled (Back, a new build, a lock).
    func awaitReadyToSend() async throws {
        while true {
            try Task.checkCancellation()
            if moneroWallet == nil, EnvelopeRuntime.shared.holdsActiveWallet {
                await EnvelopeRuntime.shared.returnWalletForSend()
            }
            if isReadyToSend { return }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// The active wallet runs and is synced, so Send's review can build.
    /// The "Synced" held through a restart after a payment-link check does
    /// not count: that wallet is still starting.
    var isReadyToSend: Bool {
        SendWaitRules.isReady(
            walletRunning: isUnlocked && moneroWallet != nil,
            walletState: moneroWallet?.syncState ?? .idle,
            daemonHeight: moneroWallet?.daemonHeight ?? 0,
            syncBlocked: isSyncBlocked
        )
    }

    /// The step Send's review shows while it waits: the balance card's,
    /// except while "Synced" holds through a restart. Then it is where the
    /// restarted wallet really is.
    var sendWaitStage: ConnectionStage {
        if isReadyToSend { return .synced }
        guard connectionStage == .synced else { return connectionStage }
        guard let wallet = moneroWallet else { return .connecting }
        return SendWaitRules.stage(walletState: wallet.syncState, daemonHeight: wallet.daemonHeight)
    }

    /// The scan's percent for `sendWaitStage`.
    var sendWaitProgress: Double? {
        if case .syncing(let progress, _) = moneroWallet?.syncState { return progress }
        return nil
    }

    func estimateFee(to address: String, amount: Decimal, priority: SendPriority = .default) async throws -> Decimal {
        if isViewOnly && !isHardwareWallet { throw WalletError.viewOnlyCannotSend }
        // A payment-link check (Activity's Links filter or a link's detail)
        // may have just let go of the wallet: wait for it to start again.
        if moneroWallet == nil { await EnvelopeRuntime.shared.waitForActiveWallet() }
        guard let wallet = moneroWallet else {
            throw WalletError.notUnlocked
        }
        return try await wallet.estimateFee(to: address, amount: amount, priority: priority)
    }

    func send(to address: String, amount: Decimal, memo: String? = nil,
              beforeBroadcast: MoneroWallet.BeforeBroadcast? = nil) async throws -> String {
        if isHardwareWallet {
            // Hardware sends route through a device session — Send tap
            // in the UI presents `HardwareSessionSheet` which kicks off
            // `runHardwareSendSession`. This direct `send()` path is
            // for software wallets only; hitting it for a hardware
            // wallet means a caller skipped the gating in WalletView.
            throw WalletError.hardwareSessionRequired
        }
        if isViewOnly { throw WalletError.viewOnlyCannotSend }
        guard let wallet = moneroWallet else {
            throw WalletError.notUnlocked
        }
        return try await wallet.send(to: address, amount: amount, memo: memo, beforeBroadcast: beforeBroadcast)
    }

    /// Signs a transfer (a sweep of the unlocked balance when `amount` is
    /// nil) and keeps it for `send(_:beforeBroadcast:)`, not sent: the fee
    /// it pays for the inputs it really spends. Software wallets only; a
    /// hardware wallet would sign on the device, so its review keeps the
    /// estimate.
    func prepareSend(to address: String, amount: Decimal?, memo: String? = nil) async throws -> PreparedTransaction {
        if isHardwareWallet { throw WalletError.hardwareSessionRequired }
        if isViewOnly { throw WalletError.viewOnlyCannotSend }
        // A payment-link check may have just let go of the wallet.
        if moneroWallet == nil { await EnvelopeRuntime.shared.waitForActiveWallet() }
        guard let wallet = moneroWallet else { throw WalletError.notUnlocked }
        return try await wallet.prepareSend(to: address, amount: amount, memo: memo)
    }

    /// The transaction from `prepareSend` can still go out on the open
    /// wallet. False once that wallet closed (a payment-link check, a
    /// switch, a restart) or the transaction was sent.
    func isPrepared(_ prepared: PreparedTransaction) async -> Bool {
        guard !isHardwareWallet, let wallet = moneroWallet else { return false }
        return await wallet.isPrepared(prepared)
    }

    /// Broadcasts the transaction from `prepareSend` as it is, after
    /// `beforeBroadcast`. Returns its txid.
    func send(_ prepared: PreparedTransaction, beforeBroadcast: MoneroWallet.BeforeBroadcast? = nil) async throws -> String {
        if isHardwareWallet { throw WalletError.hardwareSessionRequired }
        if isViewOnly { throw WalletError.viewOnlyCannotSend }
        guard let wallet = moneroWallet else { throw WalletError.notUnlocked }
        return try await wallet.send(prepared, beforeBroadcast: beforeBroadcast)
    }

    func sendAll(to address: String, memo: String? = nil) async throws -> String {
        if isHardwareWallet {
            throw WalletError.hardwareSessionRequired
        }
        if isViewOnly { throw WalletError.viewOnlyCannotSend }
        guard let wallet = moneroWallet else {
            throw WalletError.notUnlocked
        }
        return try await wallet.sendAll(to: address, memo: memo)
    }

    // MARK: - Seed Export

    /// Returns the legacy 25-word seed from the running wallet.
    func getLegacySeed() -> [String]? {
        openWalletsLiveWallet?.getLegacySeed()
    }

    /// Returns the polyseed (16 words) if wallet was created with one.
    func getPolyseed() -> [String]? {
        openWalletsLiveWallet?.getPolyseed()
    }

    /// Per-transaction secret key for the given outgoing tx, usable by the
    /// recipient (along with txid + destination) to prove the payment.
    func getTxKey(txId: String) -> String? {
        moneroWallet?.getTxKey(txId: txId)
    }

    /// Detected seed type for the current wallet
    var detectedSeedType: SeedType? {
        guard let seed = currentSeed else { return nil }
        return SeedType.detect(from: seed.count)
    }

    // MARK: - Subaddresses

    /// Create a new subaddress for receiving payments
    /// - Returns: The newly created SubAddress, or nil if creation failed
    func createSubaddress() async -> MoneroKit.SubAddress? {
        guard let wallet = moneroWallet else { return nil }
        let result = wallet.createSubaddress()
        if let newSubaddr = result {
            userCreatedSubaddressIndices.insert(newSubaddr.index)
            saveUserCreatedSubaddresses()
            return newSubaddr
        }
        return nil
    }

    /// Derives the next subaddress and makes it the address Receive shows
    /// until it gets paid (New Address). Retries once after half a second:
    /// wallet2 can fail right after a node switch. Keys only, no sync
    /// needed, so view-only and hardware wallets work the same.
    /// - Parameter willSelect: runs with the new address just before it
    ///   becomes the selection, so a screen can show it before the kit
    ///   lists it.
    /// - Returns: the new address, or nil if both tries failed.
    func createAndSelectSubaddress(willSelect: (MoneroKit.SubAddress) -> Void = { _ in }) async -> MoneroKit.SubAddress? {
        var created = await createSubaddress()
        if created == nil {
            try? await Task.sleep(nanoseconds: 500_000_000)
            created = await createSubaddress()
        }
        guard let created else { return nil }
        // The kit lists it on its next update; until then reconciling would
        // not find it and would pick another address.
        pendingRotatedIndex = created.index
        willSelect(created)
        noteManualReceiveSelection(index: created.index)
        return created
    }

    /// Rename a subaddress. Label is persisted via wallet2's `.keys` cache on disk.
    @discardableResult
    func setSubaddressLabel(index: Int, label: String) -> Bool {
        guard let wallet = moneroWallet, wallet.setSubaddressLabel(index: index, label: label) else { return false }
        // wallet2 has the label now, but the kit republishes its list only
        // on its next update: show the new name at once.
        if let entry = subaddresses.first(where: { $0.index == index }) {
            entry.label = label
            subaddresses = subaddresses
        }
        return true
    }

    // MARK: - User-Created Subaddress Persistence

    private func saveUserCreatedSubaddresses() {
        guard var info = activeWallet else { return }
        info.userCreatedSubaddressIndices = Array(userCreatedSubaddressIndices)
        walletStore.updateWallet(info)
        activeWallet = info
    }

    private func loadUserCreatedSubaddresses() {
        let saved = activeWallet?.userCreatedSubaddressIndices ?? []
        userCreatedSubaddressIndices = Set(saved)
    }

    // MARK: - Receive Address Rotation

    /// UserDefaults key of the "Fresh Receive Address" setting. Default on.
    nonisolated static let rotateReceiveAddressKey = "rotateReceiveAddress"

    /// The subaddress index the Receive screen shows, for the active
    /// wallet. Each wallet keeps its own (`ReceiveSelectionStore`), so a
    /// wallet switch shows that wallet's last address, not the index the
    /// other wallet had.
    @Published private(set) var selectedReceiveIndex: Int = 0

    private let receiveSelection = ReceiveSelectionStore(defaults: .standard)

    /// One address the way the rotation rule sees it.
    struct ReceiveAddressSlot: Equatable {
        let index: Int
        let transactionsCount: Int
        let isLabeled: Bool
    }

    /// Reads the active wallet's selection, after moving the old app-wide
    /// value to it once.
    private func loadReceiveSelection() {
        guard let id = activeWallet?.id else {
            selectedReceiveIndex = 0
            return
        }
        receiveSelection.migrateLegacy(activeWalletId: id)
        selectedReceiveIndex = receiveSelection.index(for: id)
    }

    /// Shows `index` on Receive for the active wallet.
    func setReceiveSelection(_ index: Int) {
        guard let id = activeWallet?.id else { return }
        receiveSelection.setIndex(index, for: id)
        if selectedReceiveIndex != index {
            selectedReceiveIndex = index
        }
    }

    /// The "Fresh Receive Address" setting; on unless the user turned it off.
    var rotateReceiveAddress: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.rotateReceiveAddressKey) != nil else { return true }
        return defaults.bool(forKey: Self.rotateReceiveAddressKey)
    }

    /// Decides which subaddress index the Receive screen shows.
    ///
    /// Rotation on (Cake Wallet's "auto generate subaddresses"): the first
    /// unused, unlabeled subaddress whose index is above every used and
    /// every labeled address. Labeled addresses are reserved for what the
    /// user named them for. The primary (index 0) is never chosen by the
    /// rule. A manual pick, given as `selectedBaselineCount`, is kept until
    /// that address receives a payment (pool included), then the rule runs.
    ///
    /// Rotation off: the selection persists; an index missing in this
    /// wallet falls back to 0.
    ///
    /// - Parameters:
    ///   - selected: the current `selectedSubaddressIndex`.
    ///   - selectedBaselineCount: `transactionsCount` of `selected` when the
    ///     user picked it in this wallet; nil when there was no manual pick.
    ///   - subaddresses: the wallet's addresses that have a real address string.
    ///   - rotate: the "Fresh Receive Address" setting.
    /// - Returns: the index to show, or nil when rotation wants a fresh
    ///   address and the wallet has none yet (the caller derives one).
    nonisolated static func nextReceiveIndex(
        selected: Int,
        selectedBaselineCount: Int? = nil,
        subaddresses: [ReceiveAddressSlot],
        rotate: Bool
    ) -> Int? {
        let selectedSlot = subaddresses.first { $0.index == selected }
        // The primary exists even before the kit lists it.
        let selectedExists = selected == 0 || selectedSlot != nil

        guard rotate else {
            return selectedExists ? selected : 0
        }

        if let baseline = selectedBaselineCount, selectedExists,
           (selectedSlot?.transactionsCount ?? 0) <= baseline {
            return selected
        }

        let lastReserved = subaddresses
            .filter { $0.transactionsCount > 0 || $0.isLabeled }
            .map(\.index)
            .max() ?? 0
        return subaddresses
            .filter { $0.index > lastReserved && $0.transactionsCount == 0 && !$0.isLabeled }
            .map(\.index)
            .min()
    }

    /// Incoming payments per receiving address, pool included, failed
    /// ones excluded. The kit's `SubAddress.transactionsCount` resets to
    /// 0 on every refresh (wallet2's address table replaces the stored
    /// rows before the counts are written back), so the transaction list
    /// is the source the app can trust.
    nonisolated static func receiveUsageCounts(transactions: [MoneroTransaction]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for tx in transactions where tx.type == .incoming && tx.status != .failed && !tx.address.isEmpty {
            counts[tx.address, default: 0] += 1
        }
        return counts
    }

    /// The active wallet's addresses as the rotation rule sees them.
    /// Usage is the larger of the kit's count and the app's own count.
    private func receiveAddressSlots() -> [ReceiveAddressSlot] {
        let usage = Self.receiveUsageCounts(transactions: transactions)
        return subaddresses
            .filter { !$0.address.isEmpty && !NullKeyAddress.isNullKey($0.address) }
            .map {
                ReceiveAddressSlot(
                    index: $0.index,
                    transactionsCount: max($0.transactionsCount, usage[$0.address] ?? 0),
                    isLabeled: !$0.label.trimmingCharacters(in: .whitespaces).isEmpty
                )
            }
    }

    /// Records a pick made in the address picker so rotation keeps it
    /// until that address receives a payment.
    func noteManualReceiveSelection(index: Int) {
        guard let id = activeWallet?.id else { return }
        setReceiveSelection(index)
        let count = receiveAddressSlots().first { $0.index == index }?.transactionsCount ?? 0
        receiveSelection.setBaseline(.init(index: index, transactionsCount: count), for: id)
    }

    /// True when `index` is the user's own pick in this wallet (New Address
    /// or the address list), which rotation keeps until it gets paid.
    func isManualReceiveSelection(index: Int) -> Bool {
        guard let id = activeWallet?.id, let baseline = receiveSelection.baseline(for: id) else { return false }
        return baseline.index == index
    }

    /// Applies `nextReceiveIndex` to the active wallet and writes the
    /// result to `selectedReceiveIndex`. Runs after every subaddress
    /// and transaction update from the kit (one each per refresh), so a
    /// payment to the shown address moves Receive on within a refresh.
    /// Derives at most one new subaddress per update when the wallet has
    /// no fresh one.
    func reconcileReceiveAddress() {
        guard let walletId = activeWallet?.id else { return }
        let slots = receiveAddressSlots()
        // Nothing to decide until the kit has listed the wallet's addresses.
        guard !slots.isEmpty else { return }

        if let pending = pendingRotatedIndex {
            // The address derived below is selected already; judge again
            // once the kit lists it, not before.
            guard slots.contains(where: { $0.index == pending }) else { return }
            pendingRotatedIndex = nil
        }

        let selected = receiveSelection.index(for: walletId)
        var baselineCount: Int?
        if let baseline = receiveSelection.baseline(for: walletId), baseline.index == selected {
            baselineCount = baseline.transactionsCount
        }
        let rotate = rotateReceiveAddress

        if let next = Self.nextReceiveIndex(
            selected: selected,
            selectedBaselineCount: baselineCount,
            subaddresses: slots,
            rotate: rotate
        ) {
            if next != selected {
                setReceiveSelection(next)
                receiveSelection.setBaseline(nil, for: walletId)
            }
            return
        }

        // Rotation wants a fresh address and the wallet has none after the
        // last used or labeled one. Deriving one needs only the wallet's
        // public keys, so view-only and hardware wallets work the same.
        // Not `createSubaddress()`: rotation's addresses are not user
        // created and stay out of `userCreatedSubaddressIndices`.
        // New stops at the seed-restore limit, and rotation stops there
        // too: a restore from the seed would miss a payment to one more
        // unused address. The shown address stays.
        guard rotate, !primaryAddress.isEmpty, let wallet = moneroWallet,
              Self.rotationMayCreate(subaddresses: subaddresses.map(SubaddressSummary.init), transactions: transactions),
              let created = wallet.createSubaddress() else { return }
        pendingRotatedIndex = created.index
        setReceiveSelection(created.index)
        receiveSelection.setBaseline(nil, for: walletId)
    }

    /// False at the stop limit of New (`ReceiveAddressLogic.creationLimit`).
    nonisolated static func rotationMayCreate(subaddresses: [SubaddressSummary], transactions: [MoneroTransaction]) -> Bool {
        if case .stop = ReceiveAddressLogic.creationLimit(subaddresses: subaddresses, transactions: transactions) { return false }
        return true
    }

    // MARK: - Validation

    func isValidAddress(_ address: String) -> Bool {
        MoneroWallet.isValidAddress(address, networkType: networkType)
    }

    // MARK: - Refresh

    func refresh() async {
        guard !isRefreshing, !isSyncBlocked else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        // If stuck on unreachable, reset and re-test (user escape hatch)
        if nodeReachable == false {
            #if DEBUG
            NSLog("[WalletManager] Pull-to-refresh: resetting stuck reachability state")
            #endif
            nodeReachable = nil
            reachabilityRetryCount = 0
            reachabilityRetryTask?.cancel()
            reachabilityRetryTask = nil
            updateConnectionStage()
        }

        // A retry on the same tor goes to the same stuck onion circuit (N8).
        if case .error = syncState { await closeOnionCircuitsBeforeRetry() }

        // If wallet2 is in an error state, a simple refresh won't recover —
        // the C++ connection is dead. Do a full restart instead.
        if case .error = syncState, case .seed = activeWallet?.source, restartActiveWallet() {
            #if DEBUG
            NSLog("[WalletManager] refresh(): wallet in error state, doing full restart")
            #endif
            return
        }

        // Let MoneroKit determine actual sync state via walletStateDidChange() callback
        // Don't force .connecting - if already synced and no new blocks, stay synced
        moneroWallet?.startSync()
        moneroWallet?.refresh()
        // Note: Live Activity is updated by TrustedLocationSyncManager.handleSyncStateChange()
        // when sync state transitions to .synced - no need to call markSynced() here
    }

    /// Closes built-in Tor's joined circuits to an onion node, all of them
    /// or only those in the set, and gives the ids of the joined circuits
    /// (`BuiltInTor.closeJoinedOnionCircuits`). Tests replace it.
    var closeOnionCircuits: @MainActor (String, Set<String>?) async -> [String]? = {
        await BuiltInTor.shared.closeJoinedOnionCircuits(to: $0, only: $1)?.joined
    }

    /// The last retry on an onion node since the last success: the joined
    /// circuits tor had then, and the wallet height.
    private struct OnionRetry {
        let onion: String
        let joined: Set<String>
        let height: UInt64
    }
    private var onionRetry: OnionRetry?

    /// Before a retry: with Tor on and an onion node, tor's circuit to the
    /// onion can be stuck (N8), so it is closed first. The first retry after
    /// an error closes all the joined circuits. A later retry in a row closes
    /// only those already joined at the previous retry: a slow new circuit
    /// can join just before the timeout, and a close would start it again.
    /// A clearnet node keeps its circuits.
    private func closeOnionCircuitsBeforeRetry() async {
        let nodeURL = UserDefaults.standard.string(forKey: isTestnet ? "selectedTestnetNodeURL" : "selectedNodeURL")
        guard let onion = Self.builtInTorOnionHost(nodeURL: nodeURL, torEnabled: TorNetwork.isEnabled()) else { return }
        let previous = onionRetry.flatMap { $0.onion == onion ? $0.joined : nil }
        guard let joined = await closeOnionCircuits(onion, previous) else { return }
        onionRetry = OnionRetry(onion: onion, joined: Set(joined), height: walletHeight)
    }

    /// A sync success ends a row of retries: Synced, or the wallet height
    /// moves past its height at the last retry while the node answers.
    private func endOnionRetriesAfterSuccess() {
        guard let retry = onionRetry else { return }
        if syncState == .synced || (daemonHeight > 0 && walletHeight > retry.height) { onionRetry = nil }
    }

    /// The node's onion host when the wallet reaches it through built-in
    /// Tor, else nil. On iOS, Tor on is always built-in tor.
    nonisolated static func builtInTorOnionHost(nodeURL: String?, torEnabled: Bool) -> String? {
        guard torEnabled, let host = nodeURL.flatMap(URL.init(string:))?.host?.lowercased(),
              host.hasSuffix(".onion") else { return nil }
        return host
    }

    /// Restart sync to check for new blocks
    func startSync() {
        guard !isSyncBlocked else { return }
        moneroWallet?.startSync()
    }

    /// Whether sync is blocked (e.g. outside trusted zone in block mode)
    /// When true, startSync() and refresh() become no-ops
    var isSyncBlocked: Bool = false

    /// Pause sync — stops refresh and state polling. Fire-and-forget;
    /// returns before wallet2 actually stops scanning. Use the async
    /// variant when the next thing must wait for the pause to complete.
    func pauseSync() {
        isSyncBlocked = true
        moneroWallet?.pauseSync()
        syncState = .idle
    }

    /// Async variant of `pauseSync` for the background scene-phase path,
    /// where iOS suspending the process before wallet2 has stopped scanning
    /// leaves asio state torn and crashes on resume. Caller wraps this in
    /// a `beginBackgroundTask` assertion to buy enough time. A restart in
    /// flight opens its wallet later and pauses it without waiting, so this
    /// waits for the restart first.
    ///
    /// The sync state stays as it was. The pause is for the time in the
    /// background only, and the app resumes sync when it is active again.
    /// Before, the pause set `.idle`: the status row then fell from
    /// "Synced" to the step ladder, and on each return to the app the
    /// ladder showed for 2 to 10 s until wallet2 sent "synced" again.
    func pauseSyncAsync() async {
        isSyncBlocked = true
        var waited: Task<Void, Never>?
        while let restart = restartTask, restart != waited {
            waited = restart
            await restart.value
        }
        // The app came back to the foreground while a restart ran.
        guard isSyncBlocked else { return }
        await moneroWallet?.pauseSyncAsync()
    }

    /// Resume sync capability (does not start sync, just unblocks it)
    func resumeSync() {
        isSyncBlocked = false
    }

    /// The app is active again. The background pause ends here, also when
    /// the return locked the wallet (Auto-Lock): before, only an unlocked
    /// return ended it, so after the PIN the reopened wallet stayed paused.
    /// Its sync updates were dropped and pull to refresh did nothing: Home
    /// said "Scanning..." until the app was killed. A Trusted Locations
    /// block pauses the wallet again at the unlock.
    func appDidBecomeActive() {
        resumeSync()
        guard isUnlocked else { return }
        Task { await refresh() }
    }

    // MARK: - Node Management

    /// Set node URL and restart wallet to use new node immediately
    @discardableResult
    func setNode(url: String, isTrusted: Bool = false, login: String? = nil, password: String? = nil) -> Bool {
        saveNode(url: url, login: login, password: password)
        restartForNodeChange()
        return true
    }

    /// Saves the node and its login without a restart. For a change that
    /// restarts the wallet next anyway: Tor going off restarts it on the
    /// Tor route change.
    func saveNode(url: String, login: String? = nil, password: String? = nil) {
        UserDefaults.standard.set(url, forKey: isTestnet ? "selectedTestnetNodeURL" : "selectedNodeURL")
        NodeCredentialStore.save(login: login, password: password, isTestnet: isTestnet)
    }

    // MARK: - Wallet Restart

    /// What a restart opens the active wallet from: the secret each wallet
    /// type opens from at unlock.
    enum RestartKeys: Equatable {
        /// A seeded wallet opens from the seed it holds while unlocked.
        case seed([String])
        /// View-only and Trezor wallets open watch-only from the address and
        /// private view key in the Keychain. The address holds the spend
        /// public key, so a Trezor restart never needs the device.
        case viewKeys(walletId: UUID, pin: String)
    }

    /// How a node, login or proxy change restarts the active wallet. Nil
    /// means no restart: the app is locked, the secret is not in memory, a
    /// wallet switch is opening a wallet, or a Trezor session holds the
    /// wallet. The session opens its wallet with the saved node and proxy.
    /// A change during a switch restarts the wallet when the switch ends.
    static func restartKeys(
        for wallet: WalletInfo?,
        isUnlocked: Bool,
        currentSeed: [String]?,
        currentPin: String?,
        hardwareSession: HardwareSessionState,
        isSwitchingWallet: Bool
    ) -> RestartKeys? {
        guard isUnlocked, !isSwitchingWallet, let wallet, !hardwareSession.holdsWallet else { return nil }
        switch wallet.source {
        case .seed:
            return currentSeed.map(RestartKeys.seed)
        case .viewOnly, .hardware:
            return currentPin.map { RestartKeys.viewKeys(walletId: wallet.id, pin: $0) }
        }
    }

    /// Restart the wallet, serializing teardown → create to prevent dual C++ connections.
    /// The old wallet is stopped explicitly before the new one is created.
    /// Rapid re-entry (e.g. quick node switching) cancels the in-flight restart.
    /// Every wallet type restarts. Returns false when `restartKeys` gives none.
    @discardableResult
    private func restartActiveWallet() -> Bool {
        guard let keys = Self.restartKeys(for: activeWallet, isUnlocked: isUnlocked, currentSeed: currentSeed,
                                          currentPin: currentPin, hardwareSession: hardwareSessionState,
                                          isSwitchingWallet: isSwitchingWallet) else { return false }
        return restartActiveWallet(with: keys)
    }

    /// Restarts the wallet after a node, login or proxy change. A wallet
    /// switch can open its wallet with the old values, so during a switch
    /// the restart runs when the switch ends.
    private func restartForNodeChange() {
        guard !isSwitchingWallet else {
            restartAfterSwitch = true
            return
        }
        restartActiveWallet()
    }

    /// Starts the restart with `keys`. Internal for tests.
    /// `clearingCaches` are cache ids to delete after the old wallet has
    /// stopped and before the new one opens (Reset Sync Data).
    @discardableResult
    func restartActiveWallet(with keys: RestartKeys, clearingCaches: [String] = []) -> Bool {
        guard let walletId = activeWallet?.id else { return false }

        let nodeURL = UserDefaults.standard.string(forKey: isTestnet ? "selectedTestnetNodeURL" : "selectedNodeURL") ?? "default"
        DiagnosticLog.shared.log("Restarting wallet with node: \(nodeURL)")
        syncState = .connecting

        // Cancel any in-flight restart. This one waits for it to end, so two
        // restarts never open wallets at the same time.
        let supersededRestart = restartTask
        supersededRestart?.cancel()

        let oldWallet = moneroWallet
        moneroWallet = nil
        cancellables.removeAll()

        let walletRestoreHeight = activeWallet?.restoreHeight ?? 0
        let resetCount = activeWallet?.syncResetCount ?? 0
        let resetSuffix: String? = resetCount > 0 ? "\(resetCount)" : nil
        let netType = networkType
        let keychain = self.keychain

        restartTask = Task {
            await supersededRestart?.value

            // Stop old wallet explicitly — `stopAsync` blocks until
            // MONERO_WalletManager_closeWallet() returns and wallet2's
            // refresh thread has joined, so the new wallet doesn't share
            // process-global C++ state with a still-running old one.
            await oldWallet?.stopAsync()

            // Before the cancel check: a restart that supersedes this one
            // waits for it, so its open still finds the cache gone.
            for cacheId in clearingCaches {
                self.clearWalletCache(walletCacheId: cacheId)
            }

            // Another restart superseded this one
            guard !Task.isCancelled else { return }

            do {
                #if DEBUG
                let openForTesting = self.openRestartedWalletForTesting
                #else
                let openForTesting: ((RestartKeys) async throws -> MoneroWallet)? = nil
                #endif
                let wallet: MoneroWallet
                if let openForTesting {
                    wallet = try await openForTesting(keys)
                } else {
                    wallet = MoneroWallet()
                    switch keys {
                    case .seed(let seed):
                        try await wallet.create(seed: seed, restoreHeight: walletRestoreHeight,
                                          resetSuffix: resetSuffix, networkType: netType)
                    case .viewKeys(let id, let pin):
                        // The same open as unlock: the Keychain read checks the
                        // PIN, so it runs off the main thread.
                        let stored = try await Task.detached {
                            try keychain.getViewOnly(pin: pin, walletId: id)
                        }.value
                        guard let stored else { throw WalletError.invalidPin }
                        try await wallet.createWatchOnly(address: stored.address, viewKey: stored.viewKey,
                                                         restoreHeight: walletRestoreHeight, networkType: netType)
                    }
                }

                // Check again — create() takes time. Another restart, a lock
                // or a wallet switch may have come in.
                guard !Task.isCancelled, self.isUnlocked, self.activeWallet?.id == walletId else {
                    await wallet.stopAsync()
                    return
                }

                self.moneroWallet = wallet
                self.bindToWallet(wallet)
                self.startConnectionTracking()
                // Sync was paused while this restart ran (the app went to the
                // background, or a trusted-location block). The open started
                // sync, so pause it again.
                if self.isSyncBlocked { self.pauseSync() }
            } catch {
                if !Task.isCancelled, self.activeWallet?.id == walletId {
                    self.syncState = .error(String(localized: "Failed to reconnect: \(error.localizedDescription)"))
                }
            }
        }
        return true
    }

    /// Cancels a restart in flight and waits until it ends: its stop of the
    /// old wallet has returned, and it has stopped any wallet it opened.
    /// Unlock, a wallet switch and a Trezor session call this before they
    /// open a wallet, so two wallets never run at once.
    func finishPendingRestart() async {
        guard let restart = restartTask else { return }
        restart.cancel()
        await restart.value
    }

    private func beginOpen() {
        opensInFlight += 1
    }

    private func endOpen() {
        opensInFlight -= 1
        guard opensInFlight == 0 else { return }
        let waiters = openWaiters
        openWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Waits until each open in flight has ended. After a lock, each one has
    /// then stopped the wallet it opened.
    private func finishOpensInFlight() async {
        while opensInFlight > 0 {
            await withCheckedContinuation { openWaiters.append($0) }
        }
    }

    // MARK: - Seed Access

    func getSeedPhrase(pin: String) throws -> [String]? {
        guard let active = activeWallet else { return nil }
        return try getSeedPhrase(pin: pin, expectedWalletId: active.id)
    }

    /// Seed export gated on the caller's expected wallet identity. Export
    /// screens capture the active wallet's ID at `.onAppear` and pass it
    /// here so a mid-view wallet swap is rejected rather than silently
    /// returning the new wallet's seed. `walletMismatch` is distinct from
    /// `invalidPin` so the UI can tell the user the wallet changed.
    func getSeedPhrase(pin: String, expectedWalletId: UUID) throws -> [String]? {
        guard let active = activeWallet else { return nil }
        guard active.id == expectedWalletId else {
            throw WalletError.walletMismatch
        }
        guard let seedPhrase = try keychain.getSeed(pin: pin, walletId: expectedWalletId) else {
            return nil
        }
        let mnemonic = seedPhrase.split(separator: " ").map(String.init)

        // CRITICAL: Verify seed matches the currently unlocked wallet
        if !primaryAddress.isEmpty, let currentSeedMnemonic = currentSeed {
            if mnemonic != currentSeedMnemonic {
                #if DEBUG
                NSLog("[WalletManager] CRITICAL: Keychain seed doesn't match unlocked wallet seed!")
                #endif
                throw WalletError.seedMismatch
            }
        }

        return mnemonic
    }

    /// The words the user wrote down, for the active wallet with a
    /// passphrase (Backup Seed). Nil for a wallet without a passphrase and
    /// for a wrong PIN. Same wallet check as `getSeedPhrase`.
    func getDisplaySeedPhrase(pin: String, expectedWalletId: UUID) throws -> [String]? {
        guard let active = activeWallet else { return nil }
        guard active.id == expectedWalletId else {
            throw WalletError.walletMismatch
        }
        guard active.hasPassphrase,
              let phrase = try keychain.getDisplaySeed(pin: pin, walletId: expectedWalletId) else {
            return nil
        }
        return phrase.split(separator: " ").map(String.init)
    }

    /// Fetch the address + private view key for a view-only wallet. Used by
    /// the Backup screen to export the same pair the user originally pasted.
    func getViewOnlyKeys(pin: String) throws -> (address: String, viewKey: String)? {
        guard let active = activeWallet else { return nil }
        return try keychain.getViewOnly(pin: pin, walletId: active.id)
    }

    /// The live wallet's private view key (64 hex chars). Works for both
    /// seeded and view-only wallets so any wallet can be exported to
    /// another device as view-only.
    var currentViewKey: String? {
        openWalletsLiveWallet?.secretViewKey
    }

    /// Atomic snapshot of everything the view-key export screen needs,
    /// gated on the caller's expected wallet ID. Returns nil if the
    /// active wallet changed underneath the caller — callers should
    /// treat nil as "dismiss the export sheet". Pulling all four fields
    /// inside a single guard prevents a mid-switch race from producing
    /// a share payload with wallet A's address and wallet B's view key.
    func exportViewKeyData(expectedWalletId: UUID) -> (address: String, viewKey: String, restoreHeight: UInt64)? {
        guard let active = activeWallet, active.id == expectedWalletId else { return nil }
        guard let wallet = openWalletsLiveWallet else { return nil }
        let snapshotAddress = primaryAddress
        // A null-key address or all-zero view key means the wallet's keys
        // never loaded (MoneroKit also filters these; this is the app-side
        // belt). Exporting them would hand out a broken watch-only pairing.
        guard !snapshotAddress.isEmpty, !NullKeyAddress.isNullKey(snapshotAddress) else { return nil }
        guard let snapshotViewKey = wallet.secretViewKey, !snapshotViewKey.isEmpty,
              snapshotViewKey != NullKeyAddress.zeroSecretKey else { return nil }
        let snapshotHeight = restoreHeight
        // Re-verify after the reads: if `activeWallet` moved between the
        // first guard and the last field read, we must discard the tuple.
        guard activeWallet?.id == expectedWalletId else { return nil }
        return (snapshotAddress, snapshotViewKey, snapshotHeight)
    }

    /// Expose current PIN for adding wallets (only available while unlocked)
    var currentPinForAddWallet: String? {
        currentPin
    }

    // MARK: - Biometric Unlock

    /// True when `pin` is the PIN of the active wallet. Runs the keychain
    /// check that `unlock` runs for each wallet source: a seed wallet
    /// decrypts its seed, a view-only or hardware wallet its view-key pair.
    /// Those wallets keep no seed, so a seed read can never pass for them
    /// (GitHub #7: "Invalid PIN" on a Trezor wallet when turning on Face ID).
    /// A wrong PIN counts toward the lockout, and a lockout throws
    /// `KeychainError.lockedOut`. The decrypted material is not kept.
    func verifyPin(_ pin: String) throws -> Bool {
        guard let active = activeWallet else { return false }
        switch active.source {
        case .seed:
            return try keychain.getSeed(pin: pin, walletId: active.id) != nil
        case .viewOnly, .hardware:
            return try keychain.getViewOnly(pin: pin, walletId: active.id) != nil
        }
    }

    /// Enable biometric unlock by storing PIN securely
    func enableBiometricUnlock(pin: String) throws {
        try keychain.savePinForBiometrics(pin)
    }

    /// Disable biometric unlock
    func disableBiometricUnlock() {
        keychain.deleteBiometricPin()
    }

    /// Check if biometric unlock is available
    var hasBiometricPinStored: Bool {
        keychain.hasBiometricPin()
    }

    /// Unlock using biometrics - retrieves PIN via Face ID/Touch ID
    func unlockWithBiometrics() async throws {
        guard let pin = BiometricPrompt.around({ keychain.getPinWithBiometrics() }) else {
            throw WalletError.biometricFailed
        }
        try await unlock(pin: pin)
    }

    // MARK: - Reset Sync

    func resetSyncData() {
        if let info = activeWallet {
            switch info.source {
            case .viewOnly, .hardware:
                resetKeyOnlySyncData(info)
                return
            case .seed:
                break
            }
        }
        guard let seed = currentSeed, var info = activeWallet else {
            syncState = .error(String(localized: "No wallet to reset"))
            return
        }

        // The rescan's sync sets the Money arrives baseline again, with
        // no moment.
        MoneyArrivalStore().forgetBaseline(walletId: info.id, network: MoneyArrivalStore.network(isTestnet: isTestnet))

        // Reset displayed state
        syncState = .connecting
        balance = 0
        unlockedBalance = 0
        transactions = []

        // Cancel Combine subscriptions — they hold strong refs to the old wallet
        cancellables.removeAll()

        // Capture old wallet so its deallocation happens off main thread
        let oldWallet = moneroWallet
        moneroWallet = nil
        Task.detached { [oldWallet] in let _ = oldWallet }

        // Clear only THIS wallet's cache directory. Removing the whole
        // MoneroKit dir here would also destroy every other wallet's
        // wallet2 cache — and with it their stored per-transaction keys,
        // which no rescan can rebuild.
        let seedPhrase = seed.joined(separator: " ")
        clearWalletCache(walletCacheId: info.derivedWalletId
            ?? derivedWalletId(seedPhrase: seedPhrase, syncResetCount: info.syncResetCount))

        // Increment reset counter and re-derive the on-disk wallet id the
        // next create() will use. Persisting the new id is what keeps the
        // launch-time orphan sweep from treating the freshly-synced cache
        // as unknown and deleting it on every launch.
        info.syncResetCount += 1
        info.derivedWalletId = derivedWalletId(seedPhrase: seedPhrase, syncResetCount: info.syncResetCount)
        walletStore.updateWallet(info)
        activeWallet = info
        if let idx = wallets.firstIndex(where: { $0.id == info.id }) {
            wallets[idx] = info
        }

        let walletRestoreHeight = info.restoreHeight
        let resetSuffix = "\(info.syncResetCount)"
        let netType = networkType
        let walletId = info.id
        let resetLockCount = lockCount
        #if DEBUG
        let openForTesting = openWalletForTesting
        #else
        let openForTesting: (@MainActor (UUID?) async throws -> MoneroWallet)? = nil
        #endif

        // Create new wallet — Kit init runs off main via async create().
        // The open counts as in flight: an unlock after a lock waits until
        // this task has stopped the wallet it opened.
        beginOpen()
        Task {
            defer { self.endOpen() }
            do {
                let wallet: MoneroWallet
                if let openForTesting {
                    wallet = try await openForTesting(walletId)
                } else {
                    wallet = MoneroWallet()
                    try await wallet.create(seed: seed, restoreHeight: walletRestoreHeight, resetSuffix: resetSuffix, networkType: netType)
                }
                // A lock or a wallet switch came in while the wallet opened,
                // or another open already shows a wallet. Stop this one
                // before it shows: it must not run behind the lock, and its
                // address, balance and restore height must not show or be
                // saved under the next wallet.
                guard self.isUnlocked, self.lockCount == resetLockCount,
                      self.activeWallet?.id == walletId, self.moneroWallet == nil else {
                    DiagnosticLog.shared.log("Lock or wallet switch during Reset Sync Data: stopped the new wallet")
                    await wallet.stopAsync()
                    return
                }
                self.moneroWallet = wallet
                self.bindToWallet(wallet)
            } catch {
                guard self.lockCount == resetLockCount, self.activeWallet?.id == walletId else { return }
                self.syncState = .error(String(localized: "Failed to restart wallet: \(error.localizedDescription)"))
            }
        }
    }

    /// Reset Sync Data for a view-only or Trezor wallet, which holds no
    /// seed. It opens again from the address and view key in the Keychain,
    /// at its own restore height, as unlock does. Its cache id comes from
    /// those keys (no reset counter), and wallet2 reopens an existing cache
    /// as-is, so the cache goes once the old wallet has stopped. A Trezor
    /// wallet's session cache goes too, so its next session scans again.
    private func resetKeyOnlySyncData(_ info: WalletInfo) {
        guard let keys = Self.restartKeys(for: info, isUnlocked: isUnlocked, currentSeed: nil,
                                          currentPin: currentPin, hardwareSession: hardwareSessionState,
                                          isSwitchingWallet: isSwitchingWallet),
              case .viewKeys = keys
        else {
            syncState = .error(String(localized: "No wallet to reset"))
            return
        }

        // The rescan's sync sets the Money arrives baseline again, with
        // no moment.
        MoneyArrivalStore().forgetBaseline(walletId: info.id, network: MoneyArrivalStore.network(isTestnet: isTestnet))

        balance = 0
        unlockedBalance = 0
        transactions = []

        let caches = [info.derivedWalletId, info.deviceWalletId].compactMap { $0 }
        restartActiveWallet(with: keys, clearingCaches: caches)
    }

    private func clearWalletCache(walletCacheId: String) {
        let fileManager = FileManager.default

        // Clear Library/Application Support/MoneroKit/<id> — this wallet's
        // cache only. Other wallets' caches (and their tx keys) stay.
        if let appSupportURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let walletCacheDir = appSupportURL
                .appendingPathComponent("MoneroKit")
                .appendingPathComponent(walletCacheId)
            try? fileManager.removeItem(at: walletCacheDir)
            keychain.deleteWalletFilePassword(cacheId: walletCacheId, folder: walletCacheDir)
        }

        // Legacy junk locations from old builds — never held per-wallet
        // data in the current layout, safe to remove wholesale.
        if let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? fileManager.removeItem(at: documentsURL.appendingPathComponent("MoneroKit"))
            try? fileManager.removeItem(at: documentsURL.appendingPathComponent("monero-kit"))
        }

        if let cachesURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? fileManager.removeItem(at: cachesURL.appendingPathComponent("MoneroKit"))
        }
        // Note: Do NOT clear restoreHeight - user may have set a custom value
    }

    // MARK: - Delete Wallet

    func deleteWallet() {
        guard let active = activeWallet else { return }
        deleteWallet(id: active.id)
    }

    /// Wipes every wallet on this device. After this returns, `wallets` is empty
    /// and `ContentView` will route to onboarding.
    func deleteAllWallets() {
        // Tear down active wallet first so deleteWallet(id:) doesn't auto-switch.
        let ids = wallets.map { $0.id }
        for id in ids {
            deleteWallet(id: id, switchToNext: false)
        }
        // A Change PIN that no launch could finish has no wallet left.
        keychain.discardPinChange()
        // Remove All is the full wipe: payment links and their secrets too.
        EnvelopeStore.shared.removeAll()
        Task { await EnvelopeRuntime.shared.wipeAll() }
        // OpenAlias pins belong to this device's payment history.
        OpenAliasPinStore().clearAll()
        // So do the names of sends between wallets.
        SendRecordStore().clearAll()
        ContactStore.shared.clearAll()
        // The Face ID item holds the old PIN. Left behind, it would offer
        // Face ID on the next wallet's PIN screen and fail with that PIN,
        // which counts toward the lockout.
        keychain.deleteBiometricPin()
        // A full wipe starts the next wallet with Confirm Sends on, as a
        // new install does.
        keychain.setConfirmSends(true)
        // No wallet is left for the widgets to show.
        removeWalletFromWidgets()
    }

    /// `switchToNext`: with the session PIN, deleting the active wallet opens
    /// the next wallet with its keys, as the wallet switcher does, and the app
    /// stays unlocked. Remove All passes false.
    func deleteWallet(id: UUID, switchToNext: Bool = true) {
        let isDeletingActive = (id == activeWallet?.id)

        // Delete keychain data for this wallet — both seed and view-only slots;
        // deleteSeed wipes shared pinhash/salt as well.
        keychain.deleteViewOnly(walletId: id)
        keychain.deleteSeed(walletId: id)
        receiveSelection.removeAll(for: id)
        // Rows that named this wallet go back to "Sent" and "Received".
        SendRecordStore().removeRecords(naming: id)
        walletStore.removeWallet(id: id)
        wallets = walletStore.loadWallets()
        walletsNeedingRestore.remove(id)
        // A Change PIN that no launch could finish has no wallet left (as
        // in Remove All, also when Remove All was cut off after its deletes).
        if wallets.isEmpty { keychain.discardPinChange() }
        if isDeletingActive {
            removeWalletFromWidgets()
        }

        if isDeletingActive, switchToNext, currentPin != nil,
           let next = wallets.first(where: { !walletsNeedingRestore.contains($0.id) }) {
            // The deleted wallet has nothing to snapshot or save, so the
            // switch starts from no active wallet. The switch stops the old
            // wallet and opens the next one.
            activeWallet = nil
            if let result = prepareSwitchToWallet(id: next.id) {
                Task {
                    try? await completeSwitchToWallet(target: result.target)
                }
            }
            return
        }

        if isDeletingActive {
            // Stop current wallet
            cancellables.removeAll()
            errorDebounceTask?.cancel()
            errorDebounceTask = nil
            currentReachabilityTask?.cancel()
            currentReachabilityTask = nil
            connectionTimer?.invalidate()
            connectionTimer = nil
            reachabilityRetryCount = 0
            let oldWallet = moneroWallet
            moneroWallet = nil
            Task.detached { [oldWallet] in let _ = oldWallet }
            heldSeed = nil
            isUnlocked = false
            balance = 0
            unlockedBalance = 0
            address = ""
            primaryAddress = ""
            syncState = .idle
            transactions = []
            subaddresses = []
            userCreatedSubaddressIndices = []

            // Prefer a wallet that still has its keys. With only wallets
            // that need restore left, ContentView shows the restore screen.
            if let next = wallets.first(where: { !walletsNeedingRestore.contains($0.id) }) ?? wallets.first {
                // Switch to next wallet
                activeWallet = next
                walletStore.setActiveWalletId(next.id)

                // If we have the PIN, auto-switch
                if let pin = currentPin, !walletsNeedingRestore.contains(next.id) {
                    Task {
                        try? await switchToWallet(id: next.id, pin: pin)
                    }
                }
            } else {
                activeWallet = nil
                currentPin = nil
                walletStore.setActiveWalletId(nil)
            }
        }
    }

    // MARK: - Network Switching

    // MARK: - Multi-Wallet

    /// Phase 1: Instant UI update (synchronous, no await).
    /// Returns (target, previousWalletInfo) if the switch should proceed, nil otherwise.
    func prepareSwitchToWallet(id: UUID) -> (target: WalletInfo, previous: WalletInfo?)? {
        guard let target = wallets.first(where: { $0.id == id }) else { return nil }
        guard target.id != activeWallet?.id else { return nil }

        // Snapshot previous wallet data in-memory only (no disk I/O).
        // Read from the live wallet instance, not the manager's mirrored
        // @Published state — see cacheActiveWalletData for why.
        var previousInfo: WalletInfo?
        if var info = activeWallet {
            if let wallet = moneroWallet {
                info.cachedBalance = hardwareAwareBalance(viewBalance: wallet.balance, viewTransactions: wallet.transactions)
                let addr = wallet.primaryAddress
                info.cachedPrimaryAddress = addr.isEmpty ? nil : addr
            } else if !primaryAddress.isEmpty {
                info.cachedBalance = displayBalance
                info.cachedPrimaryAddress = primaryAddress
            }
            // Else a stop (the address check of a phrase) blanked the shown
            // values: the stored address and balance stay (R-IE4).
            info.userCreatedSubaddressIndices = Array(userCreatedSubaddressIndices)
            previousInfo = info
            activeWallet = info
            if let idx = wallets.firstIndex(where: { $0.id == info.id }) {
                wallets[idx] = info
            }
        }

        // Set new active wallet immediately — UI sees the change NOW
        activeWallet = target
        walletStore.setActiveWalletId(target.id)

        // Show cached data instantly. The address comes from the Keychain,
        // not from the plist: another app that can write the container must
        // not choose what Receive shows.
        balance = target.cachedBalance ?? 0
        let keptAddress = WalletFileRecords.shared.primaryAddress(of: target) ?? ""
        primaryAddress = keptAddress
        address = keptAddress
        historyHeldForWalletId = nil
        endSyncedHold()
        syncState = .connecting
        heldSeed = nil
        connectionStage = .connecting
        daemonHeight = 0
        walletHeight = 0
        restoreHeight = target.restoreHeight
        walletSessionId = UUID()
        sessionBumpedForSwitch = true
        isSwitchingWallet = true
        newestSwitchTargetId = target.id
        transactions = []
        subaddresses = []
        userCreatedSubaddressIndices = []

        return (target, previousInfo)
    }

    /// Phase 2: Heavy work (async, runs in background after UI has updated).
    func completeSwitchToWallet(target: WalletInfo, persistPrevious: WalletInfo? = nil) async throws {
        let openLockCount = lockCount
        defer {
            // Delete Wallet of this switch's target started a newer switch.
            // That one ends the switch: until then the wallet list takes no
            // tap, and a node change waits.
            if newestSwitchTargetId == nil || newestSwitchTargetId == target.id {
                newestSwitchTargetId = nil
                isSwitchingWallet = false
                sessionBumpedForSwitch = false
                // A node, login or proxy change came in while this switch opened
                // its wallet. Restart, so the wallet uses the change.
                if restartAfterSwitch {
                    restartAfterSwitch = false
                    restartActiveWallet()
                }
            }
        }
        // A node or proxy change can still be restarting the previous
        // wallet. Wait until it has stopped before this switch opens one.
        await finishPendingRestart()

        // Persist previous wallet's cached data to disk (off the animation hot path)
        if let previous = persistPrevious {
            walletStore.updateWallet(previous)
        }

        // Cancel old wallet's Combine bindings BEFORE the animation sleep.
        // Otherwise the still-running old wallet keeps publishing $balance,
        // $address, $transactions, etc. into this manager for 400ms, clobbering
        // the new wallet's cached values set in prepareSwitchToWallet and
        // leaving the UI showing the new wallet's name with the old wallet's
        // data until some later republish refreshes it.
        cancellables.removeAll()
        let oldWallet = moneroWallet
        moneroWallet = nil

        // Let the collapse animation finish before tearing down the old wallet
        try await Task.sleep(nanoseconds: 400_000_000) // 0.4s — just past the 0.35s animation

        // Await full C++ teardown via `stopAsync` before falling through to
        // `startWalletFromSeed/ViewKey`, which also call `stopAsync` (no-op
        // now that moneroWallet is nil) and then create the new wallet.
        // Fire-and-forget `stop()` plus a 100ms sleep was racing wallet2's
        // refresh-thread join.
        await oldWallet?.stopAsync()

        // A lock came in while the old wallet stopped. An unlock after it
        // can already have opened the target wallet. That is safe: KitManager
        // runs one kit at a time, so the target's wallet2 object is created
        // only after the old kit has closed its wallet.
        guard let pin = currentPin, lockCount == openLockCount else {
            DiagnosticLog.shared.log("Locked during a wallet switch: opened no wallet")
            throw WalletError.notUnlocked
        }
        // Delete Wallet removed the target while the old wallet stopped,
        // and another wallet is the open wallet now. Read no keys and open
        // no wallet.
        guard isOpenWallet(target.id) else { throw WalletError.walletMismatch }
        if walletsNeedingRestore.contains(target.id) { throw WalletError.keysMissing }

        // Route by wallet source. View-only and hardware wallets share the
        // watch-only startup path — neither has a seed on-device, both open
        // wallet2 from address + view key. Trying to read a seed for them
        // returns nil and stalls the switcher.
        switch target.source {
        case .seed:
            guard let seedPhrase = try keychain.getSeed(pin: pin, walletId: target.id) else {
                throw WalletError.invalidPin
            }
            let mnemonic = seedPhrase.split(separator: " ").map(String.init)
            heldSeed = (target.id, mnemonic)
            try await startWalletFromSeed(mnemonic, walletId: target.id, lockCount: openLockCount)

        case .viewOnly, .hardware:
            guard let keys = try keychain.getViewOnly(pin: pin, walletId: target.id) else {
                throw WalletError.invalidPin
            }
            heldSeed = nil
            try await startWalletFromViewKey(address: keys.address, viewKey: keys.viewKey, walletId: target.id, lockCount: openLockCount)
        }
    }

    /// Switch to a different wallet. Requires the app to be unlocked (currentPin available).
    func switchToWallet(id: UUID) async throws {
        guard let pin = currentPin else {
            throw WalletError.notUnlocked
        }
        try await switchToWallet(id: id, pin: pin)
    }

    /// Switch to a different wallet with explicit PIN (convenience that calls both phases sequentially)
    func switchToWallet(id: UUID, pin: String) async throws {
        guard let result = prepareSwitchToWallet(id: id) else { return }
        try await completeSwitchToWallet(target: result.target, persistPrevious: result.previous)
    }

    /// Rename a wallet (and optionally change its emoji)
    func renameWallet(id: UUID, name: String, emoji: String? = nil) {
        guard var info = wallets.first(where: { $0.id == id }) else { return }
        info.name = name
        if let emoji { info.emoji = emoji }
        walletStore.updateWallet(info)
        if let idx = wallets.firstIndex(where: { $0.id == id }) {
            wallets[idx] = info
        }
        if activeWallet?.id == id {
            activeWallet = info
        }
    }

    // MARK: - Reorder

    /// Persist a drag-to-reorder from the wallet switcher. `wallets` IS the
    /// switcher's display order and the active wallet keeps its slot like any
    /// other row, so only the array order changes: `activeWallet` and the
    /// stored active id are untouched. The in-memory array is reordered
    /// directly (it can carry cached balances newer than disk) and the store
    /// rewrites its own copy in the same order.
    func moveWallets(fromOffsets source: IndexSet, toOffset destination: Int) {
        var reordered = wallets
        reordered.move(fromOffsets: source, toOffset: destination)
        let ids = reordered.map(\.id)
        guard ids != wallets.map(\.id) else { return }
        wallets = reordered
        walletStore.reorderWallets(ids)
    }

    /// Move one wallet so it lands at `index` in the list, the drop target the
    /// switcher computes. Does the insert-before-removal arithmetic of
    /// `move(fromOffsets:toOffset:)` here so callers pass a plain index.
    func moveWallet(id: UUID, to index: Int) {
        guard let from = wallets.firstIndex(where: { $0.id == id }) else { return }
        let to = min(max(index, 0), wallets.count - 1)
        guard to != from else { return }
        moveWallets(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
    }

    /// Persist a system drag-to-reorder from the switcher (iOS 27): the
    /// wallets in `moving` land before the wallet `before`, or at the end when
    /// it is nil, the shape of SwiftUI's `ReorderDifference`. Same contract as
    /// `moveWallets`: only the array order changes, the active wallet and its
    /// stored id are untouched, and a drop that changes nothing writes nothing.
    func applyReorder(moving: [UUID], before: UUID?) {
        let reordered = WalletStore.reordered(wallets, moving: moving, before: before)
        let ids = reordered.map(\.id)
        guard ids != wallets.map(\.id) else { return }
        wallets = reordered
        walletStore.reorderWallets(ids)
    }

    /// Re-encrypt every wallet's secret material when PIN changes. Walks
    /// wallets by `source` so view-only and hardware wallets (no seed) are
    /// re-encrypted through their view-key slot — the previous seed-only
    /// loop hit `invalidPin` on those entries and aborted the whole PIN
    /// change, leaving mixed installs unable to rotate.
    ///
    /// Every wallet ends on the new PIN or every wallet stays on the old
    /// one, also when the process dies in the middle: see
    /// `KeychainStorage.commitPinChange`. The PIN length and the Face ID
    /// item change with the wallets.
    func reencryptAllWallets(oldPin: String, newPin: String) throws {
        // Every wallet's keys, read with the old PIN and sealed under the
        // new one. Nothing is stored yet. Wallets that need restore have no
        // keys to re-encrypt. A later restore saves them under the PIN in
        // use then.
        var changes: [KeychainStorage.WalletItems] = []
        for wallet in wallets where !walletsNeedingRestore.contains(wallet.id) {
            switch wallet.source {
            case .seed:
                guard let seed = try keychain.getSeed(pin: oldPin, walletId: wallet.id) else {
                    throw WalletError.invalidPin
                }
                // The words a passphrase wallet's user wrote down.
                let displaySeed = try keychain.getDisplaySeed(pin: oldPin, walletId: wallet.id)
                changes.append(try keychain.seedItems(seed, displaySeed: displaySeed, pin: newPin, walletId: wallet.id))
            case .viewOnly, .hardware:
                guard let keys = try keychain.getViewOnly(pin: oldPin, walletId: wallet.id) else {
                    throw WalletError.invalidPin
                }
                changes.append(try keychain.viewOnlyItems(address: keys.address, viewKey: keys.viewKey, pin: newPin, walletId: wallet.id))
            }
        }

        try keychain.commitPinChange(changes, newPin: newPin)
        currentPin = newPin
    }

    /// Change PIN: every wallet on `newPin`, with the PIN length and the
    /// Face ID unlock item. It throws only when the wallets stay on the old
    /// PIN. When the Face ID item cannot take the new PIN, Face ID unlock
    /// turns off (the user turns it on again in Security): the PIN did
    /// change, and an item with the old PIN would feed a wrong PIN into the
    /// lockout at each Face ID unlock.
    func changePIN(from oldPin: String, to newPin: String) throws {
        try reencryptAllWallets(oldPin: oldPin, newPin: newPin)
    }

    /// The restore check for the seed step (a wallet is being added), before
    /// the person goes on. See `checkForDuplicateRestore`.
    func checkForDuplicateSeed(seedPhrase: String, pin: String) async throws {
        let derivedId = derivedWalletId(seedPhrase: seedPhrase, syncResetCount: 0)
        try await checkForDuplicateRestore(seedPhrase: seedPhrase, derivedId: derivedId, pin: pin)
    }

    /// Reject a seed that matches one already on-device. Primary check is
    /// the derived wallet ID (SHA-256 of seed+network) — needs no PIN and
    /// catches duplicates regardless of which PIN each wallet was saved
    /// under. The PIN-gated seed comparison is kept as a fallback for
    /// wallets created before `derivedWalletId` existed.
    func checkForDuplicateSeed(seedPhrase: String, derivedId: String, pin: String) throws {
        try checkDerivedWalletIds(derivedId)
        let candidates = storedSeedCandidates(sameType: nil)
        if let name = Self.walletWithStoredSeed(matching: seedPhrase, canonical: nil, in: candidates, pin: pin) {
            throw WalletError.duplicateWallet(existingName: name)
        }
    }

    /// The duplicate check for restores. It also catches a wallet whose
    /// stored seed spells the same phrase differently: restores from before
    /// the seed entry screen saved the phrase as typed ("abb" for "abbey",
    /// capitals), and their derived ID hashes that text. A wallet records
    /// only its seed type, not whether it was created or restored, so the
    /// check reads every wallet of the phrase's type. The stored seed goes
    /// through the entry screen's validator for the comparison only; it and
    /// `derivedWalletId` stay as they are (wallet-id lockstep).
    ///
    /// The derived-ID pass runs first and costs nothing. The keychain reads
    /// (two PBKDF2 runs, about 0.2 s per wallet) run off the main actor.
    private func checkForDuplicateRestore(seedPhrase: String, derivedId: String, pin: String) async throws {
        try checkDerivedWalletIds(derivedId)
        let words = seedPhrase.split(separator: " ").map(String.init)
        let canonical = Self.canonicalWords(words)
        let candidates = storedSeedCandidates(sameType: canonical == nil ? nil : WalletSource.seeded(wordCount: words.count))
        guard !candidates.isEmpty else { return }
        let match = await Task.detached(priority: .userInitiated) {
            WalletManager.walletWithStoredSeed(matching: seedPhrase, canonical: canonical, in: candidates, pin: pin)
        }.value
        if let match {
            throw WalletError.duplicateWallet(existingName: match)
        }
    }

    /// No PIN, no keychain: a wallet on this device already has this ID.
    private func checkDerivedWalletIds(_ derivedId: String) throws {
        if let wallet = wallets.first(where: { $0.derivedWalletId == derivedId }) {
            throw WalletError.duplicateWallet(existingName: wallet.name)
        }
    }

    /// A wallet whose stored seed the duplicate check reads.
    private struct StoredSeedCandidate: Sendable {
        let walletId: UUID
        let name: String
        /// The unlocked wallet's words, from memory. Nil: read the keychain.
        let seedInMemory: String?
    }

    /// Wallets without a derived ID, and every wallet of `sameType`.
    private func storedSeedCandidates(sameType seedType: WalletSource?) -> [StoredSeedCandidate] {
        wallets
            .filter { $0.derivedWalletId == nil || $0.source == seedType }
            .map { wallet in
                StoredSeedCandidate(
                    walletId: wallet.id,
                    name: wallet.name,
                    seedInMemory: wallet.id == activeWallet?.id ? currentSeed?.joined(separator: " ") : nil
                )
            }
    }

    /// The name of the first wallet whose stored seed is `seedPhrase` or,
    /// with `canonical`, resolves to the same list words. Each keychain read
    /// is a PIN-keyed decryption, about 0.2 s.
    nonisolated private static func walletWithStoredSeed(matching seedPhrase: String, canonical: [String]?, in candidates: [StoredSeedCandidate], pin: String) -> String? {
        let keychain = KeychainStorage()
        for candidate in candidates {
            guard let stored = candidate.seedInMemory ?? (try? keychain.getSeed(pin: pin, walletId: candidate.walletId)) else {
                continue
            }
            if stored == seedPhrase {
                return candidate.name
            }
            if let canonical, canonicalWords(stored.split(separator: " ").map(String.init)) == canonical {
                return candidate.name
            }
        }
        return nil
    }

    /// Update restore height for the active wallet and persist
    func updateRestoreHeight(_ height: UInt64) {
        guard var info = activeWallet else { return }
        info.restoreHeight = height
        walletStore.updateWallet(info)
        activeWallet = info
        if let idx = wallets.firstIndex(where: { $0.id == info.id }) {
            wallets[idx] = info
        }
        restoreHeight = height
    }

    // MARK: - Network Switching

    /// Switch networks without clearing sync cache - each network maintains separate sync state
    func switchNetwork() {
        guard let seed = currentSeed else {
            syncState = .error(String(localized: "No wallet to switch"))
            return
        }

        // CRITICAL: Clear address fields FIRST to prevent stale address display if init fails
        address = ""
        primaryAddress = ""
        subaddresses = []

        // Capture old wallet so its deallocation happens off main thread
        let oldWallet = moneroWallet
        moneroWallet = nil
        cancellables.removeAll()
        Task.detached { [oldWallet] in let _ = oldWallet }

        // Reset UI state
        balance = 0
        unlockedBalance = 0
        transactions = []
        syncState = .connecting

        let walletRestoreHeight = activeWallet?.restoreHeight ?? 0
        let resetCount = activeWallet?.syncResetCount ?? 0
        let resetSuffix: String? = resetCount > 0 ? "\(resetCount)" : nil
        let netType = networkType

        // Create new wallet — Kit init runs off main via async create()
        Task {
            do {
                let wallet = MoneroWallet()
                try await wallet.create(seed: seed, restoreHeight: walletRestoreHeight, resetSuffix: resetSuffix, networkType: netType)
                self.moneroWallet = wallet
                self.bindToWallet(wallet)
            } catch {
                self.syncState = .error(String(localized: "Failed to switch network: \(error.localizedDescription)"))
            }
        }
    }
}

// MARK: - Errors

enum WalletError: LocalizedError, Equatable {
    case invalidMnemonic
    case invalidPin
    case saveFailed
    case notUnlocked
    case biometricFailed
    case seedMismatch
    case duplicateWallet(existingName: String)
    /// A view-only or hardware restore whose address another wallet tracks.
    case duplicateAddress(existingName: String)
    case invalidViewKey
    case walletMismatch
    case viewOnlyCannotSend
    case hardwareSessionRequired
    /// The wallet's keys are not on this iPhone (device backup, Quick Start).
    case keysMissing
    /// A recovery phrase for another wallet than the one being restored.
    case phraseMismatch(walletName: String)
    /// The restore screen: the phrase belongs to none of its wallets.
    case phraseMatchesNoWallet

    var errorDescription: String? {
        switch self {
        case .invalidMnemonic: return String(localized: "Invalid seed phrase")
        case .invalidPin: return String(localized: "Invalid PIN")
        case .saveFailed: return String(localized: "Failed to save wallet")
        case .notUnlocked: return String(localized: "Wallet is locked")
        case .biometricFailed: return String(localized: "Biometric authentication failed")
        case .seedMismatch: return String(localized: "Seed phrase doesn't match current wallet")
        case .duplicateWallet(let name): return String(localized: "This seed phrase is already used by \"\(name)\"", comment: "Wallet name in quotes")
        case .duplicateAddress(let name): return String(localized: "This address is already used by \"\(name)\"", comment: "Wallet name in quotes")
        case .invalidViewKey: return String(localized: "View key doesn't match this address")
        case .walletMismatch: return String(localized: "Active wallet changed — please retry")
        case .viewOnlyCannotSend: return String(localized: "View-only wallets cannot send transactions")
        case .hardwareSessionRequired: return String(localized: "Connect your hardware device to sign this transaction.")
        case .keysMissing: return String(localized: "Restore this wallet with its recovery phrase.", comment: "Error: the wallet's keys are not on this iPhone")
        case .phraseMismatch(let name): return String(localized: "This recovery phrase is for a different wallet. Enter the phrase for \"\(name)\".", comment: "Wallet name in quotes")
        case .phraseMatchesNoWallet: return String(localized: "This recovery phrase does not match any of these wallets.")
        }
    }
}

// MARK: - Connection Stages

/// Connection stages for progressive UI feedback with REAL detection
/// Each stage represents a checkpoint in the connection process
enum ConnectionStage: Equatable {
    case noNetwork              // Stage 1: No network connectivity
    case reachingNode           // Stage 2: Testing node reachability
    case connecting             // Stage 3: Node reachable, waiting for daemon
    case loadingBlocks(wallet: UInt64, daemon: UInt64)  // Stage 4: Loading blocks
    case syncing                // Stage 5: Scanning blocks for transactions
    case synced                 // Stage 6: Fully synced

    var displayText: String {
        switch self {
        case .noNetwork: return String(localized: "No network", comment: "Connection stage")
        case .reachingNode: return String(localized: "Reaching node...", comment: "Connection stage")
        case .connecting: return String(localized: "Connecting...", comment: "Connection stage")
        case .loadingBlocks(let wallet, let daemon):
            return String(localized: "Loading... \(Self.formatHeight(wallet)) / \(Self.formatHeight(daemon))", comment: "Connection stage: wallet height / node height, e.g. 1.2M / 3.4M")
        case .syncing: return String(localized: "Scanning...", comment: "Connection stage")
        case .synced: return String(localized: "Synced", comment: "Wallet sync status")
        }
    }

    /// Stage index for the progress indicator (0-5)
    var stageIndex: Int {
        switch self {
        case .noNetwork: return 0
        case .reachingNode: return 1
        case .connecting: return 2
        case .loadingBlocks: return 3
        case .syncing: return 4
        case .synced: return 5
        }
    }

    private static func formatHeight(_ height: UInt64) -> String {
        if height >= 1_000_000 {
            return String(format: "%.2fM", Double(height) / 1_000_000)
        } else if height >= 1_000 {
            return String(format: "%.1fK", Double(height) / 1_000)
        }
        return "\(height)"
    }
}

// MARK: - URLSession Delegate for Node Reachability

/// Accepts all server certificates and handles digest auth for node reachability checks.
/// Matches the behavior of NodeManager's NWConnection latency tests,
/// which use `sec_protocol_options_set_verify_block { _, _, complete in complete(true) }`.
private class AllCertsTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    static let shared = AllCertsTrustDelegate()

    // Session-level: TLS trust
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    // Task-level: HTTP digest/basic auth (monerod uses digest)
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPDigest ||
           challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPBasic {
            // Only attempt credentials once to avoid loops
            guard challenge.previousFailureCount == 0 else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let isTestnet = UserDefaults.standard.bool(forKey: "isTestnet")
            let creds = NodeCredentialStore.load(isTestnet: isTestnet)
            let login = creds.login
            let password = creds.password
            if let login = login, !login.isEmpty {
                let credential = URLCredential(user: login, password: password ?? "", persistence: .forSession)
                completionHandler(.useCredential, credential)
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        } else if let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

// MARK: - Payment links

extension WalletManager {
    /// A payment request from a `monero:` link: the address and amount only.
    /// The link's free-text fields never reach the screen.
    struct PaymentRequest: Equatable {
        let address: String
        let amount: String?
        let receivedAt: Date
    }

    /// How long a held link stays good. A link left at the lock screen must
    /// not open Send when someone unlocks the app an hour later.
    nonisolated static let paymentRequestLifetime: TimeInterval = 10 * 60

    /// Reads a URL the system opened us with. A good `monero:` link waits in
    /// `pendingPaymentRequest` until the dashboard opens Send with it; a bad
    /// one sets `paymentLinkError`. Other schemes (the widget's
    /// `moneroone://`) and links that arrive before any wallet exists are
    /// ignored.
    func openPaymentLink(_ url: URL) {
        guard url.scheme?.lowercased() == "monero", hasWallet else { return }
        do {
            let uri = try MoneroPaymentURI.parseLink(url.absoluteString)
            // Checked against this app's network: a testnet link must not
            // fill a mainnet send, and the other way round.
            guard isValidAddress(uri.address) else {
                paymentLinkError = MoneroPaymentURI.ParseError.invalidAddress.message
                return
            }
            // A view-only wallet has no spend key, so say so instead of
            // opening a Send it cannot finish. Read from the wallet record:
            // `canSend` is only current once the wallet has started, and a
            // link can wake a locked app. Hardware wallets send as usual.
            if case .viewOnly = activeWallet?.source {
                paymentLinkError = String(localized: "This wallet is view-only and cannot send. Switch to a wallet that can send, then open the link again.")
                return
            }
            paymentLinkError = nil
            pendingPaymentRequest = PaymentRequest(address: uri.address, amount: uri.amount, receivedAt: Date())
        } catch {
            paymentLinkError = (error as? MoneroPaymentURI.ParseError)?.message
                ?? MoneroPaymentURI.ParseError.notMoneroURI.message
        }
    }

    /// The held link while it is still good. Drops a stale one, so the
    /// dashboard never opens an empty Send for it.
    ///
    /// Reading does not clear it. The link stays held while Send shows it:
    /// a link that brings the app back after the auto-lock time arrives in
    /// the same activation as the lock, and the lock can close Send just
    /// after Send took the link.
    func currentPaymentRequest(now: Date = Date()) -> PaymentRequest? {
        guard let request = Self.freshPaymentRequest(pendingPaymentRequest, now: now) else {
            if pendingPaymentRequest != nil { pendingPaymentRequest = nil }
            return nil
        }
        return request
    }

    /// Send is done with `request`. It is done when the user confirms the
    /// send (`confirmed`), so a sent link never opens again, or when Send
    /// closes while the wallet stays unlocked. A lock also closes Send; then
    /// the link stays held and opens again after the PIN.
    func releasePaymentRequest(_ request: PaymentRequest, confirmed: Bool) {
        guard pendingPaymentRequest == request, confirmed || isUnlocked else { return }
        pendingPaymentRequest = nil
    }

    /// Drops `request` and tells the user why: for a link Send cannot take
    /// now. Held, it would fill the next Send the user opens on purpose.
    func refusePaymentRequest(_ request: PaymentRequest, message: String) {
        guard pendingPaymentRequest == request else { return }
        pendingPaymentRequest = nil
        paymentLinkError = message
    }

    nonisolated static func freshPaymentRequest(_ request: PaymentRequest?, now: Date) -> PaymentRequest? {
        guard let request, now.timeIntervalSince(request.receivedAt) < paymentRequestLifetime else { return nil }
        return request
    }
}

// MARK: - Receive selection

/// The Receive screen's selection, kept per wallet: the subaddress index it
/// shows, and the user's own pick (New Address or the address list), which
/// rotation keeps until that address gets paid. Before this it was one
/// app-wide value, so switching wallets carried one wallet's index into
/// the other.
struct ReceiveSelectionStore {
    let defaults: UserDefaults

    /// A pick: the address and its payment count when it was picked.
    struct Baseline: Codable, Equatable {
        let index: Int
        let transactionsCount: Int
    }

    /// The app-wide keys used before the selection was per wallet.
    static let legacyIndexKey = "selectedSubaddressIndex"
    static let legacyBaselineKey = "receiveSelectionBaseline"
    private static let indexPrefix = "one.monero.receiveIndex."
    private static let baselinePrefix = "one.monero.receiveBaseline."

    /// The shape of `legacyBaselineKey`: it named its own wallet.
    private struct LegacyBaseline: Codable {
        let walletId: UUID?
        let index: Int
        let transactionsCount: Int
    }

    func index(for walletId: UUID) -> Int {
        defaults.integer(forKey: Self.indexPrefix + walletId.uuidString)
    }

    func setIndex(_ index: Int, for walletId: UUID) {
        defaults.set(index, forKey: Self.indexPrefix + walletId.uuidString)
    }

    func baseline(for walletId: UUID) -> Baseline? {
        guard let data = defaults.data(forKey: Self.baselinePrefix + walletId.uuidString) else { return nil }
        return try? JSONDecoder().decode(Baseline.self, from: data)
    }

    func setBaseline(_ baseline: Baseline?, for walletId: UUID) {
        let key = Self.baselinePrefix + walletId.uuidString
        if let baseline, let data = try? JSONEncoder().encode(baseline) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    /// Forgets a deleted wallet's selection.
    func removeAll(for walletId: UUID) {
        defaults.removeObject(forKey: Self.indexPrefix + walletId.uuidString)
        defaults.removeObject(forKey: Self.baselinePrefix + walletId.uuidString)
    }

    /// Moves the app-wide values into the per-wallet keys, once, then
    /// deletes them. The index belonged to whichever wallet was open, which
    /// on the first launch after the update is the active one; the pick
    /// names its own wallet. A wallet that already has its own value keeps
    /// it.
    func migrateLegacy(activeWalletId: UUID) {
        if defaults.object(forKey: Self.legacyIndexKey) != nil {
            if defaults.object(forKey: Self.indexPrefix + activeWalletId.uuidString) == nil {
                setIndex(defaults.integer(forKey: Self.legacyIndexKey), for: activeWalletId)
            }
            defaults.removeObject(forKey: Self.legacyIndexKey)
        }
        if let data = defaults.data(forKey: Self.legacyBaselineKey) {
            if let legacy = try? JSONDecoder().decode(LegacyBaseline.self, from: data),
               let owner = legacy.walletId,
               defaults.object(forKey: Self.baselinePrefix + owner.uuidString) == nil {
                setBaseline(Baseline(index: legacy.index, transactionsCount: legacy.transactionsCount), for: owner)
            }
            defaults.removeObject(forKey: Self.legacyBaselineKey)
        }
    }
}
