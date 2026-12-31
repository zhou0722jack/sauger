import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct MCPServer: Codable, Identifiable, Equatable {
    let id: String
    let endpoint: URL
    var enabled: Bool

    init(name: String, address: String, enabled: Bool = true) throws {
        let alias = name.trimmingCharacters(in:.whitespacesAndNewlines)
        let raw = address.trimmingCharacters(in:.whitespacesAndNewlines)
        guard (1...48).contains(alias.utf8.count),
              alias.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }) else {
            throw Failure("MCP 名称仅支持字母、汉字、数字、短横线和下划线")
        }
        guard raw.utf8.count <= 2048, !raw.contains("\\"),
              raw.rangeOfCharacter(from:.whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let parts = URLComponents(string:raw), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, !host.contains("%"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 443), let url = parts.url else {
            throw Failure("请输入完整的 HTTPS MCP 地址，不能包含用户名、密码、查询或片段")
        }
        self.id = alias
        self.endpoint = url
        self.enabled = enabled
    }
}

private final class MCPRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        #if canImport(FoundationNetworking)
        completionHandler(.cancelAuthenticationChallenge,nil)
        #else
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ?
                          .performDefaultHandling : .cancelAuthenticationChallenge,nil)
        #endif
    }
}

// Parse raw bytes so an open SSE stream can be closed as soon as the matching
// reply arrives, including when UTF-8 characters span network packets.
struct MCPReply {
    let id: String
    let stream: Bool
    static let limit = 2 * 1024 * 1024
    private var count = 0
    private var line = Data()
    private var event = Data()
    private var cr = false

    init(id: String, stream: Bool) { self.id = id; self.stream = stream }

    mutating func accept(_ byte: UInt8) throws -> Object? {
        count += 1
        guard count <= Self.limit else { throw Failure("MCP 响应超过 2 MiB") }
        guard stream else { event.append(byte); return nil }
        if byte == 10 && cr { cr = false; return nil }
        cr = byte == 13
        guard cr || byte == 10 else { line.append(byte); return nil }
        defer { line.removeAll(keepingCapacity:true) }
        if line.isEmpty {
            defer { event.removeAll(keepingCapacity:true) }
            return event.isEmpty ? nil : try decode(event)
        }
        if line.starts(with: "data:".utf8) {
            var payload = line.dropFirst(5)
            if payload.first == 32 { payload = payload.dropFirst() }
            if !event.isEmpty { event.append(10) }
            event.append(contentsOf:payload)
        }
        return nil
    }

    mutating func finish() throws -> Object {
        if stream, let result = try accept(10) { return result }
        guard !event.isEmpty, let result = try decode(event) else {
            throw Failure("MCP 连接已结束，未收到匹配的结果。若已调用工具，请先核实执行状态。")
        }
        return result
    }

    private func decode(_ data: Data) throws -> Object? {
        guard let item = (try? JSONSerialization.jsonObject(with:data)) as? Object,
              item["jsonrpc"] as? String == "2.0" else { throw Failure("MCP 返回了无效的 JSON-RPC 消息") }
        guard item["method"] == nil, item["id"] as? String == id else { return nil }
        if let error = item["error"] as? Object {
            let code = error["code"] as? Int ?? 0
            throw Failure("MCP 服务返回错误 \(code)，请检查参数与服务权限")
        }
        guard let result = item["result"] as? Object else { throw Failure("MCP 返回结果格式错误") }
        return result
    }
}

struct MCPClient {
    let server: MCPServer
    private let token: String
    private let authHeaderName: String?
    private let session: URLSession
    static let versions = ["2025-11-25","2025-06-18","2025-03-26"]

    private static let reservedHeaderNames: Set<String> = [
        "host", "content-type", "content-length", "accept",
        "mcp-protocol-version", "mcp-session-id", "transfer-encoding", "connection"
    ]

    static func makeSession(protocolClasses: [AnyClass]? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 90
        if let protocolClasses { config.protocolClasses = protocolClasses }
        return URLSession(configuration:config,delegate:MCPRedirectPolicy(),delegateQueue:nil)
    }

    private static let shared = makeSession()
    init(server: MCPServer, token: String, authHeaderName: String? = nil, session: URLSession? = nil) throws {
        _ = try MCPServer(name:server.id,address:server.endpoint.absoluteString)
        guard server.enabled else { throw Failure("此 MCP 服务已停用") }
        guard token.utf8.count <= 4096, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw Failure("MCP 令牌格式无效")
        }
        if let header = authHeaderName {
            let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...64).contains(trimmed.utf8.count),
                  trimmed == header,
                  trimmed.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }),
                  !Self.reservedHeaderNames.contains(trimmed.lowercased()) else {
                throw Failure("MCP 鉴权请求头名称无效")
            }
        }
        self.server = server
        self.token = token
        self.authHeaderName = authHeaderName
        self.session = session ?? Self.shared
    }

    private struct Handshake {
        let version: String
        let sessionID: String?
    }

    func export(_ result: Object) throws -> String {
        var output = try json(result)
        if !token.isEmpty {
            // Redact a reflected Authorization value before journal/relay output.
            let encoded = try JSONEncoder().encode(token)
            let literal = String(String(decoding:encoded,as:UTF8.self).dropFirst().dropLast())
            output = output.replacingOccurrences(of:literal,with:"[redacted]")
                           .replacingOccurrences(of:token,with:"[redacted]")
        }
        return output
    }

    private func post(_ method: String, _ params: Object?, handshake: Handshake? = nil) async throws -> (Object,String?) {
        let notification = method == "notifications/initialized"
        let id = UUID().uuidString
        var payload: Object = ["jsonrpc":"2.0","method":method]
        if !notification { payload["id"] = id }
        if let params { payload["params"] = params }
        var request = URLRequest(url:server.endpoint,timeoutInterval:60)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject:payload)
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.setValue("application/json, text/event-stream",forHTTPHeaderField:"Accept")
        if !token.isEmpty {
            if let authHeaderName {
                request.setValue(token, forHTTPHeaderField: authHeaderName)
            } else {
                request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            }
        }
        if let handshake {
            request.setValue(handshake.version,forHTTPHeaderField:"MCP-Protocol-Version")
            request.setValue(handshake.sessionID,forHTTPHeaderField:"MCP-Session-Id")
        }
        try Task.checkCancellation()
        #if canImport(FoundationNetworking)
        let (body,response) = try await session.data(for:request)
        #else
        let (body,response) = try await session.bytes(for:request)
        #endif
        guard let http = response as? HTTPURLResponse, response.url == server.endpoint else {
            throw Failure("MCP 响应地址与配置不符")
        }
        let status = http.statusCode
        if notification && (status == 202 || status == 204) { return ([:],nil) }
        guard status == 200 else {
            switch status {
            case 300...399: throw Failure("MCP 已拒绝 HTTP 重定向，请填写最终服务地址")
            case 401,403: throw Failure("MCP HTTP \(status)，请检查该服务的令牌与权限")
            case 404 where handshake?.sessionID != nil:
                throw Failure("MCP 会话已失效。下次操作将重新连接，本次没有自动重试。")
            default: throw Failure("MCP 请求失败，HTTP \(status)")
            }
        }
        if notification { return ([:],nil) }
        let sid = http.value(forHTTPHeaderField:"MCP-Session-Id")
        if let sid {
            guard (1...1024).contains(sid.utf8.count), sid.utf8.allSatisfy({ (33...126).contains($0) }),
                  handshake == nil || handshake?.sessionID == sid else { throw Failure("MCP 会话标识无效") }
        }
        guard response.expectedContentLength <= Int64(MCPReply.limit) else { throw Failure("MCP 响应超过 2 MiB") }
        guard let type = response.mimeType?.lowercased(), ["application/json","text/event-stream"].contains(type)
        else { throw Failure("MCP 服务须返回 JSON 或 SSE") }
        var parser = MCPReply(id:id,stream:type == "text/event-stream")
        #if canImport(FoundationNetworking)
        for byte in body { if let reply = try parser.accept(byte) { return (reply,sid) } }
        #else
        for try await byte in body { if let reply = try parser.accept(byte) { return (reply,sid) } }
        #endif
        return (try parser.finish(),sid)
    }

    // A fresh session for every approved operation prevents one project from
    // accidentally sharing a stateful server session with another.
    func perform(_ method: String, params: Object = [:]) async throws -> Object {
        guard ["initialize","tools/list","tools/call","resources/list","resources/templates/list","resources/read"].contains(method)
        else { throw Failure("不支持此 MCP 操作") }
        do {
            let (hello,sid) = try await post("initialize",[
                "protocolVersion":Self.versions[0],"capabilities":Object(),
                "clientInfo":["name":"Sauger","version":"0.11.0"]
            ])
            guard let version = hello["protocolVersion"] as? String, Self.versions.contains(version),
                  let capabilities = hello["capabilities"] as? Object else { throw Failure("MCP 协议版本或能力声明不兼容") }
            let handshake = Handshake(version:version,sessionID:sid)
            _ = try await post("notifications/initialized",nil,handshake:handshake)
            if method == "initialize" { return ["protocolVersion":version,"capabilities":capabilities] }
            let feature = method.hasPrefix("tools/") ? "tools" : "resources"
            guard capabilities[feature] is Object else { throw Failure("MCP 服务未声明 \(feature) 能力") }
            let (result,_) = try await post(method,params,handshake:handshake)
            try Task.checkCancellation()
            return result
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let safe = error as? Failure { throw safe }
            throw Failure("MCP 通信中断，请先核实操作是否已完成。未自动重试。")
        }
    }
}
