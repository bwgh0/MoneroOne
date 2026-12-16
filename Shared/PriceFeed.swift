import Foundation
import CommonCrypto
import os.log

private let feedLog = Logger(subsystem: "one.monero.MoneroOne", category: "WidgetPrice")

// MARK: - Price API Response

struct PriceResponse: Codable {
    let quotes: [String: PriceQuote]
    let timestamp: Double
}

struct PriceQuote: Codable {
    let price: Double
    let change24h: Double
}

// MARK: - Checks

/// The monero.one price feed and the checks every price passes before it
/// is used. The app and the Price widget share them.
enum PriceFeed {
    static let priceURL = URL(string: "https://monero.one/api/v1/price")!

    /// Outer bounds for a believable XMR price in any supported fiat currency.
    /// Deliberately wide: this rejects garbage (0, negative, NaN, $0.01,
    /// $10M), not unusual-but-real market moves.
    static let minPlausiblePrice: Double = 0.5
    static let maxPlausiblePrice: Double = 1_000_000
    /// Maximum accepted move between consecutive updates.
    static let maxPriceDeviation: Double = 0.5
    /// Maximum age of a server-stamped response.
    static let maxResponseAge: TimeInterval = 3600

    /// The price API stamps responses with JavaScript `Date.now()`, i.e.
    /// milliseconds, while everything here works in seconds.
    static func responseTimestampSeconds(_ raw: Double) -> TimeInterval {
        raw > 1e11 ? raw / 1000 : raw
    }

    static func isPlausiblePrice(_ price: Double) -> Bool {
        price.isFinite && price >= minPlausiblePrice && price <= maxPlausiblePrice
    }

    /// False for a move of `maxPriceDeviation` or more from `previous`.
    static func isPlausibleMove(from previous: Double, to new: Double) -> Bool {
        guard previous > 0 else { return true }
        let ratio = new / previous
        return ratio > (1 - maxPriceDeviation) && ratio < (1 + maxPriceDeviation)
    }

    /// Seconds since the server stamped `response`.
    static func age(of response: PriceResponse, now: Date) -> TimeInterval {
        now.timeIntervalSince1970 - responseTimestampSeconds(response.timestamp)
    }
}

// MARK: - Widget price refresh

/// The Price widget's own price fetch. The widget fetches only while the app
/// allows it (`WidgetPreferences.priceFetchAllowed`: a wallet exists and the
/// app's route is direct, so Use Tor is off). With Use Tor on, the widget
/// makes no network request and shows what the app saved.
enum WidgetPriceRefresh {
    enum Outcome: Equatable {
        /// Use Tor is on, or no wallet exists: no request.
        case notAllowed
        /// The app has saved no price yet, so the currency is unknown.
        case noSavedPrice
        /// The saved price is recent: no request.
        case fresh
        case updated
        /// The response failed a check; the saved price stays.
        case rejected
        case failed
    }

    /// A saved price younger than this is not fetched again. Under the
    /// timeline's 15-minute refresh, so each refresh fetches once.
    static let staleAfter: TimeInterval = 10 * 60

    static func shouldFetch(allowed: Bool, lastUpdated: Date?, now: Date) -> Bool {
        guard allowed else { return false }
        guard let lastUpdated else { return true }
        return now.timeIntervalSince(lastUpdated) >= staleAfter
    }

    /// Puts a fetched price into the saved widget data, with the checks the
    /// app makes. Returns false, and changes nothing, when a check fails.
    /// The move check compares with the saved price only while that price
    /// is recent: an old price says nothing about one update's move.
    static func apply(_ response: PriceResponse, to data: inout WidgetData, now: Date) -> Bool {
        guard let currency = data.priceCurrency,
              let quote = response.quotes[currency],
              PriceFeed.isPlausiblePrice(quote.price),
              PriceFeed.age(of: response, now: now) < PriceFeed.maxResponseAge else { return false }
        if let previous = data.currentPrice, let at = data.priceLastUpdated,
           now.timeIntervalSince(at) < PriceFeed.maxResponseAge,
           !PriceFeed.isPlausibleMove(from: previous, to: quote.price) {
            return false
        }
        data.currentPrice = quote.price
        data.priceChange24h = quote.change24h
        data.priceLastUpdated = now
        return true
    }

    /// Fetches the price and saves it to the App Group when the app allows a
    /// fetch and the saved price is stale. `fetch` runs only then.
    static func refresh(
        allowed: Bool = WidgetPreferences.priceFetchAllowed,
        now: Date = Date(),
        saved: () -> WidgetData? = { WidgetDataManager.shared.load() },
        update: (_ mutate: (inout WidgetData) -> Void) -> Void = { WidgetDataManager.shared.update($0) },
        fetch: () async throws -> PriceResponse = fetchDirect
    ) async -> Outcome {
        guard allowed else {
            feedLog.info("Widget price: no fetch (Use Tor on or no wallet)")
            return .notAllowed
        }
        guard let data = saved(), data.currentPrice != nil, data.priceCurrency != nil else {
            feedLog.info("Widget price: no fetch (no saved price)")
            return .noSavedPrice
        }
        guard shouldFetch(allowed: allowed, lastUpdated: data.priceLastUpdated, now: now) else {
            return .fresh
        }
        let response: PriceResponse
        do {
            response = try await fetch()
        } catch {
            feedLog.error("Widget price: fetch failed: \(error.localizedDescription, privacy: .public)")
            return .failed
        }
        var applied = false
        update { applied = apply(response, to: &$0, now: now) }
        feedLog.info("Widget price: fetch \(applied ? "saved" : "rejected", privacy: .public)")
        return applied ? .updated : .rejected
    }

    /// One direct request to the price API, with the app's certificate pins.
    /// Called only with Use Tor off.
    static func fetchDirect() async throws -> PriceResponse {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration, delegate: PriceCertPinningDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: PriceFeed.priceURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(PriceResponse.self, from: data)
    }
}

// MARK: - Certificate Pinning

/// Pins the monero.one TLS chain to prevent MITM price manipulation.
/// Hashes are SHA-256 of the SubjectPublicKeyInfo (SPKI) DER encoding.
/// monero.one uses an AWS ACM certificate. Each ACM renewal makes a new leaf
/// key and can pick a different Amazon intermediate, so leaf and intermediate
/// pins break at renewal (the 2026-12-15 renewal broke every price fetch).
/// The Amazon Root CA 1 pin holds until that root expires in 2037.
/// Regenerate: print the served chain with
///   openssl s_client -connect monero.one:443 -servername monero.one -showcerts </dev/null
/// then save each certificate to a file and hash it with
///   openssl x509 -in cert.pem -pubkey -noout | openssl pkey -pubin -outform der \
///     | openssl dgst -sha256 -binary | base64
final class PriceCertPinningDelegate: NSObject, URLSessionDelegate {
    static let pinnedSPKIHashes: Set<String> = [
        "++MBgDH5WGvL9Bcn5Be30cRcL0f5O+NyoXuWtQdX1aI=",  // Amazon Root CA 1 (RSA 2048, expires 2037)
        "5p7zGJbtITX07c5VyPb9w+AD4OPG7pBM7xPqf5hzNSA=",  // Amazon RSA 2048 S20 intermediate (current)
    ]

    // ASN.1 header for RSA 2048 SubjectPublicKeyInfo
    // SecKeyCopyExternalRepresentation returns raw key bytes without this header,
    // but the openssl-derived hashes include it, so we must prepend it.
    private static let rsa2048SPKIHeader: [UInt8] = [
        0x30, 0x82, 0x01, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86,
        0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x01, 0x0f, 0x00
    ]

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == "monero.one",
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // Evaluate the trust chain first
        var error: CFError?
        guard SecTrustEvaluateWithError(serverTrust, &error) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        // Check each certificate in the chain for a pinned SPKI hash
        guard let certChain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate] else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        for cert in certChain {
            guard let publicKey = SecCertificateCopyKey(cert),
                  let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
                continue
            }

            // Rebuild the full SPKI by prepending the ASN.1 header to the raw key
            var spkiData = Data(Self.rsa2048SPKIHeader)
            spkiData.append(publicKeyData)

            var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
            spkiData.withUnsafeBytes { bytes in
                _ = CC_SHA256(bytes.baseAddress, CC_LONG(spkiData.count), &hash)
            }
            let hashBase64 = Data(hash).base64EncodedString()

            if Self.pinnedSPKIHashes.contains(hashBase64) {
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
                return
            }
        }

        // No pinned hash matched — reject connection
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
