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

    // MARK: - The gate asks again (first unlock, design 1)

    /// At the unlock the Keychain answers while UserDefaults still gives no
    /// wallet list for a moment. No second notice comes: the gate asks
    /// again by itself.
    func testTheGateAsksAgainWhenUserDefaultsLagsBehindTheUnlock() async {
        var keychain = false
        var asked = 0
        let gate = ProtectedData(keychainAnswers: { keychain }, defaultsAnswer: { asked += 1; return asked > 2 },
                                 center: nil, retryWait: .milliseconds(20))
        let ran = expectation(description: "the waiting work ran")
        gate.whenAvailable { late in
            XCTAssertTrue(late)
            ran.fulfill()
        }
        keychain = true
        gate.recheck()
        XCTAssertFalse(gate.isAvailable, "UserDefaults gave no wallet list yet")
        await fulfillment(of: [ran], timeout: 3)
        XCTAssertTrue(gate.isAvailable)
        XCTAssertEqual(asked, 3)
    }

    /// A phone with no wallet never gives a saved list: the gate stops
    /// asking after a few tries. The next notice starts again.
    func testTheGateStopsAskingAfterAFewTries() async throws {
        var keychain = false
        var asked = 0
        let gate = ProtectedData(keychainAnswers: { keychain }, defaultsAnswer: { asked += 1; return false },
                                 center: nil, retryWait: .milliseconds(5))
        gate.recheck()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(asked, 0, "the Keychain does not answer: the phone is still locked, nothing to ask")

        keychain = true
        gate.recheck()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(gate.isAvailable)
        XCTAssertEqual(asked, 1 + ProtectedData.retries)
    }

    // MARK: - Price alerts (first unlock, design 1)

    private func alert(_ price: Double) -> PriceAlert {
        PriceAlert(targetPrice: price, alertType: .above, currency: "usd")
    }

    private func storedAlerts() -> [PriceAlert] {
        defaults.data(forKey: "priceAlerts").flatMap { try? JSONDecoder().decode([PriceAlert].self, from: $0) } ?? []
    }

    /// The service was made while UserDefaults read as empty. An alert
    /// added after the unlock must join the saved alerts, not replace them.
    func testAnAlertAddedAfterALateUnlockJoinsTheSavedAlerts() throws {
        var answers = false
        let gate = ProtectedData(keychainAnswers: { answers }, defaultsAnswer: { true }, center: nil)
        // Before the first unlock UserDefaults gives nothing.
        let service = PriceAlertService(defaults: defaults, gate: gate)
        XCTAssertEqual(service.alerts.count, 0)

        // After the unlock the 3 saved alerts read back.
        let saved = [alert(100), alert(200), alert(300)]
        defaults.set(try JSONEncoder().encode(saved), forKey: "priceAlerts")
        answers = true
        gate.recheck()
        XCTAssertEqual(service.alerts.map(\.id), saved.map(\.id), "the saved alerts did not load when the gate opened")

        service.addAlert(type: .below, targetPrice: 50, currency: "usd")
        XCTAssertEqual(storedAlerts().count, 4, "the added alert replaced the saved alerts")
        XCTAssertEqual(Array(storedAlerts().map(\.id).prefix(3)), saved.map(\.id))
    }

    /// While the stores cannot be read the list in memory is not the saved
    /// list, so no save runs.
    func testNoAlertSaveWhileTheGateIsShut() throws {
        let gate = ProtectedData(keychainAnswers: { false }, defaultsAnswer: { true }, center: nil)
        let service = PriceAlertService(defaults: defaults, gate: gate)
        // The saved alerts, which this process cannot read yet.
        let saved = [alert(100), alert(200), alert(300)]
        defaults.set(try JSONEncoder().encode(saved), forKey: "priceAlerts")

        service.addAlert(type: .below, targetPrice: 50, currency: "usd")
        XCTAssertEqual(storedAlerts().map(\.id), saved.map(\.id), "a save while the gate is shut replaced the saved alerts")
    }

    /// A normal launch: the gate is open and every change saves, as before.
    func testAlertsSaveOnANormalLaunch() {
        let gate = ProtectedData(keychainAnswers: { true }, defaultsAnswer: { true }, center: nil)
        let service = PriceAlertService(defaults: defaults, gate: gate)
        service.addAlert(type: .above, targetPrice: 100, currency: "usd")
        service.addAlert(type: .below, targetPrice: 50, currency: "usd")
        XCTAssertEqual(storedAlerts().count, 2)
        service.removeAlert(service.alerts[0])
        XCTAssertEqual(storedAlerts().map(\.targetPrice), [50])
        XCTAssertEqual(PriceAlertService(defaults: defaults, gate: gate).alerts.map(\.targetPrice), [50])
    }

    // MARK: - First unlock, design 2

    /// A process that started before the first unlock shows the plain
    /// launch background in place of Disclaimer and Welcome, until the
    /// stores are confirmed or the wait is over.
    func testTheCoverTakesThePlaceOfDisclaimerAndWelcome() {
        var unlocked = false
        let gate = ProtectedData(keychainAnswers: { unlocked }, defaultsAnswer: { true }, center: nil)
        func cover(waitedOut: Bool = false, accepted: Bool, hasWallet: Bool) -> Bool {
            ContentView.showsCover(storesReadable: gate.isAvailable, waitedOut: waitedOut,
                                   hasAcceptedDisclaimer: accepted, hasWallet: hasWallet)
        }
        XCTAssertTrue(cover(accepted: false, hasWallet: false), "Disclaimer showed")
        XCTAssertTrue(cover(accepted: true, hasWallet: false), "Welcome showed")
        // The lock screen is never covered.
        XCTAssertFalse(cover(accepted: true, hasWallet: true))
        // The time limit: a process with nothing saved never confirms.
        XCTAssertFalse(cover(waitedOut: true, accepted: false, hasWallet: false))
        XCTAssertFalse(cover(waitedOut: true, accepted: true, hasWallet: false))

        unlocked = true
        gate.recheck()
        XCTAssertFalse(cover(accepted: false, hasWallet: false))
        XCTAssertFalse(cover(accepted: true, hasWallet: false))
    }

    /// A new install on an unlocked phone: nothing is saved, and the gate
    /// is open from the start. Disclaimer and Welcome show at once.
    func testANewInstallOnAnUnlockedPhoneShowsNoCover() {
        let gate = ProtectedData(keychainAnswers: { true }, defaultsAnswer: { false }, center: nil)
        XCTAssertTrue(gate.isAvailable)
        for accepted in [false, true] {
            XCTAssertFalse(ContentView.showsCover(storesReadable: gate.isAvailable, waitedOut: false,
                                                  hasAcceptedDisclaimer: accepted, hasWallet: false))
        }
    }

    /// No wallet list is saved (a new install, Remove All) and the process
    /// started before the first unlock. The marker of an earlier launch
    /// reads back, so the gate opens. With nothing to read back the gate
    /// stays shut: UserDefaults can still be empty.
    func testTheMarkerOfAnEarlierLaunchOpensTheGateWithNoWalletList() {
        var unlocked = false
        let defaults = self.defaults!
        let gate = ProtectedData(
            keychainAnswers: { unlocked },
            defaultsAnswer: { ProtectedData.defaultsReadBack(listSaved: false, defaults: defaults) },
            center: nil, retryWait: .milliseconds(1)
        )
        unlocked = true
        gate.recheck()
        XCTAssertFalse(gate.isAvailable)

        defaults.set(true, forKey: ProtectedData.readableMarkerKey)
        gate.recheck()
        XCTAssertTrue(gate.isAvailable)
    }

    /// Each launch that can read the stores saves the marker (the test
    /// host is such a launch).
    func testALaunchWithReadableStoresSavesTheMarker() {
        XCTAssertTrue(UserDefaults.standard.bool(forKey: ProtectedData.readableMarkerKey))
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

// MARK: - IG4, IG5, UI6: Change PIN cut off by a process kill

/// A process kill at any Keychain write of Change PIN must leave one PIN
/// (the old one or the new one) that opens every wallet, and a lock screen
/// that takes a PIN of that length.
@MainActor
final class ChangePinKillTests: XCTestCase {

    private let oldPin = "1234"
    private let newPin = "123456"
    private let keychain = KeychainStorage()
    private let store = WalletStore()
    /// A real mainnet address (the Monero general fund).
    private let realAddress = "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A"
    private let viewKey = String(repeating: "ab", count: 32)
    private var lengthBefore: Any?

    override func setUp() async throws {
        UserDefaults.standard.set(false, forKey: "isTestnet")
        lengthBefore = UserDefaults.standard.object(forKey: "preferredPINLength")
        KeychainStorage.failWriteForTesting = nil
        KeychainStorage.relaunchForTesting()
        WalletManager().deleteAllWallets()
        keychain.resetFailedAttempts()
    }

    override func tearDown() async throws {
        KeychainStorage.failWriteForTesting = nil
        KeychainStorage.relaunchForTesting()
        keychain.settlePinChange()
        WalletManager().deleteAllWallets()
        keychain.resetFailedAttempts()
        UserDefaults.standard.set(lengthBefore, forKey: "preferredPINLength")
        UserDefaults.standard.removeObject(forKey: "isTestnet")
    }

    // MARK: - Fixture

    private struct Fixture {
        let plainId: UUID
        let plainWords: String
        let passphraseId: UUID
        let passphraseWords: String
        let writtenWords: String
        let viewOnlyId: UUID
        var ids: [UUID] { [plainId, passphraseId, viewOnlyId] }
    }

    /// A plain seed wallet, a seed-passphrase wallet and a view-only wallet,
    /// all under the 4-digit `oldPin`.
    private func addThreeWallets() throws -> Fixture {
        let manager = WalletManager()
        let plain = manager.generatePolyseed()
        try manager.addWallet(name: "Plain", mnemonic: plain, pin: oldPin)
        let plainId = try XCTUnwrap(manager.activeWallet?.id)

        let created = try SeedPassphraseDerivation.create(words: manager.generatePolyseed(), passphrase: "correct horse battery")
        try manager.addWallet(name: "Passphrase", mnemonic: created.walletWords, pin: oldPin, displayMnemonic: created.displayWords)
        let passphraseId = try XCTUnwrap(manager.activeWallet?.id)

        let viewOnlyId = UUID()
        try keychain.saveViewOnly(address: realAddress, viewKey: viewKey, pin: oldPin, walletId: viewOnlyId)
        store.addWallet(WalletInfo(
            id: viewOnlyId, name: "View only", source: .viewOnly, createdAt: Date(), restoreHeight: 3_500_000,
            syncResetCount: 0, userCreatedSubaddressIndices: [], cachedPrimaryAddress: realAddress,
            cachedBalance: nil, derivedWalletId: String(repeating: "3", count: 32)
        ))
        setLength(oldPin.count)
        return Fixture(plainId: plainId, plainWords: plain.joined(separator: " "), passphraseId: passphraseId,
                       passphraseWords: created.walletWords.joined(separator: " "),
                       writtenWords: created.displayWords.joined(separator: " "), viewOnlyId: viewOnlyId)
    }

    /// The PIN length as the app saves it with a PIN.
    private func setLength(_ length: Int) {
        keychain.savePinLength(length)
        UserDefaults.standard.set(length, forKey: "preferredPINLength")
    }

    /// The PIN length the lock screen asks for (`UnlockView`).
    private func lockScreenLength() -> Int {
        if UserDefaults.standard.object(forKey: "preferredPINLength") != nil {
            return UserDefaults.standard.integer(forKey: "preferredPINLength")
        }
        return KeychainStorage().getPinLength() ?? 6
    }

    /// The one PIN that opens every wallet, read by a fresh `KeychainStorage`
    /// as after a launch. Fails when a wallet opens with no PIN, with both,
    /// or with another PIN than the other wallets, or shows other words.
    /// Words are compared without printing them.
    private func pinThatOpensEveryWallet(_ f: Fixture, _ note: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let fresh = KeychainStorage()
        let oldOpensFirst = try fresh.getSeed(pin: oldPin, walletId: f.plainId) != nil
        fresh.resetFailedAttempts()
        let winner = oldOpensFirst ? oldPin : newPin
        let loser = oldOpensFirst ? newPin : oldPin

        XCTAssertTrue(try fresh.getSeed(pin: winner, walletId: f.plainId) == f.plainWords, "Plain seed, \(note)", file: file, line: line)
        fresh.resetFailedAttempts()
        XCTAssertTrue(try fresh.getDisplaySeed(pin: winner, walletId: f.plainId) == nil, "A plain wallet has no written words apart, \(note)", file: file, line: line)
        XCTAssertTrue(try fresh.getSeed(pin: winner, walletId: f.passphraseId) == f.passphraseWords, "Passphrase wallet seed, \(note)", file: file, line: line)
        fresh.resetFailedAttempts()
        XCTAssertTrue(try fresh.getDisplaySeed(pin: winner, walletId: f.passphraseId) == f.writtenWords, "Written words, \(note)", file: file, line: line)
        fresh.resetFailedAttempts()
        let keys = try fresh.getViewOnly(pin: winner, walletId: f.viewOnlyId)
        fresh.resetFailedAttempts()
        XCTAssertTrue(keys?.address == realAddress && keys?.viewKey == viewKey, "View-only keys, \(note)", file: file, line: line)

        XCTAssertTrue(try fresh.getSeed(pin: loser, walletId: f.plainId) == nil, "Two PINs open the plain wallet, \(note)", file: file, line: line)
        fresh.resetFailedAttempts()
        XCTAssertTrue(try fresh.getSeed(pin: loser, walletId: f.passphraseId) == nil, "Two PINs open the passphrase wallet, \(note)", file: file, line: line)
        fresh.resetFailedAttempts()
        XCTAssertTrue(try fresh.getDisplaySeed(pin: loser, walletId: f.passphraseId) == nil, "Two PINs show the written words, \(note)", file: file, line: line)
        fresh.resetFailedAttempts()
        XCTAssertTrue(try fresh.getViewOnly(pin: loser, walletId: f.viewOnlyId) == nil, "Two PINs open the view-only wallet, \(note)", file: file, line: line)
        fresh.resetFailedAttempts()
        XCTAssertFalse(fresh.hasPendingPinChangeForTesting, "No change is left open, \(note)", file: file, line: line)
        return winner
    }

    /// Every wallet back on the old PIN, as before a change.
    private func putBack(_ before: [KeychainStorage.WalletItemsSnapshot]) {
        KeychainStorage.failWriteForTesting = nil
        KeychainStorage.relaunchForTesting()
        keychain.settlePinChange()
        for snapshot in before { XCTAssertTrue(keychain.restoreWalletItems(snapshot)) }
        setLength(oldPin.count)
    }

    /// The three wallets' items under `newPin`, sealed and not stored.
    private func sealedUnderTheNewPin(_ f: Fixture) throws -> [KeychainStorage.WalletItems] {
        [
            try keychain.seedItems(f.plainWords, displaySeed: nil, pin: newPin, walletId: f.plainId),
            try keychain.seedItems(f.passphraseWords, displaySeed: f.writtenWords, pin: newPin, walletId: f.passphraseId),
            try keychain.viewOnlyItems(address: realAddress, viewKey: viewKey, pin: newPin, walletId: f.viewOnlyId),
        ]
    }

    // MARK: - A kill at every write

    func testAKillAtEveryKeychainWriteLeavesOnePinForEveryWallet() throws {
        let f = try addThreeWallets()
        let before = try f.ids.map { try keychain.snapshotWalletItems(walletId: $0) }

        // A change that is not cut off, to count its Keychain writes.
        KeychainStorage.writesForTesting = 0
        try WalletManager().changePIN(from: oldPin, to: newPin)
        let writes = KeychainStorage.writesForTesting
        XCTAssertGreaterThan(writes, 9, "3 wallets, 3 items or more each")
        XCTAssertEqual(try pinThatOpensEveryWallet(f, "no kill"), newPin)

        var ended: [String: Int] = [:]
        for k in 0...writes {
            putBack(before)

            // The process dies after `k` writes.
            let manager = WalletManager()
            KeychainStorage.writesUntilKillForTesting = k
            try? manager.changePIN(from: oldPin, to: newPin)

            // The next launch.
            KeychainStorage.relaunchForTesting()
            _ = WalletManager()
            let winner = try pinThatOpensEveryWallet(f, "killed after write \(k) of \(writes)")
            XCTAssertEqual(lockScreenLength(), winner.count, "The lock screen takes the PIN that opens the wallets, killed after write \(k) of \(writes)")
            ended[winner, default: 0] += 1
        }
        XCTAssertNotNil(ended[oldPin], "An early kill ends on the old PIN")
        XCTAssertNotNil(ended[newPin], "A late kill ends on the new PIN")
    }

    /// A write fails in the second wallet, and the process dies while the
    /// wallets are put back.
    func testAKillWhileAFailedChangeIsPutBackLeavesOnePinForEveryWallet() throws {
        let f = try addThreeWallets()
        let before = try f.ids.map { try keychain.snapshotWalletItems(walletId: $0) }
        let changes = try sealedUnderTheNewPin(f)
        let failing = "one.monero.MoneroOne.wallet.\(f.passphraseId.uuidString).seed"
        func failOneWrite() {
            var failures = 0
            KeychainStorage.failWriteForTesting = { account in
                guard account == failing, failures == 0 else { return false }
                failures += 1
                return true
            }
        }

        // No kill: every wallet goes back to the old PIN.
        failOneWrite()
        KeychainStorage.writesForTesting = 0
        XCTAssertThrowsError(try keychain.commitPinChange(changes, newPin: newPin))
        let writes = KeychainStorage.writesForTesting
        KeychainStorage.failWriteForTesting = nil
        XCTAssertEqual(try pinThatOpensEveryWallet(f, "a failed write, no kill"), oldPin)
        XCTAssertEqual(lockScreenLength(), oldPin.count)

        var ended: [String: Int] = [:]
        for k in 0...writes {
            putBack(before)
            failOneWrite()
            KeychainStorage.writesUntilKillForTesting = k
            XCTAssertThrowsError(try keychain.commitPinChange(changes, newPin: newPin))

            // The next launch: the first read of a wallet's items settles it.
            KeychainStorage.failWriteForTesting = nil
            KeychainStorage.relaunchForTesting()
            let winner = try pinThatOpensEveryWallet(f, "a failed write, killed after write \(k) of \(writes)")
            XCTAssertEqual(lockScreenLength(), winner.count, "Lock screen length, a failed write, killed after write \(k) of \(writes)")
            ended[winner, default: 0] += 1
        }
        XCTAssertNotNil(ended[oldPin])
        XCTAssertNotNil(ended[newPin], "A kill in the middle of the put-back ends on the new PIN")
    }

    /// One item that cannot be written at all (not in the change, not in the
    /// put-back, not at the next launch): every wallet stays on the old PIN,
    /// and no change is left for a launch to write half of.
    func testAnItemThatCannotBeWrittenLeavesEveryWalletOnTheOldPin() throws {
        let f = try addThreeWallets()
        let failing = "one.monero.MoneroOne.wallet.\(f.passphraseId.uuidString).seed"
        KeychainStorage.failWriteForTesting = { $0 == failing }
        XCTAssertThrowsError(try WalletManager().changePIN(from: oldPin, to: newPin))

        KeychainStorage.relaunchForTesting()
        XCTAssertEqual(try pinThatOpensEveryWallet(f, "an item that cannot be written"), oldPin)
        XCTAssertEqual(lockScreenLength(), oldPin.count)
    }

    /// The process dies again while the next launch finishes the change.
    func testAKillWhileACutOffChangeIsFinishedEndsOnTheNewPin() throws {
        let f = try addThreeWallets()
        let before = try f.ids.map { try keychain.snapshotWalletItems(walletId: $0) }
        let changes = try sealedUnderTheNewPin(f)

        /// The first kill: only the stored change reached the Keychain.
        func cutAfterTheChangeIsStored() {
            putBack(before)
            KeychainStorage.writesUntilKillForTesting = 1
            XCTAssertThrowsError(try keychain.commitPinChange(changes, newPin: newPin))
            KeychainStorage.relaunchForTesting()
            XCTAssertTrue(keychain.hasPendingPinChangeForTesting)
        }

        cutAfterTheChangeIsStored()
        KeychainStorage.writesForTesting = 0
        XCTAssertTrue(KeychainStorage().settlePinChange())
        let writes = KeychainStorage.writesForTesting
        XCTAssertGreaterThan(writes, 9)

        for k in 0...writes {
            cutAfterTheChangeIsStored()
            // The second kill, in the launch that finishes the change.
            KeychainStorage.writesUntilKillForTesting = k
            _ = KeychainStorage().settlePinChange()
            // The third launch.
            KeychainStorage.relaunchForTesting()
            XCTAssertEqual(try pinThatOpensEveryWallet(f, "second kill after write \(k) of \(writes)"), newPin)
            XCTAssertEqual(lockScreenLength(), newPin.count, "Lock screen length, second kill after write \(k) of \(writes)")
        }
    }

    // MARK: - Seed shown, receive address, send destination

    /// A change that a kill cut off right after it was decided: after the
    /// next launch the new PIN shows the same words, the words give the same
    /// receive address, and the send destination is the same address.
    func testACutOffChangeKeepsSeedsAndAddresses() async throws {
        let f = try addThreeWallets()
        let probe = MoneroWallet()
        let plainAddress = try await probe.probePrimaryAddress(seed: f.plainWords.split(separator: " ").map(String.init), networkType: .mainnet)
        let passphraseAddress = try await probe.probePrimaryAddress(seed: f.passphraseWords.split(separator: " ").map(String.init), networkType: .mainnet)

        let manager = WalletManager()
        KeychainStorage.writesUntilKillForTesting = 1
        XCTAssertThrowsError(try manager.changePIN(from: oldPin, to: newPin))
        KeychainStorage.relaunchForTesting()
        let relaunched = WalletManager()

        // Seed shown.
        XCTAssertEqual(try pinThatOpensEveryWallet(f, "cut off after the change was decided"), newPin)
        XCTAssertEqual(lockScreenLength(), newPin.count)
        XCTAssertEqual(relaunched.wallets.map(\.id), f.ids, "The wallet list is as before")
        // Receive address.
        let fresh = KeychainStorage()
        let plainAfter = try XCTUnwrap(try fresh.getSeed(pin: newPin, walletId: f.plainId)).split(separator: " ").map(String.init)
        let passphraseAfter = try XCTUnwrap(try fresh.getSeed(pin: newPin, walletId: f.passphraseId)).split(separator: " ").map(String.init)
        let plainAddressAfter = try await probe.probePrimaryAddress(seed: plainAfter, networkType: .mainnet)
        let passphraseAddressAfter = try await probe.probePrimaryAddress(seed: passphraseAfter, networkType: .mainnet)
        XCTAssertEqual(plainAddressAfter, plainAddress, "Receive address")
        XCTAssertEqual(passphraseAddressAfter, passphraseAddress, "Receive address of the passphrase wallet")
        // Send destination.
        let viewOnly = try XCTUnwrap(try fresh.getViewOnly(pin: newPin, walletId: f.viewOnlyId))
        XCTAssertEqual(viewOnly.address, realAddress)
        for address in [plainAddressAfter, passphraseAddressAfter, viewOnly.address] {
            XCTAssertNoThrow(try MoneroWallet.checkRecipient(address), "Send destination")
            XCTAssertTrue(relaunched.isValidAddress(address))
        }
        fresh.resetFailedAttempts()
    }

    // MARK: - The stored format

    /// A finished change leaves each wallet with the items a plain save
    /// writes (the 1.1.0 items, and the written words of a passphrase
    /// wallet), of the same sizes, and nothing else.
    func testAFinishedChangeLeavesTheItemsOfAPlainSave() throws {
        let f = try addThreeWallets()
        let savedSizes = f.ids.map { keychain.walletItemSizesForTesting(walletId: $0) }
        XCTAssertEqual(savedSizes.map { Set($0.keys) }, [["seed", "pinhash", "salt"], ["seed", "displayseed", "pinhash", "salt"], ["viewonly", "pinhash", "salt"]])
        XCTAssertEqual(try pinThatOpensEveryWallet(f, "written by a plain save"), oldPin)

        try WalletManager().changePIN(from: oldPin, to: newPin)

        XCTAssertEqual(f.ids.map { keychain.walletItemSizesForTesting(walletId: $0) }, savedSizes)
        XCTAssertEqual(try pinThatOpensEveryWallet(f, "after the change"), newPin)
        XCTAssertEqual(lockScreenLength(), newPin.count)
        XCTAssertEqual(keychain.getPinLength(), newPin.count)

        // And back, as a second change does.
        try WalletManager().changePIN(from: newPin, to: oldPin)
        XCTAssertEqual(f.ids.map { keychain.walletItemSizesForTesting(walletId: $0) }, savedSizes)
        XCTAssertEqual(try pinThatOpensEveryWallet(f, "after the change back"), oldPin)
        XCTAssertEqual(lockScreenLength(), oldPin.count)
    }

    /// A removed wallet gets no items back from a change that was cut off.
    func testACutOffChangeGivesARemovedWalletNoItems() throws {
        let f = try addThreeWallets()
        let changes = try sealedUnderTheNewPin(f)
        KeychainStorage.writesUntilKillForTesting = 1
        XCTAssertThrowsError(try keychain.commitPinChange(changes, newPin: newPin))
        keychain.deleteViewOnly(walletId: f.viewOnlyId)
        for suffix in ["pinhash", "salt"] {
            keychain.deleteKeychainAccount("one.monero.MoneroOne.wallet.\(f.viewOnlyId.uuidString).\(suffix)")
        }

        KeychainStorage.relaunchForTesting()
        XCTAssertTrue(KeychainStorage().settlePinChange())
        XCTAssertEqual(keychain.walletItemSizesForTesting(walletId: f.viewOnlyId), [:])
        XCTAssertTrue(try keychain.getSeed(pin: newPin, walletId: f.plainId) == f.plainWords)
        XCTAssertFalse(keychain.hasPendingPinChangeForTesting)
    }

    /// R-IA1. A launch could not finish a stored change (a Keychain write
    /// failed), and the user removed every wallet. The stored change must go
    /// with the wallets: left behind, it sets its PIN length for the lock
    /// screen when the next wallet is saved, and that wallet's PIN has
    /// another length.
    func testRemoveAllDropsAStoredChangeAndItsPinLength() throws {
        let f = try addThreeWallets()
        KeychainStorage.writesUntilKillForTesting = 1
        XCTAssertThrowsError(try keychain.commitPinChange(try sealedUnderTheNewPin(f), newPin: newPin))

        // The next launch cannot finish the change.
        KeychainStorage.relaunchForTesting()
        let failing = "one.monero.MoneroOne.wallet.\(f.plainId.uuidString).seed"
        KeychainStorage.failWriteForTesting = { $0 == failing }
        let manager = WalletManager()
        XCTAssertTrue(keychain.hasPendingPinChangeForTesting, "the test did not leave a stored change")

        manager.deleteAllWallets()
        XCTAssertFalse(keychain.hasPendingPinChangeForTesting, "Remove All left the stored change")

        // A new wallet with a PIN of the old length. Onboarding sets the
        // length before the save.
        KeychainStorage.failWriteForTesting = nil
        setLength(oldPin.count)
        try manager.addWallet(name: "New", mnemonic: manager.generatePolyseed(), pin: oldPin)
        XCTAssertEqual(lockScreenLength(), oldPin.count, "the lock screen took the PIN length of a change that no wallet has")
        XCTAssertEqual(keychain.getPinLength(), oldPin.count)
        XCTAssertFalse(keychain.hasPendingPinChangeForTesting)
    }

    /// R-ID4. The same, with the single delete of each wallet in place of
    /// Remove All (also a Remove All cut off after the deletes). The last
    /// delete drops the stored change.
    func testDeletingTheLastWalletDropsAStoredChangeAndItsPinLength() throws {
        let f = try addThreeWallets()
        KeychainStorage.writesUntilKillForTesting = 1
        XCTAssertThrowsError(try keychain.commitPinChange(try sealedUnderTheNewPin(f), newPin: newPin))

        // The next launch cannot finish the change.
        KeychainStorage.relaunchForTesting()
        let failing = "one.monero.MoneroOne.wallet.\(f.plainId.uuidString).seed"
        KeychainStorage.failWriteForTesting = { $0 == failing }
        let manager = WalletManager()
        XCTAssertTrue(keychain.hasPendingPinChangeForTesting, "the test did not leave a stored change")

        for id in manager.wallets.map(\.id) {
            manager.deleteWallet(id: id)
        }
        XCTAssertTrue(manager.wallets.isEmpty)
        XCTAssertFalse(keychain.hasPendingPinChangeForTesting, "the last delete left the stored change")

        KeychainStorage.failWriteForTesting = nil
        setLength(oldPin.count)
        try manager.addWallet(name: "New", mnemonic: manager.generatePolyseed(), pin: oldPin)
        XCTAssertEqual(lockScreenLength(), oldPin.count, "the lock screen took the PIN length of a change that no wallet has")
        XCTAssertEqual(keychain.getPinLength(), oldPin.count)
    }
}

// MARK: - No wallet save while the stores are not confirmed (first unlock, design 2)

@MainActor
final class SaveBeforeFirstUnlockTests: XCTestCase {

    private let pin = "123456"
    private let listKey = "one.monero.walletStore.wallets"
    /// The gate of a process that started before the first unlock.
    private let shut = ProtectedData(keychainAnswers: { false }, defaultsAnswer: { false }, center: nil)
    /// A real mainnet address (the Monero general fund).
    private let realAddress = "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A"
    private var lengthBefore: Any?
    private var keychainLengthBefore: Int?

    override func setUp() async throws {
        UserDefaults.standard.set(false, forKey: "isTestnet")
        lengthBefore = UserDefaults.standard.object(forKey: "preferredPINLength")
        keychainLengthBefore = KeychainStorage().getPinLength()
        WalletManager().deleteAllWallets()
    }

    override func tearDown() async throws {
        if WalletStore().loadWallets().isEmpty {
            UserDefaults.standard.removeObject(forKey: listKey)
        }
        WalletManager().deleteAllWallets()
        if let keychainLengthBefore { KeychainStorage().savePinLength(keychainLengthBefore) }
        UserDefaults.standard.set(lengthBefore, forKey: "preferredPINLength")
        UserDefaults.standard.removeObject(forKey: "isTestnet")
    }

    /// A gate that is shut until `open` runs, as in a process that started
    /// before the first unlock. When it opens, `manager` reads the stored
    /// list again, as `WalletManager.init` arranges.
    private func lateGate(for manager: WalletManager) -> (gate: ProtectedData, open: () -> Void) {
        final class Unlocked { var yes = false }
        let unlocked = Unlocked()
        let gate = ProtectedData(keychainAnswers: { unlocked.yes }, defaultsAnswer: { unlocked.yes }, center: nil)
        gate.whenAvailable { late in
            if late { manager.reloadWalletListAfterFirstUnlock() }
        }
        return (gate, { unlocked.yes = true })
    }

    private func assertSaveFailed(_ error: Error, _ what: String, line: UInt = #line) {
        guard case WalletError.saveFailed = error else {
            return XCTFail("\(what): \(error)", line: line)
        }
    }

    /// The list in memory is empty and the store holds a wallet. The same
    /// words must not be saved as a second wallet, and no other wallet is
    /// saved either.
    func testNoWalletIsSavedWhileTheStoresAreNotConfirmed() async throws {
        let stale = WalletManager()
        let words = stale.generatePolyseed()
        try WalletManager().addWallet(name: "W", mnemonic: words, pin: pin)
        XCTAssertTrue(stale.wallets.isEmpty, "the test did not leave the list in memory empty")
        stale.saveGate = shut

        XCTAssertThrowsError(try stale.addWallet(name: "Create", mnemonic: words, pin: pin)) {
            assertSaveFailed($0, "create")
        }
        do {
            try await stale.restoreWallet(name: "Restore", mnemonic: words, pin: pin)
            XCTFail("the restore saved a wallet")
        } catch {
            assertSaveFailed(error, "restore")
        }
        do {
            try await stale.restoreViewOnlyWallet(name: "View", address: realAddress, viewKey: String(repeating: "ab", count: 32), pin: pin)
            XCTFail("the view-only restore saved a wallet")
        } catch {
            assertSaveFailed(error, "view-only restore")
        }
        XCTAssertEqual(WalletStore().loadWallets().map(\.name), ["W"])
        XCTAssertTrue(stale.wallets.isEmpty)
    }

    /// R-ID2: the gate stayed shut through the cover, so Welcome showed on
    /// a phone with wallets. The gate opens only at the save of Create, and
    /// the stored list loads in that moment. The new wallet must not join
    /// that list (with its own PIN length and Face ID PIN): the save fails,
    /// and the PIN screen shows, as the list is no longer empty.
    func testNoWalletIsSavedWhenTheStoredListLoadsAtTheSave() throws {
        let stale = WalletManager()
        let words = stale.generatePolyseed()
        try WalletManager().addWallet(name: "W", mnemonic: stale.generatePolyseed(), pin: pin)
        XCTAssertTrue(stale.wallets.isEmpty, "the test did not leave the list in memory empty")
        final class Unlocked { var yes = false }
        let unlocked = Unlocked()
        let gate = ProtectedData(keychainAnswers: { unlocked.yes }, defaultsAnswer: { unlocked.yes }, center: nil)
        gate.whenAvailable { late in
            if late { stale.reloadWalletListAfterFirstUnlock() }
        }
        stale.saveGate = gate
        unlocked.yes = true

        XCTAssertThrowsError(try stale.addWallet(name: "Create", mnemonic: words, pin: pin)) {
            assertSaveFailed($0, "create")
        }
        XCTAssertEqual(WalletStore().loadWallets().map(\.name), ["W"])
        XCTAssertEqual(stale.wallets.map(\.name), ["W"], "the stored list loaded")
        XCTAssertTrue(stale.hasWallet)
    }

    /// R-IG2: the stored wallets have a 4-digit PIN (from an older version).
    /// Welcome showed, and the PIN step of Create set the lock screen's PIN
    /// length to 6. The stored list loads at the save, and the PIN screen
    /// shows: it must ask for the 4 digits of the stored PIN.
    func testTheLockScreenTakesTheStoredPinLengthWhenTheStoredListLoads() throws {
        let stale = WalletManager()
        let words = stale.generatePolyseed()
        try WalletManager().addWallet(name: "W", mnemonic: stale.generatePolyseed(), pin: "1234")
        KeychainStorage().savePinLength(4)
        XCTAssertTrue(stale.wallets.isEmpty, "the test did not leave the list in memory empty")
        let (gate, open) = lateGate(for: stale)
        stale.saveGate = gate
        // The PIN step of Create.
        UserDefaults.standard.set(6, forKey: "preferredPINLength")
        open()

        XCTAssertThrowsError(try stale.addWallet(name: "Create", mnemonic: words, pin: pin)) {
            assertSaveFailed($0, "create")
        }
        XCTAssertEqual(stale.wallets.map(\.name), ["W"], "the stored list loaded")
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "preferredPINLength"), 4, "the PIN screen asks for a PIN length that the stored wallets do not have")
        XCTAssertEqual(KeychainStorage().getPinLength(), 4)
    }

    /// No wallet is stored (a Remove All can leave the PIN length of the
    /// old wallets in the Keychain). The stores open late, at the save of a
    /// new first wallet with a 6-digit PIN: the lock screen keeps 6.
    func testANewFirstWalletKeepsItsPinLengthWhenTheStoresOpenLate() throws {
        let manager = WalletManager()
        KeychainStorage().savePinLength(4)
        let (gate, open) = lateGate(for: manager)
        manager.saveGate = gate
        // The PIN step of Create.
        UserDefaults.standard.set(6, forKey: "preferredPINLength")
        open()

        try manager.addWallet(name: "New", mnemonic: manager.generatePolyseed(), pin: pin)
        XCTAssertEqual(manager.wallets.map(\.name), ["New"])
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "preferredPINLength"), 6)
    }

    /// Stored list data that does not decode is never replaced: it can
    /// hold wallets that this build cannot read.
    func testAStoredListThatDoesNotDecodeIsNotReplaced() throws {
        let unreadable = Data("not a wallet list".utf8)
        UserDefaults.standard.set(unreadable, forKey: listKey)
        let manager = WalletManager()

        XCTAssertThrowsError(try manager.addWallet(name: "New", mnemonic: manager.generatePolyseed(), pin: pin)) {
            assertSaveFailed($0, "create")
        }
        XCTAssertEqual(UserDefaults.standard.data(forKey: listKey), unreadable)
        XCTAssertFalse(manager.hasWallet)

        WalletStore().saveWallets([])
        XCTAssertEqual(UserDefaults.standard.data(forKey: listKey), unreadable, "the store replaced the data")
    }
}

// MARK: - Other saves over a wallet's stored keys, cut off by a process kill

/// The writers of a wallet's stored keys other than Change PIN: Restore of a
/// wallet marked "Needs restore" (it writes over the items the wallet still
/// holds), and a save over a complete wallet. A process kill at any Keychain
/// write must never leave a wallet that reads as complete and that no PIN
/// opens.
@MainActor
final class WalletKeysSaveKillTests: XCTestCase {

    private let pin = "123456"
    private let otherPin = "654321"
    private let keychain = KeychainStorage()
    private let store = WalletStore()
    /// A real mainnet address (the Monero general fund).
    private let realAddress = "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A"
    private let viewKey = String(repeating: "ab", count: 32)
    private var lengthBefore: Any?

    override func setUp() async throws {
        UserDefaults.standard.set(false, forKey: "isTestnet")
        lengthBefore = UserDefaults.standard.object(forKey: "preferredPINLength")
        KeychainStorage.failWriteForTesting = nil
        KeychainStorage.relaunchForTesting()
        WalletManager().deleteAllWallets()
        keychain.resetFailedAttempts()
    }

    override func tearDown() async throws {
        KeychainStorage.failWriteForTesting = nil
        KeychainStorage.relaunchForTesting()
        keychain.settlePinChange()
        WalletManager().deleteAllWallets()
        keychain.deleteBiometricPin()
        keychain.resetFailedAttempts()
        UserDefaults.standard.set(lengthBefore, forKey: "preferredPINLength")
        UserDefaults.standard.removeObject(forKey: "isTestnet")
    }

    // MARK: - Fixture

    private struct Made {
        let id: UUID
        let words: [String]
        /// The words the user wrote down, for a wallet with a passphrase.
        let written: [String]?
    }

    /// One seed wallet under `pin`, the only wallet in the list.
    private func addWallet(passphrase: Bool = false) throws -> Made {
        let manager = WalletManager()
        manager.deleteAllWallets()
        if passphrase {
            let created = try SeedPassphraseDerivation.create(words: manager.generatePolyseed(), passphrase: "correct horse battery")
            try manager.addWallet(name: "Passphrase", mnemonic: created.walletWords, pin: pin, displayMnemonic: created.displayWords)
            return Made(id: try XCTUnwrap(manager.activeWallet?.id), words: created.walletWords, written: created.displayWords)
        }
        let words = manager.generatePolyseed()
        try manager.addWallet(name: "Plain", mnemonic: words, pin: pin)
        return Made(id: try XCTUnwrap(manager.activeWallet?.id), words: words, written: nil)
    }

    private func account(_ id: UUID, _ suffix: String) -> String {
        "one.monero.MoneroOne.wallet.\(id.uuidString).\(suffix)"
    }

    private enum End { case needsRestore, restored }

    /// The wallet after the next launch: still "Needs restore", or open
    /// with `pin` to the right words. Fails for a wallet that reads as
    /// complete and that the PIN does not open. Words are never printed.
    private func endAfterRelaunch(_ w: Made, _ note: String, file: StaticString = #filePath, line: UInt = #line) throws -> End {
        KeychainStorage.failWriteForTesting = nil
        KeychainStorage.relaunchForTesting()
        let relaunched = WalletManager()
        let fresh = KeychainStorage()
        XCTAssertFalse(fresh.hasPendingPinChangeForTesting, "No save is left open, \(note)", file: file, line: line)
        let missing = fresh.walletKeysMissing(walletId: w.id, holdsSeed: true)
        XCTAssertEqual(relaunched.walletsNeedingRestore.contains(w.id), missing,
                       "\"Needs restore\" follows the stored keys, \(note)", file: file, line: line)
        if missing { return .needsRestore }

        XCTAssertTrue(try fresh.getSeed(pin: pin, walletId: w.id) == w.words.joined(separator: " "), "The PIN shows the seed, \(note)", file: file, line: line)
        fresh.resetFailedAttempts()
        XCTAssertTrue(try fresh.getDisplaySeed(pin: pin, walletId: w.id) == w.written?.joined(separator: " "), "Written words, \(note)", file: file, line: line)
        fresh.resetFailedAttempts()
        XCTAssertTrue(try fresh.getSeed(pin: otherPin, walletId: w.id) == nil, "Another PIN opens the wallet, \(note)", file: file, line: line)
        fresh.resetFailedAttempts()
        return .restored
    }

    /// Restore of `w` as the Restore screen runs it. The process dies after
    /// `k` Keychain writes (nil: no kill). Returns the writes that went
    /// through.
    @discardableResult
    private func restore(_ w: Made, killAfter k: Int?) async throws -> Int {
        let manager = WalletManager()
        XCTAssertTrue(manager.walletsNeedingRestore.contains(w.id), "The wallet is marked \"Needs restore\"")
        let row = try XCTUnwrap(manager.wallets.first { $0.id == w.id })
        let match = try await manager.matchWalletNeedingRestore(mnemonic: w.words)
        KeychainStorage.writesForTesting = 0
        KeychainStorage.writesUntilKillForTesting = k
        do {
            try manager.restoreWalletNeedingRestore(match, mnemonic: w.words, pin: pin, name: row.name, emoji: row.emoji, displayMnemonic: w.written)
        } catch {
            if k == nil, KeychainStorage.failWriteForTesting == nil { throw error }
        }
        return KeychainStorage.writesForTesting
    }

    /// The wallet's items as `before` holds them, in a new process.
    private func putBack(_ before: KeychainStorage.WalletItemsSnapshot) {
        KeychainStorage.failWriteForTesting = nil
        KeychainStorage.relaunchForTesting()
        keychain.settlePinChange()
        XCTAssertTrue(keychain.restoreWalletItems(before))
    }

    // MARK: - Restore of a wallet marked "Needs restore"

    /// A wallet that lost some of its items (never all of them: a wallet
    /// with no item is a new write). The restore is killed after every write.
    func testAKillAtEveryWriteOfARestoreOverLeftoverItemsLeavesNoWalletThatNoPinOpens() async throws {
        let cases: [(lost: [String], passphrase: Bool)] = [
            (["pinhash"], false), (["salt"], false), (["pinhash", "salt"], false),
            (["seed"], false), (["seed", "salt"], false), (["pinhash"], true), (["salt"], true),
        ]
        for (lost, passphrase) in cases {
            let w = try addWallet(passphrase: passphrase)
            lost.forEach { keychain.deleteKeychainAccount(account(w.id, $0)) }
            let before = try keychain.snapshotWalletItems(walletId: w.id)
            let kind = "\(passphrase ? "passphrase wallet" : "plain wallet") without \(lost.joined(separator: " and "))"

            // A restore that is not cut off, to count its Keychain writes.
            let writes = try await restore(w, killAfter: nil)
            XCTAssertGreaterThan(writes, 3, kind)
            XCTAssertEqual(try endAfterRelaunch(w, "\(kind), no kill"), .restored)

            var ended: [End: Int] = [:]
            for k in 0...writes {
                putBack(before)
                try await restore(w, killAfter: k)
                ended[try endAfterRelaunch(w, "\(kind), killed after write \(k) of \(writes)"), default: 0] += 1
            }
            XCTAssertNotNil(ended[.needsRestore], "An early kill leaves the wallet marked \"Needs restore\", \(kind)")
            XCTAssertNotNil(ended[.restored], "A late kill ends with the wallet restored, \(kind)")
        }
    }

    /// A write fails in the middle of the restore, and the process dies
    /// while the items are put back.
    func testAKillWhileAFailedRestoreIsPutBackLeavesNoWalletThatNoPinOpens() async throws {
        let w = try addWallet()
        keychain.deleteKeychainAccount(account(w.id, "pinhash"))
        let before = try keychain.snapshotWalletItems(walletId: w.id)
        let sizesBefore = keychain.walletItemSizesForTesting(walletId: w.id)
        let failing = account(w.id, "seed")
        func failOneWrite() {
            var failures = 0
            KeychainStorage.failWriteForTesting = { name in
                guard name == failing, failures == 0 else { return false }
                failures += 1
                return true
            }
        }

        // No kill: the wallet holds what it held, and still needs a restore.
        failOneWrite()
        let writes = try await restore(w, killAfter: nil)
        XCTAssertEqual(try endAfterRelaunch(w, "a failed write, no kill"), .needsRestore)
        XCTAssertEqual(keychain.walletItemSizesForTesting(walletId: w.id), sizesBefore)

        for k in 0...writes {
            putBack(before)
            failOneWrite()
            try await restore(w, killAfter: k)
            _ = try endAfterRelaunch(w, "a failed write, killed after write \(k) of \(writes)")
        }
    }

    // MARK: - A save over a complete wallet

    /// `saveSeed` and `saveViewOnly` over a wallet that holds every item,
    /// under another PIN, killed after every write: one PIN opens the wallet.
    func testAKillAtEveryWriteOfASaveOverACompleteWalletLeavesOnePinThatOpensIt() throws {
        let w = try addWallet()
        let words = w.words.joined(separator: " ")
        let viewOnlyId = UUID()
        try keychain.saveViewOnly(address: realAddress, viewKey: viewKey, pin: pin, walletId: viewOnlyId)
        defer {
            keychain.deleteViewOnly(walletId: viewOnlyId)
            ["pinhash", "salt"].forEach { keychain.deleteKeychainAccount(account(viewOnlyId, $0)) }
        }

        let saves: [(name: String, id: UUID, save: () throws -> Void, opens: (KeychainStorage, String) throws -> Bool)] = [
            ("seed", w.id,
             { try WalletManager().saveWallet(mnemonic: w.words, pin: self.otherPin) },
             { try $0.getSeed(pin: $1, walletId: w.id) == words }),
            ("view-only", viewOnlyId,
             { try self.keychain.saveViewOnly(address: self.realAddress, viewKey: self.viewKey, pin: self.otherPin, walletId: viewOnlyId) },
             { keychain, pin in
                 let keys = try keychain.getViewOnly(pin: pin, walletId: viewOnlyId)
                 return keys?.address == self.realAddress && keys?.viewKey == self.viewKey
             }),
        ]
        for (name, id, save, opens) in saves {
            let before = try keychain.snapshotWalletItems(walletId: id)
            let sizesBefore = keychain.walletItemSizesForTesting(walletId: id)
            func pinsThatOpen() throws -> [String] {
                KeychainStorage.relaunchForTesting()
                let fresh = KeychainStorage()
                let pins = try [pin, otherPin].filter { candidate in
                    defer { fresh.resetFailedAttempts() }
                    return try opens(fresh, candidate)
                }
                XCTAssertFalse(fresh.hasPendingPinChangeForTesting, name)
                return pins
            }

            KeychainStorage.writesForTesting = 0
            try save()
            let writes = KeychainStorage.writesForTesting
            XCTAssertEqual(try pinsThatOpen(), [otherPin], "\(name), no kill")
            XCTAssertEqual(keychain.walletItemSizesForTesting(walletId: id), sizesBefore, "\(name): the stored format")

            var ended = Set<String>()
            for k in 0...writes {
                putBack(before)
                KeychainStorage.writesUntilKillForTesting = k
                try? save()
                let pins = try pinsThatOpen()
                XCTAssertEqual(pins.count, 1, "\(name): one PIN opens the wallet, killed after write \(k) of \(writes)")
                ended.formUnion(pins)
            }
            XCTAssertEqual(ended, [pin, otherPin], "\(name): an early kill keeps the old PIN, a late kill ends on the new PIN")
        }
    }

    // MARK: - Seed shown, receive address, send destination, format

    /// A restore that a kill cut off right after it was decided: after the
    /// next launch the PIN shows the same words, the words give the same
    /// receive address, and that address is a valid send destination. The
    /// PIN length and the Face ID item stay as they were, and the wallet
    /// holds the items of a plain save.
    func testACutOffRestoreKeepsSeedAddressesPinLengthAndFormat() async throws {
        let probe = MoneroWallet()
        for passphrase in [false, true] {
            let w = try addWallet(passphrase: passphrase)
            let address = try await probe.probePrimaryAddress(seed: w.words, networkType: .mainnet)
            let savedSizes = keychain.walletItemSizesForTesting(walletId: w.id)
            XCTAssertEqual(Set(savedSizes.keys), passphrase ? ["seed", "displayseed", "pinhash", "salt"] : ["seed", "pinhash", "salt"])
            keychain.savePinLength(pin.count)
            UserDefaults.standard.set(4, forKey: "preferredPINLength")
            // The sim may refuse the item (no passcode set).
            let hadFaceID = (try? keychain.savePinForBiometrics(pin)) != nil
            let listBefore = store.loadWallets()

            keychain.deleteKeychainAccount(account(w.id, "salt"))
            let reached = try await restore(w, killAfter: 1)
            XCTAssertEqual(reached, 1, "Only the decision reached the Keychain")
            XCTAssertTrue(keychain.hasPendingPinChangeForTesting)

            // Seed shown.
            XCTAssertEqual(try endAfterRelaunch(w, "cut off after the restore was decided"), .restored)
            let fresh = KeychainStorage()
            // Receive address.
            let wordsAfter = try XCTUnwrap(try fresh.getSeed(pin: pin, walletId: w.id)).split(separator: " ").map(String.init)
            let addressAfter = try await probe.probePrimaryAddress(seed: wordsAfter, networkType: .mainnet)
            XCTAssertEqual(addressAfter, address, "Receive address")
            // Send destination.
            XCTAssertNoThrow(try MoneroWallet.checkRecipient(addressAfter), "Send destination")
            XCTAssertTrue(WalletManager().isValidAddress(addressAfter))
            // A save of one wallet's keys is no PIN change.
            XCTAssertEqual(fresh.getPinLength(), pin.count, "The PIN length item")
            XCTAssertEqual(UserDefaults.standard.integer(forKey: "preferredPINLength"), 4, "The lock screen's PIN length")
            XCTAssertEqual(fresh.hasBiometricPin(), hadFaceID, "The Face ID item")
            XCTAssertEqual(store.loadWallets(), listBefore, "The wallet list is as before")
            // The stored format.
            XCTAssertEqual(fresh.walletItemSizesForTesting(walletId: w.id), savedSizes)
            fresh.resetFailedAttempts()
        }
    }

    /// A restore without a passphrase over a wallet that held written words
    /// removes them, also when the next launch finishes it.
    func testACutOffRestoreWithoutPassphraseRemovesTheOldWrittenWords() async throws {
        let w = try addWallet(passphrase: true)
        let plain = Made(id: w.id, words: w.words, written: nil)
        keychain.deleteKeychainAccount(account(w.id, "salt"))
        let reached = try await restore(plain, killAfter: 1)
        XCTAssertEqual(reached, 1)
        XCTAssertEqual(try endAfterRelaunch(plain, "cut off after the restore was decided"), .restored)
        XCTAssertEqual(Set(keychain.walletItemSizesForTesting(walletId: w.id).keys), ["seed", "pinhash", "salt"])
    }
}
