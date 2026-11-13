import Foundation
import Security
import CryptoKit
import CommonCrypto

class KeychainStorage {
    // MARK: - Migration

    private static let migrationKey = "one.monero.keychain.migratedToAfterFirstUnlock"

    /// Migrate existing keychain items to use kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    /// This fixes the issue where wallet data appears lost after device reboot or extended lock
    func migrateKeychainAccessibilityIfNeeded() {
        // Only run migration once
        guard !UserDefaults.standard.bool(forKey: Self.migrationKey) else { return }

        // Migrate all network variants
        migrateKeychainItem(account: "one.monero.MoneroOne.mainnet.seed")
        migrateKeychainItem(account: "one.monero.MoneroOne.mainnet.pinhash")
        migrateKeychainItem(account: "one.monero.MoneroOne.mainnet.salt")
        migrateKeychainItem(account: "one.monero.MoneroOne.mainnet.pinlength")
        migrateKeychainItem(account: "one.monero.MoneroOne.testnet.seed")
        migrateKeychainItem(account: "one.monero.MoneroOne.testnet.pinhash")
        migrateKeychainItem(account: "one.monero.MoneroOne.testnet.salt")
        migrateKeychainItem(account: "one.monero.MoneroOne.testnet.pinlength")

        // Biometric PIN uses access control, handle separately
        migrateBiometricPinIfNeeded()

        // Mark migration as complete
        UserDefaults.standard.set(true, forKey: Self.migrationKey)
    }

    private func migrateKeychainItem(account: String) {
        // Read existing data
        let readQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(readQuery as CFDictionary, &result)

        guard status == errSecSuccess, let data = result as? Data else {
            return // Item doesn't exist or can't be read
        }

        // Delete the old item
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        // Re-add with new accessibility
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private func migrateBiometricPinIfNeeded() {
        // Check if biometric PIN exists (without triggering auth)
        let checkQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: biometricPinKey,
            kSecReturnData as String: false,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail
        ]
        let checkStatus = SecItemCopyMatching(checkQuery as CFDictionary, nil)

        // If it exists, we can't migrate it without user authentication
        // The new accessibility will be applied when the user re-enables biometrics
        // or on next save. For now, just skip biometric migration.
        if checkStatus == errSecSuccess || checkStatus == errSecInteractionNotAllowed {
            // Item exists - will be updated on next biometric setup
            return
        }
    }

    // MARK: - Network-Prefixed Keychain Keys
    // CRITICAL: Each network (mainnet/testnet) must have separate seed storage
    // to prevent users from backing up the wrong seed after switching networks

    private var isTestnet: Bool {
        UserDefaults.standard.bool(forKey: "isTestnet")
    }

    private var networkPrefix: String {
        isTestnet ? "testnet" : "mainnet"
    }

    private var seedKey: String {
        "one.monero.MoneroOne.\(networkPrefix).seed"
    }

    private var pinHashKey: String {
        "one.monero.MoneroOne.\(networkPrefix).pinhash"
    }

    private var saltKey: String {
        "one.monero.MoneroOne.\(networkPrefix).salt"
    }

    private var pinLengthKey: String {
        "one.monero.MoneroOne.\(networkPrefix).pinlength"
    }

    // Biometric PIN is shared across networks (same PIN unlocks both)
    private let biometricPinKey = "one.monero.MoneroOne.biometricpin"

    // MARK: - Rate Limiting (Keychain-backed)

    private let rateLimitService = "one.monero.MoneroOne.rateLimit"
    private let failedAttemptsAccount = "failedAttempts"
    /// 1.1.0 and older: the end of the wait on the wall clock, which the
    /// user can set. Read once and moved to `lockoutAccount`.
    private let lockoutUntilAccount = "lockoutUntil"
    /// The wait on `LockClock` (`PINLockout.stored`).
    private let lockoutAccount = "lockoutClock"
    private let maxAttempts = 5

    private var failedAttempts: Int {
        get { getRateLimitInt(failedAttemptsAccount) }
        set { setRateLimitValue(failedAttemptsAccount, value: "\(newValue)") }
    }

    /// The seconds left of the lockout, 0 when there is none. A wait from
    /// another boot starts again in full; a wait in the old wall-clock form
    /// keeps what was left of it (at most an hour).
    private func lockoutRemaining() -> TimeInterval {
        let now = LockClock.now()
        let boot = LockClock.bootID()
        if let stored = getRateLimitString(lockoutAccount), let lockout = PINLockout(stored: stored) {
            if let left = lockout.remaining(now: now, bootID: boot) {
                // Over in this boot: a later reboot must not start it again.
                if left <= 0 { deleteRateLimitValue(lockoutAccount) }
                return left
            }
            // Rebooted (or a clock below the start): the full wait again.
            setRateLimitValue(lockoutAccount, value: PINLockout(bootID: boot, start: now, duration: lockout.duration).stored)
            return lockout.duration
        }
        let legacyUntil = getRateLimitDouble(lockoutUntilAccount)
        guard legacyUntil > 0 else { return 0 }
        deleteRateLimitValue(lockoutUntilAccount)
        let left = min(max(0, legacyUntil - Date().timeIntervalSince1970), Self.maxLockout)
        guard left > 0 else { return 0 }
        setRateLimitValue(lockoutAccount, value: PINLockout(bootID: boot, start: now, duration: left).stored)
        return left
    }

    /// The longest wait (the backoff cap).
    private static let maxLockout: TimeInterval = 60 * 60

    /// Check if PIN entry is currently locked out
    var isLockedOut: Bool {
        lockoutRemaining() > 0
    }

    /// Remaining lockout time in seconds (0 if not locked)
    var lockoutRemainingSeconds: Int {
        let remaining = lockoutRemaining()
        return remaining > 0 ? Int(remaining.rounded(.up)) : 0
    }

    /// Reset failed attempts (call after successful PIN entry)
    func resetFailedAttempts() {
        failedAttempts = 0
        deleteRateLimitValue(lockoutAccount)
        deleteRateLimitValue(lockoutUntilAccount)
    }

    /// Record a failed PIN attempt and apply lockout if needed
    private func recordFailedAttempt() {
        failedAttempts += 1

        if failedAttempts >= maxAttempts {
            // Exponential backoff: 1min, 2min, 4min, 8min, 16min...
            let lockoutMinutes = pow(2.0, Double(failedAttempts - maxAttempts))
            let wait = min(lockoutMinutes * 60, Self.maxLockout)
            setRateLimitValue(lockoutAccount, value: PINLockout(bootID: LockClock.bootID(), start: LockClock.now(), duration: wait).stored)
        }
    }

    #if DEBUG
    /// Tests: the stored wait, as is.
    var lockoutForTesting: PINLockout? {
        get { getRateLimitString(lockoutAccount).flatMap(PINLockout.init(stored:)) }
        set {
            if let newValue { setRateLimitValue(lockoutAccount, value: newValue.stored) } else { deleteRateLimitValue(lockoutAccount) }
        }
    }

    /// Tests: a 1.1.0 lockout, the end of the wait on the wall clock.
    func setLegacyLockoutUntilForTesting(_ until: TimeInterval) {
        deleteRateLimitValue(lockoutAccount)
        setRateLimitValue(lockoutUntilAccount, value: "\(until)")
    }
    #endif

    /// One-time migration of rate limiting from UserDefaults to Keychain
    func migrateRateLimitIfNeeded() {
        let migrated = UserDefaults.standard.bool(forKey: "rateLimitMigratedToKeychain")
        guard !migrated else { return }

        let oldAttempts = UserDefaults.standard.integer(forKey: "pinFailedAttempts")
        let oldLockout = UserDefaults.standard.double(forKey: "pinLockoutUntil")
        if oldAttempts > 0 { failedAttempts = oldAttempts }
        // The wall-clock form: `lockoutRemaining` moves it to the lock clock.
        if oldLockout > 0 { setRateLimitValue(lockoutUntilAccount, value: "\(oldLockout)") }

        UserDefaults.standard.removeObject(forKey: "pinFailedAttempts")
        UserDefaults.standard.removeObject(forKey: "pinLockoutUntil")
        UserDefaults.standard.set(true, forKey: "rateLimitMigratedToKeychain")
    }

    private func setRateLimitValue(_ account: String, value: String) {
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: rateLimitService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        guard let data = value.data(using: .utf8) else { return }
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: rateLimitService,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private func deleteRateLimitValue(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: rateLimitService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func getRateLimitString(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: rateLimitService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func getRateLimitInt(_ account: String) -> Int {
        guard let str = getRateLimitString(account) else { return 0 }
        return Int(str) ?? 0
    }

    private func getRateLimitDouble(_ account: String) -> Double {
        guard let str = getRateLimitString(account) else { return 0 }
        return Double(str) ?? 0
    }

    // MARK: - Confirm Sends (Keychain-backed)

    // Confirm Sends (Face ID or the app PIN before each send) lives in the
    // Keychain. Whoever can write the app's files can change UserDefaults,
    // but not this item. Only the exact "off" value turns it off: no item,
    // a Keychain that does not answer, or any other value reads as on.
    private let settingsService = "one.monero.MoneroOne.settings"
    private let confirmSendsAccount = "one.monero.MoneroOne.requireAuthForSend"
    private static let confirmSendsOn = "on"
    private static let confirmSendsOff = "off"
    /// 1.1.0 kept Confirm Sends in UserDefaults under this key.
    static let legacyConfirmSendsKey = "requireAuthForSend"
    /// UserDefaults: this install moved the setting into the Keychain.
    /// UserDefaults goes with the app, the Keychain item stays.
    static let confirmSendsMovedKey = "confirmSendsInKeychain"

    /// What the Confirm Sends item holds.
    enum ConfirmSendsItem: Equatable {
        case on
        case off
        /// No item: a new install, or a 1.1.0 user before the move.
        case missing
        /// The Keychain did not answer (it stays locked after a restart
        /// until the first unlock), or the value is not one of ours.
        case unreadable
    }

    #if DEBUG
    /// Tests: the status a read of the Confirm Sends item gets, for
    /// example errSecInteractionNotAllowed for a locked Keychain.
    nonisolated(unsafe) static var confirmSendsReadStatusForTesting: OSStatus?

    /// Tests: stores any value, as a damaged item would hold.
    func setConfirmSendsRawForTesting(_ value: String) {
        _ = writeConfirmSends(value)
    }

    /// Tests: removes the item, as on a phone that never had it.
    func deleteConfirmSendsForTesting() {
        SecItemDelete(confirmSendsQuery() as CFDictionary)
    }
    #endif

    func readConfirmSends() -> ConfirmSendsItem {
        var query = confirmSendsQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        #if DEBUG
        if let forced = Self.confirmSendsReadStatusForTesting { status = forced }
        #endif
        switch status {
        case errSecSuccess:
            switch (result as? Data).flatMap({ String(data: $0, encoding: .utf8) }) {
            case Self.confirmSendsOn: return .on
            case Self.confirmSendsOff: return .off
            default: return .unreadable
            }
        case errSecItemNotFound:
            return .missing
        default:
            return .unreadable
        }
    }

    /// True unless the item says off: the fail-safe answer.
    var confirmSendsIsOn: Bool {
        readConfirmSends() != .off
    }

    /// Stores Confirm Sends. True when the setting now reads as `isOn`.
    /// A failed write to on removes the item (no item reads as on), so
    /// only a failed write to off leaves the setting as it was: on.
    @discardableResult
    func setConfirmSends(_ isOn: Bool) -> Bool {
        if writeConfirmSends(isOn ? Self.confirmSendsOn : Self.confirmSendsOff) {
            return true
        }
        guard isOn else { return false }
        SecItemDelete(confirmSendsQuery() as CFDictionary)
        return confirmSendsIsOn
    }

    /// Once per install, at launch: moves the 1.1.0 value out of
    /// UserDefaults.
    ///
    /// - No item: the 1.1.0 value goes into the Keychain (on when there is
    ///   none). The old key is removed after the write.
    /// - An item this install did not write: iOS keeps Keychain items when
    ///   the app is deleted, so it comes from an earlier install. A new
    ///   install starts with Confirm Sends on, as it did in 1.1.0.
    /// - An item this install wrote: UserDefaults has no say any more (a
    ///   file writer could add the old key again).
    /// - A Keychain that does not answer: nothing changes until the next
    ///   launch, and Confirm Sends reads as on until then.
    func migrateConfirmSendsIfNeeded(defaults: UserDefaults = .standard) {
        let item = readConfirmSends()
        guard item != .unreadable else { return }
        let legacy = Self.legacyConfirmSendsKey
        if item == .missing {
            let wasOff = defaults.object(forKey: legacy) != nil && !defaults.bool(forKey: legacy)
            guard writeConfirmSends(wasOff ? Self.confirmSendsOff : Self.confirmSendsOn) else { return }
        } else if !defaults.bool(forKey: Self.confirmSendsMovedKey) {
            guard setConfirmSends(true) else { return }
        }
        defaults.set(true, forKey: Self.confirmSendsMovedKey)
        defaults.removeObject(forKey: legacy)
    }

    private func confirmSendsQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: settingsService,
            kSecAttrAccount as String: confirmSendsAccount,
        ]
    }

    /// Replaces the value in place, or adds the item when there is none.
    private func writeConfirmSends(_ value: String) -> Bool {
        #if DEBUG
        if Self.failWriteForTesting?(confirmSendsAccount) == true { return false }
        #endif
        guard let data = value.data(using: .utf8) else { return false }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        switch SecItemUpdate(confirmSendsQuery() as CFDictionary, attributes as CFDictionary) {
        case errSecSuccess:
            return true
        case errSecItemNotFound:
            var add = confirmSendsQuery()
            add.merge(attributes) { _, new in new }
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        default:
            return false
        }
    }

    // MARK: - Seed Storage

    func hasSeed() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: seedKey,
            kSecReturnData as String: false
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    func saveSeed(_ seed: String, pin: String) throws {
        // Generate random salt for this wallet
        guard let salt = generateSalt() else { throw KeychainError.encryptionFailed }

        // Hash the PIN with salt for verification
        let pinHash = hashPin(pin, salt: salt)

        // Encrypt seed with PIN-derived key using AES-GCM
        guard let encryptedSeed = encrypt(seed, with: pin, salt: salt) else {
            throw KeychainError.encryptionFailed
        }

        // Delete existing if present
        deleteSeed()

        // Save encrypted seed
        let seedQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: seedKey,
            kSecValueData as String: encryptedSeed,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        var status = SecItemAdd(seedQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.saveFailed
        }

        // Save PIN hash
        let pinQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: pinHashKey,
            kSecValueData as String: pinHash,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        status = SecItemAdd(pinQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.saveFailed
        }

        // Save salt
        let saltQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: saltKey,
            kSecValueData as String: salt,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        status = SecItemAdd(saltQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.saveFailed
        }

        // Reset failed attempts on successful save
        resetFailedAttempts()
    }

    func getSeed(pin: String) throws -> String? {
        // Check lockout first
        if isLockedOut {
            throw KeychainError.lockedOut(remainingSeconds: lockoutRemainingSeconds)
        }

        // Verify PIN first
        guard verifyPin(pin) else {
            recordFailedAttempt()
            return nil
        }

        // Reset failed attempts on successful verification
        resetFailedAttempts()

        // Get salt
        guard let salt = getSalt() else {
            // Legacy wallet without salt - try old decryption
            return try getLegacySeed(pin: pin)
        }

        // Retrieve encrypted seed
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: seedKey,
            kSecReturnData as String: true
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let encryptedData = result as? Data,
              let seed = decrypt(encryptedData, with: pin, salt: salt) else {
            return nil
        }

        // Migrate to current iterations if decrypted with legacy count
        if decryptWith(encryptedData, pin: pin, salt: salt, iterations: Self.currentIterations) == nil {
            // Decryption succeeded with legacy iterations — re-encrypt with current
            try? saveSeed(seed, pin: pin)
        }

        return seed
    }

    /// Attempt to retrieve seed using legacy XOR encryption (for migration)
    private func getLegacySeed(pin: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: seedKey,
            kSecReturnData as String: true
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let encryptedData = result as? Data,
              let seed = decryptLegacy(encryptedData, with: pin) else {
            return nil
        }

        // Migration: re-encrypt with new secure method
        try? saveSeed(seed, pin: pin)

        return seed
    }

    func deleteSeed() {
        let seedQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: seedKey
        ]
        SecItemDelete(seedQuery as CFDictionary)

        let pinQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: pinHashKey
        ]
        SecItemDelete(pinQuery as CFDictionary)

        let saltQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: saltKey
        ]
        SecItemDelete(saltQuery as CFDictionary)
    }

    // MARK: - PIN Length Storage

    func savePinLength(_ length: Int) {
        let data = Data("\(length)".utf8)

        // Delete existing
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: pinLengthKey
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: pinLengthKey,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    func getPinLength() -> Int? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: pinLengthKey,
            kSecReturnData as String: true
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8),
              let length = Int(str) else {
            return nil
        }

        return length
    }

    // MARK: - Biometric PIN Storage

    /// Save PIN with biometric protection for Face ID/Touch ID unlock
    func savePinForBiometrics(_ pin: String) throws {
        // Delete existing biometric PIN if present
        deleteBiometricPin()
#if DEBUG
        if Self.failWriteForTesting?(biometricPinKey) == true { throw KeychainError.saveFailed }
        guard Self.writeAllowedForTesting() else { throw KeychainError.saveFailed }
#endif

        // Create access control requiring biometric authentication
        var error: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            kCFAllocatorDefault,
            kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
            .biometryCurrentSet,
            &error
        ) else {
            throw KeychainError.saveFailed
        }

        // Store PIN with biometric protection
        // Security comes from keychain access control (Face ID required), not encryption
        guard let pinData = pin.data(using: .utf8) else {
            throw KeychainError.saveFailed
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: biometricPinKey,
            kSecValueData as String: pinData,
            kSecAttrAccessControl as String: accessControl
        ]

        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.saveFailed
        }
    }

    /// Retrieve PIN using biometric authentication (Face ID/Touch ID prompt)
    /// Returns nil if biometrics fail or PIN not stored
    func getPinWithBiometrics() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: biometricPinKey,
            kSecReturnData as String: true,
            kSecUseOperationPrompt as String: String(localized: "Unlock your Monero wallet")
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let pinData = result as? Data,
              let pin = String(data: pinData, encoding: .utf8) else {
            return nil
        }

        return pin
    }

    /// Check if biometric PIN is stored
    func hasBiometricPin() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: biometricPinKey,
            kSecReturnData as String: false,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        // errSecInteractionNotAllowed means it exists but needs biometrics
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    // MARK: - Wallet-ID-Scoped Methods

    /// Save seed encrypted with PIN for a specific wallet.
    ///
    /// `displaySeed`: for a wallet with a passphrase, the words the user
    /// wrote down. `seed` is then the wallet's own seed (the words with the
    /// passphrase applied), which opens the wallet and names its cache. Both
    /// go under the same PIN and salt; the passphrase is never stored.
    ///
    /// The new items go over the old ones in place, never after a delete. A
    /// failed write puts every item back as it was and throws, and the new
    /// copy must decrypt to the same words before anything is removed.
    ///
    /// A wallet that already holds an item (a restore of a wallet marked
    /// "Needs restore") goes through `commitWalletItems`, so a process kill
    /// between two writes never leaves a mix of old and new items.
    func saveSeed(_ seed: String, pin: String, walletId: UUID, displaySeed: String? = nil) throws {
        settlePinChange()
        if try walletHoldsItems(walletId: walletId) {
            try commitWalletItems([seedItems(seed, displaySeed: displaySeed, pin: pin, walletId: walletId)], pinLength: nil, biometricPin: nil)
            return
        }
        let (new, key) = try sealSeedItems(seed, displaySeed: displaySeed, pin: pin, walletId: walletId)
        let prefix = new.prefix

        try replaceWalletItems(prefix: prefix, with: new.items, removing: new.removing) {
            self.open(self.getKeychainData(account: "\(prefix).seed"), key: key) == seed
                && (displaySeed == nil || self.open(self.getKeychainData(account: "\(prefix).displayseed"), key: key) == displaySeed)
        }

        resetFailedAttempts()
    }

    /// The items a seed wallet holds under `pin`, sealed with a new salt,
    /// and their key. Nothing is stored here.
    private func sealSeedItems(_ seed: String, displaySeed: String?, pin: String, walletId: UUID) throws -> (WalletItems, SymmetricKey) {
        let prefix = "one.monero.MoneroOne.wallet.\(walletId.uuidString)"
        guard let salt = generateSalt() else { throw KeychainError.encryptionFailed }
        let pinHash = hashPin(pin, salt: salt)
        let key = SymmetricKey(data: deriveKey(from: pin, salt: salt, keyLength: 32))

        guard let encryptedSeed = seal(seed, key: key) else {
            throw KeychainError.encryptionFailed
        }
        var items = ["seed": encryptedSeed, "pinhash": pinHash, "salt": salt]
        if let displaySeed {
            guard let data = seal(displaySeed, key: key) else {
                throw KeychainError.encryptionFailed
            }
            items["displayseed"] = data
        }
        return (WalletItems(prefix: prefix, items: items, removing: displaySeed == nil ? ["displayseed"] : []), key)
    }

    /// Retrieve seed for a specific wallet
    func getSeed(pin: String, walletId: UUID) throws -> String? {
        try getSeedItem(suffix: "seed", pin: pin, walletId: walletId)
    }

    /// The words the user wrote down, for a wallet with a passphrase. Nil
    /// for a wrong PIN and for a wallet without a passphrase. The same PIN
    /// check and lockout as `getSeed(pin:walletId:)`.
    func getDisplaySeed(pin: String, walletId: UUID) throws -> String? {
        let account = "one.monero.MoneroOne.wallet.\(walletId.uuidString).displayseed"
        guard !itemIsMissing(account: account) else { return nil }
        return try getSeedItem(suffix: "displayseed", pin: pin, walletId: walletId)
    }

    private func getSeedItem(suffix: String, pin: String, walletId: UUID) throws -> String? {
        settlePinChange()
        let prefix = "one.monero.MoneroOne.wallet.\(walletId.uuidString)"

        // A missing verifier or salt is a missing key, not a wrong PIN: it
        // must never count toward the lockout.
        try throwIfVerifierMissing(prefix: prefix)

        if isLockedOut {
            throw KeychainError.lockedOut(remainingSeconds: lockoutRemainingSeconds)
        }

        // Verify PIN against this wallet's stored hash
        guard verifyPin(pin, pinHashAccount: "\(prefix).pinhash", saltAccount: "\(prefix).salt") else {
            recordFailedAttempt()
            return nil
        }

        resetFailedAttempts()

        guard let salt = getKeychainData(account: "\(prefix).salt") else { return nil }
        guard let encryptedData = getKeychainData(account: "\(prefix).\(suffix)") else {
            if itemIsMissing(account: "\(prefix).\(suffix)") { throw KeychainError.keysMissing }
            return nil
        }
        return decrypt(encryptedData, with: pin, salt: salt)
    }

    /// Delete seed for a specific wallet
    func deleteSeed(walletId: UUID) {
        let prefix = "one.monero.MoneroOne.wallet.\(walletId.uuidString)"
        for suffix in ["seed", "pinhash", "salt", "displayseed"] {
            deleteKeychainItem(account: "\(prefix).\(suffix)")
        }
    }

    /// Check if a wallet has a stored seed
    func hasSeed(walletId: UUID) -> Bool {
        let account = "one.monero.MoneroOne.wallet.\(walletId.uuidString).seed"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: false
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    // MARK: - View-only wallet storage

    private struct ViewOnlyKeys: Codable {
        let address: String
        let viewKey: String
    }

    /// Save an address + private view key pair for a view-only wallet.
    /// Shares the PIN hash / salt slots with the seed path so the unlock
    /// flow is identical regardless of wallet source.
    /// Writes in place and checks the copy, as `saveSeed` does, and goes
    /// through `commitWalletItems` over a wallet that already holds an item.
    func saveViewOnly(address: String, viewKey: String, pin: String, walletId: UUID) throws {
        settlePinChange()
        if try walletHoldsItems(walletId: walletId) {
            try commitWalletItems([viewOnlyItems(address: address, viewKey: viewKey, pin: pin, walletId: walletId)], pinLength: nil, biometricPin: nil)
            return
        }
        let (new, key, payloadString) = try sealViewOnlyItems(address: address, viewKey: viewKey, pin: pin, walletId: walletId)
        let prefix = new.prefix

        // A stale seed must not share these slots: it goes after the check.
        try replaceWalletItems(prefix: prefix, with: new.items, removing: new.removing) {
            self.open(self.getKeychainData(account: "\(prefix).viewonly"), key: key) == payloadString
        }

        resetFailedAttempts()
    }

    /// The items a view-only or hardware wallet holds under `pin`, sealed
    /// with a new salt, their key and the sealed text. Nothing is stored.
    private func sealViewOnlyItems(address: String, viewKey: String, pin: String, walletId: UUID) throws -> (WalletItems, SymmetricKey, String) {
        let prefix = "one.monero.MoneroOne.wallet.\(walletId.uuidString)"
        guard let salt = generateSalt() else { throw KeychainError.encryptionFailed }
        let pinHash = hashPin(pin, salt: salt)
        let key = SymmetricKey(data: deriveKey(from: pin, salt: salt, keyLength: 32))

        let payload = ViewOnlyKeys(address: address, viewKey: viewKey)
        guard
            let payloadData = try? JSONEncoder().encode(payload),
            let payloadString = String(data: payloadData, encoding: .utf8),
            let encrypted = seal(payloadString, key: key)
        else {
            throw KeychainError.encryptionFailed
        }
        let items = ["viewonly": encrypted, "pinhash": pinHash, "salt": salt]
        return (WalletItems(prefix: prefix, items: items, removing: ["seed", "displayseed"]), key, payloadString)
    }

    func getViewOnly(pin: String, walletId: UUID) throws -> (address: String, viewKey: String)? {
        settlePinChange()
        let prefix = "one.monero.MoneroOne.wallet.\(walletId.uuidString)"

        // Same rule as `getSeed(pin:walletId:)`: missing keys never count
        // as a wrong PIN.
        try throwIfVerifierMissing(prefix: prefix)

        if isLockedOut {
            throw KeychainError.lockedOut(remainingSeconds: lockoutRemainingSeconds)
        }

        guard verifyPin(pin, pinHashAccount: "\(prefix).pinhash", saltAccount: "\(prefix).salt") else {
            recordFailedAttempt()
            return nil
        }

        resetFailedAttempts()

        if itemIsMissing(account: "\(prefix).viewonly") {
            throw KeychainError.keysMissing
        }

        guard
            let salt = getKeychainData(account: "\(prefix).salt"),
            let encrypted = getKeychainData(account: "\(prefix).viewonly"),
            let decoded = decrypt(encrypted, with: pin, salt: salt),
            let data = decoded.data(using: .utf8),
            let payload = try? JSONDecoder().decode(ViewOnlyKeys.self, from: data)
        else {
            return nil
        }
        return (payload.address, payload.viewKey)
    }

    func deleteViewOnly(walletId: UUID) {
        let prefix = "one.monero.MoneroOne.wallet.\(walletId.uuidString)"
        deleteKeychainItem(account: "\(prefix).viewonly")
        // Leave pinhash/salt — shared with seed path; deleteWallet cleans those
    }

    func hasViewOnly(walletId: UUID) -> Bool {
        let account = "one.monero.MoneroOne.wallet.\(walletId.uuidString).viewonly"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: false
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    // MARK: - Missing keys

    /// True when any keychain item this wallet needs to unlock is gone.
    /// A device backup or Quick Start brings the wallet list (UserDefaults)
    /// to a new iPhone but none of these ThisDeviceOnly items, so the wallet
    /// cannot unlock there until it is restored with its phrase. Reads
    /// attributes only: no secret data, no biometric prompt.
    func walletKeysMissing(walletId: UUID, holdsSeed: Bool) -> Bool {
        let prefix = "one.monero.MoneroOne.wallet.\(walletId.uuidString)"
        let secret = holdsSeed ? "seed" : "viewonly"
        return [secret, "pinhash", "salt"].contains { itemIsMissing(account: "\(prefix).\($0)") }
    }

    /// Only `errSecItemNotFound` means missing. Any other failure, such as
    /// `errSecInteractionNotAllowed` before the first unlock after a reboot,
    /// counts as present, so a locked keychain never reads as empty.
    private func itemIsMissing(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecItemNotFound
    }

    private func throwIfVerifierMissing(prefix: String) throws {
        if itemIsMissing(account: "\(prefix).pinhash") || itemIsMissing(account: "\(prefix).salt") {
            throw KeychainError.keysMissing
        }
    }

    /// Copy raw keychain data from one account to another (for migration)
    func copyKeychainData(fromAccount: String, toAccount: String) {
        guard let data = getKeychainData(account: fromAccount) else { return }
        deleteKeychainItem(account: toAccount)
        try? saveKeychainItem(account: toAccount, data: data)
    }

    /// Delete a keychain item by account. Exposed so migration can scrub
    /// legacy global-key entries after copying them into wallet-ID-scoped
    /// slots. Idempotent — a missing item is a no-op.
    func deleteKeychainAccount(_ account: String) {
        deleteKeychainItem(account: account)
    }

    /// Wipe the legacy single-wallet global keychain entries for both
    /// mainnet and testnet. Call exactly once per install after migration
    /// has copied them into wallet-ID-scoped slots. Leaving the originals
    /// in place means a partial WalletInfo-list corruption could silently
    /// fall back to reading the legacy seed under the wrong identity.
    func wipeLegacyGlobalSeedEntries() {
        for network in ["mainnet", "testnet"] {
            for suffix in ["seed", "pinhash", "salt"] {
                deleteKeychainItem(account: "one.monero.MoneroOne.\(network).\(suffix)")
            }
        }
    }

    // MARK: - Wallet file passwords

    /// One item per wallet2 file set: the account is its cache id, the
    /// folder name under `Application Support/MoneroKit`.
    static let walletFilePasswordService = "one.monero.MoneroOne.walletFilePassword"

    /// The password of the wallet2 `.keys` file in `MoneroKit/<cacheId>`,
    /// which holds the private spend key. It is 32 random bytes as 64 hex
    /// characters and lives only here (ThisDeviceOnly, so no backup or
    /// iCloud Keychain carries it). Older builds used the cache id itself,
    /// which is the folder name and sits in UserDefaults; MoneroKit re-keys
    /// such a file to this password when it opens it.
    ///
    /// Fails closed: when no stored password can be read back, this throws
    /// and the wallet does not open. A locked Keychain (before the first
    /// unlock after a restart) also throws, so a password that exists is
    /// never replaced by a new one.
    func walletFilePassword(cacheId: String) throws -> String {
        switch readWalletFilePassword(cacheId: cacheId) {
        case .found(let password):
            return password
        case .failed:
            throw KeychainError.saveFailed
        case .notFound:
            break
        }

        let password = try Self.randomWalletFilePassword()
        var query = walletFilePasswordQuery(cacheId: cacheId)
        query[kSecValueData as String] = Data(password.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw KeychainError.saveFailed
        }
        // Read it back, and use what the Keychain holds: a wallet file must
        // never be encrypted with a password the Keychain does not have.
        // After errSecDuplicateItem (another open saved one first) that is
        // the other password.
        guard case .found(let stored) = readWalletFilePassword(cacheId: cacheId) else {
            throw KeychainError.saveFailed
        }
        return stored
    }

    /// 32 random bytes from `SecRandomCopyBytes` as 64 lowercase hex
    /// characters. Throws when the system generator fails.
    static func randomWalletFilePassword() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        defer { bytes.withUnsafeMutableBytes { memset($0.baseAddress, 0, $0.count) } }
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw KeychainError.encryptionFailed
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Delete the password of `cacheId` once its folder is gone. While any
    /// file of it is still on disk, the password stays.
    func deleteWalletFilePassword(cacheId: String, folder: URL) {
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        SecItemDelete(walletFilePasswordQuery(cacheId: cacheId) as CFDictionary)
        deleteWalletFileRecord(cacheId: cacheId)
    }

    /// Delete the passwords of every cache id that starts with `prefix`
    /// (payment-link envelopes: "envelopes/"). Only for a caller that has
    /// just deleted all of those folders.
    func deleteWalletFilePasswords(cacheIdPrefix prefix: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.walletFilePasswordService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return }
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String, account.hasPrefix(prefix) else { continue }
            SecItemDelete(walletFilePasswordQuery(cacheId: account) as CFDictionary)
        }
        deleteWalletFileRecords(cacheIdPrefix: prefix)
    }

    private enum WalletFilePasswordRead {
        case found(String)
        case notFound
        case failed
    }

    /// Only `errSecItemNotFound` counts as missing (see `itemIsMissing`).
    /// A stored value that is not 64 hex characters counts as failed, not
    /// missing, so it is never replaced.
    private func readWalletFilePassword(cacheId: String) -> WalletFilePasswordRead {
        var query = walletFilePasswordQuery(cacheId: cacheId)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data,
                  let password = String(data: data, encoding: .utf8),
                  password.count == 64, password.allSatisfy(\.isHexDigit) else { return .failed }
            return .found(password)
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed
        }
    }

    private func walletFilePasswordQuery(cacheId: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.walletFilePasswordService,
            kSecAttrAccount as String: cacheId
        ]
    }

    // MARK: - Wallet file records

    /// One item per wallet2 file set, next to its password. The app
    /// container holds the wallet's address too (UserDefaults, the GRDB
    /// database), and another app that can write the container can change
    /// those. This copy is the one Transfer, payment-link claims and Receive
    /// use. See `WalletFileRecord`.
    static let walletFileRecordService = "one.monero.MoneroOne.walletFileRecord"

    enum WalletFileRecordRead: Equatable {
        case found(WalletFileRecord)
        case notFound
        /// The Keychain did not answer (for example before the first unlock
        /// after a restart).
        case failed
    }

    /// A stored value that does not decode counts as missing: only this app
    /// writes it, and the next open writes it again.
    func walletFileRecord(cacheId: String) -> WalletFileRecordRead {
        var query = walletFileRecordQuery(cacheId: cacheId)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            guard let data = result as? Data,
                  let record = try? JSONDecoder().decode(WalletFileRecord.self, from: data) else { return .notFound }
            return .found(record)
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed
        }
    }

    /// AfterFirstUnlockThisDeviceOnly, as the password: the launch re-key
    /// reads it before the PIN, and no backup carries it.
    func saveWalletFileRecord(_ record: WalletFileRecord, cacheId: String) throws {
        let data = try JSONEncoder().encode(record)
        let query = walletFileRecordQuery(cacheId: cacheId)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            }
        }
        guard status == errSecSuccess else { throw KeychainError.saveFailed }
    }

    func deleteWalletFileRecord(cacheId: String) {
        SecItemDelete(walletFileRecordQuery(cacheId: cacheId) as CFDictionary)
        WalletFileRecords.shared.forget(cacheId: cacheId)
    }

    private func deleteWalletFileRecords(cacheIdPrefix prefix: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.walletFileRecordService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return }
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String, account.hasPrefix(prefix) else { continue }
            deleteWalletFileRecord(cacheId: account)
        }
    }

    private func walletFileRecordQuery(cacheId: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.walletFileRecordService,
            kSecAttrAccount as String: cacheId
        ]
    }

    // MARK: - Wallet item writes

    /// Every keychain item a wallet can hold, by account suffix.
    private static let walletItemSuffixes = ["seed", "displayseed", "viewonly", "pinhash", "salt"]

    /// A wallet's stored items, byte for byte, to put back with
    /// `restoreWalletItems` when a change fails.
    struct WalletItemsSnapshot {
        fileprivate let prefix: String
        fileprivate let items: [String: Data]
    }

    /// Throws when an item cannot be read (for example a locked keychain):
    /// a snapshot that missed an item would delete it on restore.
    func snapshotWalletItems(walletId: UUID) throws -> WalletItemsSnapshot {
        settlePinChange()
        return try snapshotWalletItems(prefix: "one.monero.MoneroOne.wallet.\(walletId.uuidString)")
    }

    private func snapshotWalletItems(prefix: String) throws -> WalletItemsSnapshot {
        var items: [String: Data] = [:]
        for suffix in Self.walletItemSuffixes {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: "\(prefix).\(suffix)",
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var result: AnyObject?
            switch SecItemCopyMatching(query as CFDictionary, &result) {
            case errSecSuccess:
                guard let data = result as? Data else { throw KeychainError.saveFailed }
                items[suffix] = data
            case errSecItemNotFound:
                continue
            default:
                throw KeychainError.saveFailed
            }
        }
        return WalletItemsSnapshot(prefix: prefix, items: items)
    }

    /// True when the wallet holds at least one stored item. Throws when an
    /// item cannot be read.
    private func walletHoldsItems(walletId: UUID) throws -> Bool {
        try !snapshotWalletItems(prefix: "one.monero.MoneroOne.wallet.\(walletId.uuidString)").items.isEmpty
    }

    /// Puts a wallet's items back as `snapshot` holds them, and removes the
    /// items it did not hold. False when a write or a delete failed.
    /// An item that still holds its data gets no write: the item whose
    /// write failed did not change, and must not count as "not put back".
    @discardableResult
    func restoreWalletItems(_ snapshot: WalletItemsSnapshot) -> Bool {
        var restored = true
        for suffix in Self.walletItemSuffixes {
            let account = "\(snapshot.prefix).\(suffix)"
            do {
                if let data = snapshot.items[suffix] {
                    if getKeychainData(account: account) == data { continue }
                    try upsertKeychainItem(account: account, data: data)
                } else {
                    try deleteKeychainItemChecked(account: account)
                }
            } catch {
                restored = false
            }
        }
        if !restored { NSLog("[Keychain] could not put back a wallet's items") }
        return restored
    }

    /// Writes `items` over the wallet's items in place, reads each one back,
    /// runs `verify`, and only then removes the `removing` items. Any
    /// failure puts every item back as it was and throws.
    private func replaceWalletItems(prefix: String, with items: [String: Data], removing: [String], verify: () -> Bool) throws {
        let snapshot = try snapshotWalletItems(prefix: prefix)
        do {
            for (suffix, data) in items.sorted(by: { $0.key < $1.key }) {
                let account = "\(prefix).\(suffix)"
                try upsertKeychainItem(account: account, data: data)
                guard getKeychainData(account: account) == data else { throw KeychainError.saveFailed }
            }
            guard verify() else { throw KeychainError.saveFailed }
            for suffix in removing {
                try deleteKeychainItemChecked(account: "\(prefix).\(suffix)")
            }
        } catch {
            restoreWalletItems(snapshot)
            throw error
        }
    }

    // MARK: - PIN change

    /// A wallet's complete item set under a PIN, sealed and not yet stored.
    struct WalletItems {
        fileprivate let prefix: String
        fileprivate let items: [String: Data]
        /// Items of another wallet kind that must not stay beside the set.
        fileprivate let removing: [String]
    }

    /// The items `saveSeed` stores for this wallet under `pin`, for
    /// `commitPinChange`. Nothing is stored here. The sealed copy must open
    /// to the same words.
    func seedItems(_ seed: String, displaySeed: String?, pin: String, walletId: UUID) throws -> WalletItems {
        let (new, key) = try sealSeedItems(seed, displaySeed: displaySeed, pin: pin, walletId: walletId)
        guard open(new.items["seed"], key: key) == seed,
              displaySeed == nil || open(new.items["displayseed"], key: key) == displaySeed else {
            throw KeychainError.encryptionFailed
        }
        return new
    }

    /// The items `saveViewOnly` stores for this wallet under `pin`, for
    /// `commitPinChange`. Nothing is stored here.
    func viewOnlyItems(address: String, viewKey: String, pin: String, walletId: UUID) throws -> WalletItems {
        let (new, key, payload) = try sealViewOnlyItems(address: address, viewKey: viewKey, pin: pin, walletId: walletId)
        guard open(new.items["viewonly"], key: key) == payload else { throw KeychainError.encryptionFailed }
        return new
    }

    /// A PIN change that is decided and not yet finished: every wallet's
    /// complete new item set and the new PIN length, in one Keychain item.
    /// It holds what the wallet items hold (sealed keys, PIN check values,
    /// salts), never a PIN and never plain words.
    ///
    /// A save of one wallet's keys over items the wallet already holds uses
    /// the same item with no PIN length: the PIN stays as it is.
    private struct PendingPinChange: Codable {
        struct Wallet: Codable {
            let prefix: String
            let items: [String: Data]
            let removing: [String]
        }
        let pinLength: Int?
        let wallets: [Wallet]
    }

    private static let walletAccountPrefix = "one.monero.MoneroOne.wallet."
    private static let pendingPinChangeAccount = "one.monero.MoneroOne.wallet.pinchange"
    /// One PIN change, or one `settlePinChange`, at a time in the process.
    private static let pinChangeLock = NSRecursiveLock()
    /// True once this process saw the Keychain with no change left open.
    nonisolated(unsafe) private static var pinChangeSettled = false

    /// Change PIN in the Keychain: every wallet in `changes` goes to its new
    /// items or none does, also when the process dies at any point.
    ///
    /// First one Keychain item is stored with every wallet's new items and
    /// the new PIN length. That is one Keychain transaction, and it decides
    /// the change: a kill before it leaves every wallet on the old PIN, and
    /// after a kill behind it `settlePinChange` writes the new items again
    /// at the next launch. Then come the wallet items, the PIN length and
    /// the Face ID item, and last that one item goes.
    ///
    /// A write that fails puts every wallet back on the old PIN and throws.
    /// (When neither the new items nor the old ones can be written, it
    /// throws and the change finishes at the next launch.)
    func commitPinChange(_ changes: [WalletItems], newPin: String) throws {
        try commitWalletItems(changes, pinLength: newPin.count, biometricPin: newPin)
    }

    /// The steps of `commitPinChange`. `pinLength` nil: a save of a wallet's
    /// keys under the PIN the app already has, so the PIN length and the
    /// Face ID item stay as they are.
    private func commitWalletItems(_ changes: [WalletItems], pinLength: Int?, biometricPin: String?) throws {
        Self.pinChangeLock.lock()
        defer { Self.pinChangeLock.unlock() }
        // A change that was cut off comes first. While it cannot be
        // finished, no other change starts over it.
        guard settlePinChange() else { throw KeychainError.saveFailed }
        let snapshots = try changes.map { try snapshotWalletItems(prefix: $0.prefix) }
        let pending = try JSONEncoder().encode(PendingPinChange(
            pinLength: pinLength,
            wallets: changes.map { .init(prefix: $0.prefix, items: $0.items, removing: $0.removing) }
        ))

        Self.pinChangeSettled = false
        do {
            try upsertKeychainItem(account: Self.pendingPinChangeAccount, data: pending)
            guard getKeychainData(account: Self.pendingPinChangeAccount) == pending else { throw KeychainError.saveFailed }
        } catch {
            // No wallet item changed yet.
            Self.pinChangeSettled = (try? deleteKeychainItemChecked(account: Self.pendingPinChangeAccount)) != nil
            throw error
        }

        var touched = 0
        do {
            for change in changes {
                touched += 1
                try applyWalletItems(change)
            }
        } catch {
            // Put the wallets back while the stored change still stands (a
            // kill now still ends with every wallet on the new PIN), then
            // remove it. When a wallet cannot go back, it stays, and the
            // change finishes at the next launch.
            let restored = snapshots.prefix(touched).map { restoreWalletItems($0) }.allSatisfy { $0 }
            if restored {
                Self.pinChangeSettled = (try? deleteKeychainItemChecked(account: Self.pendingPinChangeAccount)) != nil
            }
            throw error
        }

        Self.pinChangeSettled = finishPinChange(length: pinLength, biometricPin: biometricPin)
        resetFailedAttempts()
    }

    /// Finishes a PIN change that a process kill cut off: writes every
    /// wallet's new items again from the stored change, then the PIN length,
    /// and removes the stored change. Face ID unlock turns off, because the
    /// new PIN is not known here (the user turns it on again in Security).
    /// A stored save of one wallet's keys finishes the same way, and leaves
    /// the PIN length and Face ID unlock as they are.
    /// Runs at launch and before a wallet's items are read or saved.
    /// True when no change is open.
    @discardableResult
    func settlePinChange() -> Bool {
        Self.pinChangeLock.lock()
        defer { Self.pinChangeLock.unlock() }
        if Self.pinChangeSettled { return true }
        // Before the first unlock the Keychain answers nothing: ask later.
        guard ProtectedData.keychainProbe() else { return false }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: Self.pendingPinChangeAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecItemNotFound:
            Self.pinChangeSettled = true
        case errSecSuccess:
            guard let data = result as? Data else { return false }
            guard let pending = try? JSONDecoder().decode(PendingPinChange.self, from: data) else {
                // Not a change this app stored: there is nothing to write.
                Self.pinChangeSettled = (try? deleteKeychainItemChecked(account: Self.pendingPinChangeAccount)) != nil
                return Self.pinChangeSettled
            }
            do {
                for wallet in pending.wallets where Self.isWalletPrefix(wallet.prefix) {
                    // A wallet that was removed since gets no items back.
                    guard !itemIsMissing(account: "\(wallet.prefix).pinhash") else { continue }
                    try applyWalletItems(WalletItems(prefix: wallet.prefix, items: wallet.items, removing: wallet.removing))
                }
            } catch {
                // The stored change stays: the next read or launch tries again.
                return false
            }
            NSLog("[Keychain] finished a change of wallet items that was cut off")
            Self.pinChangeSettled = finishPinChange(length: pending.pinLength, biometricPin: nil)
        default:
            break
        }
        return Self.pinChangeSettled
    }

    /// Remove All: no wallet is left for a stored change to write, so the
    /// stored change goes too. Left behind, it would set its PIN length for
    /// the lock screen when the next wallet is saved (`finishPinChange`).
    func discardPinChange() {
        Self.pinChangeLock.lock()
        defer { Self.pinChangeLock.unlock() }
        deleteKeychainItem(account: Self.pendingPinChangeAccount)
    }

    private static func isWalletPrefix(_ prefix: String) -> Bool {
        prefix.hasPrefix(walletAccountPrefix) && UUID(uuidString: String(prefix.dropFirst(walletAccountPrefix.count))) != nil
    }

    /// Writes a wallet's new items in place, each one read back, in the
    /// order `replaceWalletItems` uses, then removes the `removing` items.
    /// Writing the same set twice changes nothing.
    private func applyWalletItems(_ new: WalletItems) throws {
        for suffix in Self.walletItemSuffixes.sorted() {
            guard let data = new.items[suffix] else { continue }
            let account = "\(new.prefix).\(suffix)"
            try upsertKeychainItem(account: account, data: data)
            guard getKeychainData(account: account) == data else { throw KeychainError.saveFailed }
        }
        for suffix in new.removing where Self.walletItemSuffixes.contains(suffix) {
            try deleteKeychainItemChecked(account: "\(new.prefix).\(suffix)")
        }
    }

    /// The last steps of a decided change. The PIN length (in the Keychain
    /// and for the lock screen) and the Face ID item change while the stored
    /// change still stands, so a kill here runs them again at the next
    /// launch. Then the stored change goes. False when it could not go yet.
    /// `length` nil: the PIN did not change, so only the stored change goes.
    private func finishPinChange(length: Int?, biometricPin: String?) -> Bool {
        if let length {
            try? upsertKeychainItem(account: pinLengthKey, data: Data("\(length)".utf8))
#if DEBUG
            guard Self.writeAllowedForTesting() else { return false }
#endif
            // The lock screen reads this value first (`UnlockView`).
            // `synchronize` hands it to the system before the stored change goes.
            UserDefaults.standard.set(length, forKey: "preferredPINLength")
            UserDefaults.standard.synchronize()

            // The Face ID item must never stay with the old PIN: that PIN would
            // count as a wrong one at each Face ID unlock. When the new PIN
            // cannot be saved or is not known, Face ID unlock turns off.
            if hasBiometricPin() {
                let saved = biometricPin.map { (try? savePinForBiometrics($0)) != nil } ?? false
                if !saved { deleteBiometricPin() }
            }
        }
        return (try? deleteKeychainItemChecked(account: Self.pendingPinChangeAccount)) != nil
    }

#if DEBUG
    /// Tests only: a write to an account for which this returns true fails,
    /// as a full disk would make it fail.
    nonisolated(unsafe) static var failWriteForTesting: ((String) -> Bool)?

    /// Tests only, a process kill: this many more writes of wallet items
    /// reach the Keychain, then none does. No put-back can run after it,
    /// as none runs in a dead process. Nil: no kill.
    nonisolated(unsafe) static var writesUntilKillForTesting: Int?
    /// Tests only: the writes that went through (the number of kill points).
    nonisolated(unsafe) static var writesForTesting = 0

    /// False once the "process" is dead. Counts a write that goes through.
    private static func writeAllowedForTesting() -> Bool {
        if let left = writesUntilKillForTesting {
            guard left > 0 else { return false }
            writesUntilKillForTesting = left - 1
        }
        writesForTesting += 1
        return true
    }

    /// Tests only: a new process. The kill is lifted, and the next read
    /// looks for a PIN change that was cut off.
    static func relaunchForTesting() {
        pinChangeLock.lock()
        defer { pinChangeLock.unlock() }
        writesUntilKillForTesting = nil
        pinChangeSettled = false
    }

    /// Tests only: a PIN change is stored and not finished.
    var hasPendingPinChangeForTesting: Bool {
        getKeychainData(account: Self.pendingPinChangeAccount) != nil
    }

    /// Tests only: the byte count of each item a wallet holds (no data).
    func walletItemSizesForTesting(walletId: UUID) -> [String: Int] {
        let prefix = "one.monero.MoneroOne.wallet.\(walletId.uuidString)"
        return (try? snapshotWalletItems(prefix: prefix))?.items.mapValues(\.count) ?? [:]
    }
#endif

    /// Replaces the item's data in place, or adds the item when there is none.
    private func upsertKeychainItem(account: String, data: Data) throws {
#if DEBUG
        if Self.failWriteForTesting?(account) == true { throw KeychainError.saveFailed }
        guard Self.writeAllowedForTesting() else { throw KeychainError.saveFailed }
#endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        switch SecItemUpdate(query as CFDictionary, attributes as CFDictionary) {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            try saveKeychainItem(account: account, data: data)
        default:
            throw KeychainError.saveFailed
        }
    }

    private func deleteKeychainItemChecked(account: String) throws {
#if DEBUG
        guard Self.writeAllowedForTesting() else { throw KeychainError.saveFailed }
#endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.saveFailed }
    }

    // MARK: - Keychain Helpers

    private func saveKeychainItem(account: String, data: Data) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.saveFailed
        }
    }

    private func getKeychainData(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private func deleteKeychainItem(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Verify PIN against a specific pinHash/salt account pair
    private func verifyPin(_ pin: String, pinHashAccount: String, saltAccount: String) -> Bool {
        guard let storedHash = getKeychainData(account: pinHashAccount) else { return false }
        let salt = getKeychainData(account: saltAccount).flatMap { $0.isEmpty ? nil : $0 }

        guard let match = pinMatch(pin, storedHash: storedHash, salt: salt) else { return false }
        upgradeStoredPinHashIfNeeded(match, pin: pin, salt: salt, pinHashAccount: pinHashAccount)
        return true
    }

    /// Replace a pre-HKDF stored hash with the current verifier format, now
    /// that a correct PIN has proven we can recompute it. Keeps the AES key
    /// derivation untouched, so existing ciphertext still decrypts.
    private func upgradeStoredPinHashIfNeeded(_ match: PinMatch, pin: String, salt: Data?, pinHashAccount: String) {
        // `.unsaltedLegacy` wallets have no salt yet; the legacy-seed migration
        // path re-saves them wholesale, which writes a fresh salt + verifier.
        guard match == .masterKey, let salt else { return }
        let verifier = hashPin(pin, salt: salt)
        // In place: a failed write keeps the old hash, which still matches.
        try? upsertKeychainItem(account: pinHashAccount, data: verifier)
    }

    /// Delete all keychain items (used by UI tests for clean state)
    func deleteAll() {
        for prefix in ["mainnet", "testnet"] {
            for suffix in ["seed", "pinhash", "salt", "pinlength"] {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrAccount as String: "one.monero.MoneroOne.\(prefix).\(suffix)"
                ]
                SecItemDelete(query as CFDictionary)
            }
        }
        // Also delete all wallet-ID-scoped items
        deleteAllWalletKeychainItems()
        deleteBiometricPin()
        resetFailedAttempts()

        // Clear rate limiting Keychain entries
        let rateLimitQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: rateLimitService,
        ]
        SecItemDelete(rateLimitQuery as CFDictionary)
    }

    /// Delete all wallet-ID-scoped keychain items (matches prefix pattern)
    private func deleteAllWalletKeychainItems() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return }

        for item in items {
            if let account = item[kSecAttrAccount as String] as? String,
               account.hasPrefix("one.monero.MoneroOne.wallet.") {
                deleteKeychainItem(account: account)
            }
        }
    }

    /// Delete biometric PIN
    func deleteBiometricPin() {
#if DEBUG
        guard Self.writeAllowedForTesting() else { return }
#endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: biometricPinKey
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - PIN Verification

    private func verifyPin(_ pin: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: pinHashKey,
            kSecReturnData as String: true
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let storedHash = result as? Data else {
            return false
        }

        let salt = getSalt()
        guard let match = pinMatch(pin, storedHash: storedHash, salt: salt) else { return false }
        upgradeStoredPinHashIfNeeded(match, pin: pin, salt: salt, pinHashAccount: pinHashKey)
        return true
    }

    // MARK: - Salt Management

    /// 16 random bytes, or nil if the system CSPRNG fails.
    ///
    /// Returning a zero-filled salt on failure (the previous behavior, since
    /// `Data(count:)` is zero-initialized and the result was discarded) would
    /// silently save a wallet under a known salt — the same fail-open pattern
    /// that made the old PBKDF2 SHA-256 fallback dangerous. Fail closed and let
    /// the caller surface a save error instead.
    private func generateSalt() -> Data? {
        var salt = Data(count: 16)
        let ok = salt.withUnsafeMutableBytes { buffer -> Bool in
            guard let baseAddress = buffer.baseAddress else { return false }
            return SecRandomCopyBytes(kSecRandomDefault, 16, baseAddress) == errSecSuccess
        }
        return ok ? salt : nil
    }

    /// Stored salt, treating a zero-length item as absent. An empty salt would
    /// make `CCKeyDerivationPBKDF` return `kCCParamError`, which `deriveKey`
    /// turns into a `fatalError` — i.e. an unrecoverable crash on every unlock.
    private func getSalt() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: saltKey,
            kSecReturnData as String: true
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let salt = result as? Data,
              !salt.isEmpty else {
            return nil
        }

        return salt
    }

    // MARK: - Modern Encryption (AES-GCM with PBKDF2)

    private static let currentIterations: UInt32 = 600_000
    private static let legacyIterations: UInt32 = 100_000

    /// Info string separating the stored PIN verifier from the seed-encryption
    /// key. Changing it invalidates every stored verifier (users would have to
    /// re-enter nothing — `pinMatch` upgrades them — but old verifiers stop
    /// matching, so treat it as a format version).
    private static let pinVerifierInfo = Data("MoneroOne.pin-verification.v2".utf8)

    /// The PIN verifier written to the keychain.
    ///
    /// This is deliberately NOT the seed-encryption key. Both used to be the
    /// same 32 bytes of PBKDF2 output, which meant the verifier sitting next to
    /// the ciphertext *was* the AES key: one keychain read yielded the seed
    /// outright and the 600k-iteration work factor protected nothing. HKDF
    /// makes the verifier a one-way function of the master key instead.
    private func hashPin(_ pin: String, salt: Data) -> Data {
        let masterKey = deriveKey(from: pin, salt: salt, keyLength: 32)
        return Self.pinVerifier(fromMasterKey: masterKey, salt: salt)
    }

    private static func pinVerifier(fromMasterKey masterKey: Data, salt: Data) -> Data {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: masterKey),
            salt: salt,
            info: pinVerifierInfo,
            outputByteCount: 32
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    /// How a supplied PIN matched the stored verifier. Anything other than
    /// `.verifier` means the keychain still holds a pre-HKDF artifact that
    /// should be upgraded in place.
    private enum PinMatch {
        /// Current format: HKDF-separated verifier.
        case verifier
        /// Legacy: the stored hash is the raw PBKDF2 master key (== AES key).
        case masterKey
        /// Very old wallets: unsalted SHA-256(PIN), no salt item present.
        case unsaltedLegacy
    }

    /// Single place that decides whether a PIN is correct, across all stored
    /// formats. Returns nil when the PIN is wrong.
    private func pinMatch(_ pin: String, storedHash: Data, salt: Data?) -> PinMatch? {
        if let salt, !salt.isEmpty {
            let masterKey = deriveKey(from: pin, salt: salt, keyLength: 32)
            if storedHash == Self.pinVerifier(fromMasterKey: masterKey, salt: salt) { return .verifier }
            if storedHash == masterKey { return .masterKey }

            let legacyIterMaster = deriveKey(from: pin, salt: salt, keyLength: 32, iterations: Self.legacyIterations)
            if storedHash == legacyIterMaster { return .masterKey }
        }

        if storedHash == hashPinLegacy(pin) { return .unsaltedLegacy }
        return nil
    }

    private func deriveKey(from pin: String, salt: Data, keyLength: Int, iterations: UInt32 = currentIterations) -> Data {
        var derivedKey = Data(count: keyLength)

        let result = derivedKey.withUnsafeMutableBytes { derivedKeyBytes in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pin,
                    pin.utf8.count,
                    saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    derivedKeyBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    keyLength
                )
            }
        }

        guard result == kCCSuccess else {
            fatalError("PBKDF2 key derivation failed with CCStatus \(result). This indicates a programming error in key derivation parameters.")
        }

        return derivedKey
    }

    private func encrypt(_ string: String, with pin: String, salt: Data) -> Data? {
        // Derive encryption key using PBKDF2
        seal(string, key: SymmetricKey(data: deriveKey(from: pin, salt: salt, keyLength: 32)))
    }

    /// AES-GCM: nonce + ciphertext + tag combined.
    private func seal(_ string: String, key: SymmetricKey) -> Data? {
        guard let plaintext = string.data(using: .utf8) else { return nil }
        return try? AES.GCM.seal(plaintext, using: key).combined
    }

    /// The text `seal` sealed with `key`, or nil.
    private func open(_ data: Data?, key: SymmetricKey) -> String? {
        guard let data,
              let sealedBox = try? AES.GCM.SealedBox(combined: data),
              let plaintext = try? AES.GCM.open(sealedBox, using: key) else { return nil }
        return String(data: plaintext, encoding: .utf8)
    }

    private func decrypt(_ data: Data, with pin: String, salt: Data) -> String? {
        // Try current iteration count first
        if let result = decryptWith(data, pin: pin, salt: salt, iterations: Self.currentIterations) {
            return result
        }
        // Fall back to legacy iteration count (migration)
        return decryptWith(data, pin: pin, salt: salt, iterations: Self.legacyIterations)
    }

    private func decryptWith(_ data: Data, pin: String, salt: Data, iterations: UInt32) -> String? {
        let keyData = deriveKey(from: pin, salt: salt, keyLength: 32, iterations: iterations)
        let key = SymmetricKey(data: keyData)

        do {
            let sealedBox = try AES.GCM.SealedBox(combined: data)
            let decrypted = try AES.GCM.open(sealedBox, using: key)
            return String(data: decrypted, encoding: .utf8)
        } catch {
            return nil
        }
    }

#if DEBUG
    // MARK: - Test hooks
    //
    // Debug-only so they can't be reached from a shipped build. They exist to
    // let the test suite assert the H6 invariant — that the stored PIN verifier
    // is never the seed-encryption key — which is otherwise unobservable from
    // outside this type.

    func debugStoredPinHash() -> Data? {
        getKeychainData(account: pinHashKey)
    }

    func debugEncryptionKey(pin: String) -> Data? {
        guard let salt = getSalt() else { return nil }
        return deriveKey(from: pin, salt: salt, keyLength: 32)
    }

    func debugOverwriteStoredPinHash(_ data: Data) {
        deleteKeychainItem(account: pinHashKey)
        try? saveKeychainItem(account: pinHashKey, data: data)
    }
#endif

    // MARK: - Legacy Encryption (for migration from old wallets)

    private func hashPinLegacy(_ pin: String) -> Data {
        let data = Data(pin.utf8)
        var hash = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBytes { buffer in
            CC_SHA256(buffer.baseAddress, CC_LONG(buffer.count), &hash)
        }
        return Data(hash)
    }

    private func decryptLegacy(_ data: Data, with pin: String) -> String? {
        let key = deriveKeyLegacy(from: pin, length: data.count)

        var decrypted = [UInt8](repeating: 0, count: data.count)
        for i in 0..<data.count {
            decrypted[i] = data[i] ^ key[i % key.count]
        }
        return String(data: Data(decrypted), encoding: .utf8)
    }

    private func deriveKeyLegacy(from pin: String, length: Int) -> [UInt8] {
        let pinData = Data(pin.utf8)
        var key = [UInt8](repeating: 0, count: 32)
        pinData.withUnsafeBytes { buffer in
            CC_SHA256(buffer.baseAddress, CC_LONG(buffer.count), &key)
        }
        return key
    }
}

enum KeychainError: LocalizedError {
    case saveFailed
    case encryptionFailed
    case notFound
    case lockedOut(remainingSeconds: Int)
    /// The wallet's keys are not in this iPhone's keychain (device backup
    /// or Quick Start). Never a wrong PIN.
    case keysMissing

    var errorDescription: String? {
        switch self {
        case .saveFailed: return String(localized: "Failed to save to keychain")
        case .encryptionFailed: return String(localized: "Encryption failed")
        case .notFound: return String(localized: "Item not found in keychain")
        case .keysMissing: return String(localized: "Restore this wallet with its recovery phrase.", comment: "Error: the wallet's keys are not on this iPhone")
        case .lockedOut(let seconds):
            let minutes = seconds / 60
            let secs = seconds % 60
            if minutes > 0 {
                return String(localized: "Too many failed attempts. Try again in \(minutes)m \(secs)s", comment: "Lockout: minutes and seconds left, e.g. 4m 30s")
            } else {
                return String(localized: "Too many failed attempts. Try again in \(secs)s", comment: "Lockout: seconds left, e.g. 30s")
            }
        }
    }
}
