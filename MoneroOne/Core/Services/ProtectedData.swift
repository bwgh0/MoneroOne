import Combine
import Foundation
import Security
import UIKit

/// Tells whether the Keychain and UserDefaults can be read.
///
/// Before the first unlock after a restart they cannot: UserDefaults reads
/// as empty and the Keychain refuses every item. iOS can start the app in
/// that state (a region event, a background fetch, prewarming). Launch work
/// that deletes or writes after an empty read must wait: `whenAvailable`.
///
/// The signal is a Keychain item of the same class as the wallet items
/// (after first unlock). `UIApplication.isProtectedDataAvailable` is not
/// used: it is also false each time the phone is locked later, when both
/// stores still read.
final class ProtectedData: ObservableObject, @unchecked Sendable {
    static let shared = ProtectedData()
    /// How many times `recheck` asks UserDefaults again by itself.
    static let retries = 5

    private let keychainAnswers: () -> Bool
    private let defaultsAnswer: () -> Bool
    private let retryWait: Duration
    private let lock = NSLock()
    private var available: Bool
    private var waiting: [@MainActor (Bool) -> Void] = []
    private var observers: [NSObjectProtocol] = []

    /// `keychainAnswers`: the Keychain reads an after-first-unlock item.
    /// `defaultsAnswer`: UserDefaults gives back a value that is saved.
    /// Tests pass fakes and no notification center.
    init(
        keychainAnswers: @escaping () -> Bool = ProtectedData.keychainProbe,
        defaultsAnswer: @escaping () -> Bool = { ProtectedData.defaultsReadBack() },
        center: NotificationCenter? = .default,
        retryWait: Duration = .milliseconds(500)
    ) {
        self.keychainAnswers = keychainAnswers
        self.defaultsAnswer = defaultsAnswer
        self.retryWait = retryWait
        available = keychainAnswers()
        guard !available, let center else { return }
        // The first unlock, and the app on screen (the phone is unlocked
        // then, whatever the first notification did).
        let names = [
            UIApplication.protectedDataDidBecomeAvailableNotification,
            UIApplication.didBecomeActiveNotification,
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.recheck() }
            })
        }
    }

    /// False while the phone was not unlocked since its restart. A process
    /// that started in that state stays false until `recheck` passes.
    var isAvailable: Bool { lock.withLock { available } }

    /// Runs `work` now when protected data is available. Else `work` runs
    /// once, when the data is available; `late` is true then.
    @MainActor
    func whenAvailable(_ work: @escaping @MainActor (_ late: Bool) -> Void) {
        let runNow = lock.withLock { () -> Bool in
            if available { return true }
            waiting.append(work)
            return false
        }
        if runNow { work(false) }
    }

    /// Asks again, and runs the waiting work when the data is available.
    ///
    /// A process that started before the first unlock can keep an empty
    /// UserDefaults after it. So here the Keychain answer is not enough: the
    /// saved wallet list must read back too, or the marker of an earlier
    /// launch (`defaultsReadBack`). With neither (UserDefaults still empty,
    /// or nothing saved yet) the work waits for the next launch.
    ///
    /// UserDefaults can lag a moment behind the unlock, and no second
    /// notice comes. So while the Keychain answers and the list does not
    /// read back, this asks again `retries` times, `retryWait` apart.
    @MainActor
    func recheck() {
        recheck(retriesLeft: Self.retries)
    }

    @MainActor
    private func recheck(retriesLeft: Int) {
        guard !isAvailable, keychainAnswers() else { return }
        guard defaultsAnswer() else {
            guard retriesLeft > 0 else { return }
            Task { @MainActor [weak self, retryWait] in
                try? await Task.sleep(for: retryWait)
                self?.recheck(retriesLeft: retriesLeft - 1)
            }
            return
        }
        // For `ContentView`, which covers Disclaimer and Welcome until now.
        objectWillChange.send()
        let work = lock.withLock { () -> [@MainActor (Bool) -> Void] in
            available = true
            defer { waiting = [] }
            return waiting
        }
        for item in work { item(true) }
    }

    // MARK: - UserDefaults probe

    /// Saved by each launch that can read the stores (`MoneroOneApp`). A
    /// later process that started before the first unlock reads it back,
    /// and so tells "UserDefaults reads, and holds no wallet list" (a new
    /// install, Remove All) from "UserDefaults still reads as empty".
    static let readableMarkerKey = "one.monero.protectedData.readable"

    /// UserDefaults gives back a value that is saved: the wallet list, or
    /// the marker.
    static func defaultsReadBack(listSaved: Bool = WalletStore.hasSavedList, defaults: UserDefaults = .standard) -> Bool {
        listSaved || defaults.bool(forKey: readableMarkerKey)
    }

    // MARK: - Keychain probe

    private static let probeService = "one.monero.MoneroOne.protectedDataProbe"
    private static let probeAccount = "probe"

    /// True only when the Keychain reads the probe item, or stores it when
    /// it is not there yet. Before the first unlock both calls fail
    /// (errSecInteractionNotAllowed). The item holds one byte, no secret.
    static func keychainProbe() -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: probeService,
            kSecAttrAccount as String: probeAccount,
        ]
        var read = base
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(read as CFDictionary, &result)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var add = base
        add[kSecValueData as String] = Data([1])
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}
