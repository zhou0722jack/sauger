import SwiftUI

/// One attachment, one writer/read loop. The SwiftUI view only schedules
/// refreshes. Cancelling a view task during rotation must never cancel a
/// Shell.poll (the Linux backend treats that as stopping the process).
@MainActor
final class LinuxPTY: ObservableObject {
    let id: Int
    let model: Bool
    let screen: TerminalScreen
    private let shell: Shell
    private var pending = TerminalInput()
    private var requestedSize: (Int, Int)?
    private var pump: Task<Void, Never>?
    private var attached = true
    private var draining = false
    @Published var notice: String?
    var onExit: ((String) -> Void)?
    weak var surface: LinuxTerminalSurface?

    init(id: Int, model: Bool, shell: Shell, screen: TerminalScreen) {
        self.id = id
        self.model = model
        self.shell = shell
        self.screen = screen
    }

    func resize(columns: Int, rows: Int) {
        guard attached, !draining else { return }
        screen.resize(columns: columns, rows: rows)
        requestedSize = (screen.columns, screen.rows)
        refresh()
    }

    func key(_ key: TerminalKey) {
        send(key.sequence(application: screen.applicationCursor))
    }

    func paste(_ text: String) {
        guard text.utf8.count <= 65_536 else { notice = "粘贴内容过长，请分段粘贴"; return }
        send(TerminalInput.paste(text, bracketed: screen.bracketedPaste))
    }

    func send(_ value: String) {
        guard attached, !draining else { return }
        guard pending.enqueue(value) else { notice = "输入过长或包含空字节，未发送"; return }
        surface?.followOutput()
        refresh()
    }

    func refresh() {
        guard attached, !draining, pump == nil else { return }
        pump = Task { [weak self] in await self?.process() }
    }

    private func process() async {
        defer { pump = nil }
        do {
            repeat {
                guard attached else { return }
                if let (cols, rows) = requestedSize {
                    requestedSize = nil
                    try await shell.resizeLinux(id, columns: cols, rows: rows)
                }
                guard attached else { return }
                if let text = pending.next() {
                    do { try await shell.writeLinux(id, chars: text) }
                    catch {
                        // A partial write is not safe to replay.
                        pending = TerminalInput()
                        notice = error.localizedDescription
                    }
                }
                guard attached else { return }
                let result = try await shell.poll(id, chars: "", wait: 0)
                guard attached else { return }
                consume(result)
                if let code = result.exitCode {
                    detach()
                    onExit?("退出码 \(code)")
                    return
                }
                if !pending.isEmpty { try await Task.sleep(for: .milliseconds(8)) }
            } while !pending.isEmpty || requestedSize != nil
        } catch {
            guard attached else { return }
            detach()
            onExit?(error.localizedDescription)
        }
    }

    func consume(_ result: ShellResult) {
        guard !result.output.isEmpty || result.truncated else { return }
        let reply = screen.feed(result.output, truncated: result.truncated)
        if result.truncated { notice = "终端输出已截断" }
        if !reply.isEmpty && !draining { send(reply) }
        surface?.redisplay()
    }

    func drain() async {
        draining = true
        await pump?.value
        attached = false
    }

    func resume() {
        attached = true
        draining = false
        refresh()
    }

    func detach() {
        attached = false
        pending = TerminalInput()
        requestedSize = nil
    }
}
