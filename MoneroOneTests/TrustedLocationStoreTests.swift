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
