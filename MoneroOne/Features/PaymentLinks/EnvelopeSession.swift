import Foundation
import MoneroKit

/// Drives one payment link on screen: opens its envelope wallet, keeps its
/// status current, and claims or reclaims it. The claim sheet and the sent
/// link's detail both use it.
@MainActor
final class EnvelopeSession: ObservableObject {
    enum Phase: Equatable {
        case idle
        /// Syncing the envelope; progress 0...1 when known.
        case checking(progress: Double?)
        /// Funding seen, not unlocked yet.
        case waiting(confirmations: Int)
        /// Claimable: unlocked piconero.
        case ready(unlocked: UInt64)
        case sweeping
        case done(txid: String, amount: UInt64)
        /// Nothing to claim: no funding yet, or it was spent.
        case noFunding
        case alreadyClaimed
        case reclaimed
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var record: EnvelopeRecord
    /// A received link: claim on the first check that finds it ready (the
    /// user tapped Claim on its row in Activity). Once only.
    var claimWhenReady = false
    /// The wallets the money can go to, in wallet switcher order. The sheet
    /// offers a choice when there are two or more.
    @Published private(set) var destinations: [PaymentLinkClaimDestination] = []
    /// The wallet the money goes to.
    @Published var destinationId: UUID?

    /// The chosen wallet, nil when no list could be read.
    var destination: PaymentLinkClaimDestination? {
        destinations.first { $0.walletId == destinationId }
    }

    private let walletManager: WalletManager
    private let store: EnvelopeStore
    private let runtime: EnvelopeRuntime
    private var leased = false
    private var stopped = false
    private var pollTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?

    /// Blocks are 2 minutes; look for new ones well inside that.
    private static let pollInterval: Duration = .seconds(15)

    init(record: EnvelopeRecord, walletManager: WalletManager, store: EnvelopeStore = .shared, runtime: EnvelopeRuntime = .shared) {
        var record = record
        record.status = EnvelopeStatusRules.reconciled(record.status, role: record.role, fundingTxid: record.knownFundingTxid)
        self.record = record
        self.walletManager = walletManager
        self.store = store
        self.runtime = runtime
    }

    var isSweeping: Bool {
        if case .sweeping = phase { return true }
        return false
    }

    var destinationWalletName: String {
        sweepTarget?.walletName ?? walletManager.activeWallet?.name ?? ""
    }

    /// The chosen wallet; with no list (none could be read), the active
    /// wallet's receive address as before.
    private var sweepTarget: (address: String, walletName: String)? {
        if let chosen = destination {
            return (chosen.address, chosen.name)
        }
        return runtime.destination.map { ($0.address, $0.walletName) }
    }

    // MARK: - Lifecycle

    /// Opens the envelope and checks it. Keeps looking for new blocks while
    /// the money is on its way. A claimed or reclaimed link shows its result
    /// with no scan: a scan would stop the active wallet on every open, and
    /// one made before our claim is mined still sees the money. The link's
    /// detail looks once for money left behind (PaymentLinksStatusChecker).
    func start() async {
        stopped = false
        pollTask?.cancel()
        guard let link = record.link, !record.status.isSettled else {
            apply(status: record.status, observation: nil)
            return
        }
        phase = .checking(progress: nil)
        do {
            if !leased {
                try await runtime.acquire(walletManager)
                leased = true
                // The screen closed while the active wallet was stopping:
                // give the lease straight back.
                if stopped {
                    leased = false
                    runtime.release()
                    return
                }
            }
            loadDestinations()
            watchProgress()
            let observation = try await runtime.check(
                link: link,
                address: record.address,
                estimateSweepFee: record.role == .received,
                fundingHeight: fundingHeight,
                number: record.number
            )
            progressTask?.cancel()
            update(with: observation)
            guard !stopped else { return }
            schedulePolling()
        } catch {
            progressTask?.cancel()
            phase = .failed(Self.message(for: error))
        }
    }

    /// The screen went away: stop polling and let the active wallet start
    /// again.
    func stop() {
        stopped = true
        pollTask?.cancel()
        pollTask = nil
        progressTask?.cancel()
        progressTask = nil
        if leased {
            leased = false
            runtime.release()
        }
    }

    /// Claim (received link) or reclaim (sent link): sweep everything
    /// unlocked to the chosen wallet. A closed wallet stays closed; the
    /// money shows when it next syncs. The link reads settled by the sweep
    /// before the broadcast, so an app kill after it never leaves the link
    /// claimable a second time.
    func sweep() async {
        guard case .ready = phase, let destination = sweepTarget else { return }
        // The wallet list was read with the runtime's destination as the
        // open wallet. After a wallet switch that is the wallet from
        // before: send nothing, and let go, so Retry reads the open wallet.
        guard runtime.holdsOpenWalletsDestination(walletManager) else {
            stop()
            phase = .failed(Self.message(for: EnvelopeRuntime.RuntimeError.walletBusy))
            return
        }
        pollTask?.cancel()
        phase = .sweeping
        let before = record
        do {
            let result = try await runtime.sweep(envelopeId: record.id, envelopeAddress: record.address, to: destination.address) { [self] attempt in
                // Nothing goes out unless this save holds.
                let settling = Self.settling(record, attempt: attempt, walletName: destination.walletName, now: Date())
                try store.save(settling)
                record = settling
            }
            PaymentLinksStatusChecker.settledLooks.remove(record.id)
            // Keep the secret until explicit Remove All: a mined sweep can
            // reorg, or leave newer locked funding in this envelope.
            phase = .done(txid: result.txid, amount: result.amount)
            await runtime.deleteFiles(id: record.id)
        } catch {
            if let after = Self.afterFailedSweep(record, before: before, error: error, transactions: walletManager.transactions) {
                record = after
                try? store.save(record)
            }
            if case EnvelopeRuntime.RuntimeError.alreadyClaimed = error {
                phase = .alreadyClaimed
                await runtime.deleteFiles(id: record.id)
            } else {
                phase = .failed(Self.message(for: error))
            }
        }
    }

    /// The record as it is saved before the sweep's broadcast: settled by
    /// the sweep, which joins the link's own settles.
    nonisolated static func settling(_ record: EnvelopeRecord, attempt: EnvelopeRuntime.SweepAttempt, walletName: String?, now: Date) -> EnvelopeRecord {
        var settling = record
        settling.settle(txids: attempt.txids, amount: attempt.amount, walletName: walletName,
                        height: attempt.height, leftLocked: attempt.leavesLocked, at: now)
        return settling
    }

    /// What a failed sweep leaves in the record: `record` as saved before
    /// the broadcast (or `before` when the sweep failed earlier), `before`
    /// the record before the sweep. Nil: keep it as it is.
    /// - The node refused it as a double spend: another spend took the
    ///   money. Our own earlier claim or reclaim (read as dropped, then
    ///   mined) when there is one: it settles the link again, Reclaimed or
    ///   Claimed by us, until a scan shows another spend. Else a claim made
    ///   elsewhere: Claimed, with no sweep of ours.
    /// - No answer from the node: the sweep may have gone out. It stays
    ///   settled; a settle that dropped opens the link again once its
    ///   grace is over.
    /// - Any other failure sent nothing: the link is as it was.
    /// `transactions`: this wallet's history, where an earlier sweep of ours
    /// that is live or mined shows.
    nonisolated static func afterFailedSweep(_ record: EnvelopeRecord, before: EnvelopeRecord, error: Error,
                                             transactions: [MoneroTransaction] = [], now: Date = Date()) -> EnvelopeRecord? {
        var after = record
        switch error {
        case EnvelopeRuntime.RuntimeError.alreadyClaimed:
            after.undoSettle(to: before)
            if let earlier = earlierOwnSettle(of: before, transactions: transactions) {
                after.resumeSettle(earlier, at: now)
                return after
            }
            after.status = .claimed
            return after
        case EnvelopeRuntime.RuntimeError.sweepUnconfirmed:
            return nil
        default:
            guard record != before else { return nil }
            after.undoSettle(to: before)
            return after
        }
    }

    /// The claim or reclaim of ours from before `record`'s sweep that can
    /// have beaten it: the newest one this wallet's history shows live or
    /// mined, else the newest one it does not show failed. Nil when there
    /// is none.
    nonisolated static func earlierOwnSettle(of record: EnvelopeRecord, transactions: [MoneroTransaction]) -> EnvelopeRecord.OwnSettle? {
        let earlier = record.ownSettles ?? []
        func rows(_ settle: EnvelopeRecord.OwnSettle) -> [MoneroTransaction] {
            transactions.filter { settle.txids.contains($0.id) }
        }
        if let live = earlier.last(where: { rows($0).contains { $0.status != .failed } }) { return live }
        // Not in this history (it paid another wallet, or the history lags).
        return earlier.last { rows($0).isEmpty }
    }

    /// Reads the wallets the money can go to. Keeps the user's pick when
    /// it is still in the list, else takes the default.
    private func loadDestinations() {
        let list = PaymentLinkClaimDestinations.eligible(
            wallets: walletManager.wallets,
            active: runtime.destination,
            activeBalance: walletManager.displayBalance,
            isValidAddress: { walletManager.isValidAddress($0) }
        )
        destinations = list
        if !list.contains(where: { $0.walletId == destinationId }) {
            destinationId = PaymentLinkClaimDestinations.defaultChoice(
                among: list,
                role: record.role,
                fundingWalletId: record.walletId,
                activeWalletId: runtime.destination?.walletId
            )?.walletId
        }
    }

    // MARK: - Status

    /// A sent link's funding block, where the envelope's scan must start.
    private var fundingHeight: UInt64? {
        PaymentLinksStatusChecker.fundingHeight(of: record, in: walletManager.transactions)
    }

    private func update(with observation: EnvelopeObservation) {
        // The store's copy may have learned the funding since this screen
        // opened (the Send flow marks it funded after the broadcast).
        if let stored = store.record(id: record.id, role: record.role) {
            if record.fundingTxid == nil { record.fundingTxid = stored.fundingTxid }
            record.attemptTxids = record.attemptTxids ?? stored.attemptTxids
            record.fundingFailed = stored.fundingFailed
        }
        record = PaymentLinksStatusChecker.applying(observation, to: record, transactions: walletManager.transactions, now: Date()).record
        let status = record.status
        try? store.save(record)
        apply(status: status, observation: observation)
        if status.isSettled {
            Task { await runtime.deleteFiles(id: record.id) }
        }
    }

    private func apply(status: EnvelopeStatus, observation: EnvelopeObservation?) {
        switch status {
        case .created, .notFunded:
            phase = .noFunding
        case .pending:
            phase = .waiting(confirmations: observation?.fundingConfirmations ?? record.confirmations ?? 0)
        case .ready:
            phase = .ready(unlocked: observation?.unlockedBalance ?? record.lastBalance ?? 0)
            if claimWhenReady, record.role == .received, observation != nil {
                claimWhenReady = false
                Task { await sweep() }
            }
        case .claimed:
            if record.role == .received, let txid = record.settleTxid {
                phase = .done(txid: txid, amount: record.settledAmount ?? 0)
            } else {
                phase = .alreadyClaimed
            }
        case .reclaimed:
            if record.role == .sent, let txid = record.settleTxid {
                phase = .done(txid: txid, amount: record.settledAmount ?? 0)
            } else {
                phase = .reclaimed
            }
        }
    }

    private func schedulePolling() {
        pollTask?.cancel()
        let waiting: Bool
        switch phase {
        case .waiting, .noFunding: waiting = true
        // A sent link that is ready can still be claimed by the recipient.
        case .ready: waiting = record.role == .sent
        default: waiting = false
        }
        guard waiting else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard !Task.isCancelled, let self else { return }
                if case .sweeping = self.phase { return }
                guard let observation = try? await self.runtime.poll(envelopeId: self.record.id, estimateSweepFee: self.record.role == .received), !Task.isCancelled else { continue }
                self.update(with: observation)
                if self.record.status.isSettled { return }
            }
        }
    }

    private func watchProgress() {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if case .checking = self.phase {
                    self.phase = .checking(progress: self.runtime.syncProgress)
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    static func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

/// A wallet a claim or reclaim can send the money to, with what its
/// switcher row shows.
struct PaymentLinkClaimDestination: Identifiable, Equatable {
    let wallet: WalletInfo
    /// The wallet's main address: the claim pays it, the row shows it.
    let address: String
    /// The open wallet's balance, or a closed wallet's last known one. Nil
    /// when unknown.
    let balance: Decimal?
    /// The wallet the app has open (the one the envelope stopped).
    let isOpen: Bool

    var id: UUID { wallet.id }
    var walletId: UUID { wallet.id }
    var name: String { wallet.name }
}

/// Which wallets a payment link can be claimed into, and the one it goes to
/// unless the user picks another. Choosing a wallet does not open it: the
/// sweep goes to its main address and the money shows when it next syncs.
enum PaymentLinkClaimDestinations {
    /// In wallet switcher order, each at its main address: the open wallet
    /// at the address the runtime read before it stopped, every other
    /// wallet at the one the Keychain keeps for it (`WalletFileRecords`,
    /// never the plist) when that is valid on this network. A wallet
    /// without one is left out. View-only and hardware wallets can receive,
    /// so they stay in.
    static func eligible(
        wallets: [WalletInfo],
        active: EnvelopeRuntime.Destination?,
        activeBalance: Decimal?,
        isValidAddress: (String) -> Bool,
        keptAddress: (WalletInfo) -> String? = WalletFileRecords.shared.primaryAddress(of:)
    ) -> [PaymentLinkClaimDestination] {
        wallets.compactMap { wallet in
            if let active, active.walletId == wallet.id {
                return PaymentLinkClaimDestination(wallet: wallet, address: active.address, balance: activeBalance, isOpen: true)
            }
            guard let address = keptAddress(wallet)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !address.isEmpty,
                  !NullKeyAddress.isNullKey(address),
                  isValidAddress(address) else { return nil }
            return PaymentLinkClaimDestination(wallet: wallet, address: address, balance: wallet.cachedBalance, isOpen: false)
        }
    }

    /// Claim: the open wallet. Reclaim: the wallet that funded the link, when
    /// it can still receive, else the open wallet.
    static func defaultChoice(
        among destinations: [PaymentLinkClaimDestination],
        role: EnvelopeRecord.Role,
        fundingWalletId: String?,
        activeWalletId: UUID?
    ) -> PaymentLinkClaimDestination? {
        if role == .sent, let fundingId = fundingWalletId.flatMap(UUID.init(uuidString:)),
           let funding = destinations.first(where: { $0.walletId == fundingId }) {
            return funding
        }
        return destinations.first { $0.walletId == activeWalletId }
    }
}
