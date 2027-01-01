import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private final class ComposerCatalogFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let first = #"{"data":["gpt-6","claude-sonnet","gpt-6"],"has_more":true,"last_id":"next"}"#
        let second = #"{"data":["gemini-3","gpt-6","a"]}"#
        let response = HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:nil)!
        client?.urlProtocol(self, didReceive:response, cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self, didLoad:Data((url.query == nil ? first : second).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class ComposerRelayTests: XCTestCase {
    func testFirstModelSurvivesSortingPaginationAndCache() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ComposerCatalogFixture.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let address = try Connection.resolve("https://example.invalid")
        let result = try await Relay(session: session).models(address.absoluteString, key: "test")
        XCTAssertEqual(result.map(\.id), ["a", "claude-sonnet", "gemini-3", "gpt-6"])
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        try ModelCatalog.save(ModelCatalog.inRelayOrder(result), for: address, defaults: prefs)
        let raw = ModelCatalog.read(address, defaults: prefs)
        XCTAssertEqual(raw.map(\.id), ["gpt-6", "claude-sonnet", "gemini-3", "a"])
        let station = try XCTUnwrap(ComposerRelay.stations(current: address.absoluteString, profiles: []).first)
        XCTAssertEqual(station.choices(catalog: raw, current: "a", query: " GEMINI ").map(\.id), ["gemini-3"])
        XCTAssertEqual(ModelIconFamily.classify(station.firstModel(in: raw)), .openai)
    }

    func testStationsUseExactEndpointAndStableProviderColors() throws {
        let a = try RelayProfile(endpoint: "https://relay.invalid/one/v1", model: "shared", customPatch: true)
        let b = try RelayProfile(endpoint: "https://relay.invalid/two/v1", model: "shared", customPatch: false)
        let extra = try RelayProfile(endpoint: a.endpoint, model: "private-a", customPatch: false)
        let stations = ComposerRelay.stations(current: a.endpoint, profiles: [a,b,extra])
        let switched = ComposerRelay.stations(current: b.endpoint, profiles: [b,extra,a])
        XCTAssertEqual(stations.count, 2)
        XCTAssertNotEqual(stations[0].colorIndex, stations[1].colorIndex)
        XCTAssertEqual(stations.map(\.id), switched.map(\.id))
        XCTAssertEqual(stations.map(\.colorIndex), switched.map(\.colorIndex))
        XCTAssertEqual(try stations[0].profile(for: "private-a"), extra)
        XCTAssertEqual(try stations[1].profile(for: "catalog-only"), b)
        XCTAssertTrue(stations[1].choices(catalog: [], current: "", query: "private-a").isEmpty)
        for (id, family) in [("CLAUDE-opus", ModelIconFamily.claude), ("GPT-6", .openai), ("gemini-3", .gemini)] {
            let catalog = [ModelInfo(id:id, context:nil, efforts:nil, catalogIndex:0)]
            for station in stations {
                XCTAssertEqual(ModelIconFamily.classify(station.firstModel(in: catalog)), family)
            }
        }
    }

    func testFastEffortAndModelAtWireBoundary() throws {
        let input: [Object] = [["role":"user", "content":"Hello"]]
        for api in ModelProtocol.allCases {
            let url = try Connection.resolve("https://relay.invalid/\(api.rawValue)/v1", using: api)
            for fast in [true, false] {
                let config = try Connection(url.absoluteString, model:"chosen-\(api.rawValue)", key:"test",
                                            options:ModelOptions(effort:.high), fast:fast)
                let request = try config.request(input:input, tools:[])
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
                XCTAssertEqual(request.url, url)
                XCTAssertEqual(body["model"] as? String, "chosen-\(api.rawValue)")
                XCTAssertEqual(body["service_tier"] as? String, fast && api != .anthropic ? "priority" : nil)
                XCTAssertEqual((body["reasoning"] as? Object)?["effort"] as? String, api == .responses ? "high" : nil)
                XCTAssertEqual(body["reasoning_effort"] as? String, api == .chat ? "high" : nil)
                let summary = try config.request(input:input, tools:[], summary:true)
                let compact = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(summary.httpBody)) as? Object)
                XCTAssertNil(compact["service_tier"])
            }
        }
    }

    func testComposerFitsFullNarrowAndSplitPaneWidths() {
        for width in [320.0, 375, 390, 768, 1024, 1366] {
            for pane in [width, (width - 1) / 2] {
                for busy in [true, false] {
                    let layout = ComposerLayout(width: pane, busy: busy)
                    let available = pane - layout.inset * 2 - 8
                    let controls = 138.0 + (busy && !layout.separateActions ? 88 : 0)
                    XCTAssertGreaterThanOrEqual(available, controls + (layout.separateModels ? 0 : 146))
                    if layout.separateModels { XCTAssertGreaterThanOrEqual(available - 8, 128) }
                }
            }
        }
        XCTAssertFalse(ComposerLayout(width: 320, busy: false).separateModels)
        XCTAssertTrue(ComposerLayout(width: 195, busy: false).separateModels)
        XCTAssertTrue(ComposerLayout(width: 195, busy: true).separateActions)
        XCTAssertFalse(ComposerLayout(width: 768, busy: true).separateModels)
    }
}
