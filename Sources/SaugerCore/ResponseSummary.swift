import Foundation

/// Request-local display data. Never pass stream timing or synthesized metadata
/// to a subsequent model request. Only explicit summary fields are eligible.
final class ResponseSummary {
    @TaskLocal static var current: ResponseSummary?
    private var start: TimeInterval?
    private var end: TimeInterval?
    private var parts = [Int:[Int:String]]()
    private var bytes = 0
    private var compatibilityText: String?
    private let progress: (Bool)->Void

    init(progress:@escaping (Bool)->Void = { _ in }) { self.progress = progress }

    func consume(_ event:Object, uptime:TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let type = event["type"] as? String
        let item = event["item"] as? Object
        let index = event["output_index"] as? Int ?? 0
        let part = event["summary_index"] as? Int ?? 0
        switch type {
        case "response.output_item.added" where item?["type"] as? String == "reasoning":
            if start == nil { start = uptime }
            progress(true)
        case "response.output_item.done" where item?["type"] as? String == "reasoning":
            if start != nil { end = uptime }
            progress(false)
            if let item, let text = Self.publicText(item) {
                parts[index] = [0:text]
            }
        case "response.reasoning_summary_text.delta","response.reasoning_summary_text.done","response.reasoning_summary_part.done":
            guard bytes < 65536, parts.count < 128 else { return }
            if let delta = event["delta"] as? String {
                bytes += delta.utf8.count
                if bytes <= 65536 { parts[index,default:[:]][part,default:""] += delta }
            } else if let value = (event["text"] as? String) ?? ((event["part"] as? Object)?["text"] as? String) {
                parts[index,default:[:]][part] = String(value.prefix(16384))
            }
        default: break
        }
    }

    func acceptPublicSummary(_ value: String?) {
        if let value, !value.isEmpty { compatibilityText = String(value.prefix(16384)) }
    }

    static func publicText(_ item:Object) -> String? {
        guard item["type"] as? String == "reasoning",
              let summary = item["summary"] as? [Object] else { return nil }
        let text = summary.compactMap { part in
            part["type"] as? String == "summary_text" ? part["text"] as? String : nil
        }.joined(separator:"\n\n")
        return text.isEmpty ? nil : String(text.prefix(16384))
    }

    func finish(_ output:[Object]) -> (text:String,seconds:Int?)? {
        progress(false)
        let complete = output.compactMap(Self.publicText)
        let streamed = parts.keys.sorted().flatMap { key -> [String] in
            let group = parts[key] ?? [:]
            return group.keys.sorted().compactMap { group[$0] }
        }
        let text = (compatibilityText ?? (complete.isEmpty ? streamed : complete).joined(separator:"\n\n"))
            .trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var elapsed: Int?
        if let start, let end, end >= start { elapsed = Int((end-start).rounded()) }
        return (String(text.prefix(16384)),elapsed)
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
