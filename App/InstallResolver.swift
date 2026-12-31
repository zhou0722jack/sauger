import Foundation
import Darwin
import dnssd

/// This registration is never advertised on Wi-Fi or cellular. Keep the
/// reference until the system finishes fetching, including background time.
@MainActor
final class InstallLocalName {
    private var service: DNSServiceRef?

    func register() -> Bool {
        stop()
        var client: DNSServiceRef?
        guard DNSServiceCreateConnection(&client) == 0, let client else { return false }
        var record: DNSRecordRef?
        let ip: [UInt8] = [127, 0, 0, 1]
        let status = ip.withUnsafeBytes { bytes in
            DNSServiceRegisterRecord(client, &record, DNSServiceFlags(kDNSServiceFlagsShared),
                                     UInt32.max, // kDNSServiceInterfaceIndexLocalOnly
                                     InstallHost.localName + ".", UInt16(kDNSServiceType_A),
                                     UInt16(kDNSServiceClass_IN), 4, bytes.baseAddress, 30,
                                     { _, _, _, _, _ in }, nil)
        }
        // Do not infer reachability from registration. Require resolution
        // and exact-host TLS verification before handing anything to iOS.
        guard status == 0, DNSServiceSetDispatchQueue(client, .main) == 0 else {
            DNSServiceRefDeallocate(client)
            return false
        }
        service = client
        return true
    }

    func stop() {
        if let service { DNSServiceRefDeallocate(service) }
        service = nil
    }
}

/// Bounded wait for system DNS, without a second, public DNS resolver. No
/// project names, tokens or paths go into DNS. Reject mixed answers outright.
enum InstallResolver {
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Set<String>, Never>?

        init(_ continuation: CheckedContinuation<Set<String>, Never>) {
            self.continuation = continuation
        }

        func finish(_ result: Set<String>) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: result)
        }
    }

    static func resolve(_ host: String) async -> Set<String> {
        guard InstallHost.names.contains(host), !Task.isCancelled else { return [] }
        return await withCheckedContinuation { continuation in
            let answer = Answer(continuation)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) { answer.finish([]) }
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_STREAM
                var head: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, nil, &hints, &head) == 0, let first = head else {
                    answer.finish([])
                    return
                }
                defer { freeaddrinfo(first) }
                var answers = Set<String>()
                var node = head
                while let item = node?.pointee {
                    var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    guard getnameinfo(item.ai_addr, item.ai_addrlen, &buffer, socklen_t(buffer.count),
                                      nil, 0, NI_NUMERICHOST) == 0 else {
                        answer.finish([])
                        return
                    }
                    answers.insert(String(cString: buffer))
                    node = item.ai_next
                }
                answer.finish(answers)
            }
        }
    }

    static func choose(_ candidates: [String]) async throws -> (String, Set<String>) {
        var candidates = candidates
        if candidates.first == InstallHost.localName {
            candidates.removeFirst()
            let addresses = await resolve(InstallHost.localName)
            if InstallHost.allowed(addresses) { return (InstallHost.localName, addresses) }
        }
        let resolved = await withTaskGroup(of: (String, Set<String>).self) { group in
            for host in candidates {
                group.addTask { (host, await resolve(host)) }
            }
            var values = [String: Set<String>]()
            for await (host, addresses) in group { values[host] = addresses }
            return values
        }
        try Task.checkCancellation()
        for host in candidates {
            if let answers = resolved[host], InstallHost.allowed(answers) { return (host, answers) }
        }
        throw Failure("本机证书模式 · DNS 无应答或包含非回环地址。请检查网络、DNS 与代理直连设置后重试。未请求外部清单。")
    }
}
