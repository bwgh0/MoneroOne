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
}
