import Foundation

/// The clock for auto-lock and the PIN lockout. The user cannot set it: it
/// counts from boot, also while the phone sleeps, and a change of the date
/// and time does not move it. A reboot starts it again from 0, so a time
/// kept across launches goes with the boot it came from (`bootID`).
enum LockClock {
    /// Seconds since boot, sleep included.
    static func now() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }

    /// Names this boot: the boot session UUID. Else the boot time, which a
    /// change of the date moves: then a lockout counts again from its start,
    /// so it never gets shorter.
    static func bootID() -> String {
        if let uuid = sysctlString("kern.bootsessionuuid"), !uuid.isEmpty {
            return uuid
        }
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 {
            return "boottime-\(boot.tv_sec)"
        }
        return "unknown"
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

/// When the app locks after a time in the background.
enum AutoLockPolicy {
    /// The Add Wallet sheet holds the lock (typing a seed, copying a key
    /// from a password manager), for at most the longest Auto-Lock choice.
    static let addWalletLimit: TimeInterval = 15 * 60

    /// The wait before the lock; nil for Never.
    static func delay(autoLockMinutes: Int, addWalletOpen: Bool) -> TimeInterval? {
        guard autoLockMinutes >= 0 else { return nil }
        let delay = TimeInterval(autoLockMinutes * 60)
        return addWalletOpen ? max(delay, addWalletLimit) : delay
    }

    /// `background` and `now` are `LockClock` times. A gap below 0 cannot
    /// happen in one boot: it locks.
    static func shouldLock(background: TimeInterval, now: TimeInterval, autoLockMinutes: Int, addWalletOpen: Bool) -> Bool {
        guard let delay = delay(autoLockMinutes: autoLockMinutes, addWalletOpen: addWalletOpen) else { return false }
        let elapsed = now - background
        return elapsed < 0 || elapsed >= delay
    }
}

/// The Unlock screen's lockout countdown. It runs on `LockClock`, as the
/// Keychain check does, so a change of the date and time does not move it.
struct LockoutCountdown: Equatable {
    /// `LockClock` time at the end of the wait.
    let end: TimeInterval

    init(remainingSeconds: Int, now: TimeInterval = LockClock.now()) {
        end = now + TimeInterval(remainingSeconds)
    }

    /// Whole seconds left at `now`; 0 once the wait is over.
    func secondsLeft(now: TimeInterval = LockClock.now()) -> Int {
        max(0, Int(end - now))
    }
}

/// The PIN lockout's wait, kept in the Keychain. It counts on `LockClock`,
/// so moving the date forward does not end it. After a reboot the clock
/// starts again from 0: the wait then starts again in full, so a reboot
/// never ends it either.
struct PINLockout: Equatable {
    var bootID: String
    /// `LockClock` time at the start of the wait.
    var start: TimeInterval
    var duration: TimeInterval

    /// The seconds left at `now` in boot `bootID`; nil when the wait must
    /// start again (another boot, or a clock below the start).
    func remaining(now: TimeInterval, bootID: String) -> TimeInterval? {
        guard bootID == self.bootID, now >= start else { return nil }
        return max(0, start + duration - now)
    }

    /// Keychain form: "v2;<boot>;<start>;<duration>".
    var stored: String {
        "v2;\(bootID);\(start);\(duration)"
    }

    init(bootID: String, start: TimeInterval, duration: TimeInterval) {
        self.bootID = bootID
        self.start = start
        self.duration = duration
    }

    init?(stored: String) {
        let parts = stored.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == "v2",
              let start = TimeInterval(parts[2]), let duration = TimeInterval(parts[3]),
              start.isFinite, duration.isFinite, duration >= 0 else { return nil }
        self.init(bootID: parts[1], start: start, duration: duration)
    }
}
