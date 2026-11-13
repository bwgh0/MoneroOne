import Foundation
import CoreLocation
import Security
import UserNotifications
import SwiftUI

/// Sync behavior when outside trusted locations
enum TrustedLocationMode: String, CaseIterable, Identifiable {
    case warnOnly = "warnOnly"
    case blockSync = "blockSync"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .warnOnly: return String(localized: "Warn Only", comment: "Trusted locations sync mode")
        case .blockSync: return String(localized: "Block Sync", comment: "Trusted locations sync mode")
        }
    }

    var description: String {
        switch self {
        case .warnOnly: return String(localized: "Sync everywhere, notify when outside trusted zones")
        case .blockSync: return String(localized: "Only sync when inside a trusted zone")
        }
    }
}

/// Stores the Trusted Locations list (names, coordinates, radii) in the
/// Keychain. Builds before 1.1.1 kept it as JSON in the app's UserDefaults
/// plist (key `trustedLocations`), where anyone who can read the app
/// container, or a device backup, could read the user's places.
///
/// The item is AfterFirstUnlockThisDeviceOnly, as the wallet file
/// passwords and node logins are: background sync at a trusted location
/// runs while the phone is locked, and no backup or iCloud Keychain
/// carries it.
///
/// Keychain items outlive the app, UserDefaults does not. So a flag in
/// UserDefaults (`trustedLocationsInKeychain`) says that this install wrote
/// the item. With no flag the item is a leftover from a deleted install:
/// the store deletes it and starts with no locations, as the plist did.
struct TrustedLocationStore {
    static let service = "one.monero.MoneroOne.trustedLocations"
    static let account = "locations"
    /// Where builds before 1.1.1 kept the list.
    static let legacyDefaultsKey = "trustedLocations"
    /// True while this install's list is in the Keychain.
    static let inKeychainKey = "trustedLocationsInKeychain"

    enum KeychainRead: Equatable {
        case found(Data)
        case notFound
        /// The Keychain did not answer (before the first unlock after a
        /// restart, for example). The item may exist.
        case failed
    }

    /// One item's access. `live` is the Keychain; tests pass a fake.
    struct Keychain {
        var read: () -> KeychainRead
        /// True when the write went through.
        var write: (Data) -> Bool
        var delete: () -> Void

        static let live = Keychain(
            read: {
                var query = baseQuery
                query[kSecReturnData as String] = true
                query[kSecMatchLimit as String] = kSecMatchLimitOne
                var result: AnyObject?
                switch SecItemCopyMatching(query as CFDictionary, &result) {
                case errSecSuccess:
                    guard let data = result as? Data else { return .failed }
                    return .found(data)
                case errSecItemNotFound:
                    return .notFound
                default:
                    return .failed
                }
            },
            write: { data in
                let attributes: [String: Any] = [
                    kSecValueData as String: data,
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                ]
                var status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
                if status == errSecItemNotFound {
                    let add = baseQuery.merging(attributes) { _, new in new }
                    status = SecItemAdd(add as CFDictionary, nil)
                }
                return status == errSecSuccess
            },
            delete: {
                SecItemDelete(baseQuery as CFDictionary)
            }
        )

        private static var baseQuery: [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
        }
    }

    enum Load: Equatable {
        case loaded([TrustedLocation])
        /// The list is in the Keychain but the Keychain did not answer.
        case unavailable
    }

    var keychain: Keychain = .live
    var defaults: UserDefaults = .standard
    /// False before the first unlock after a restart (`ProtectedData`).
    var protectedDataAvailable: () -> Bool = { ProtectedData.shared.isAvailable }

    /// Moves a list that an earlier build left in the plist into the
    /// Keychain, then removes the plist copy. Safe to run at every launch,
    /// and safe to stop at any step: the plist copy goes only after the
    /// Keychain gives the same list back, and while a plist copy exists it
    /// is the newest list, so a rerun writes it again.
    ///
    /// Returns the list it moved, or nil when there was nothing to move or
    /// the move must wait (the plist copy then stays for the next launch).
    @discardableResult
    func migrateFromUserDefaultsIfNeeded() -> [TrustedLocation]? {
        guard let legacy = defaults.data(forKey: Self.legacyDefaultsKey) else { return nil }
        // A copy that does not decode loaded as no locations before, too.
        guard let locations = try? JSONDecoder().decode([TrustedLocation].self, from: legacy) else {
            defaults.removeObject(forKey: Self.legacyDefaultsKey)
            return nil
        }
        guard save(locations) else {
            NSLog("[TrustedLocations] Keychain move deferred: the Keychain did not take the list")
            return nil
        }
        defaults.removeObject(forKey: Self.legacyDefaultsKey)
        NSLog("[TrustedLocations] Moved the list from UserDefaults to the Keychain")
        return locations
    }

    /// The saved list. Runs the move first, so the first launch of 1.1.1
    /// reads the list it just moved.
    func load() -> Load {
        // Before the first unlock the flag below reads as false, as on a
        // fresh install. Delete nothing then, and load later.
        guard protectedDataAvailable() else { return .unavailable }
        if defaults.data(forKey: Self.legacyDefaultsKey) != nil {
            if let moved = migrateFromUserDefaultsIfNeeded() { return .loaded(moved) }
            // The move must wait: use the plist copy for this run.
            if let legacy = defaults.data(forKey: Self.legacyDefaultsKey),
               let locations = try? JSONDecoder().decode([TrustedLocation].self, from: legacy) {
                return .loaded(locations)
            }
            return .loaded([])
        }
        guard defaults.bool(forKey: Self.inKeychainKey) else {
            // Fresh install, or no locations: drop any leftover item.
            keychain.delete()
            return .loaded([])
        }
        switch keychain.read() {
        case .found(let data):
            return .loaded((try? JSONDecoder().decode([TrustedLocation].self, from: data)) ?? [])
        case .notFound:
            return .loaded([])
        case .failed:
            return .unavailable
        }
    }

    /// Writes the list to the Keychain and reads it back. True only when the
    /// Keychain gives the same list back. An empty list deletes the item.
    /// Never writes the plist.
    @discardableResult
    func save(_ locations: [TrustedLocation]) -> Bool {
        guard !locations.isEmpty else {
            keychain.delete()
            defaults.set(false, forKey: Self.inKeychainKey)
            return keychain.read() == .notFound
        }
        guard let data = try? JSONEncoder().encode(locations) else { return false }
        // The flag goes first: a stop between the two steps then leaves a
        // flag with no item (no locations), never an item that the next
        // launch takes for a leftover and deletes.
        defaults.set(true, forKey: Self.inKeychainKey)
        _ = keychain.write(data)
        guard case .found(let stored) = keychain.read(),
              (try? JSONDecoder().decode([TrustedLocation].self, from: stored)) == locations else {
            return false
        }
        return true
    }
}

/// Manages trusted location security zones for wallet sync
/// When trusted locations are configured, the user is warned when syncing outside them
/// Syncing can optionally be blocked (configurable)
@MainActor
class TrustedLocationsManager: NSObject, ObservableObject {
    static let shared = TrustedLocationsManager()

    // MARK: - Published State

    @Published private(set) var trustedLocations: [TrustedLocation] = []
    @Published private(set) var currentLocationName: String?  // Name of current trusted zone, nil if outside all
    @Published private(set) var isInTrustedZone: Bool = true  // True if no locations configured OR inside a zone
    @Published private(set) var lastKnownLocation: CLLocation?

    /// User preference for sync behavior outside trusted zones
    @Published var syncMode: TrustedLocationMode {
        didSet { UserDefaults.standard.set(syncMode.rawValue, forKey: "trustedLocationMode") }
    }

    // MARK: - Private

    private let store: TrustedLocationStore
    /// True while the Keychain holds a list it has not given us yet. No
    /// save runs then, so the stored list is never overwritten.
    private var loadPending = false
    private var locationManager: CLLocationManager?
    private var hasWarnedOutsideTrustedZone = false
    private var lastWarningTime: Date?
    private let warningCooldown: TimeInterval = 3600  // Don't warn more than once per hour

    // MARK: - Init

    /// `store` and `gate`: tests pass fakes. The app uses `shared`.
    init(store: TrustedLocationStore = TrustedLocationStore(), gate: ProtectedData = .shared) {
        let raw = UserDefaults.standard.string(forKey: "trustedLocationMode") ?? TrustedLocationMode.warnOnly.rawValue
        self.syncMode = TrustedLocationMode(rawValue: raw) ?? .warnOnly
        self.store = store
        super.init()
        loadLocations()
        // A launch before the first unlock (a geofence event after a
        // restart) cannot read the Keychain. Load once it can.
        NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reloadIfPending() }
        }
        // The gate can also open with no unlock notice, when the app comes
        // on screen. UserDefaults gave nothing before: read the mode again.
        gate.whenAvailable { [weak self] late in
            guard late, let self else { return }
            if let raw = UserDefaults.standard.string(forKey: "trustedLocationMode"),
               let mode = TrustedLocationMode(rawValue: raw), mode != self.syncMode {
                self.syncMode = mode
            }
            self.reloadIfPending()
        }
    }

    // MARK: - Location Management

    /// Add a new trusted location
    func addLocation(_ location: TrustedLocation) {
        reloadIfPending()
        trustedLocations.append(location)
        saveLocations()
        startMonitoringRegion(location)
        reevaluateZoneStatus()
    }

    /// Remove a trusted location
    func removeLocation(_ location: TrustedLocation) {
        reloadIfPending()
        trustedLocations.removeAll { $0.id == location.id }
        saveLocations()
        stopMonitoringRegion(location)
        reevaluateZoneStatus()
    }

    /// Update an existing trusted location
    func updateLocation(_ location: TrustedLocation) {
        reloadIfPending()
        if let index = trustedLocations.firstIndex(where: { $0.id == location.id }) {
            // Stop monitoring old region
            stopMonitoringRegion(trustedLocations[index])
            // Update
            trustedLocations[index] = location
            saveLocations()
            // Start monitoring new region
            startMonitoringRegion(location)
            reevaluateZoneStatus()
        }
    }

    /// Check if any trusted locations are configured
    var hasTrustedLocations: Bool {
        !trustedLocations.isEmpty
    }

    // MARK: - Geofence Monitoring

    /// Start monitoring all trusted location geofences
    func startMonitoring() {
        guard !trustedLocations.isEmpty else { return }

        if locationManager == nil {
            locationManager = CLLocationManager()
            locationManager?.delegate = self
        }

        // Monitor each trusted location
        for location in trustedLocations {
            startMonitoringRegion(location)
        }

        // Get initial location to determine current zone
        locationManager?.requestLocation()
    }

    /// Stop monitoring all geofences
    func stopMonitoring() {
        guard let manager = locationManager else { return }

        for region in manager.monitoredRegions {
            manager.stopMonitoring(for: region)
        }
    }

    private func startMonitoringRegion(_ location: TrustedLocation) {
        guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return }
        locationManager?.startMonitoring(for: location.region)
    }

    private func stopMonitoringRegion(_ location: TrustedLocation) {
        locationManager?.stopMonitoring(for: location.region)
    }

    // MARK: - Zone Detection

    /// Re-evaluate zone status after locations or settings change
    private func reevaluateZoneStatus() {
        if let location = lastKnownLocation {
            updateZoneStatus(for: location)
        } else if trustedLocations.isEmpty {
            currentLocationName = nil
            isInTrustedZone = true
        } else {
            // Have locations but no position yet — assume outside
            currentLocationName = nil
            isInTrustedZone = false
        }
    }

    /// Update current zone status based on a location
    func updateZoneStatus(for location: CLLocation) {
        lastKnownLocation = location

        // Find which trusted zone we're in (if any)
        let matchingZone = trustedLocations.first { $0.contains(location) }

        if let zone = matchingZone {
            currentLocationName = zone.name
            isInTrustedZone = true
            hasWarnedOutsideTrustedZone = false
        } else if trustedLocations.isEmpty {
            // No trusted locations configured - treat as trusted
            currentLocationName = nil
            isInTrustedZone = true
        } else {
            // Outside all trusted zones
            currentLocationName = nil
            isInTrustedZone = false
        }
    }

    /// Called when sync is about to happen - warns if outside trusted zone
    /// Returns the name of the current trusted zone (nil if outside or no zones configured)
    func checkAndWarnIfNeeded() -> String? {
        // If no trusted locations configured, no warning needed
        guard hasTrustedLocations else { return nil }

        // If inside a trusted zone, return the name
        if isInTrustedZone {
            return currentLocationName
        }

        // Outside trusted zone - warn if we haven't recently
        if shouldShowWarning() {
            showOutsideTrustedZoneWarning()
        }

        return nil
    }

    /// Check if sync should be blocked based on current location and user settings
    /// Returns true if sync should be BLOCKED, false if sync is allowed
    func shouldBlockSync() -> Bool {
        // A Keychain read of the list that failed once is asked again here,
        // so the block does not wait for the next unlock notice. Reads only
        // while the load is pending.
        reloadIfPending()
        // The stored list did not load, so the zone is not known: Block
        // Sync blocks. Before the first unlock the mode is not known either.
        if loadPending { return syncMode == .blockSync || !store.protectedDataAvailable() }

        // If no trusted locations configured, never block
        guard hasTrustedLocations else { return false }

        // If mode is warn only, never block
        guard syncMode == .blockSync else { return false }

        // Block if outside trusted zone
        return !isInTrustedZone
    }

    private func shouldShowWarning() -> Bool {
        // Don't warn if already warned recently
        if let lastWarning = lastWarningTime,
           Date().timeIntervalSince(lastWarning) < warningCooldown {
            return false
        }
        return !hasWarnedOutsideTrustedZone
    }

    private func showOutsideTrustedZoneWarning() {
        hasWarnedOutsideTrustedZone = true
        lastWarningTime = Date()

        let content = UNMutableNotificationContent()
        content.title = String(localized: "Syncing Outside Trusted Zone")
        content.body = String(localized: "Your wallet is syncing from an untrusted location. Add this location as trusted in Settings if this is intentional.")
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "outsideTrustedZone",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Persistence

    private func loadLocations() {
        switch store.load() {
        case .loaded(let locations):
            loadPending = false
            trustedLocations = locations
        case .unavailable:
            loadPending = true
        }
    }

    private func reloadIfPending() {
        guard loadPending else { return }
        loadLocations()
        guard !loadPending else { return }
        reevaluateZoneStatus()
        if !trustedLocations.isEmpty, locationManager != nil {
            for location in trustedLocations { startMonitoringRegion(location) }
        }
    }

    private func saveLocations() {
        guard !loadPending else {
            NSLog("[TrustedLocations] Save skipped: the stored list has not loaded yet")
            return
        }
        if !store.save(trustedLocations) {
            NSLog("[TrustedLocations] Save failed: the Keychain did not take the list")
        }
    }
}

// MARK: - CLLocationManagerDelegate

extension TrustedLocationsManager: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        guard let circularRegion = region as? CLCircularRegion else { return }

        Task { @MainActor in
            // Find the trusted location for this region
            if let location = trustedLocations.first(where: { $0.id.uuidString == circularRegion.identifier }) {
                currentLocationName = location.name
                isInTrustedZone = true
                hasWarnedOutsideTrustedZone = false
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        Task { @MainActor in
            // Check if we're still in any trusted zone
            if let location = lastKnownLocation {
                updateZoneStatus(for: location)
            } else {
                // No location data - assume outside
                currentLocationName = nil
                isInTrustedZone = trustedLocations.isEmpty
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }

        Task { @MainActor in
            updateZoneStatus(for: location)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Location failed - keep previous state
    }

    nonisolated func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        // Region monitoring failed - this can happen if too many regions are monitored
        // iOS limits to 20 regions per app
    }
}
