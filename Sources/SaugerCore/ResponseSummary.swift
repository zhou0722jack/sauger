import Foundation

/// Request-local display data. Never pass stream timing or synthesized metadata
/// to a subsequent model request. Only explicit summary fields are eligible.
final class ResponseSummary {
    @TaskLocal static var current: ResponseSummary?
    private var active = Set<Int>()
    private var start: TimeInterval?
    private var duration: TimeInterval?
    private var tokens: Int?
    private var parts = [Int:[Int:String]]()
    private var bytes = 0
    private var lastPreview: TimeInterval?
    var preview: ((String)->Void)?
    private let progress: (Bool)->Void

    init(progress:@escaping (Bool)->Void = { _ in }) { self.progress = progress }

    func consume(_ event:Object, uptime:TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let item = event["item"] as? Object
        let index = event["output_index"] as? Int ?? 0
        let part = event["summary_index"] as? Int ?? 0
        switch event["type"] as? String {
        case "response.output_item.added" where item?["type"] as? String == "reasoning":
            if active.isEmpty { start = uptime; progress(true) }
            active.insert(index)
            return
        case "response.output_item.done" where item?["type"] as? String == "reasoning":
            // Count the union of paired event intervals, excluding inter-item gaps.
            if active.remove(index) != nil, active.isEmpty, let start {
                if uptime >= start { duration = (duration ?? 0) + uptime - start }
                self.start = nil
                progress(false)
            }
            if let item, let text = Self.publicText(item) { replace(index,text) }
        case "response.reasoning_summary_text.delta":
            guard let delta = event["delta"] as? String, !delta.isEmpty,
                  bytes + delta.utf8.count <= 65536 else { return }
            bytes += delta.utf8.count
            parts[index,default:[:]][part,default:""] += delta
            if let lastPreview, uptime - lastPreview < 0.1 { return }
        case "response.reasoning_summary_text.done":
            guard let text = event["text"] as? String else { return }
            set(index,part,text)
        case "response.reasoning_summary_part.added","response.reasoning_summary_part.done":
            guard let block = event["part"] as? Object, block["type"] as? String == "summary_text",
                  let text = block["text"] as? String else { return }
            set(index,part,text)
        case "response.completed":
            if let response = event["response"] as? Object {
                acceptUsage(response["usage"] as? Object)
                acceptPublicSummary(response["reasoning_summary"])
            }
            return
        default: return
        }
        lastPreview = uptime
        if let preview, !parts.isEmpty {
            let text = joined()
            if !text.isEmpty { preview(text) }
        }
    }

    private func set(_ index:Int,_ part:Int,_ value:String) {
        let text = String(value.prefix(16384))
        guard !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return }
        let size = bytes - (parts[index]?[part]?.utf8.count ?? 0) + text.utf8.count
        guard size <= 65536 else { return }
        bytes = size
        parts[index,default:[:]][part] = text
    }

    private func replace(_ index:Int,_ text:String) {
        if let previous = parts.removeValue(forKey:index) {
            for part in previous.values { bytes -= part.utf8.count }
        }
        set(index,0,text)
    }

    func acceptUsage(_ usage:Object?) {
        guard let usage else { return }
        let details = (usage["output_tokens_details"] ?? usage["completion_tokens_details"]) as? Object
        let output = (usage["output_tokens"] ?? usage["completion_tokens"]) as? Int
        guard let number = (details?["reasoning_tokens"] ?? usage["reasoning_tokens"]) as? NSNumber,
              String(cString:number.objCType) != "c", let count = number as? Int,
              count > 0, count <= min(output ?? 1_000_000_000,1_000_000_000) else { return }
        tokens = count
    }

    func acceptPublicSummary(_ value:Any?) {
        if let text = value as? String { set(0,0,text) }
        else if let blocks = value as? [Object] {
            for (i,block) in blocks.enumerated() where block["type"] as? String == "summary_text" {
                if let text = block["text"] as? String { set(0,i,text) }
            }
        }
    }

    static func publicText(_ item:Object) -> String? {
        guard item["type"] as? String == "reasoning",
              let summary = item["summary"] as? [Object] else { return nil }
        let text = summary.compactMap { part in
            part["type"] as? String == "summary_text" ? part["text"] as? String : nil
        }.joined(separator:"\n\n").trimmingCharacters(in:.whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(16384))
    }

    private func joined() -> String {
        let text = parts.keys.sorted().flatMap { key -> [String] in
            let group = parts[key] ?? [:]
            return group.keys.sorted().compactMap { group[$0] }
        }.joined(separator:"\n\n").trimmingCharacters(in:.whitespacesAndNewlines)
        return String(text.prefix(16384))
    }

    func finish(_ output:[Object]) -> (text:String,seconds:Int?,tokens:Int?)? {
        if !active.isEmpty { progress(false); active.removeAll() }
        for (index,item) in output.enumerated() {
            if let text = Self.publicText(item) { replace(index,text) }
        }
        let text = joined()
        guard !text.isEmpty || duration != nil || tokens != nil else { return nil }
        return (text,duration.map { Int($0) },tokens)
    }
}

struct UnsupportedSummary: Error {
    static func matches(_ response:Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with:response) as? Object,
              let error = json["error"] as? Object else { return false }
        if (error["param"] as? String) == "reasoning.summary" { return true }
        let text = (error["message"] as? String)?.lowercased() ?? ""
        return text.contains("reasoning.summary") &&
            ["not supported","unsupported","not allowed","unknown","unrecognized","不支持"].contains { text.contains($0) }
    }
}
