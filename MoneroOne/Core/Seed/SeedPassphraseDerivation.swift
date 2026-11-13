import Foundation
import MoneroKit

/// Seed passphrases: the same words with a passphrase open a different
/// wallet. Each derivation is the one the reference wallets use, so a seed
/// and passphrase from another wallet open the same funds here:
///
/// - 25 words: the wallet2 seed offset (monero-wallet-cli, Feather). The
///   wallet's own seed is the offset key as 25 words in the seed's language.
/// - 16 words, encrypted (the Polyseed feature bit, Cake): the passphrase
///   decrypts the words to a plain Polyseed, which keeps its birthday.
/// - 16 words, plain (Feather): the wallet2 offset on the Polyseed key, as
///   25 English words. The typed Polyseed's birthday starts the scan.
/// - 24 words: the BIP39 passphrase (the PBKDF2 salt), then the usual
///   BIP39 path, as 25 English words.
///
/// The app stores the wallet's own seed (it opens the wallet and names its
/// cache) and the words the user wrote down. It never stores the
/// passphrase. Every result is decoded again before it is returned; a
/// result that does not decode back to the same key throws.
enum SeedPassphraseDerivation {
    /// The longest passphrase, in UTF-8 bytes. One cap for every seed type:
    /// the Polyseed library cannot take more.
    static let byteLimit = SeedPassphrase.polyseedPassphraseLimit

    enum Failure: Error, Equatable {
        case empty
        case tooLong
        /// The words do not decode, or a derived seed does not decode back.
        case invalid
    }

    struct Restored: Equatable {
        /// The wallet's own seed: list words that open the wallet with no
        /// passphrase.
        let words: [String]
        /// The plain Polyseed that carries the birthday, for both 16-word
        /// cases: the decrypted words, or the typed words of a plain
        /// Polyseed (its 25-word `words` carry no birthday). The scan starts
        /// at `MoneroWallet.polyseedRestoreHeight(seed:)` of it. Nil for 25
        /// and 24 words.
        let birthdayPolyseed: [String]?
    }

    struct Created: Equatable {
        /// The words the user writes down.
        let displayWords: [String]
        /// The wallet's own seed.
        let walletWords: [String]
    }

    /// True when the passphrase is over the cap, as typed or in its NFKD
    /// form (the form Polyseed and BIP39 read).
    static func isTooLong(_ passphrase: String) -> Bool {
        passphrase.utf8.count > byteLimit
            || passphrase.decomposedStringWithCompatibilityMapping.utf8.count > byteLimit
    }

    /// The passphrase without the characters that nobody can see or type
    /// again: the control characters (Unicode category Cc: U+0000 to U+001F
    /// and U+007F to U+009F, so line breaks and tabs) and the line and
    /// paragraph separators U+2028 and U+2029. A paste can carry them.
    /// Spaces and every other character stay; nothing is trimmed. The
    /// passphrase field passes each entry through this.
    static func withoutControlCharacters(_ passphrase: String) -> String {
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: passphrase.unicodeScalars.filter {
            $0.properties.generalCategory != .control && $0 != "\u{2028}" && $0 != "\u{2029}"
        })
        return String(kept)
    }

    /// The wallet that `words` with `passphrase` open. `words` is a phrase
    /// the validator accepts (`.valid`, or `.passphrase` for an encrypted
    /// Polyseed). Slow (the 25-word offset runs cn_slow_hash): call it off
    /// the main actor.
    static func restore(words: [String], passphrase: String) throws -> Restored {
        try check(passphrase)
        guard let format = SeedFormat(wordCount: words.count) else { throw Failure.invalid }
        switch (format, SeedPhraseValidator.validate(words, format: format)) {
        case (.legacy, .valid(let phrase)):
            return Restored(words: try legacyOffset(phrase.words, passphrase: passphrase), birthdayPolyseed: nil)
        case (.polyseed, .passphrase(let phrase)):
            let plain = try polyseedCrypt(phrase.words, passphrase: passphrase, encrypted: false)
            return Restored(words: plain, birthdayPolyseed: plain)
        case (.polyseed, .valid(let phrase)):
            guard let key = SeedPassphrase.polyseedSpendKey(polyseedString(phrase.words)) else {
                throw Failure.invalid
            }
            let words = try offsetWords(key: key, passphrase: passphrase, list: SeedWordlists.legacyEnglishIndex)
            return Restored(words: words, birthdayPolyseed: phrase.words)
        case (.bip39, .valid(let phrase)):
            let key: [UInt8]
            do {
                key = try SeedPassphrase.bip39SpendKey(mnemonic: phrase.words, passphrase: passphrase)
            } catch {
                throw Failure.invalid
            }
            return Restored(words: try keyWords(key, list: SeedWordlists.legacyEnglishIndex), birthdayPolyseed: nil)
        default:
            throw Failure.invalid
        }
    }

    /// A new wallet with a passphrase, from freshly made `words` (16 or 24).
    /// 16 words: the user writes down the encrypted Polyseed and the wallet
    /// is the plain one. 24 words: the user writes down the BIP39 words and
    /// the wallet is their passphrase seed.
    static func create(words: [String], passphrase: String) throws -> Created {
        try check(passphrase)
        // The last guard behind the field. Only here: a restore must take
        // each passphrase that another wallet could have made.
        guard passphrase == withoutControlCharacters(passphrase) else { throw Failure.invalid }
        switch words.count {
        case SeedFormat.polyseed.wordCount:
            guard case .valid(let plain) = SeedPhraseValidator.validate(words, format: .polyseed) else {
                throw Failure.invalid
            }
            let display = try polyseedCrypt(plain.words, passphrase: passphrase, encrypted: true)
            // The written words must open this wallet again.
            guard try restore(words: display, passphrase: passphrase).words == plain.words else {
                throw Failure.invalid
            }
            return Created(displayWords: display, walletWords: plain.words)
        case SeedFormat.bip39.wordCount:
            let wallet = try restore(words: words, passphrase: passphrase)
            guard case .valid(let display) = SeedPhraseValidator.validate(words, format: .bip39) else {
                throw Failure.invalid
            }
            return Created(displayWords: display.words, walletWords: wallet.words)
        default:
            throw Failure.invalid
        }
    }

    // MARK: - Backup words

    /// What Backup Seed shows for a wallet.
    struct BackupWords: Equatable {
        /// The words to write down.
        let words: [String]
        /// True: the open wallet's other seed formats may show next to them.
        let offersOtherFormats: Bool
        /// True: the words open the wallet only with the passphrase.
        let needsPassphrase: Bool
    }

    /// The words Backup Seed shows for a wallet with the stored seed
    /// `stored`. `written`: the words the user wrote down for a wallet with
    /// a passphrase, nil for every other wallet.
    ///
    /// Stored words that are an encrypted Polyseed are not a backup. A build
    /// before 1.1.0 restored such words with no passphrase, so the wallet's
    /// keys come from the still-encrypted data. A restore of those 16 words
    /// asks for the passphrase and opens another wallet. The backup is the
    /// 25 words of the wallet's key, and only those: no other format shows.
    /// Nil when the 25 words cannot be made: show no words then.
    static func backupWords(stored: [String], written: [String]?) -> BackupWords? {
        if let written {
            return BackupWords(words: written, offersOtherFormats: false, needsPassphrase: true)
        }
        if isEncryptedPolyseed(stored) {
            guard let key = SeedPassphrase.polyseedWalletKey(polyseedString(stored)),
                  let words = try? keyWords(key, list: SeedWordlists.legacyEnglishIndex) else {
                return nil
            }
            return BackupWords(words: words, offersOtherFormats: false, needsPassphrase: false)
        }
        return BackupWords(words: stored, offersOtherFormats: true, needsPassphrase: false)
    }

    /// True when `words` carry the Polyseed encrypted bit, by the app's
    /// validator or by the Polyseed library.
    private static func isEncryptedPolyseed(_ words: [String]) -> Bool {
        guard words.count == SeedFormat.polyseed.wordCount else { return false }
        if case .passphrase = SeedPhraseValidator.validate(words, format: .polyseed) { return true }
        return SeedPassphrase.polyseedIsEncrypted(polyseedString(words)) == true
    }

    // MARK: - Private

    private static func check(_ passphrase: String) throws {
        guard !passphrase.isEmpty else { throw Failure.empty }
        guard !isTooLong(passphrase) else { throw Failure.tooLong }
    }

    /// The phrase as the kit's Polyseed restore reads it (NFKD).
    private static func polyseedString(_ words: [String]) -> String {
        words.joined(separator: " ").decomposedStringWithCompatibilityMapping
    }

    /// `polyseed_crypt` on list words, then the result's own list words.
    /// `encrypted`: the result must carry the encrypted bit (true) or not.
    private static func polyseedCrypt(_ words: [String], passphrase: String, encrypted: Bool) throws -> [String] {
        guard let result = SeedPassphrase.polyseedCrypt(polyseedString(words), passphrase: passphrase) else {
            throw Failure.invalid
        }
        let tokens = result.split(whereSeparator: \.isWhitespace).map(String.init)
        switch SeedPhraseValidator.validate(tokens, format: .polyseed) {
        case .passphrase(let phrase) where encrypted:
            return phrase.words
        case .valid(let phrase) where !encrypted:
            return phrase.words
        default:
            throw Failure.invalid
        }
    }

    private static func legacyOffset(_ words: [String], passphrase: String) throws -> [String] {
        guard let decoded = LegacySeedCodec.key(words) else { throw Failure.invalid }
        return try offsetWords(key: decoded.key, passphrase: passphrase, list: decoded.language)
    }

    private static func offsetWords(key: [UInt8], passphrase: String, list: Int) throws -> [String] {
        guard let offset = SeedPassphrase.seedOffset(spendKey: key, passphrase: passphrase) else {
            throw Failure.invalid
        }
        return try keyWords(offset, list: list)
    }

    /// A reduced 32-byte key as 25 words of legacy list `list`, checked to
    /// decode back to the same key in the same list.
    private static func keyWords(_ key: [UInt8], list: Int) throws -> [String] {
        guard key.count == 32, let words = LegacySeedCodec.encode(key, list: SeedWordlists.legacy[list]),
              case .valid(let phrase) = SeedPhraseValidator.validate(words, format: .legacy),
              let decoded = LegacySeedCodec.key(phrase.words),
              decoded.language == list, decoded.key == key else {
            throw Failure.invalid
        }
        return phrase.words
    }
}
