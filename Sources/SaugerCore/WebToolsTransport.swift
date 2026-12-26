import Foundation
#if canImport(Network) && canImport(Darwin)
import Darwin
import Network
import Security
#endif

/// GET-only public text reader. A validated DNS answer is the endpoint used
/// by the connection, so a second DNS lookup cannot change the destination.
struct PublicWebRequest {
    let url: URL
    let host: String
    let target: String

    init(_ raw: String) throws {
        guard raw.utf8.count <= 4096,
              raw.hasPrefix("https://"), !raw.contains("\\"),
              raw.rangeOfCharacter(from:.controlCharacters.union(.whitespacesAndNewlines)) == nil,
              let c = URLComponents(string:raw), c.scheme == "https",
              let host = c.host?.lowercased(), !host.isEmpty, host.count <= 253,
              c.user == nil, c.password == nil, c.port == nil,
              let url = c.url, url.host?.lowercased() == host,
              raw.dropFirst(8).prefix(while: { !"/?#".contains($0) }).lowercased() == host
        else { throw Failure("只接受无账号和端口的公开 HTTPS 地址") }
        let labels = host.split(separator:".",omittingEmptySubsequences:false)
        guard labels.count > 1,
              let tld = labels.last, tld.count >= 2, tld.allSatisfy({$0.isLetter}),
              labels.allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                    label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }),
              !["test","invalid","example","localhost","local","localdomain","lan","home","internal",
                "intranet","private","corp","onion","arpa"].contains(String(tld)),
              !c.percentEncodedPath.hasPrefix("//")
        else { throw Failure("请使用公开域名，禁止本地地址、IP 字面量和内部域名") }
        self.host = host
        self.url = url
        self.target = (c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath) +
            (c.percentEncodedQuery.map { "?" + $0 } ?? "")
    }

    static func isPublic(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 4 {
            let a = bytes[0], b = bytes[1], c = bytes[2]
            if [0,10,127].contains(a) || a >= 224 { return false }
            if a == 100 && (64...127).contains(b) || a == 169 && b == 254 ||
               a == 172 && (16...31).contains(b) || a == 192 && b == 168 { return false }
            if a == 192 && (b == 0 || b == 88 && c == 99 || b == 31 && c == 196 || b == 52 && c == 193) ||
               a == 198 && (b == 18 || b == 19 || b == 51 && c == 100) ||
               a == 203 && b == 0 && c == 113 { return false }
            return true
        }
        guard bytes.count == 16, (0x20...0x3f).contains(bytes[0]) else { return false }
        return !(bytes[0] == 0x20 && bytes[1] == 1 && (bytes[2] <= 1 || bytes[2] == 0xd && bytes[3] == 0xb8) ||
                 bytes[0] == 0x20 && bytes[1] == 2 || bytes[0] == 0x3f && bytes[1] == 0xff)
    }

    func wire(braveKey: String?) throws -> Data {
        var lines = ["GET \(target) HTTP/1.1","Host: \(host)",
                     "User-Agent: Sauger/0.11 (https://github.com/zhou0722jack/sauger)",
                     "Accept: text/html, text/plain, application/json, text/markdown, application/xhtml+xml",
                     "Accept-Encoding: identity","Connection: close"]
        if let key = braveKey {
            guard host == "api.search.brave.com", target.hasPrefix("/res/v1/web/search?"),
                  Self.validKey(key) else { throw Failure("请在联网设置中填写有效的 Brave Search API 密钥") }
            lines.append("X-Subscription-Token: " + key)
        }
        return Data((lines.joined(separator:"\r\n") + "\r\n\r\n").utf8)
    }

    static func validKey(_ key: String) -> Bool {
        (1...512).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    func fetch(braveKey: String?) async throws -> PublicWebPage {
        #if canImport(Network) && canImport(Darwin)
        let client = WebConnection()
        return try await client.get(host:host,bytes:wire(braveKey:braveKey))
        #else
        throw Failure("联网工具需要 Apple Network.framework")
        #endif
    }
}

struct PublicWebPage {
    static let maximum = 1_048_576
    static let transferLimit = maximum + 65_536
    let text: String
    let mime: String

    static func parse(_ wire: Data) throws -> Self {
        guard wire.count <= transferLimit,
              let separator = wire.range(of:Data("\r\n\r\n".utf8)), separator.lowerBound <= 32_768,
              let header = String(data:wire[..<separator.lowerBound],encoding:.utf8)
        else { throw Failure("响应超过限制或 HTTP 头无效") }
        let lines = header.components(separatedBy:"\r\n")
        let status = lines[0].split(separator:" ")
        guard status.count >= 2, ["HTTP/1.0","HTTP/1.1"].contains(String(status[0])),
              let code = Int(status[1]) else { throw Failure("无法解析 HTTP 状态") }
        guard code == 200 else {
            if (300..<400).contains(code) { throw Failure("已阻止重定向，请核对目标后使用最终 HTTPS 地址") }
            throw Failure("网页请求失败 · HTTP \(code)")
        }
        var fields = [String:String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of:":") else { throw Failure("无效的 HTTP 头") }
            let key = line[..<colon].lowercased()
            if ["content-type","content-length","content-encoding","transfer-encoding"].contains(key) {
                guard fields[key] == nil else { throw Failure("重复的 HTTP 响应头") }
                fields[key] = line[line.index(after:colon)...].trimmingCharacters(in:.whitespaces).lowercased()
            }
        }
        let mime = fields["content-type"]?.components(separatedBy:";").first?.trimmingCharacters(in:.whitespaces) ?? ""
        guard ["text/html","text/plain","text/markdown","application/xhtml+xml","application/json"].contains(mime),
              fields["content-encoding"] ?? "identity" == "identity"
        else { throw Failure("仅支持未压缩的 HTML、文本和 JSON") }
        let body = wire[separator.upperBound...]
        let data: Data
        if let transfer = fields["transfer-encoding"] {
            guard transfer == "chunked", fields["content-length"] == nil else { throw Failure("不支持该传输编码") }
            data = try unchunk(body)
        } else {
            if let length = fields["content-length"], Int(length) != body.count { throw Failure("网页数据不完整") }
            data = Data(body)
        }
        guard data.count <= maximum, let text = String(data:data,encoding:.utf8), !text.contains("\0")
        else { throw Failure("仅支持 1 MiB 以内的 UTF-8 页面") }
        return Self(text:text,mime:mime)
    }

    private static func unchunk(_ data: Data) throws -> Data {
        var result = Data()
        var i = data.startIndex
        let newline = Data("\r\n".utf8)
        while let end = data.range(of:newline,in:i..<data.endIndex) {
            let size = String(decoding:data[i..<end.lowerBound].prefix(while:{$0 != 59}),as:UTF8.self)
            guard size.count <= 16, size.allSatisfy(\.isHexDigit),
                  let n = Int(size,radix:16), n <= maximum - result.count else { break }
            i = end.upperBound
            guard data.endIndex-i >= n+2 else { break }
            if n == 0 && data.suffix(2) == newline { return result }
            guard data[i+n..<i+n+2] == newline else { break }
            result.append(data[i..<i+n])
            i += n+2
        }
        throw Failure("分块响应不完整或超过 1 MiB")
    }
}

#if canImport(Network) && canImport(Darwin)
private final class WebConnection: @unchecked Sendable {
    private let queue = DispatchQueue(label:"Sauger.public-web")
    private var active: NWConnection?
    private var pending: CheckedContinuation<PublicWebPage, Error>?
    private var result = Data()
    private var cancelled = false

    func get(host:String, bytes:Data) async throws -> PublicWebPage {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.pending = continuation
                    if self.cancelled { self.finish(.failure(CancellationError())); return }
                    self.queue.asyncAfter(deadline:.now()+20) { [weak self] in
                        self?.finish(.failure(Failure("网页请求超时")))
                    }
                    DispatchQueue.global(qos:.utility).async {
                        let ip = Self.lookup(host)
                        self.queue.async {
                            guard self.pending != nil else { return }
                            guard let ip else {
                                self.finish(.failure(Failure("域名无法解析或包含非公网地址")))
                                return
                            }
                            self.connect(host:host,ip:ip,bytes:bytes)
                        }
                    }
                }
            }
        } onCancel: {
            self.queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private static func lookup(_ host: String) -> NWEndpoint.Host? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_ADDRCONFIG
        var first: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host + ".",nil,&hints,&first) == 0, let start = first else { return nil }
        defer { freeaddrinfo(start) }
        var current = first
        var selected: NWEndpoint.Host?
        while let item = current {
            let info = item.pointee
            guard let address = info.ai_addr else { return nil }
            if info.ai_family == AF_INET {
                let value = address.withMemoryRebound(to:sockaddr_in.self,capacity:1) { $0.pointee.sin_addr }
                let raw = withUnsafeBytes(of:value) { Data($0) }
                guard PublicWebRequest.isPublic(Array(raw)), let ip = IPv4Address(raw) else { return nil }
                if selected == nil { selected = .ipv4(ip) }
            } else if info.ai_family == AF_INET6 {
                let value = address.withMemoryRebound(to:sockaddr_in6.self,capacity:1) { $0.pointee.sin6_addr }
                let raw = withUnsafeBytes(of:value) { Data($0) }
                guard PublicWebRequest.isPublic(Array(raw)), let ip = IPv6Address(raw) else { return nil }
                if selected == nil { selected = .ipv6(ip) }
            } else { return nil }
            current = info.ai_next
        }
        return selected
    }

    private func connect(host:String,ip:NWEndpoint.Host,bytes:Data) {
        let tls = NWProtocolTLS.Options()
        // Preserve the original SNI and TLS peer identity even on a fixed IP.
        host.withCString { sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions,$0) }
        let connection = NWConnection(host:ip,port:443,using:NWParameters(tls:tls,tcp:NWProtocolTCP.Options()))
        active = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.pending != nil else { return }
            switch state {
            case .ready:
                self.active?.send(content:bytes,completion:.contentProcessed { [weak self] error in
                    if error == nil { self?.receive() }
                    else { self?.finish(.failure(Failure("网页请求发送失败"))) }
                })
            case .failed: self.finish(.failure(Failure("无法建立可信的 HTTPS 连接")))
            default: break
            }
        }
        connection.start(queue:queue)
    }

    private func receive() {
        active?.receive(minimumIncompleteLength:1,maximumLength:32768) { [weak self] bytes,_,ended,error in
            guard let self, self.pending != nil else { return }
            if let bytes { self.result.append(bytes) }
            if self.result.count > PublicWebPage.transferLimit {
                self.finish(.failure(Failure("网页长度超过 1 MiB 上限")))
            } else if ended {
                self.finish(Result { try PublicWebPage.parse(self.result) })
            } else if error != nil {
                self.finish(.failure(Failure("网页读取中断")))
            } else { self.receive() }
        }
    }

    private func finish(_ outcome:Result<PublicWebPage,Error>) {
        let callback = pending
        pending = nil
        active?.cancel()
        active = nil
        callback?.resume(with:outcome)
    }
}
#endif
