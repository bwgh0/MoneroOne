import HsToolKit
import MoneroKit
import SwiftUI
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

    // MARK: - Characters that nobody can see (DA7 twin)

    /// What the passphrase field passes on: no control character (Unicode
    /// category Cc), no U+2028, no U+2029. Every other character stays.
    func testAPassphraseLosesOnlyTheCharactersNobodyCanSee() {
        let clean = SeedPassphraseDerivation.withoutControlCharacters
        XCTAssertEqual(clean("a\n"), "a")
        XCTAssertEqual(clean("a\r\n"), "a")
        XCTAssertEqual(clean("\ta\u{2028}b\u{2029}c"), "abc")
        // Each of the 65 Cc characters: U+0000 to U+001F, U+007F to U+009F.
        let controls = (Array(0x00...0x1F) + Array(0x7F...0x9F)).compactMap(Unicode.Scalar.init)
        XCTAssertEqual(controls.count, 65)
        for control in controls {
            XCTAssertEqual(clean("a\(control)b"), "ab", "U+\(String(control.value, radix: 16))")
        }

        for kept in ["correct horse", " a ", "a  b", "a\u{A0}b\u{3000}c", "caf\u{E9} \u{5BC6}\u{78BC}", "e\u{301}",
                     "\u{1F469}\u{200D}\u{1F4BB}", "a\u{200B}b", "\u{FEFF}a", "~!@#$%^&*()_+{}|:\"<>?`-=[]\\;',./", ""] {
            XCTAssertEqual(Array(clean(kept).unicodeScalars), Array(kept.unicodeScalars), "\(Array(kept.unicodeScalars))")
        }
    }

    /// The last guard behind the field: no new wallet gets a passphrase
    /// with a character that the user cannot see or type again.
    func testCreateRefusesAPassphraseWithAHiddenCharacter() {
        for hidden in ["a\n", "a\r\n", "\ta", "a\u{2028}b", "a\u{2029}", "a\u{0}", "a\u{7F}", "a\u{85}"] {
            XCTAssertThrowsError(try SeedPassphraseDerivation.create(words: bip39, passphrase: hidden), "\(Array(hidden.unicodeScalars))") {
                XCTAssertEqual($0 as? SeedPassphraseDerivation.Failure, .invalid)
            }
            XCTAssertThrowsError(try SeedPassphraseDerivation.create(words: words(polyseed), passphrase: hidden))
        }
        XCTAssertNoThrow(try SeedPassphraseDerivation.create(words: bip39, passphrase: " correct horse "))
    }

    /// Restore refuses nothing here: another wallet could have made such a
    /// passphrase, and it must still open its wallet.
    func testRestoreTakesAPassphraseWithAHiddenCharacter() throws {
        let plain = try SeedPassphraseDerivation.restore(words: bip39, passphrase: "ab")
        let withTab = try SeedPassphraseDerivation.restore(words: bip39, passphrase: "a\tb")
        XCTAssertNotEqual(withTab.words, plain.words, "The tab is part of the passphrase")
    }

    // MARK: - 25 words

    func testLegacyOffsetMatchesWalletRpc() async throws {
        let restored = try SeedPassphraseDerivation.restore(words: words(legacy), passphrase: "password")
        XCTAssertEqual(restored.words, words("atom dual oneself aching rigid money dejected scamper navy axle acoustic much waist nobody fossil lectures below womanly aching jerseys cowl magically cuffs double acoustic"))
        XCTAssertNil(restored.birthdayPolyseed)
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
        XCTAssertEqual(restored.birthdayPolyseed, words(polyseed), "the decrypted words carry the birthday")
        let address = try await restoredAddress(restored.words)
        XCTAssertEqual(address, "47AjPj7DVPQVGGXJXbbTMZWcKQDejGHYZChVkeujy8qPLjKkgdsxge4DzvkRMgU4sDUigGLuBN9stKBMowhuXH2HJHWAuRf")
    }

    func testPlainPolyseedWithPassphraseUsesTheOffset() async throws {
        let restored = try SeedPassphraseDerivation.restore(words: words(polyseed), passphrase: "password")
        XCTAssertEqual(restored.words, words("gauze problems online extra films zinger onward godfather faulty daytime weird gasp hiker exotic joking vowels rejoices saved input ugly waffle giddy hockey ivory ugly"))
        XCTAssertEqual(restored.birthdayPolyseed, words(polyseed), "25 words carry no birthday; the restore keeps the typed Polyseed for it")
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
        XCTAssertNil(restored.birthdayPolyseed)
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

    // MARK: - Backup words

    /// Seeds that open their wallet as written show as before: the stored
    /// words, and the open wallet's other formats.
    func testBackupShowsTheStoredWordsOfAPlainSeed() {
        for stored in [words(polyseed), words(legacy), bip39] {
            XCTAssertEqual(
                SeedPassphraseDerivation.backupWords(stored: stored, written: nil),
                .init(words: stored, offersOtherFormats: true, needsPassphrase: false),
                "\(stored.count) words"
            )
        }
    }

    /// A wallet with a passphrase (1.1.1) shows the words the user wrote
    /// down, with no other format, as before.
    func testBackupShowsTheWrittenWordsOfAPassphraseWallet() throws {
        let created = try SeedPassphraseDerivation.create(words: words(polyseed), passphrase: "password")
        XCTAssertEqual(created.displayWords, words(polyseedEncrypted))
        XCTAssertEqual(
            SeedPassphraseDerivation.backupWords(stored: created.walletWords, written: created.displayWords),
            .init(words: words(polyseedEncrypted), offersOtherFormats: false, needsPassphrase: true)
        )
        let restored = try SeedPassphraseDerivation.restore(words: words(legacy), passphrase: "password")
        XCTAssertEqual(
            SeedPassphraseDerivation.backupWords(stored: restored.words, written: words(legacy)),
            .init(words: words(legacy), offersOtherFormats: false, needsPassphrase: true)
        )
        // No written words on file: the wallet's own seed, as before.
        XCTAssertEqual(
            SeedPassphraseDerivation.backupWords(stored: created.walletWords, written: nil),
            .init(words: created.walletWords, offersOtherFormats: true, needsPassphrase: false)
        )
    }

    /// A build before 1.1.0 restored encrypted Polyseed words with no
    /// passphrase: the wallet's keys come from the still-encrypted data.
    /// Those 16 words are not its backup (a restore asks for the passphrase
    /// and opens another wallet). Its backup is the 25 words of its key, and
    /// only those: they open the old wallet's address.
    func testBackupOfEncryptedWordsOpenedWithNoPassphraseIsThe25Words() async throws {
        let stored = words(polyseedEncrypted)
        let backup = try XCTUnwrap(SeedPassphraseDerivation.backupWords(stored: stored, written: nil))
        XCTAssertEqual(backup.words.count, 25)
        XCTAssertNotEqual(backup.words, stored)
        XCTAssertFalse(backup.offersOtherFormats, "no picker, so no 16 words")
        XCTAssertFalse(backup.needsPassphrase)

        // The old wallet: the stored words as unlock opens them.
        let old = try await restoredWallet(stored)
        XCTAssertFalse(old.address.isEmpty)
        let fromBackup = try await restoredWallet(backup.words)
        XCTAssertEqual(fromBackup.address, old.address, "the 25 words restore the old wallet")
        XCTAssertEqual(backup.words, old.legacyWords, "the open wallet's own 25 words")

        // The 16 words with their passphrase open another wallet.
        let decrypted = try SeedPassphraseDerivation.restore(words: stored, passphrase: "password")
        let other = try await restoredAddress(decrypted.words)
        XCTAssertNotEqual(other, old.address)
    }

    // MARK: - Helpers

    /// The address a real wallet2 restore of `seed` opens, through the
    /// unlock handoff.
    private func restoredAddress(_ seed: [String]) async throws -> String {
        try await restoredWallet(seed).address
    }

    /// The wallet a real wallet2 restore of `seed` opens, through the
    /// unlock handoff: its address and its own 25 words.
    private func restoredWallet(_ seed: [String]) async throws -> (address: String, legacyWords: [String]) {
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
        let legacyWords = (kit.getLegacySeed() ?? "").split(separator: " ").map(String.init)
        await kit.stopAsync()
        return (address, legacyWords)
    }
}

/// The restore height of a Polyseed restored with a passphrase: one
/// birthday-to-height step, `MoneroWallet.polyseedRestoreHeight(seed:)`
/// (F1), never height 0, and no second margin in `MoneroWallet.create`
/// (it uses a height above 0 as is).
@MainActor
final class SeedPassphraseRestoreHeightTests: XCTestCase {
    private let pin = "1234"
    private let polyseed = "raven tail swear infant grief assist regular lamp duck valid someone little harsh puppy airport language"
    private let polyseedEncrypted = "soup festival edge attend unusual hawk slush grocery lady still knock way bubble shallow receive admit"
    var walletManager: WalletManager!

    override func setUp() async throws {
        walletManager = WalletManager()
    }

    override func tearDown() async throws {
        walletManager.deleteAllWallets()
        walletManager = nil
    }

    private func words(_ phrase: String) -> [String] {
        phrase.split(separator: " ").map(String.init)
    }

    /// F1's height of the plain Polyseed's birthday.
    private func expectedHeight() throws -> UInt64 {
        let height = try XCTUnwrap(MoneroWallet.polyseedRestoreHeight(seed: words(polyseed)))
        XCTAssertGreaterThan(height, 2_400_000)
        return height
    }

    /// The restore screen's call for `typed` with `passphrase`.
    private func restore(_ typed: [String], passphrase: String) async throws -> WalletInfo {
        let restored = try SeedPassphraseDerivation.restore(words: typed, passphrase: passphrase)
        try await walletManager.restoreWallet(
            name: "Passphrase", mnemonic: restored.words, pin: pin,
            displayMnemonic: typed, birthdayPolyseed: restored.birthdayPolyseed
        )
        return try XCTUnwrap(walletManager.activeWallet)
    }

    func testFeatherOffsetSavesTheTypedPolyseedHeight() async throws {
        let info = try await restore(words(polyseed), passphrase: "password")
        XCTAssertEqual(info.source, .seeded(wordCount: 25))
        XCTAssertTrue(info.hasPassphrase)
        XCTAssertEqual(info.restoreHeight, try expectedHeight(), "the 25-word seed has no birthday: the typed Polyseed's height is saved")
        XCTAssertNil(MoneroWallet.polyseedRestoreHeight(seed: try XCTUnwrap(walletManager.getSeedPhrase(pin: pin))))
    }

    func testEncryptedPolyseedSavesTheDecryptedPolyseedHeight() async throws {
        let info = try await restore(words(polyseedEncrypted), passphrase: "password")
        XCTAssertEqual(info.source, .seeded(wordCount: 16))
        XCTAssertTrue(info.hasPassphrase)
        XCTAssertEqual(try walletManager.getSeedPhrase(pin: pin), words(polyseed))
        XCTAssertEqual(info.restoreHeight, try expectedHeight())
    }

    /// No passphrase: height 0 is saved, and `MoneroWallet.create` runs the
    /// same function on the seed (F1).
    func testPlainPolyseedLeavesTheHeightToCreate() async throws {
        try await walletManager.restoreWallet(name: "Plain", mnemonic: words(polyseed), pin: pin)
        let info = try XCTUnwrap(walletManager.activeWallet)
        XCTAssertFalse(info.hasPassphrase)
        XCTAssertEqual(info.restoreHeight, 0)
        XCTAssertEqual(MoneroWallet.polyseedRestoreHeight(seed: try XCTUnwrap(walletManager.getSeedPhrase(pin: pin))), try expectedHeight())
    }

    func testNotAPolyseedForTheBirthdayThrows() async throws {
        let restored = try SeedPassphraseDerivation.restore(words: words(polyseed), passphrase: "password")
        do {
            try await walletManager.restoreWallet(
                name: "Bad", mnemonic: restored.words, pin: pin,
                displayMnemonic: words(polyseed), birthdayPolyseed: restored.words
            )
            XCTFail("a 25-word seed has no birthday")
        } catch {
            XCTAssertEqual(error as? WalletError, .invalidMnemonic)
        }
        XCTAssertFalse(walletManager.hasWallet)
    }
}

// MARK: - Characters that nobody can see (DA7 twin)

/// The real passphrase field of Create and Restore, in a window. A paste
/// goes through UIKit's own paste path (`paste(itemProviders:)`), with no
/// use of the system pasteboard.
@MainActor
final class PassphraseFieldPasteTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    private final class Box: ObservableObject {
        @Published var text = ""
        @Published var isShown = false
    }

    private struct Host: View {
        @ObservedObject var box: Box
        var body: some View {
            PassphraseField(placeholder: "Passphrase", text: $box.text, isShown: $box.isShown,
                            showsEye: true, identifier: "test.passphrase.field")
        }
    }

    private func textField(in view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        return view.subviews.lazy.compactMap { self.textField(in: $0) }.first
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// The field on screen with the keyboard focus.
    private func fieldOnScreen(_ box: Box) throws -> UITextField {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let controller = UIHostingController(rootView: Host(box: box))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        self.window = window
        spin(0.5)
        let field = try XCTUnwrap(textField(in: controller.view))
        XCTAssertTrue(field.becomeFirstResponder())
        spin(0.3)
        return field
    }

    /// Pastes `pasted` and returns the passphrase the screen gets.
    private func passphrase(afterPasting pasted: String, into field: UITextField, _ box: Box) -> String {
        box.text = ""
        spin(0.3)
        field.paste(itemProviders: [NSItemProvider(object: pasted as NSString)])
        let end = Date().addingTimeInterval(3)
        while box.text.isEmpty, Date() < end { spin(0.05) }
        spin(0.3)
        return box.text
    }

    /// A copy from a notes app or a password manager can end with a line
    /// break. UIKit turned it into a space, which nobody sees in the field:
    /// Create then made a wallet that the written passphrase cannot open.
    func testAPastedLineBreakNeverReachesAHiddenPassphrase() throws {
        let box = Box()
        let field = try fieldOnScreen(box)
        XCTAssertTrue(field.isSecureTextEntry)

        XCTAssertEqual(passphrase(afterPasting: "a\n", into: field, box), "a")
        XCTAssertEqual(passphrase(afterPasting: "a\r\n", into: field, box), "a")
        XCTAssertEqual(passphrase(afterPasting: "a\tb\u{2028}c\u{2029}d\u{85}e\u{0}f\r", into: field, box), "abcdef")
        XCTAssertEqual(field.text, "abcdef", "The field holds what the screen got")
        XCTAssertEqual(passphrase(afterPasting: "correct horse ", into: field, box), "correct horse ",
                       "Spaces are part of a passphrase: no trim")
    }

    func testAPastedLineBreakNeverReachesAShownPassphrase() throws {
        let box = Box()
        let field = try fieldOnScreen(box)
        box.isShown = true
        spin(0.5)
        XCTAssertFalse(field.isSecureTextEntry)

        XCTAssertEqual(passphrase(afterPasting: "a\n", into: field, box), "a")
        XCTAssertEqual(passphrase(afterPasting: "a\tb\u{2028}c\u{2029}d\u{85}e\u{0}f\r\n", into: field, box), "abcdef")
        XCTAssertEqual(field.text, "abcdef", "The field holds what the screen got")
        XCTAssertEqual(passphrase(afterPasting: " correct horse", into: field, box), " correct horse")
    }

    /// Text that reaches the field by another way than a paste (a hardware
    /// keyboard, a keyboard app) goes through the field's own edit.
    func testInsertedControlCharactersNeverReachThePassphrase() throws {
        let box = Box()
        let field = try fieldOnScreen(box)
        let delegate = try XCTUnwrap(field.delegate)
        func insert(_ string: String) {
            let end = NSRange(location: (field.text ?? "").utf16.count, length: 0)
            if delegate.textField?(field, shouldChangeCharactersIn: end, replacementString: string) ?? true {
                field.insertText(string)
            }
            spin(0.2)
        }

        insert("a\t")
        insert("b\u{2029}")
        insert(" c")
        XCTAssertEqual(box.text, "ab c", "Hidden field")

        box.isShown = true
        spin(0.5)
        insert("\u{1B}d")
        insert("\u{2028}")
        insert(" e")
        XCTAssertEqual(box.text, "ab cd e", "Shown field")
        XCTAssertEqual(field.text, "ab cd e")
    }
}
