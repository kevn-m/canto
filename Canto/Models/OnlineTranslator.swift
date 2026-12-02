import Foundation

// Typed replacement for the old nil-on-any-failure contract: a subscriber
// whose entitlement was rejected needs different recovery from a quota
// outage, and nil can't say which (tech-plan "OnlineTranslationResult").
enum OnlineTranslationResult: Equatable {
    case success(String)
    case entitlementRejected
    case quotaExceeded
    case unavailable
}

/// The app's one network call: English word -> Cantonese characters.
/// Debug builds with a local key call Cloud Translation v2 directly;
/// everyone else goes through the stateless proxy (proxy/) with an Apple
/// subscription JWS. Compiling the key path out of Release keeps even the
/// lookup strings out of the shipped binary (ADR 0019); the build phase in
/// project.yml enforces the same rule on the bundle itself.
struct OnlineTranslator {
    // Deployed 2026-08-06 (proxy/README.md); the sandbox purchase in the
    // next TestFlight build is the runtime gate's final proof.
    static let proxyURL = URL(string: "https://jyutkeep-translate.south-kay.workers.dev/translate")!

    private let apiKey: String?
    private let session: URLSession
    private let proxyURL: URL

    init(
        bundle: Bundle = .main,
        session: URLSession = .shared,
        proxyURL: URL = Self.proxyURL
    ) {
        self.session = session
        #if DEBUG
        if let harnessURL = HarnessOverrides.proxyURL {
            self.proxyURL = harnessURL
            apiKey = nil
            return
        }
        #endif
        self.proxyURL = proxyURL
        #if DEBUG
        if let url = bundle.url(forResource: "secrets", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let dict = try? JSONDecoder().decode([String: String].self, from: data),
           let key = dict["translateApiKey"], !key.isEmpty {
            apiKey = key
        } else {
            apiKey = nil
        }
        #else
        apiKey = nil
        #endif
    }

    var usesLocalKey: Bool { apiKey != nil }

    func translate(_ english: String, transactionJWS: String?) async -> OnlineTranslationResult {
        #if DEBUG
        if apiKey != nil {
            return await translateDirect(english)
        }
        #endif
        guard let transactionJWS, !transactionJWS.isEmpty else {
            // No verified purchase token means no request to burn quota on.
            return .entitlementRejected
        }
        var request = URLRequest(url: proxyURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 4
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "q": english, "jws": transactionJWS,
        ])
        guard let (data, response) = try? await session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else {
            return .unavailable
        }
        switch status {
        case 200:
            guard let characters = Self.parseProxyTranslation(data) else { return .unavailable }
            return .success(characters)
        case 401, 403:
            NSLog("OnlineTranslator: proxy rejected entitlement (%ld)", status)
            return .entitlementRejected
        case 429:
            NSLog("OnlineTranslator: proxy quota exhausted")
            return .quotaExceeded
        default:
            // Status code only, never the body, URL, or JWS.
            NSLog("OnlineTranslator: proxy unavailable (%ld)", status)
            return .unavailable
        }
    }

    #if DEBUG
    private func translateDirect(_ english: String) async -> OnlineTranslationResult {
        guard let apiKey else { return .unavailable }
        var components = URLComponents(string: "https://translation.googleapis.com/language/translate/v2")!
        // The key rides in the query string (v2 has no header auth). Never log
        // `request` or `components.url` in future debug code — that leaks it.
        components.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 4
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "q": english, "source": "en", "target": "yue", "format": "text",
        ])
        guard let (data, response) = try? await session.data(for: request) else { return .unavailable }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            NSLog("OnlineTranslator: non-200 (%ld)", (response as? HTTPURLResponse)?.statusCode ?? -1)
            return .unavailable
        }
        guard let characters = Self.parseTranslation(data) else { return .unavailable }
        return .success(characters)
    }
    #endif

    /// Split out so tests can feed canned JSON without a network. Trims
    /// surrounding whitespace/newlines so a padded response still matches a
    /// dictionary row exactly — pickSenses keys on `traditional` verbatim.
    static func parseTranslation(_ data: Data) -> String? {
        struct Body: Decodable {
            struct D: Decodable {
                struct T: Decodable { let translatedText: String }
                let translations: [T]
            }
            let data: D
        }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return nil }
        let text = (body.data.translations.first?.translatedText ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    static func parseProxyTranslation(_ data: Data) -> String? {
        struct Body: Decodable { let characters: String }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return nil }
        let text = body.characters.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
