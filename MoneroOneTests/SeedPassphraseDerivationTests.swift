import HsToolKit
import MoneroKit
import XCTest
@testable import MoneroOne

/// Seed passphrases in the app: `SeedPassphraseDerivation` gives the
/// wallet's own seed, and a real wallet2 restore of that seed (through
/// `MoneroWallet.kitCredentials`, as unlock does) opens the reference
/// address. The vectors are the kit's SeedPassphraseTests goldens:
/// monero-wallet-rpc for 25 words, a native polyseed build for 16 words and
/// the BIP39 "TREZOR" vector for 24 words.
final class SeedPassphraseDerivationTests: XCTestCase {
    private let legacy = "sequence atlas unveil summon pebbles tuesday beer rudely snake rockets different fuselage woven tagged bested dented vegan hover rapid fawns obvious muppet randomly seasons randomly"
    private let polyseed = "raven tail swear infant grief assist regular lamp duck valid someone little harsh puppy airport language"
    private let polyseedEncrypted = "soup festival edge attend unusual hawk slush grocery lady still knock way bubble shallow receive admit"
    private let bip39 = Array(repeating: "abandon", count: 23) + ["art"]

    private func words(_ phrase: String) -> [String] {
        phrase.split(separator: " ").map(String.init)
    }

    // MARK: - 25 words

    func testLegacyOffsetMatchesWalletRpc() async throws {
        let restored = try SeedPassphraseDerivation.restore(words: words(legacy), passphrase: "password")
        XCTAssertEqual(restored.words, words("atom dual oneself aching rigid money dejected scamper navy axle acoustic much waist nobody fossil lectures below womanly aching jerseys cowl magically cuffs double acoustic"))
        XCTAssertNil(restored.polyseedBirthday)
        let address = try await restoredAddress(restored.words)
        XCTAssertEqual(address, "421Vsiy2LPfQ6ysDPS3vMyg5HTxDQvYjVKBmG4zVknn11Ah4TRuyqYrHLN1Y4x5ymM3UWzRBXamadcUwwM5ZRLpRR2Xf3US")
    }

    func testLegacyOffsetUsesRawUnicodeBytes() async throws {
        let restored = try SeedPassphraseDerivation.restore(words: words(legacy), passphrase: "Gr\u{00FC}\u{00DF}e, Zo\u{00EB} \u{1F511}")
        XCTAssertEqual(restored.words, words("abbey speedy yoga degrees thirsty ungainly also gills wiggle sushi tossed gone fawns calamity adventure exult altitude answers haystack wobbly hoax afield rated return degrees"))
        let address = try await restoredAddress(restored.words)
        XCTAssertEqual(address, "44brnfse17hd22wHkBmwXh7wBsXwGKV3y4FXgGCPkipADWbjEv4eQMpY3G7gYg7s1H6aAWdbTXJjR1yvUuHbk3uqLyd5rSw")
    }

    // MARK: - 16 words

    func testEncryptedPolyseedDecryptsToThePlainWallet() async throws {
        guard case .passphrase = SeedPhraseValidator.validate(words(polyseedEncrypted), format: .polyseed) else {
            return XCTFail("the encrypted words carry the encrypted bit")
        }
        let restored = try SeedPassphraseDerivation.restore(words: words(polyseedEncrypted), passphrase: "password")
        XCTAssertEqual(restored.words, words(polyseed))
        guard case .valid(let plain) = SeedPhraseValidator.validate(words(polyseed), format: .polyseed) else {
            return XCTFail("plain Polyseed")
        }
        XCTAssertEqual(restored.polyseedBirthday, plain.birthday)
        let address = try await restoredAddress(restored.words)
        XCTAssertEqual(address, "47AjPj7DVPQVGGXJXbbTMZWcKQDejGHYZChVkeujy8qPLjKkgdsxge4DzvkRMgU4sDUigGLuBN9stKBMowhuXH2HJHWAuRf")
    }

    func testPlainPolyseedWithPassphraseUsesTheOffset() async throws {
        let restored = try SeedPassphraseDerivation.restore(words: words(polyseed), passphrase: "password")
        XCTAssertEqual(restored.words, words("gauze problems online extra films zinger onward godfather faulty daytime weird gasp hiker exotic joking vowels rejoices saved input ugly waffle giddy hockey ivory ugly"))
        guard case .valid(let plain) = SeedPhraseValidator.validate(words(polyseed), format: .polyseed) else {
            return XCTFail("plain Polyseed")
        }
        XCTAssertEqual(restored.polyseedBirthday, plain.birthday, "25 words carry no birthday; the restore keeps the Polyseed one")
        let address = try await restoredAddress(restored.words)
        XCTAssertEqual(address, "49W8oi73Wh19bcrmXyunPeK4ynXcFjmsJdtRFBeTmMSwANiL2edNeyFDbe1iY48ZjCFLRRqs4tyb7U4FVKFk3G547D439DG")
    }

    func testCreatePolyseedWritesDownTheEncryptedWords() throws {
        let created = try SeedPassphraseDerivation.create(words: words(polyseed), passphrase: "password")
        XCTAssertEqual(created.displayWords, words(polyseedEncrypted))
        XCTAssertEqual(created.walletWords, words(polyseed))
        // A restore of the written words with the passphrase opens it again.
        XCTAssertEqual(try SeedPassphraseDerivation.restore(words: created.displayWords, passphrase: "password").words, created.walletWords)
    }

    func testWrongPassphraseOnEncryptedPolyseedOpensAnotherWallet() throws {
        let restored = try SeedPassphraseDerivation.restore(words: words(polyseedEncrypted), passphrase: "Password")
        XCTAssertNotEqual(restored.words, words(polyseed))
        XCTAssertEqual(restored.words.count, 16)
    }

    // MARK: - 24 words

    func testBip39PassphraseMatchesTrezorVector() async throws {
        let restored = try SeedPassphraseDerivation.restore(words: bip39, passphrase: "TREZOR")
        XCTAssertEqual(restored.words, words("orphans afar wonders suffice hectare because fossil earth copy mohawk hawk pyramid beer piloted aspire yellow adept liar tutor jolted quote irony kiosk meant kiosk"))
        XCTAssertNil(restored.polyseedBirthday)
        let address = try await restoredAddress(restored.words)
        XCTAssertEqual(address, "451xHkV2YE6F2bPjYrGXUDDBFPZ4WirAWSkAUp2ATCHA4FjZVQLUEUyctc2JCHMdMeiLpkSFqkmM6HrCpJSLGeC75EVqMiq")
    }

    func testCreateBip39KeepsTheWrittenWords() throws {
        let created = try SeedPassphraseDerivation.create(words: bip39, passphrase: "TREZOR")
        XCTAssertEqual(created.displayWords, bip39)
        XCTAssertEqual(created.walletWords.count, 25)
        XCTAssertEqual(created.walletWords, try SeedPassphraseDerivation.restore(words: bip39, passphrase: "TREZOR").words)
    }

    // MARK: - Passphrase checks

    func testEmptyAndTooLongPassphrasesThrow() {
        XCTAssertThrowsError(try SeedPassphraseDerivation.restore(words: words(legacy), passphrase: "")) {
            XCTAssertEqual($0 as? SeedPassphraseDerivation.Failure, .empty)
        }
        let atLimit = String(repeating: "a", count: SeedPassphraseDerivation.byteLimit)
        XCTAssertFalse(SeedPassphraseDerivation.isTooLong(atLimit))
        XCTAssertNoThrow(try SeedPassphraseDerivation.restore(words: words(legacy), passphrase: atLimit))
        XCTAssertTrue(SeedPassphraseDerivation.isTooLong(atLimit + "a"))
        XCTAssertThrowsError(try SeedPassphraseDerivation.restore(words: words(legacy), passphrase: atLimit + "a")) {
            XCTAssertEqual($0 as? SeedPassphraseDerivation.Failure, .tooLong)
        }
        // 128 "é" are 256 bytes typed (NFC) but 384 in NFKD.
        XCTAssertTrue(SeedPassphraseDerivation.isTooLong(String(repeating: "\u{00E9}", count: 128)))
    }

    func testInvalidWordsThrow() {
        XCTAssertThrowsError(try SeedPassphraseDerivation.restore(words: Array(repeating: "abandon", count: 24), passphrase: "x"))
        XCTAssertThrowsError(try SeedPassphraseDerivation.create(words: words(legacy), passphrase: "x"), "create makes 16 or 24 words")
        XCTAssertThrowsError(try SeedPassphraseDerivation.create(words: words(polyseedEncrypted), passphrase: "x"), "create takes plain words")
    }

    // MARK: - Helpers

    /// The address a real wallet2 restore of `seed` opens, through the
    /// unlock handoff.
    private func restoredAddress(_ seed: [String]) async throws -> String {
        let walletId = "seed-passphrase-test-\(UUID().uuidString)"
        defer {
            if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                try? FileManager.default.removeItem(at: support.appendingPathComponent("MoneroKit/\(walletId)"))
            }
        }
        let kit = try MoneroKit.Kit(
            wallet: MoneroWallet.kitCredentials(for: seed),
            account: 0,
            restoreHeight: 0,
            walletId: walletId,
            walletPassword: try KeychainStorage.randomWalletFilePassword(),
            node: MoneroKit.Node(url: URL(string: "https://node.monero.one:443")!, isTrusted: false),
            networkType: .mainnet,
            reachabilityManager: ReachabilityManager(),
            logger: nil,
            moneroCoreLogLevel: 0
        )
        await kit.prepareOnly()
        let address = kit.runtimePrimaryAddress
        await kit.stopAsync()
        return address
    }
}
