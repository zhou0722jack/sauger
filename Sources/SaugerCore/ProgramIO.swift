import Foundation
#if canImport(DeviceShell)
import DeviceShell
#endif

struct ProgramDelta {
    let edits: [Workspace.Change]
    let summary: String

    init(files: [String:String], changes: [String:String], workspace: Workspace, folder: String) throws {
        guard changes.count <= 32 else { throw Failure("程序修改的文件超过 32 个") }
        var edits = [Workspace.Change](), seen = Set<String>(), total = 0
        var lines = [String]()
        for key in changes.keys.sorted() {
            guard let value = changes[key], value.utf8.count <= 1_048_576, !value.contains("\0"),
                  !key.components(separatedBy:"/").contains(where: { $0.hasPrefix(".") || $0.isEmpty }),
                  !key.contains(where:{ $0.isNewline }), seen.insert(key.lowercased()).inserted
            else { throw Failure("程序写入路径或内容不合法") }
            let name = folder == "." ? key : folder + "/" + key
            let file = try workspace.url(name)
            let old = files[key]
            if old == nil && FileManager.default.fileExists(atPath:file.path) {
                throw Failure("禁止覆盖快照以外的文件 \(name)")
            }
            total += value.utf8.count
            guard total <= 4_194_304 else { throw Failure("写入内容超过 4 MiB") }
            edits.append(.init(path:name,before:old,after:value))
            lines.append("\(old == nil ? "新增" : "修改")  \(name)  ·  \(value.utf8.count) B\n" +
                         String(value.prefix(1200)) + (value.count > 1200 ? "\n[仅预览前 1200 字]" : ""))
        }
        self.edits = edits
        summary = lines.joined(separator:"\n\n")
    }
}

actor ProgramIO {
    private var id: UInt64?
    private var cursor = 0
    private var waiting = false
    private var stopped = false
    private var pending: (String,CheckedContinuation<Bool,Never>)?
    private let confirm: ((String) async -> Bool)?
    private var buffered = ""
    private var stream = true
    private var last = ContinuousClock.now

    init(confirm: ((String) async -> Bool)? = nil) { self.confirm = confirm }
    var writable: Bool { confirm != nil }
    func start(_ token: UInt64) {
        id = token
        cursor = 0
        waiting = false
        buffered = ""
        last = .now.advanced(by:.seconds(-1))
    }
    func setStreaming(_ allowed: Bool) { stream = allowed }
    func finish(_ output: String) -> String {
        id = nil
        waiting = false
        let tail = String(decoding:output.utf8.dropFirst(cursor),as:UTF8.self)
        cursor = 0
        return tail
    }
    func approve(_ summary: String) async -> Bool {
        guard confirm != nil, !stopped, !Task.isCancelled else { return false }
        return await withCheckedContinuation { pending = (summary,$0) }
    }
    func stop() {
        stopped = true
        if let item = pending { pending = nil; item.1.resume(returning:false) }
        #if SAUGER_WASI
        if let id { sg_runtime_cancel(id) }
        #endif
    }

    // Only ask for a write while the owning UI/tool is actively polling.
    // Never present a second approval sheet from a detached runtime.
    func poll(_ chars: String = "") async throws -> (output:String,waiting:Bool,consumed:Bool) {
        if let item = pending {
            pending = nil
            let allowed = await confirm?(item.0) ?? false
            item.1.resume(returning:allowed && !stopped && !Task.isCancelled)
        }
        #if SAUGER_WASI
        guard let id, !stopped else { return ("",false,false) }
        if !chars.isEmpty {
            guard chars.utf8.count <= 65536, !chars.contains("\0"), buffered.utf8.count+chars.utf8.count<=65536 else {
                throw Failure("程序输入过长")
            }
            buffered += chars
        }
        if !chars.isEmpty || ContinuousClock.now >= last.advanced(by:.milliseconds(100)) {
            last = .now
            if let raw = sg_runtime_poll(id) {
                defer { sg_runtime_free(raw) }
                struct Snapshot: Decodable { let Waiting: Bool; let Output: String }
                let snapshot = try JSONDecoder().decode(Snapshot.self,from:Data(String(cString:raw).utf8))
                waiting = snapshot.Waiting
                if waiting && !buffered.isEmpty {
                    let input = buffered == "\u{4}" ? "" : buffered
                    if sg_runtime_input(id,input) == 0 { buffered = ""; waiting = false }
                }
                if stream && snapshot.Output.utf8.count > cursor {
                    let delta = String(decoding:snapshot.Output.utf8.dropFirst(cursor),as:UTF8.self)
                    cursor = snapshot.Output.utf8.count
                    return (delta,waiting,true)
                }
            } else { waiting = false }
        }
        return ("",waiting,true)
        #else
        return ("",false,false)
        #endif
    }
}

extension ProgramRequest {
    func execute(io: ProgramIO?, workspace: Workspace, folder: String) async throws -> CommandOutput {
        var request = self
        if io == nil { request.interactive = false }
        request.writable = await io?.writable ?? false
        let response = try await request.perform(io:io)
        var output = await io?.finish(response.Output) ?? response.Output
        try Task.checkCancellation()
        if response.Code == 0, let changes = response.Changes, !changes.isEmpty {
            let delta = try ProgramDelta(files:files,changes:changes,workspace:workspace,folder:folder)
            guard let io, await io.approve("程序写入 · \(delta.edits.count) 个文件\n\n" + delta.summary) else {
                return CommandOutput(output + "\n[未保存程序生成的文件]\n",1)
            }
            try Task.checkCancellation()
            try workspace.commit(delta.edits)
            output += "\n[已保存] " + delta.edits.map(\.path).joined(separator:", ") + "\n"
        }
        return CommandOutput(output,response.Code)
    }
}
