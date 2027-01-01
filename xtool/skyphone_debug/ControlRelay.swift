import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The debug app has one in-memory destination. No saved profiles or usage ledger.
struct ModelOptions: Equatable {
    let format: ModelProtocol
}

struct RelayHTTPFailure: Error {
    let status: Int
}

extension Connection {
    init(_ address: String, model: String, key: String) throws {
        endpoint = try Self.resolve(address)
        self.model = model.trimmingCharacters(in:.whitespacesAndNewlines)
        self.key = key.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !self.model.isEmpty, !self.key.isEmpty,
              self.model.rangeOfCharacter(from:.controlCharacters) == nil,
              self.key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw SkyIssue.configuration }
        options = ModelOptions(format:Self.detect(endpoint.absoluteString) ?? .responses)
        fast = false
        customPatch = false
    }

    func request(input: [Object], tools: [Object], choice: String, context: String) throws -> URLRequest {
        guard tools.isEmpty || (tools.count == 1 && tools.first?["name"] as? String == "phone_step")
        else { throw SkyIssue.unsupported }
        var req = URLRequest(url:endpoint, cachePolicy:.reloadIgnoringLocalCacheData, timeoutInterval:90)
        req.httpMethod = "POST"
        req.setValue("Bearer " + key, forHTTPHeaderField:"Authorization")
        req.setValue("application/json", forHTTPHeaderField:"Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField:"Accept")
        let body: Object = ["model":model, "stream":true, "store":false, "instructions":context,
                            "input":input, "tools":tools, "tool_choice":choice]
        req.httpBody = try JSONSerialization.data(withJSONObject:body)
        return try ProtocolAdapter.request(req,protocol:options.format)
    }
}

/// Deliberately no redirects, automatic application retries, cookies, cache or diagnostics.
struct Relay: Transport {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 90
        return URLSession(configuration:config,delegate:NoRedirect(),delegateQueue:nil)
    }()

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        try Task.checkCancellation()
        #if canImport(FoundationNetworking)
        // Linux runs only synthetic URLRequest tests, with no network transport.
        throw SkyIssue.offline
        #else
        let (bytes, response) = try await Self.session.bytes(for:request)
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else { throw RelayHTTPFailure(status:status) }
        if let kind = ProtocolAdapter.kind(for:request) {
            return try await ProtocolAdapter.decode(bytes,protocol:kind,delta:delta) { _,_ in }
        }
        var stream = EventStream()
        var line = Data()
        for try await byte in bytes {
            if byte == 10 {
                if line.last == 13 { line.removeLast() }
                if let output = try stream.line(String(decoding:line,as:UTF8.self),delta:delta) { return output }
                line.removeAll(keepingCapacity:true)
            } else {
                guard line.count < 8_388_608 else { throw SkyIssue.invalid }
                line.append(byte)
            }
        }
        throw SkyIssue.offline
        #endif
    }
}
