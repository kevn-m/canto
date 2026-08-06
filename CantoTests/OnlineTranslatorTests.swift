import XCTest
@testable import Canto

// URLProtocol stub so proxy-path tests hit no network. Each test installs a
// handler; the translator gets an ephemeral session routed through it.
final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> Result<(Int, Data), Error>)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            fatalError("StubURLProtocol used with no handler")
        }
        switch handler(request) {
        case .success(let (status, data)):
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class OnlineTranslatorTests: XCTestCase {
    private let proxyURL = URL(string: "https://proxy.test/translate")!

    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    // Keyless (the test bundle has no secrets.json), stubbed session.
    private func makeProxyTranslator() -> OnlineTranslator {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return OnlineTranslator(
            bundle: Bundle(for: OnlineTranslatorTests.self),
            session: URLSession(configuration: config),
            proxyURL: proxyURL
        )
    }

    private func stub(status: Int, body: String) {
        StubURLProtocol.handler = { _ in .success((status, Data(body.utf8))) }
    }

    // MARK: Proxy request shape

    func test_proxyRequest_hitsProxyURLWithExactBody() async {
        var captured: URLRequest?
        StubURLProtocol.handler = { request in
            captured = request
            return .success((200, Data(#"{"characters":"食"}"#.utf8)))
        }
        _ = await makeProxyTranslator().translate("eat", transactionJWS: "jws-token")

        XCTAssertEqual(captured?.url, proxyURL)
        XCTAssertEqual(captured?.httpMethod, "POST")
        // URLProtocol exposes the body via the stream on some OS versions.
        let bodyData = captured?.httpBody ?? captured?.httpBodyStream.map { stream in
            stream.open()
            defer { stream.close() }
            var data = Data()
            let size = 4096
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: size)
                guard read > 0 else { break }
                data.append(buffer, count: read)
            }
            return data
        }
        let body = bodyData.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
        XCTAssertEqual(body?["q"], "eat")
        XCTAssertEqual(body?["jws"], "jws-token")
    }

    func test_missingJWS_makesNoRequestAndRejectsEntitlement() async {
        StubURLProtocol.handler = { _ in
            XCTFail("request must not be sent without a JWS")
            return .failure(URLError(.badURL))
        }
        let noJWS = await makeProxyTranslator().translate("eat", transactionJWS: nil)
        XCTAssertEqual(noJWS, .entitlementRejected)
        let emptyJWS = await makeProxyTranslator().translate("eat", transactionJWS: "")
        XCTAssertEqual(emptyJWS, .entitlementRejected)
    }

    // MARK: Status mapping

    func test_200_parsesAndTrimsCharacters() async {
        stub(status: 200, body: #"{"characters":" 食\n"}"#)
        let result = await makeProxyTranslator().translate("eat", transactionJWS: "jws")
        XCTAssertEqual(result, .success("食"))
    }

    func test_401_and_403_areEntitlementRejected() async {
        for status in [401, 403] {
            stub(status: status, body: #"{"error":"not_entitled"}"#)
            let result = await makeProxyTranslator().translate("eat", transactionJWS: "jws")
            XCTAssertEqual(result, .entitlementRejected, "status \(status)")
        }
    }

    func test_429_isQuotaExceeded() async {
        stub(status: 429, body: #"{"error":"quota_exceeded"}"#)
        let result = await makeProxyTranslator().translate("eat", transactionJWS: "jws")
        XCTAssertEqual(result, .quotaExceeded)
    }

    func test_otherStatuses_areUnavailable() async {
        for status in [400, 500, 502] {
            stub(status: status, body: #"{"error":"translation_unavailable"}"#)
            let result = await makeProxyTranslator().translate("eat", transactionJWS: "jws")
            XCTAssertEqual(result, .unavailable, "status \(status)")
        }
    }

    func test_transportFailure_isUnavailable() async {
        StubURLProtocol.handler = { _ in .failure(URLError(.timedOut)) }
        let result = await makeProxyTranslator().translate("eat", transactionJWS: "jws")
        XCTAssertEqual(result, .unavailable)
    }

    func test_malformedAndEmptyBodies_areUnavailable() async {
        for body in ["not json", #"{"characters":"   "}"#, ""] {
            stub(status: 200, body: body)
            let result = await makeProxyTranslator().translate("eat", transactionJWS: "jws")
            XCTAssertEqual(result, .unavailable, "body \(body)")
        }
    }

    // MARK: Debug local-key branch

    // With a keyed bundle the translator must target Google directly and
    // ignore the JWS entirely (the proxy never sees household lookups).
    func test_localKey_targetsGoogleDirectly_ignoringJWS() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("translator-key-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"translateApiKey":"test-key"}"#.utf8)
            .write(to: dir.appendingPathComponent("secrets.json"))
        let bundle = try XCTUnwrap(Bundle(url: dir))

        var captured: URLRequest?
        StubURLProtocol.handler = { request in
            captured = request
            return .success((200, Data(#"{"data":{"translations":[{"translatedText":"食"}]}}"#.utf8)))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let translator = OnlineTranslator(
            bundle: bundle,
            session: URLSession(configuration: config),
            proxyURL: proxyURL
        )
        XCTAssertTrue(translator.usesLocalKey)

        let result = await translator.translate("eat", transactionJWS: "jws-should-be-ignored")
        XCTAssertEqual(result, .success("食"))
        let url = try XCTUnwrap(captured?.url)
        XCTAssertEqual(url.host(), "translation.googleapis.com")
        XCTAssertFalse(url.absoluteString.contains("proxy.test"))
    }

    func test_keylessBundle_doesNotUseLocalKey() {
        let translator = OnlineTranslator(bundle: Bundle(for: OnlineTranslatorTests.self))
        XCTAssertFalse(translator.usesLocalKey)
    }

    // MARK: Parsers (pure functions, no network)

    func test_parseTranslation_success() {
        let json = #"{"data":{"translations":[{"translatedText":"驚"}]}}"#
        XCTAssertEqual(OnlineTranslator.parseTranslation(Data(json.utf8)), "驚")
    }

    func test_parseTranslation_emptyText_returnsNil() {
        let json = #"{"data":{"translations":[{"translatedText":""}]}}"#
        XCTAssertNil(OnlineTranslator.parseTranslation(Data(json.utf8)))
    }

    func test_parseTranslation_garbage_returnsNil() {
        XCTAssertNil(OnlineTranslator.parseTranslation(Data("not json".utf8)))
    }

    // A padded response must still match a dictionary row exactly, so the
    // trailing newline/spaces are stripped rather than breaking the WHERE match.
    func test_parseTranslation_trimsSurroundingWhitespace() {
        let json = "{\"data\":{\"translations\":[{\"translatedText\":\"  \u{9A5A}\\n\"}]}}"
        XCTAssertEqual(OnlineTranslator.parseTranslation(Data(json.utf8)), "\u{9A5A}")
    }
}
