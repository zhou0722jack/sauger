import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@MainActor protocol SkyWire: AnyObject {
    func connect(_ request: URLRequest) throws
    func read() async throws -> Object
    func send(_ event: Object) async throws
    func close()
}

private final class SkyNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor final class SkyWebSocket: SkyWire {
    private var socket: URLSessionWebSocketTask?
    private var session: URLSession?
    func connect(_ request: URLRequest) throws {
        guard socket == nil, request.url?.scheme == "wss" else { throw SkyIssue.configuration }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration:config,delegate:SkyNoRedirect(),delegateQueue:nil)
        let task = session.webSocketTask(with:request)
        task.maximumMessageSize = 2_097_152
        self.session = session
        socket = task
        task.resume()
    }

    func read() async throws -> Object {
        guard let socket else { throw CancellationError() }
        let message: URLSessionWebSocketTask.Message
        do { message = try await socket.receive() }
        catch { throw SkyRealtimeAPI.failure(status:(socket.response as? HTTPURLResponse)?.statusCode) }
        guard case .string(let text) = message, let result = try? object(text) else { throw SkyIssue.invalid }
        return result
    }

    func send(_ event: Object) async throws {
        guard let socket else { throw CancellationError() }
        try await socket.send(.string(try json(event)))
    }

    func close() {
        socket?.cancel(with:.goingAway,reason:nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
    }
}

@MainActor final class SkyRealtimeChannel {
    private let wire: SkyWire
    private let owner: SkyBinding
    private let live: () throws -> SkyBinding
    private(set) var state: SkyRealtimeState
    var output: (SkyRealtimeState.Output) throws -> Void = { _ in }
    var played: () -> Int = { 0 }
    // A missing grant must fail before even the authenticated handshake.
    var authorized: () -> Bool = { false }
    var failed: (SkyIssue) -> Void = { _ in }
    private var reading: Task<Void,Never>?
    private var writing: Task<Void,Never>?
    private var timeout: Task<Void,Never>?
    private var queue = [Object]()
    private var transmittedAudio = false

    init(owner: SkyBinding, control: Bool, wire: SkyWire, live: @escaping () throws -> SkyBinding) {
        self.wire = wire
        self.owner = owner
        self.live = live
        state = SkyRealtimeState(model:owner.connection.model,control:control)
    }

    private func check() throws {
        try Task.checkCancellation()
        guard state.phase != .closed else { throw CancellationError() }
        guard authorized() else { throw SkyIssue.microphone }
        do { try owner.check(live()) } catch { throw SkyIssue.changed }
    }

    func start() throws {
        guard reading == nil else { throw SkyIssue.invalid }
        try check()
        try wire.connect(SkyRealtimeAPI.request(owner.connection))
        watchdog()
        reading = Task { [weak self, wire] in
            do {
                while !Task.isCancelled {
                    let next = try await wire.read()
                    guard let self else { return }
                    try self.check()
                    if next["type"] as? String == "input_audio_buffer.speech_started",
                       !self.transmittedAudio { continue }
                    try self.process(self.state.receive(next,played:self.played()))
                }
            } catch { self?.fail(error) }
        }
    }

    private func watchdog() {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(25)) } catch { return }
            self?.fail(SkyIssue.offline)
        }
    }

    func append(_ data: Data) {
        perform {
            guard self.state.canCapture else { return [] }
            return [.write(try self.state.append(data))]
        }
    }
    func share(_ jpeg: Data) -> Bool {
        guard state.canShare, queue.count < 4, !jpeg.isEmpty, jpeg.count <= 1_400_000 else { return false }
        let part = ["type":"input_image","image_url":"data:image/jpeg;base64," + jpeg.base64EncodedString()]
        let item: Object = ["role":"user","type":"message","content":[part]]
        perform { [.write(["type":"conversation.item.create","item":item])] }
        return state.ready
    }
    func text(_ text: String, image: Data?, probe: Bool = false) {
        guard state.canText else { return }
        if probe {
            queue.removeAll { event in
                guard let item = event["item"] as? Object, let parts = item["content"] as? [Object] else { return false }
                return parts.first?["type"] as? String == "input_image"
            }
        }
        perform {
            guard !self.state.busy else { throw SkyIssue.stale }
            let stop = self.state.interrupt(played:self.played())
            let clear: [SkyRealtimeState.Output] = probe ? [.write(["type":"input_audio_buffer.clear"])] : []
            return stop + clear + (try self.state.text(text,image:image,probe:probe))
        }
    }
    func interrupt() { perform { self.state.interrupt(played:self.played()) } }
    func receipt(_ id: String, result: String) {
        guard state.ownsTool(id) else { return }
        perform { try self.state.receipt(id,result:result) }
    }

    private func perform(_ effects: () throws -> [SkyRealtimeState.Output]) {
        do { try check(); try process(effects()) } catch { fail(error) }
    }

    private func process(_ effects: [SkyRealtimeState.Output]) throws {
        for effect in effects {
            switch effect {
            case .discardPending:
                if queue.contains(where:{ $0["type"] as? String == "response.create" }) {
                    queue.removeAll { event in
                        if event["type"] as? String == "response.create" { return true }
                        return (event["item"] as? Object)?["type"] as? String == "message"
                    }
                    state.discardUnsentRequest()
                    timeout?.cancel()
                    try output(.discardPending)
                }
            case .write(let event):
                if event["type"] as? String == "input_audio_buffer.clear" {
                    transmittedAudio = false
                    queue.removeAll { $0["type"] as? String == "input_audio_buffer.append" }
                }
                guard queue.count < 24 else { throw SkyIssue.offline }
                queue.append(event)
                drain()
            case .began, .audio:
                watchdog()
                try output(effect)
            case .ready, .usage:
                timeout?.cancel()
                try output(effect)
            default: try output(effect)
            }
        }
    }

    private func drain() {
        guard writing == nil else { return }
        writing = Task { [weak self] in
            do {
                while let self, !self.queue.isEmpty {
                    try self.check()
                    let next = self.queue.removeFirst()
                    if next["type"] as? String == "input_audio_buffer.append" { self.transmittedAudio = true }
                    try await self.wire.send(next)
                    try self.check()
                    guard self.state.ready else { continue }
                    if let encoded = next["audio"] as? String {
                        let padding = encoded.hasSuffix("==") ? 2 : encoded.hasSuffix("=") ? 1 : 0
                        try self.output(.sent(encoded.utf8.count / 4 * 3 - padding))
                    }
                }
                self?.writing = nil
            } catch { self?.fail(error) }
        }
    }

    private func fail(_ error: Error) {
        guard state.phase != .closed else { return }
        close()
        failed(error as? SkyIssue ?? .offline)
    }

    func close() {
        state.close()
        reading?.cancel()
        writing?.cancel()
        timeout?.cancel()
        queue.removeAll()
        wire.close()
    }
}
