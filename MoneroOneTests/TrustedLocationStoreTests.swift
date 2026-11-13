import CoreLocation
import Security
import XCTest
@testable import MoneroOne

/// The Trusted Locations list moves from the UserDefaults plist into the
/// Keychain (1.1.1). These tests run the store against a fake Keychain and
/// a private UserDefaults suite; the last one checks the live item's
/// accessibility class.
final class TrustedLocationStoreTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var fake: FakeKeychain!

    override func setUp() {
        super.setUp()
        suiteName = "TrustedLocationStoreTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        fake = FakeKeychain()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private var store: TrustedLocationStore {
        TrustedLocationStore(keychain: fake.keychain, defaults: defaults)
    }

    private let home = TrustedLocation(
        name: "Home", coordinate: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194), radius: 500)
    private let office = TrustedLocation(
        name: "Office", coordinate: CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0060), radius: 200)

    private func putLegacyPlistCopy(_ locations: [TrustedLocation]) throws {
        defaults.set(try JSONEncoder().encode(locations), forKey: TrustedLocationStore.legacyDefaultsKey)
    }

    private var keychainList: [TrustedLocation]? {
        fake.item.flatMap { try? JSONDecoder().decode([TrustedLocation].self, from: $0) }
    }

    // MARK: - The move

    func testMoveCopiesThePlistListToTheKeychainAndRemovesThePlistCopy() throws {
        try putLegacyPlistCopy([home, office])

        let moved = store.migrateFromUserDefaultsIfNeeded()

        XCTAssertEqual(moved, [home, office])
        XCTAssertEqual(keychainList, [home, office])
        XCTAssertNil(defaults.data(forKey: TrustedLocationStore.legacyDefaultsKey))
        XCTAssertTrue(defaults.bool(forKey: TrustedLocationStore.inKeychainKey))
        XCTAssertEqual(store.load(), .loaded([home, office]))
    }

    func testFirstLoadAfterUpdateRunsTheMove() throws {
        try putLegacyPlistCopy([home])

        XCTAssertEqual(store.load(), .loaded([home]))
        XCTAssertEqual(keychainList, [home])
        XCTAssertNil(defaults.data(forKey: TrustedLocationStore.legacyDefaultsKey))
    }

    func testMoveRunsAgainAfterAStopBeforeThePlistCopyWasRemoved() throws {
        // A stop after the Keychain write: the item and the plist copy both
        // exist, the plist copy is the newest list.
        try putLegacyPlistCopy([home, office])
        fake.item = try JSONEncoder().encode([home])

        XCTAssertEqual(store.migrateFromUserDefaultsIfNeeded(), [home, office])
        XCTAssertEqual(keychainList, [home, office])
        XCTAssertNil(defaults.data(forKey: TrustedLocationStore.legacyDefaultsKey))
        XCTAssertNil(store.migrateFromUserDefaultsIfNeeded(), "a second run has nothing to move")
        XCTAssertEqual(store.load(), .loaded([home, office]))
    }

    func testMoveWaitsWhileTheKeychainRefusesTheWrite() throws {
        try putLegacyPlistCopy([home])
        fake.failsWrites = true

        XCTAssertNil(store.migrateFromUserDefaultsIfNeeded())
        XCTAssertNotNil(defaults.data(forKey: TrustedLocationStore.legacyDefaultsKey), "the plist copy must stay")
        XCTAssertEqual(store.load(), .loaded([home]), "this run uses the plist copy")

        fake.failsWrites = false
        XCTAssertEqual(store.migrateFromUserDefaultsIfNeeded(), [home])
        XCTAssertNil(defaults.data(forKey: TrustedLocationStore.legacyDefaultsKey))
    }

    func testMoveWaitsWhileTheKeychainIsLocked() throws {
        try putLegacyPlistCopy([home])
        fake.failsReads = true

        XCTAssertNil(store.migrateFromUserDefaultsIfNeeded())
        XCTAssertNotNil(defaults.data(forKey: TrustedLocationStore.legacyDefaultsKey))
        XCTAssertEqual(store.load(), .loaded([home]))
    }

    func testMoveOfAnEmptyListLeavesNoItem() throws {
        try putLegacyPlistCopy([])

        XCTAssertEqual(store.migrateFromUserDefaultsIfNeeded(), [])
        XCTAssertNil(fake.item)
        XCTAssertNil(defaults.data(forKey: TrustedLocationStore.legacyDefaultsKey))
        XCTAssertFalse(defaults.bool(forKey: TrustedLocationStore.inKeychainKey))
    }

    func testPlistCopyThatDoesNotDecodeIsDropped() {
        defaults.set(Data("not json".utf8), forKey: TrustedLocationStore.legacyDefaultsKey)

        XCTAssertNil(store.migrateFromUserDefaultsIfNeeded())
        XCTAssertNil(defaults.data(forKey: TrustedLocationStore.legacyDefaultsKey))
        XCTAssertEqual(store.load(), .loaded([]))
    }

    // MARK: - Fresh install

    func testFreshInstallStartsWithNoLocationsAndWritesNothing() {
        XCTAssertEqual(store.load(), .loaded([]))
        XCTAssertNil(fake.item)
        XCTAssertEqual(fake.writes, 0)
        XCTAssertNil(defaults.data(forKey: TrustedLocationStore.legacyDefaultsKey))
    }

    func testFreshInstallDeletesALeftoverItemFromADeletedInstall() throws {
        // The Keychain outlives the app; UserDefaults (and its flag) does not.
        fake.item = try JSONEncoder().encode([home])

        XCTAssertEqual(store.load(), .loaded([]))
        XCTAssertNil(fake.item, "the leftover coordinates must go")
    }

    // MARK: - Save and load

    func testSaveWritesOnlyTheKeychain() {
        XCTAssertTrue(store.save([home, office]))

        XCTAssertEqual(keychainList, [home, office])
        XCTAssertNil(defaults.data(forKey: TrustedLocationStore.legacyDefaultsKey))
        XCTAssertTrue(defaults.bool(forKey: TrustedLocationStore.inKeychainKey))
        XCTAssertEqual(store.load(), .loaded([home, office]))
    }

    func testSaveReportsAWriteThatDidNotLand() {
        fake.dropsWrites = true
        XCTAssertFalse(store.save([home]))
        XCTAssertNil(defaults.data(forKey: TrustedLocationStore.legacyDefaultsKey), "no fallback to the plist")
    }

    func testSavingAnEmptyListDeletesTheItem() {
        XCTAssertTrue(store.save([home]))
        XCTAssertTrue(store.save([]))

        XCTAssertNil(fake.item)
        XCTAssertFalse(defaults.bool(forKey: TrustedLocationStore.inKeychainKey))
        XCTAssertEqual(store.load(), .loaded([]))
    }

    func testLockedKeychainLoadsAsUnavailableAndKeepsTheItem() {
        XCTAssertTrue(store.save([home]))
        fake.failsReads = true

        XCTAssertEqual(store.load(), .unavailable)
        fake.failsReads = false
        XCTAssertEqual(store.load(), .loaded([home]))
    }

    // MARK: - Live Keychain

    func testLiveItemIsAfterFirstUnlockThisDeviceOnly() throws {
        let live = TrustedLocationStore(keychain: .live, defaults: defaults)
        let before = TrustedLocationStore.Keychain.live.read()
        defer {
            if case .found(let data) = before {
                _ = TrustedLocationStore.Keychain.live.write(data)
            } else {
                TrustedLocationStore.Keychain.live.delete()
            }
        }

        XCTAssertTrue(live.save([home]))
        XCTAssertEqual(live.load(), .loaded([home]))

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: TrustedLocationStore.service,
            kSecAttrAccount as String: TrustedLocationStore.account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let attributes = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }
}

// MARK: - R-IA2: the list loads when the gate opens late

/// A process that started before the first unlock makes the manager while
/// the gate (`ProtectedData`) is shut. The gate can open with no unlock
/// notice (the app comes on screen). The list must load then, and until it
/// loads "Block Sync" must block: the zone is not known.
@MainActor
final class TrustedLocationsLateLoadTests: XCTestCase {

    private let modeKey = "trustedLocationMode"
    private var modeBefore: Any?
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var fake: FakeKeychain!

    private let home = TrustedLocation(
        name: "Home", coordinate: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194), radius: 500)

    override func setUp() async throws {
        modeBefore = UserDefaults.standard.object(forKey: modeKey)
        UserDefaults.standard.removeObject(forKey: modeKey)
        suiteName = "TrustedLocationsLateLoadTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        fake = FakeKeychain()
        // A saved list of one location.
        XCTAssertTrue(TrustedLocationStore(keychain: fake.keychain, defaults: defaults, protectedDataAvailable: { true }).save([home]))
    }

    override func tearDown() async throws {
        UserDefaults.standard.set(modeBefore, forKey: modeKey)
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func manager(gate: ProtectedData) -> TrustedLocationsManager {
        let store = TrustedLocationStore(keychain: fake.keychain, defaults: defaults, protectedDataAvailable: { gate.isAvailable })
        return TrustedLocationsManager(store: store, gate: gate)
    }

    func testTheListLoadsWhenTheGateOpensWithNoUnlockNotice() {
        var answers = false
        let gate = ProtectedData(keychainAnswers: { answers }, defaultsAnswer: { true }, center: nil)
        let manager = manager(gate: gate)
        XCTAssertEqual(manager.trustedLocations, [], "the gate is shut: nothing loads yet")

        // The app comes on screen. No unlock notice reaches the manager.
        answers = true
        gate.recheck()
        XCTAssertEqual(manager.trustedLocations, [home], "the stored list did not load when the gate opened")
        XCTAssertEqual(fake.item.flatMap { try? JSONDecoder().decode([TrustedLocation].self, from: $0) }, [home], "the stored list is as it was")

        // No position yet: outside, as for a list that loaded at launch.
        manager.syncMode = .blockSync
        XCTAssertTrue(manager.shouldBlockSync())
        manager.syncMode = .warnOnly
        XCTAssertFalse(manager.shouldBlockSync())
    }

    /// The mode was read while UserDefaults gave nothing. It is read again
    /// when the gate opens.
    func testTheModeIsReadAgainWhenTheGateOpens() {
        var answers = false
        let gate = ProtectedData(keychainAnswers: { answers }, defaultsAnswer: { true }, center: nil)
        let manager = manager(gate: gate)
        XCTAssertEqual(manager.syncMode, .warnOnly, "UserDefaults gave no mode")

        // After the unlock UserDefaults gives the saved mode.
        UserDefaults.standard.set(TrustedLocationMode.blockSync.rawValue, forKey: modeKey)
        answers = true
        gate.recheck()
        XCTAssertEqual(manager.syncMode, .blockSync)
        XCTAssertTrue(manager.shouldBlockSync(), "Block Sync with a list and no position blocks")
    }

    /// While the gate is shut neither the list nor the mode is known.
    func testSyncIsBlockedWhileTheGateIsShut() {
        let gate = ProtectedData(keychainAnswers: { false }, defaultsAnswer: { true }, center: nil)
        let manager = manager(gate: gate)
        XCTAssertEqual(manager.syncMode, .warnOnly)
        XCTAssertTrue(manager.shouldBlockSync(), "cannot read must not mean no trusted location")
    }

    /// The gate is open and the Keychain gives no answer: the mode is
    /// known, the list is not. Block Sync blocks. Warn Only never blocks.
    func testBlockSyncBlocksWhileTheKeychainDoesNotGiveTheList() {
        let gate = ProtectedData(keychainAnswers: { true }, defaultsAnswer: { true }, center: nil)
        fake.failsReads = true
        let manager = manager(gate: gate)
        XCTAssertEqual(manager.trustedLocations, [])
        XCTAssertFalse(manager.shouldBlockSync(), "Warn Only never blocks")
        manager.syncMode = .blockSync
        XCTAssertTrue(manager.shouldBlockSync(), "the list did not load: the zone is not known")

        // A list that loaded as empty still never blocks.
        fake.failsReads = false
        fake.item = nil
        defaults.set(false, forKey: TrustedLocationStore.inKeychainKey)
        let empty = self.manager(gate: gate)
        empty.syncMode = .blockSync
        XCTAssertFalse(empty.shouldBlockSync(), "no trusted location: never block")
    }

    /// R-ID3: the Keychain read of the list failed once at the start, with
    /// the gate open. The next ask reads the list again, with no unlock
    /// notice: Block Sync does not block the foreground until the next
    /// unlock of the phone.
    func testTheNextAskReadsTheListAgainAfterAFailedRead() {
        let gate = ProtectedData(keychainAnswers: { true }, defaultsAnswer: { true }, center: nil)
        fake.failsReads = true
        let manager = manager(gate: gate)
        manager.syncMode = .blockSync
        XCTAssertTrue(manager.shouldBlockSync(), "the list did not load: the zone is not known")

        // The Keychain answers again. The list is empty.
        fake.failsReads = false
        fake.item = nil
        defaults.set(false, forKey: TrustedLocationStore.inKeychainKey)
        XCTAssertFalse(manager.shouldBlockSync(), "the list loaded as empty: no block")
        XCTAssertEqual(manager.trustedLocations, [])
    }
}

/// One Keychain item in memory.
private final class FakeKeychain {
    var item: Data?
    var failsReads = false
    var failsWrites = false
    /// The write reports success but stores nothing.
    var dropsWrites = false
    var writes = 0

    var keychain: TrustedLocationStore.Keychain {
        TrustedLocationStore.Keychain(
            read: {
                if self.failsReads { return .failed }
                return self.item.map { .found($0) } ?? .notFound
            },
            write: { data in
                self.writes += 1
                guard !self.failsWrites, !self.failsReads else { return false }
                if !self.dropsWrites { self.item = data }
                return true
            },
            delete: {
                guard !self.failsReads else { return }
                self.item = nil
            }
        )
    }
}
