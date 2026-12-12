@testable import SorceryScan
import XCTest

/// Answers requests from a table instead of the network, and records what was sent.
final class FakeServer: URLProtocol {
    static var routes: [String: (Int, String)] = [:]
    static var received: [URLRequest] = []
    static var bodies: [Data] = []
    /// Answer 500 to every request after this many.
    static var failAfter: Int?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.received.append(request)
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            stream.close()
            Self.bodies.append(data)
        } else {
            Self.bodies.append(request.httpBody ?? Data())
        }
        let key = "\(request.httpMethod ?? "GET") \(request.url!.path)"
        var (code, body) = Self.routes[key] ?? (404, "not found")
        if let n = Self.failAfter, Self.received.count > n { (code, body) = (500, "kaputt") }
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class CollectionsTests: XCTestCase {
    var web: WebCollection!

    override func setUp() {
        FakeServer.routes = [:]
        FakeServer.received = []
        FakeServer.bodies = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeServer.self]
        web = WebCollection(base: URL(string: "http://10.8.0.1:5180/api/collection")!, session: URLSession(configuration: config))
    }

    func testStatusFromTheWebService() async throws {
        FakeServer.routes["GET /api/collection/status"] = (200, """
        {"card": "Blink", "holdings": [{"layer": "Standard", "qty": 2}, {"layer": "Foil", "qty": 1}],
         "limit": 4, "needs": [{"list": "Archimago", "kind": "deck", "need": 4}], "price": {"eur": 0.16, "set": "Beta"}}
        """)
        let s = try await web.status("Blink")
        XCTAssertEqual(s?.total, 3)
        XCTAssertEqual(s?.verdict, .needed(count: 1, list: "Archimago"))
        XCTAssertEqual(s?.price?.set, "Beta")
        let url = FakeServer.received[0].url!
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, [URLQueryItem(name: "card", value: "Blink")])
    }

    func testOptionalFieldsMayBeLeftOut() async throws {
        FakeServer.routes["GET /api/collection/status"] = (200, #"{"card": "Blink", "holdings": [], "limit": null}"#)
        let s = try await web.status("Blink")
        XCTAssertEqual(s?.verdict, CardStatus.Verdict.none)
        XCTAssertNil(s?.price)
    }

    func testUnknownCardIsNil() async throws {
        let s = try await web.status("Nope")
        XCTAssertNil(s)
    }

    func testServerErrorsAreReported() async {
        FakeServer.routes["GET /api/collection/layers"] = (500, "kaputt")
        do {
            _ = try await web.layers()
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue("\(error)".contains("500"), "\(error)")
        }
    }

    func testAddSendsTheCards() async throws {
        FakeServer.routes["POST /api/collection/add"] = (200, #"{"added": 3}"#)
        var list = ScanList()
        list.change("Blink", by: 2)
        list.change("Wyvern", by: 1, foil: true)
        let message = try await web.add(list.entries, layer: "owned")
        XCTAssertEqual(message, "Added 3 cards to owned in 10.8.0.1.")
        let sent = try JSONDecoder().decode(WebAddRequest.self, from: FakeServer.bodies[0])
        XCTAssertEqual(sent, WebAddRequest(layer: "owned", cards: [.init(card: "Blink", qty: 2), .init(card: "Wyvern", qty: 1, foil: true)]))
        // "foil" is left out for normal copies, so services that don't know it aren't bothered.
        XCTAssertFalse(String(decoding: FakeServer.bodies[0], as: UTF8.self).contains("\"foil\":false"))
        XCTAssertEqual(FakeServer.received[0].value(forHTTPHeaderField: "Content-Type"), "application/json")
    }

    func testConfigRoundTripAndURLCheck() {
        let defaults = UserDefaults(suiteName: "CollectionsTests-\(UUID().uuidString)")!
        XCTAssertEqual(CollectionConfig.load(defaults), CollectionConfig())
        let config = CollectionConfig(kind: .web, webURL: " http://10.8.0.1:5180/api/collection ")
        config.save(defaults)
        XCTAssertEqual(CollectionConfig.load(defaults), config)
        XCTAssertEqual(config.webBase?.host, "10.8.0.1")
        XCTAssertNil(CollectionConfig(kind: .web, webURL: "10.8.0.1:5180").webBase)
        XCTAssertNil(CollectionConfig(kind: .web, webURL: "ftp://x/y").webBase)
    }

    func testSettingsOfARemovedKindFallBack() throws {
        // A kind this version doesn't have, and a setting that didn't exist yet (sorceryDBURL).
        let old = Data(#"{"kind": "sorcery-something", "webURL": "http://x/api"}"#.utf8)
        let config = try JSONDecoder().decode(CollectionConfig.self, from: old)
        XCTAssertEqual(config.kind, .sorceryMCP)
        XCTAssertEqual(config.webURL, "http://x/api")
        XCTAssertEqual(config.sorceryDBURL, "http://10.8.0.1:5180")
    }

    /// Against a running web collection, e.g. sorcery-db with its scanner interface:
    /// WEB_COLLECTION_TEST_URL=http://127.0.0.1:5180/api/collection swift test --filter CollectionsTests
    /// It adds one foil Blink there.
    func testAgainstARunningWebCollection() async throws {
        guard let url = ProcessInfo.processInfo.environment["WEB_COLLECTION_TEST_URL"].flatMap(URL.init(string:)) else {
            throw XCTSkip("WEB_COLLECTION_TEST_URL not set")
        }
        let live = WebCollection(base: url)
        let layers = try await live.layers()
        XCTAssertFalse(layers.isEmpty)
        let unknown = try await live.status("Zzyzx Nonsense")
        XCTAssertNil(unknown)
        let before = try await live.status("Blink")
        XCTAssertNotNil(before)
        _ = try await live.add([ScannedCard(card: "Blink", qty: 1)], layer: layers.last!)
        let after = try await live.status("Blink")
        XCTAssertEqual(after?.total, (before?.total ?? 0) + 1)
        do {
            _ = try await live.add([ScannedCard(card: "Zzyzx Nonsense", qty: 1)], layer: layers[0])
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue("\(error)".contains("Zzyzx"), "\(error)")
        }
    }
}
