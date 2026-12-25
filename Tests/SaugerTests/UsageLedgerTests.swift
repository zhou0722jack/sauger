import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private final class UsageFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let response = HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,
            headerFields:["Content-Type":"text/event-stream"])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        let payload = #"data: {"type":"response.completed","response":{"status":"completed","model":"alias","usage":{"input_tokens":50,"output_tokens":20,"input_tokens_details":{"cached_tokens":12},"output_tokens_details":{"reasoning_tokens":6}},"output":[{"type":"message"}]}}"#
        let incomplete = url.host == "partial.invalid"
        let event = incomplete ? payload.replacingOccurrences(of:"completed",with:"incomplete") : payload
        client?.urlProtocol(self,didLoad:Data((event + "\n\n").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class UsageLedgerTests: XCTestCase {
    private let key = UsageKey(endpoint:"https://relay.invalid/v1/responses",model:"m")
    private let sample = TokenUsage(["input_tokens":100,"output_tokens":20,
                                     "output_tokens_details":["reasoning_tokens":10]])!
    private var file: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    }

    func testPricesAndBreakdowns() throws {
        let prices = try TokenPrices(currency:.USD,input:2,cached:1,output:10)
        var counts = UsageTotals()
        counts.add(sample,cached:40)
        XCTAssertEqual(counts.reasoning,10)
        XCTAssertEqual(prices.estimate(counts),Decimal(360)/1_000_000)
        counts.add(nil,cached:nil)
        XCTAssertEqual(counts.missing,1)
        XCTAssertEqual(prices.estimate(counts),Decimal(360)/1_000_000)
        counts.add(sample,cached:101)
        XCTAssertNil(prices.estimate(counts))
        let same = try TokenPrices(currency:.CNY,input:2,cached:2,output:10)
        XCTAssertEqual(same.estimate(counts),Decimal(800)/1_000_000)
        XCTAssertThrowsError(try TokenPrices(currency:.USD,input:1,cached:-1,output:10))
    }

    func testPeriodsAndPersistence() throws {
        let url = file
        defer { try? FileManager.default.removeItem(at:url) }
        let ledger = UsageLedger(file:url)
        let other = UsageKey(endpoint:key.endpoint,model:"other")
        let prices = try TokenPrices(currency:.CNY,input:7,cached:1,output:12)
        let day = Calendar(identifier:.gregorian).date(from:DateComponents(year:2026,month:4,day:15,hour:12))!
        for offset in [0,2,40] {
            ledger.record(sample,cached:5,for:key,at:day.addingTimeInterval(TimeInterval(-offset * 86_400)))
        }
        ledger.record(sample,cached:7,for:other,at:day)
        try ledger.setPrices(prices,for:key)
        let result = try UsageLedger(file:url).statement()
        XCTAssertEqual(result.prices[key],prices)
        XCTAssertEqual(result.totals(.today,now:day)[key]?.input,100)
        XCTAssertEqual(result.totals(.month,now:day)[key]?.input,200)
        XCTAssertEqual(result.totals(.all)[key]?.input,300)
        XCTAssertEqual(result.totals(.all)[other]?.cached,7)
        try ledger.clearCounts()
        XCTAssertTrue(try ledger.statement().days.isEmpty)
        XCTAssertEqual(try ledger.statement().prices[key],prices)
    }

    func testConcurrentAndCorruptStore() throws {
        let url = file
        defer { try? FileManager.default.removeItem(at:url) }
        let ledger = UsageLedger(file:url)
        let target = key, usage = sample
        DispatchQueue.concurrentPerform(iterations:16) { _ in
            ledger.record(usage,cached:5,for:target)
        }
        XCTAssertEqual(try ledger.statement().totals(.all)[key]?.requests,16)
        let bad = Data("corrupt".utf8)
        try bad.write(to:url)
        let damaged = UsageLedger(file:url)
        damaged.record(sample,cached:5,for:key)
        XCTAssertThrowsError(try damaged.statement())
        XCTAssertEqual(try Data(contentsOf:url),bad)
    }

    func testTerminalUsageRecordedOnceWithoutSecrets() async throws {
        let url = file
        defer { try? FileManager.default.removeItem(at:url) }
        let ledger = UsageLedger(file:url)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UsageFixture.self]
        let session = URLSession(configuration:config)
        defer { session.invalidateAndCancel() }
        var callback = [Int]()
        let relay = Relay(session:session,ledger:ledger) { callback.append($0.input) }
        for host in ["relay.invalid","partial.invalid"] {
            let connection = try Connection("https://"+host,model:"m",key:"secret-marker")
            let request = try connection.request(input:[["role":"user","content":"secret-query"]],tools:[],summary:true)
            do {
                _ = try await relay.send(request) { _ in }
                XCTAssertEqual(host,"relay.invalid")
            } catch { XCTAssertEqual(host,"partial.invalid",error.localizedDescription) }
        }
        XCTAssertEqual(callback,[50])
        let totals = try ledger.statement().totals(.all)
        XCTAssertEqual(totals.count,2)
        XCTAssertEqual(totals[key]?.requests,1)
        XCTAssertEqual(totals[key]?.cached,12)
        XCTAssertEqual(totals[key]?.reasoning,6)
        XCTAssertFalse(try String(contentsOf:url,encoding:.utf8).contains("secret-"))
    }
}
