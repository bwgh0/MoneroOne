import Foundation

struct WalletInfo: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var emoji: String
    /// Which origin the wallet's keys came from. Codable-compatible with the
    /// legacy `seedType: String` field — existing installs decode via the
    /// same key ("seedType") and the `WalletSource` enum parses the string.
    let source: WalletSource
    let createdAt: Date
    var restoreHeight: UInt64
    var syncResetCount: Int
    var userCreatedSubaddressIndices: [Int]
    var cachedPrimaryAddress: String?
    var cachedBalance: Decimal?
    /// Stable 16-byte hash of the wallet's underlying secret material
    /// (seed+networkSuffix, or address+viewKey+networkSuffix). Matches the
    /// `walletId` MoneroKit computes internally, so two WalletInfo entries
    /// with the same value would open the same on-disk wallet2 cache. Used
    /// to detect duplicate-seed adds without needing the PIN to decrypt.
    /// Optional for backwards compatibility: wallets created before this
    /// field existed have `nil` and get populated lazily on first unlock.
    /// It names the cache folder only. The `.keys` password is a separate
    /// Keychain secret (`KeychainStorage.walletFilePassword(cacheId:)`).
    var derivedWalletId: String?

    /// Sidecar wallet2 cache identifier for hardware-backed wallets.
    /// `derivedWalletId` opens the primary view-only wallet; this opens
    /// the device-bound sidecar that gets created on demand during a
    /// reconnect session. Hashed from the THP device identifier so it
    /// stays stable across re-pairings of the same physical device.
    /// `nil` for non-hardware wallets.
    var deviceWalletId: String?

    /// True when the wallet was made or restored with a seed passphrase.
    /// Not a secret: it only tells Backup Seed to say the words alone do
    /// not restore this wallet. The passphrase itself is never stored.
    var hasPassphrase: Bool

    var keychainPrefix: String { "one.monero.MoneroOne.wallet.\(id.uuidString)" }

    /// Convenience — true when the wallet has no on-device spend key.
    /// View-only and hardware wallets both qualify; the receive flow
    /// behaves the same for both.
    var isViewOnly: Bool {
        switch source {
        case .viewOnly, .hardware: return true
        case .seed: return false
        }
    }

    /// True when sending requires bringing a hardware device online.
    var requiresHardwareSession: Bool {
        if case .hardware = source { return true }
        return false
    }

    enum CodingKeys: String, CodingKey {
        // Persisted as "seedType" for backwards compatibility with multi-wallet
        // installs created before WalletSource existed.
        case id, name, emoji
        case source = "seedType"
        case createdAt, restoreHeight
        case syncResetCount, userCreatedSubaddressIndices
        case cachedPrimaryAddress, cachedBalance
        case derivedWalletId
        case deviceWalletId
        case hasPassphrase
    }

    init(id: UUID, name: String, emoji: String = "\u{1F4B0}", source: WalletSource, createdAt: Date, restoreHeight: UInt64, syncResetCount: Int, userCreatedSubaddressIndices: [Int], cachedPrimaryAddress: String?, cachedBalance: Decimal?, derivedWalletId: String? = nil, deviceWalletId: String? = nil, hasPassphrase: Bool = false) {
        self.id = id
        self.name = name
        self.emoji = emoji
        self.source = source
        self.createdAt = createdAt
        self.restoreHeight = restoreHeight
        self.syncResetCount = syncResetCount
        self.userCreatedSubaddressIndices = userCreatedSubaddressIndices
        self.cachedPrimaryAddress = cachedPrimaryAddress
        self.cachedBalance = cachedBalance
        self.derivedWalletId = derivedWalletId
        self.deviceWalletId = deviceWalletId
        self.hasPassphrase = hasPassphrase
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        emoji = try container.decodeIfPresent(String.self, forKey: .emoji) ?? "\u{1F4B0}"
        source = try container.decode(WalletSource.self, forKey: .source)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        restoreHeight = try container.decode(UInt64.self, forKey: .restoreHeight)
        syncResetCount = try container.decode(Int.self, forKey: .syncResetCount)
        userCreatedSubaddressIndices = try container.decode([Int].self, forKey: .userCreatedSubaddressIndices)
        cachedPrimaryAddress = try container.decodeIfPresent(String.self, forKey: .cachedPrimaryAddress)
        cachedBalance = try container.decodeIfPresent(Decimal.self, forKey: .cachedBalance)
        derivedWalletId = try container.decodeIfPresent(String.self, forKey: .derivedWalletId)
        deviceWalletId = try container.decodeIfPresent(String.self, forKey: .deviceWalletId)
        hasPassphrase = try container.decodeIfPresent(Bool.self, forKey: .hasPassphrase) ?? false
    }
}
