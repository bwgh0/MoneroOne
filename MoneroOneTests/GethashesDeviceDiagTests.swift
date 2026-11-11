import CMonero
import XCTest

/// DIAGNOSTIC — not part of the regular suite (needs network + ~2 min).
/// Run on a physical device to exercise the DEVICE slice of the wallet2
/// library against the production node:
///
///   MONEROONE_DEVICE_DIAG=1 xcodebuild test -only-testing:MoneroOneTests/GethashesDeviceDiagTests
///
/// It skips itself on the simulator and unless MONEROONE_DEVICE_DIAG is set,
/// so a plain run of the MoneroOneTests target stays green without the CI
/// skip flag.
///
/// Purpose: the Trezor FULL-cache session fails with wallet2's
/// "failed to get hashes" on device, while the identical fast-refresh path
/// (old restore height → /gethashes.bin walk) works from monero-wallet-cli
/// v0.18.4.6 on macOS against the same node. This test runs that exact path
/// through the iOS-patched library with a throwaway software wallet, so a
/// failure here indicts the library build, not the Trezor wallet's cache.
final class GethashesDeviceDiagTests: XCTestCase {

    func testFastRefreshFromOldHeightAgainstProductionNode() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Device diagnostic: exercises the device slice of wallet2; run on a physical iPhone.")
        #endif
        guard ProcessInfo.processInfo.environment["MONEROONE_DEVICE_DIAG"] == "1" else {
            throw XCTSkip("Device diagnostic: set MONEROONE_DEVICE_DIAG=1 to run it (needs network, ~2 min).")
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GethashesDiag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Full wallet2/epee logging to stderr — this is a diagnostic, the
        // usual logger-race concern is acceptable for a single wallet.
        MONERO_WalletManagerFactory_setLogLevel(2)

        let wm = MONERO_WalletManagerFactory_getWalletManager()
        XCTAssertNotNil(wm)

        // Throwaway deterministic wallet (the bip39 test vector's spend key)
        let spendKeyHex = "4fe2e8fa6ad56846a4b70b5cf85a8a5ff310d8eb5daaf5b11af9591d79fc0a02"
        let restoreHeight: UInt64 = 3_600_000

        let wallet = MONERO_WalletManager_createDeterministicWalletFromSpendKey(
            wm, tempDir.appendingPathComponent("diag").path, "pw", "English",
            0, restoreHeight, spendKeyHex, 1
        )
        XCTAssertNotNil(wallet)
        XCTAssertEqual(MONERO_Wallet_status(wallet), 0, "wallet creation failed")

        // Mirror MoneroCore's daemon init for an operator default node
        // exactly: full URL string, use_ssl=true, no proxy, untrusted. Since
        // wallet2 v0.18.4 release 6 (patch 0023) use_ssl=true demands a
        // certificate-verified connection and fails closed, verified against
        // the roots MoneroKit bundles and hands over via MONERO_TLS_CA_FILE;
        // without that file iOS has no CA store and every handshake is
        // dropped with "SSL certificate is not in the allowed list".
        let caPath = try XCTUnwrap(
            Bundle.main.url(forResource: "MoneroKit.swift_MoneroKit", withExtension: "bundle")
                .flatMap(Bundle.init(url:))?
                .path(forResource: "tls-roots", ofType: "pem"),
            "MoneroKit's tls-roots.pem resource bundle not found in the host app"
        )
        setenv("MONERO_TLS_CA_FILE", caPath, 1)
        let initOK = MONERO_Wallet_init(
            wallet, "https://node.monero.one:443", 0, "", "", true, false, ""
        )
        XCTAssertTrue(initOK, "daemon init failed: \(walletError(wallet))")
        MONERO_Wallet_setTrustedDaemon(wallet, false)

        // init() opens no connection. daemonBlockChainHeight() returns 0 until
        // WalletImpl::connected() has run once (it is what sets
        // m_is_connected), so connect explicitly — this is the first TLS
        // handshake — then wait for the daemon height before refreshing.
        XCTAssertEqual(MONERO_Wallet_connected(wallet), 1, "daemon not connected: \(walletError(wallet))")
        var daemonHeight: UInt64 = 0
        for _ in 0 ..< 60 {
            daemonHeight = MONERO_Wallet_daemonBlockChainHeight(wallet)
            if daemonHeight > restoreHeight { break }
            Thread.sleep(forTimeInterval: 1)
        }
        XCTAssertGreaterThan(daemonHeight, restoreHeight, "daemon never reported a height: \(walletError(wallet))")

        // monero_c's patch 0002 gates wallet2's block-pull loop on
        // m_refreshEnabled (default false); only startRefresh() sets it.
        // Without it refresh() walks the hash chain (fast_refresh runs before
        // the gate) and then returns "blocks received: 0" in a millisecond,
        // forever. MoneroCore calls startRefresh after init; mirror that.
        MONERO_Wallet_startRefresh(wallet)

        // Now refresh — from height 3.6M this walks the whole hash chain via
        // /gethashes.bin (~3.5K chunks of 1024, under a minute) and then
        // scans every real block above 3.6M (~160K as of 2026-09). Each
        // round must end with status 0 and the last must have advanced the
        // wallet past its restore height.
        var height: UInt64 = 0
        let deadline = Date().addingTimeInterval(900)
        while Date() < deadline {
            let refreshOK = MONERO_Wallet_refresh(wallet)
            let status = MONERO_Wallet_status(wallet)
            height = MONERO_Wallet_blockChainHeight(wallet)
            let error = walletError(wallet)
            print("[GethashesDiag] refreshOK=\(refreshOK) status=\(status) height=\(height)/\(daemonHeight) error='\(error)'")
            XCTAssertTrue(refreshOK, "refresh returned false: \(error)")
            XCTAssertEqual(status, 0, "wallet2 error after refresh: \(error)")
            if height > restoreHeight, MONERO_Wallet_synchronized(wallet) { break }
            Thread.sleep(forTimeInterval: 1)
        }
        XCTAssertGreaterThan(height, restoreHeight, "wallet never advanced past its restore height")

        MONERO_WalletManager_closeWallet(wm, wallet, false)
    }

    /// DIAGNOSTIC: which use_ssl / CA-file combination reaches each https
    /// default node. Simulator or device; set MONEROONE_TLS_DIAG=1 (from
    /// xcodebuild: TEST_RUNNER_MONEROONE_TLS_DIAG=1; needs network, ~1 min).
    ///
    /// It pins the reason MoneroKit verifies TLS only for requireVerifiedTLS
    /// nodes: autodetect (use_ssl=false) reaches every https default node,
    /// verification against the bundled roots reaches node.monero.one but
    /// drops the self-signed Hashvault and Seth for Privacy nodes, and
    /// use_ssl=true without MONERO_TLS_CA_FILE fails (iOS has no CA store
    /// OpenSSL can read). Prints one line per case.
    func testTLSModeMatrixAgainstDefaultNodes() throws {
        guard ProcessInfo.processInfo.environment["MONEROONE_TLS_DIAG"] == "1" else {
            throw XCTSkip("TLS diagnostic: set MONEROONE_TLS_DIAG=1 to run it (needs network).")
        }
        let caPath = try XCTUnwrap(
            Bundle.main.url(forResource: "MoneroKit.swift_MoneroKit", withExtension: "bundle")
                .flatMap(Bundle.init(url:))?
                .path(forResource: "tls-roots", ofType: "pem"),
            "MoneroKit's tls-roots.pem resource bundle not found in the host app"
        )
        let wm = MONERO_WalletManagerFactory_getWalletManager()
        let spendKeyHex = "4fe2e8fa6ad56846a4b70b5cf85a8a5ff310d8eb5daaf5b11af9591d79fc0a02"
        let cases: [(url: String, ssl: Bool, ca: Bool, reaches: Bool)] = [
            ("https://node.monero.one:443", false, false, true),
            ("https://node.monero.one:443", true, false, false),
            ("https://node.monero.one:443", true, true, true),
            // Each box by name: US serves a YR2 chain, EU a YE2 chain.
            ("https://us.node.monero.one:443", true, true, true),
            ("https://eu.node.monero.one:443", true, true, true),
            ("https://nodes.hashvault.pro:18081", false, false, true),
            ("https://nodes.hashvault.pro:18081", true, true, false),
            ("https://node.sethforprivacy.com:18089", false, false, true),
            ("https://node.sethforprivacy.com:18089", true, true, false),
        ]
        for c in cases {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TLSDiag-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let wallet = MONERO_WalletManager_createDeterministicWalletFromSpendKey(
                wm, dir.appendingPathComponent("diag").path, "pw", "English", 0, 3_700_000, spendKeyHex, 1
            )
            if c.ca { setenv("MONERO_TLS_CA_FILE", caPath, 1) } else { unsetenv("MONERO_TLS_CA_FILE") }
            let start = Date()
            let initOK = MONERO_Wallet_init(wallet, c.url, 0, "", "", c.ssl, false, "")
            MONERO_Wallet_setTrustedDaemon(wallet, false)
            let connected = MONERO_Wallet_connected(wallet)
            var height: UInt64 = 0
            for _ in 0 ..< 15 {
                height = MONERO_Wallet_daemonBlockChainHeight(wallet)
                if height > 0 { break }
                Thread.sleep(forTimeInterval: 1)
            }
            let secs = String(format: "%.1f", Date().timeIntervalSince(start))
            let line = "\(c.url) ssl=\(c.ssl) ca=\(c.ca): init=\(initOK) connected=\(connected) height=\(height) \(secs)s err='\(walletError(wallet))'"
            print("[TLSDiag] \(line)")
            XCTAssertEqual(height > 0, c.reaches, line)
            MONERO_WalletManager_closeWallet(wm, wallet, false)
        }
        unsetenv("MONERO_TLS_CA_FILE")
    }

    private func walletError(_ wallet: UnsafeMutableRawPointer?) -> String {
        guard let wallet else { return "nil wallet" }
        guard let cstr = MONERO_Wallet_errorString(wallet) else { return "" }
        defer { MONERO_free(UnsafeMutableRawPointer(mutating: cstr)) }
        return String(cString: cstr)
    }
}
