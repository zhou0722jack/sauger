#if canImport(Darwin)
import Darwin
import Dispatch
import Foundation

/// Read-only HTTP/1.x listener. Binds IPv4 loopback explicitly, including
/// when the kernel picks an ephemeral port. One request per connection.
final class DevelopmentServer: @unchecked Sendable {
    let address: URL
    private let port: UInt16
    private let site: DevelopmentSite
    private let log: @Sendable (String) -> Void
    private let source: DispatchSourceRead
    private let lock = NSLock()
    private var stopped = false
    private var clients = Set<Int32>()
    private let workers = DispatchQueue(label:"Sauger.HTTP.assets",qos:.userInitiated,attributes:.concurrent)

    init(root: URL, folder: String = ".", port requested: UInt16 = 0,
         log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        guard requested == 0 || requested >= 1024 else { throw Failure("端口应为 1024 至 65535，0 表示自动") }
        site = try DevelopmentSite(root:root,folder:folder)
        self.log = log
        let server = Darwin.socket(AF_INET,SOCK_STREAM,0)
        guard server >= 0 else { throw Failure("无法创建本机网络连接") }
        var registered = false
        defer { if !registered { Darwin.close(server) } }
        var addr = sockaddr_in()
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        addr.sin_len = UInt8(length)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = requested.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var reuse: Int32 = 1
        var boundSize = length
        let ready = withUnsafeMutablePointer(to:&addr) { ptr in
            ptr.withMemoryRebound(to:sockaddr.self,capacity:1) { endpoint in
                setsockopt(server,SOL_SOCKET,SO_REUSEADDR,&reuse,socklen_t(MemoryLayout<Int32>.size)) == 0 &&
                Darwin.bind(server,endpoint,length) == 0 && Darwin.listen(server,12) == 0 &&
                getsockname(server,endpoint,&boundSize) == 0 && fcntl(server,F_SETFL,O_NONBLOCK) == 0
            }
        }
        guard ready, addr.sin_addr.s_addr == inet_addr("127.0.0.1") else {
            throw Failure("无法监听此端口，请改为自动或使用其他端口")
        }
        port = UInt16(bigEndian:addr.sin_port)
        address = site.address(port:port)
        source = DispatchSource.makeReadSource(fileDescriptor:server,queue:DispatchQueue(label:"Sauger.HTTP.accept"))
        source.setCancelHandler { Darwin.close(server) }
        source.setEventHandler { [weak self] in self?.acceptClients(server) }
        registered = true
        source.resume()
    }

    deinit { stop() }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        source.cancel()
        for client in clients { _ = shutdown(client,SHUT_RDWR) }
    }

    private func acceptClients(_ fd: Int32) {
        for _ in 0..<16 {
            let client = Darwin.accept(fd,nil,nil)
            guard client >= 0 else { return }
            lock.lock()
            if stopped || clients.count >= 8 {
                lock.unlock()
                Darwin.close(client)
                continue
            }
            clients.insert(client)
            lock.unlock()
            workers.async { [self] in
                defer {
                    lock.lock()
                    clients.remove(client)
                    Darwin.close(client)
                    lock.unlock()
                }
                serve(client)
            }
        }
    }

    private func serve(_ client: Int32) {
        var yes: Int32 = 1
        var timeout = timeval(tv_sec:5,tv_usec:0)
        let length = socklen_t(MemoryLayout<timeval>.size)
        guard fcntl(client,F_SETFL,0) == 0,
              setsockopt(client,SOL_SOCKET,SO_NOSIGPIPE,&yes,socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(client,SOL_SOCKET,SO_RCVTIMEO,&timeout,length) == 0,
              setsockopt(client,SOL_SOCKET,SO_SNDTIMEO,&timeout,length) == 0 else { return }
        var input = Data()
        let end = Data([13,10,13,10])
        var bytes = [UInt8](repeating:0,count:4096)
        let deadline = DispatchTime.now() + .seconds(8)
        while input.count <= DevelopmentSite.maxHeaders {
            guard DispatchTime.now() < deadline else { return }
            let read = bytes.withUnsafeMutableBytes { Darwin.recv(client,$0.baseAddress,$0.count,0) }
            guard read > 0 else { return }
            let start = max(0,input.count - 3)
            input.append(contentsOf:bytes.prefix(read))
            if input.range(of:end,in:start..<input.count) != nil { break }
        }
        let response = site.handle(input,port:port)
        log(response.message)
        response.bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let first = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count && DispatchTime.now() < deadline {
                let count = Darwin.send(client,first.advanced(by:offset),raw.count-offset,0)
                guard count > 0 else { return }
                offset += count
            }
        }
    }
}
#endif
