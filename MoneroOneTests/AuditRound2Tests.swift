import XCTest
@testable import MoneroOne

// The 1.1.1 audit round 2 fixes, phase iG1.

/// UI1. A launch before the first unlock after a restart reads the wallet
/// list as empty and the Keychain as shut. Such a launch must delete no
/// wallet folder and write no setting.
@MainActor
final class LaunchBeforeFirstUnlockTests: XCTestCase {

    private let walletA = "7d096de9fba274aec300d6f20144994b"
    private let walletB = "deadbeefdeadbeefdeadbeefdeadbeef"
    private var root: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchBeforeFirstUnlockTests-\(UUID().uuidString)")
        for name in [walletA, walletB, "metadata"] {
            let dir = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data([1]).write(to: dir.appendingPathComponent("wallet.keys"))
        }
        suiteName = "LaunchBeforeFirstUnlockTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func folders() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
    }

    /// What `WalletManager.init` does with the sweep, on `root`.
    private func sweep(protectedDataAvailable: Bool, walletCount: Int, savedListIsEmpty: Bool,
                       knownIds: Set<String> = []) -> (deleted: [String], passwords: [String]) {
        var passwords: [String] = []
        let deleted = WalletManager.sweepOrphanedWalletCaches(
            in: root,
            knownIds: knownIds,
            allWalletIdsKnown: true,
            allowed: WalletManager.launchSweepAllowed(
                protectedDataAvailable: protectedDataAvailable,
                walletCount: walletCount,
                savedListIsEmpty: savedListIsEmpty
            ),
            deletePassword: { id, _ in passwords.append(id) }
        )
        return (deleted, passwords)
    }

    // MARK: - The sweep

    func testNoSweepWhileProtectedDataIsNotAvailable() {
        XCTAssertFalse(WalletManager.launchSweepAllowed(protectedDataAvailable: false, walletCount: 0, savedListIsEmpty: false))
        XCTAssertFalse(WalletManager.launchSweepAllowed(protectedDataAvailable: false, walletCount: 0, savedListIsEmpty: true))
        XCTAssertFalse(WalletManager.launchSweepAllowed(protectedDataAvailable: false, walletCount: 2, savedListIsEmpty: false))

        // The state of the bug: the list reads as empty, so no id is known.
        let result = sweep(protectedDataAvailable: false, walletCount: 0, savedListIsEmpty: false)
        XCTAssertEqual(result.deleted, [])
        XCTAssertEqual(result.passwords, [], "no wallet-file password is deleted")
        XCTAssertEqual(folders(), [walletA, walletB, "metadata"], "no folder is deleted")
    }

    /// The second guard, with no help from the first: an empty list that is
    /// not the saved list deletes nothing.
    func testNoSweepForAnEmptyListThatIsNotSaved() {
        XCTAssertFalse(WalletManager.launchSweepAllowed(protectedDataAvailable: true, walletCount: 0, savedListIsEmpty: false))

        let result = sweep(protectedDataAvailable: true, walletCount: 0, savedListIsEmpty: false)
        XCTAssertEqual(result.deleted, [])
        XCTAssertEqual(result.passwords, [])
        XCTAssertEqual(folders(), [walletA, walletB, "metadata"])
    }

    /// Remove All and "remove the last wallet" leave their folders to the
    /// next launch's sweep. The saved list is then empty, and the sweep runs.
    func testSweepStillRunsAfterTheLastWalletIsRemoved() {
        XCTAssertTrue(WalletManager.launchSweepAllowed(protectedDataAvailable: true, walletCount: 0, savedListIsEmpty: true))

        let result = sweep(protectedDataAvailable: true, walletCount: 0, savedListIsEmpty: true)
        XCTAssertEqual(Set(result.deleted), [walletA, walletB])
        XCTAssertEqual(Set(result.passwords), [walletA, walletB])
        XCTAssertEqual(folders(), ["metadata"])
    }

    func testSweepWithWalletsKeepsTheirFolders() {
        XCTAssertTrue(WalletManager.launchSweepAllowed(protectedDataAvailable: true, walletCount: 1, savedListIsEmpty: false))

        let result = sweep(protectedDataAvailable: true, walletCount: 1, savedListIsEmpty: false, knownIds: [walletA])
        XCTAssertEqual(result.deleted, [walletB])
        XCTAssertEqual(folders(), [walletA, "metadata"])
    }

    func testOnlyASavedListThatDecodesAsEmptyCountsAsEmpty() throws {
        XCTAssertFalse(WalletStore.isSavedEmptyList(nil), "no saved list: a new install, or UserDefaults does not read")
        XCTAssertFalse(WalletStore.isSavedEmptyList(Data("not a list".utf8)))
        XCTAssertTrue(WalletStore.isSavedEmptyList(try JSONEncoder().encode([WalletInfo]())))

        let wallet = WalletInfo(
            id: UUID(), name: "A", source: .seed(.polyseed), createdAt: Date(), restoreHeight: 0,
            syncResetCount: 0, userCreatedSubaddressIndices: [], cachedPrimaryAddress: nil, cachedBalance: nil)
        XCTAssertFalse(WalletStore.isSavedEmptyList(try JSONEncoder().encode([wallet])))
    }

    // MARK: - The gate

    func testWorkRunsAtOnceWhenProtectedDataIsAvailable() {
        let gate = ProtectedData(keychainAnswers: { true }, defaultsAnswer: { false }, center: nil)
        var runs: [Bool] = []
        gate.whenAvailable { runs.append($0) }
        XCTAssertTrue(gate.isAvailable)
        XCTAssertEqual(runs, [false], "a normal launch runs the work in place, as before")
    }

    func testWorkWaitsForTheFirstUnlockAndRunsOnce() {
        var keychain = false
        var savedList = false
        let gate = ProtectedData(keychainAnswers: { keychain }, defaultsAnswer: { savedList }, center: nil)
        var runs: [Bool] = []
        gate.whenAvailable { runs.append($0) }
        gate.recheck()
        XCTAssertFalse(gate.isAvailable)
        XCTAssertEqual(runs, [])

        // The Keychain answers, but UserDefaults still gives no wallet list:
        // this process may still hold the empty copy.
        keychain = true
        gate.recheck()
        XCTAssertFalse(gate.isAvailable)
        XCTAssertEqual(runs, [])

        savedList = true
        gate.recheck()
        XCTAssertTrue(gate.isAvailable)
        XCTAssertEqual(runs, [true])

        gate.recheck()
        XCTAssertEqual(runs, [true], "the waiting work runs once")
        gate.whenAvailable { runs.append($0) }
        XCTAssertEqual(runs, [true, false])
    }

    func testTheGateHearsTheFirstUnlock() async {
        var answers = false
        let center = NotificationCenter()
        let gate = ProtectedData(keychainAnswers: { answers }, defaultsAnswer: { true }, center: center)
        let ran = expectation(description: "the waiting work ran")
        gate.whenAvailable { late in
            XCTAssertTrue(late)
            ran.fulfill()
        }
        answers = true
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await fulfillment(of: [ran], timeout: 5)
    }

    /// No default is written: the Tor setting move writes "Use Tor off" when
    /// it finds no setting, which is what an unreadable UserDefaults shows.
    func testNoSettingIsWrittenBeforeTheFirstUnlock() {
        var answers = false
        let gate = ProtectedData(keychainAnswers: { answers }, defaultsAnswer: { true }, center: nil)
        let defaults = self.defaults!
        gate.whenAvailable { _ in TorNetwork.migrateLegacySetting(defaults) }
        XCTAssertNil(defaults.object(forKey: TorNetwork.enabledKey))
        XCTAssertTrue((defaults.persistentDomain(forName: suiteName) ?? [:]).isEmpty)

        // After the unlock the real setting is there, and the move reads it.
        defaults.set("127.0.0.1:9050", forKey: TorNetwork.legacyProxyKey)
        answers = true
        gate.recheck()
        XCTAssertEqual(defaults.object(forKey: TorNetwork.enabledKey) as? Bool, true)
    }

    // MARK: - Trusted Locations

    func testTrustedLocationsLoadDeletesNothingBeforeTheFirstUnlock() {
        var deletes = 0
        let keychain = TrustedLocationStore.Keychain(
            read: { .failed },
            write: { _ in false },
            delete: { deletes += 1 }
        )
        // The flag reads as false, as on a fresh install.
        let locked = TrustedLocationStore(keychain: keychain, defaults: defaults, protectedDataAvailable: { false })
        XCTAssertEqual(locked.load(), .unavailable, "the manager loads again later")
        XCTAssertEqual(deletes, 0, "the stored list is not taken for a leftover")
        XCTAssertTrue((defaults.persistentDomain(forName: suiteName) ?? [:]).isEmpty)

        let unlocked = TrustedLocationStore(keychain: keychain, defaults: defaults, protectedDataAvailable: { true })
        XCTAssertEqual(unlocked.load(), .loaded([]))
        XCTAssertEqual(deletes, 1, "a fresh install still drops a leftover item")
    }

    /// The probe is an after-first-unlock item, like the wallet items, and
    /// it answers in a running app.
    func testTheKeychainProbeAnswers() {
        XCTAssertTrue(ProtectedData.keychainProbe())
        XCTAssertTrue(ProtectedData.keychainProbe(), "the second call reads the item the first one made")
        XCTAssertTrue(ProtectedData.shared.isAvailable)
    }
}

/// IG1 + IG2. Once the Trezor signed, the send goes out whatever the sheet
/// does. Cancel is gone from that point, Send waits for the result, and a
/// failure after the send never offers a second send of the same payment.
final class HardwareSendAfterSigningTests: XCTestCase {
    private typealias Sheet = HardwareSessionSheet
    private typealias Manager = WalletManager

    private let sent = WalletManager.HardwareSessionOutcome.sentTransaction(txId: "abc", amount: 2)
    private let send = HardwareSessionSheet.Intent.send(to: "recipient", amount: 1, memo: nil)

    // MARK: - IG1 A: the sheet

    func testNoCancelOnceTheBroadcastStarts() {
        let before: [Manager.HardwareSessionState] = [
            .idle, .connecting, .openingFull, .syncingFull(progress: 0.5, blocksRemaining: 3), .syncingKeyImages, .signing,
        ]
        for state in before {
            XCTAssertTrue(Sheet.offersCancel(state: state), "\(state): Cancel still stops the session")
        }
        XCTAssertFalse(Sheet.offersCancel(state: .broadcasting), "the node gets the transaction")
        XCTAssertFalse(Sheet.offersCancel(state: .tearingDown), "the session already ends")
    }

    // MARK: - IG1 B: Send after the sheet closed

    func testASendInFlightIsARunningSessionPastTheBroadcastStep() {
        XCTAssertTrue(Manager.hardwareSendInFlight(running: true, reachedBroadcast: true))
        XCTAssertFalse(Manager.hardwareSendInFlight(running: true, reachedBroadcast: false), "a Cancel before the broadcast sends nothing")
        XCTAssertFalse(Manager.hardwareSendInFlight(running: false, reachedBroadcast: true))
        XCTAssertFalse(Manager.hardwareSendInFlight(running: false, reachedBroadcast: false))
    }

    @MainActor
    func testANewManagerHasNoSendInFlight() async {
        let manager = WalletManager()
        XCTAssertFalse(manager.hardwareSendInFlight)
        // With no session the wait returns at once.
        await manager.waitForHardwareSession()
    }

    /// The sheet closed while the send still ran. Send shows Sent or
    /// "Transaction Status Unknown", never Review with Confirm live.
    func testALateSheetCloseNeverGoesBackToReviewWhileTheSendIsInDoubt() {
        typealias Result = SendFlowView.HardwareSheetResult
        func result(_ outcome: Manager.HardwareSessionOutcome?) -> Result {
            SendFlowView.hardwareSheetResult(outcome: outcome, sendWasInFlight: true)
        }
        XCTAssertEqual(result(sent), .sent(txId: "abc", paid: 2))
        XCTAssertEqual(result(nil), .statusUnknown, "no result after the broadcast step: it may have gone out")
        XCTAssertEqual(result(.syncedOnly), .statusUnknown)
        XCTAssertEqual(result(.failed(message: "m", mayHaveSent: true)), .statusUnknown)
        // The node refused the transaction: nothing went out, a new send is safe.
        XCTAssertEqual(result(.failed(message: "m", mayHaveSent: false)), .review)
    }

    /// A Cancel before the broadcast step is as before: nothing went out.
    func testAnEarlySheetCloseStillGoesBackToReview() {
        func result(_ outcome: Manager.HardwareSessionOutcome?) -> SendFlowView.HardwareSheetResult {
            SendFlowView.hardwareSheetResult(outcome: outcome, sendWasInFlight: false)
        }
        XCTAssertEqual(result(nil), .review)
        XCTAssertEqual(result(.syncedOnly), .review)
        XCTAssertEqual(result(.failed(message: "m", mayHaveSent: false)), .review)
        XCTAssertEqual(result(.failed(message: "m", mayHaveSent: true)), .statusUnknown)
        XCTAssertEqual(result(sent), .sent(txId: "abc", paid: 2))
    }

    // MARK: - IG2: the view wallet does not start again after the send

    func testAFailureAfterTheSendKeepsTheSentOutcome() {
        XCTAssertEqual(Manager.outcomeAfterViewRestoreFailure(sentTxId: "abc", amount: 2, message: "m"), sent)
        XCTAssertEqual(Manager.outcomeAfterViewRestoreFailure(sentTxId: nil, amount: nil, message: "m"),
                       .failed(message: "m", mayHaveSent: false), "a sync-only run sent nothing")
    }

    func testNoTryAgainAfterASendThatWentOut() {
        XCTAssertTrue(Sheet.failureCameAfterSend(sent))
        XCTAssertFalse(Sheet.failureOffersTryAgain(outcome: sent, intent: send, linkFundingAddress: nil))
        XCTAssertFalse(Sheet.failureOffersTryAgain(outcome: sent, intent: .sendAll(to: "recipient", memo: nil), linkFundingAddress: nil))
        // Send then shows Sent, not Review.
        XCTAssertEqual(SendFlowView.hardwareSheetResult(outcome: sent, sendWasInFlight: false), .sent(txId: "abc", paid: 2))
    }

    /// The other failures keep their buttons.
    func testTryAgainIsAsBeforeForTheOtherFailures() {
        let nothingSent = Manager.HardwareSessionOutcome.failed(message: "m", mayHaveSent: false)
        XCTAssertFalse(Sheet.failureCameAfterSend(nothingSent))
        XCTAssertFalse(Sheet.failureCameAfterSend(nil))
        XCTAssertTrue(Sheet.failureOffersTryAgain(outcome: nothingSent, intent: send, linkFundingAddress: nil))
        XCTAssertTrue(Sheet.failureOffersTryAgain(outcome: nil, intent: .syncSentTransactions, linkFundingAddress: nil))
        XCTAssertFalse(Sheet.failureOffersTryAgain(outcome: .failed(message: "m", mayHaveSent: true), intent: send, linkFundingAddress: nil))
        XCTAssertFalse(Sheet.failureOffersTryAgain(outcome: nothingSent, intent: send, linkFundingAddress: "recipient"),
                       "a payment link's funding has one attempt")
    }
}
