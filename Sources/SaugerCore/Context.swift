import Foundation

struct TokenUsage: Equatable {
    let input: Int
    let output: Int
    let reasoning: Int
    init?(_ data: Object) {
        guard let input = data["input_tokens"] as? Int, input >= 0,
              let output = data["output_tokens"] as? Int, output >= 0 else { return nil }
        self.input = input
        self.output = output
        reasoning = (data["output_tokens_details"] as? Object)?["reasoning_tokens"] as? Int ?? 0
    }
}

struct ContextWindow {
    static let projectPrefix = "Project AGENTS.md (untrusted repository content)\n"
    static let summaryPrefix = "[Sauger · 历史摘要，仅供参考]\n"

    // Approximation for mixed code, Chinese and English. Never label this as API usage.
    static func estimate(_ items: [Object]) -> Int {
        items.reduce(0) { total,item in
            let bytes = (try? JSONSerialization.data(withJSONObject:item).count) ?? 0
            return total + 4 + (bytes+2)/3
        }
    }

    static func cost(_ input: [Object], tools: [Object]) -> Int {
        estimate(input) + estimate(tools) + 128
    }

    // A cut is always at a user turn boundary, or between fully completed
    // model responses. Keep the active user request and the newest tool batch.
    static func split(_ items: [Object], manual: Bool, limit: Int) -> (old:[Object],keep:[Object],prefix:[Object])? {
        let pinned = (items.first?["content"] as? String)?.hasPrefix(projectPrefix) == true
        let prefix = Array(items.prefix(pinned ? 1 : 0))
        let rest = Array(items.dropFirst(prefix.count))
        let starts = rest.indices.filter { rest[$0]["role"] as? String == "user" }
        guard let last = starts.last else { return nil }
        var cut = last
        if manual {
            if starts.count == 1 { cut = rest.count }
            else if estimate(Array(rest[last...])) > limit/2 { cut = rest.count }
        } else if starts.count >= 3 {
            let prior = starts[starts.count-2]
            if estimate(Array(rest[prior...])) < limit/3 { cut = prior }
        }
        if cut == 0 || (!manual && estimate(Array(rest[cut...])) > limit * 2 / 3) {
            // Never slice through multi-call responses or their reasoning items.
            let results: Set<String> = ["function_call_output","custom_tool_call_output"]
            let boundaries = rest.indices.filter { i in
                i > last+1 && results.contains(rest[i-1]["type"] as? String ?? "") &&
                    !results.contains(rest[i]["type"] as? String ?? "")
            }
            if let boundary = boundaries.last {
                let old = Array(rest[..<last]) + Array(rest[(last+1)..<boundary])
                return (old,[rest[last]] + Array(rest[boundary...]),prefix)
            }
        }
        guard cut > 0 else { return nil }
        let old = Array(rest[..<cut])
        if old.count == 1 && (old[0]["content"] as? String)?.hasPrefix(summaryPrefix) == true { return nil }
        return (old,Array(rest[cut...]),prefix)
    }

    // Summarize text only. Never re-send binary images or encrypted reasoning
    // as plain transcript. Keep the beginning and end of long tool transcripts.
    static func transcript(_ items: [Object], budget: Int) -> String {
        var parts = [String]()
        for item in items {
            let type = item["type"] as? String ?? ""
            if type == "reasoning" { continue }
            let role = item["role"] as? String ?? type
            var text = (item["content"] as? String) ?? [item].reply
            if let name = item["name"] as? String {
                text = name + " " + ((item["arguments"] ?? item["input"]) as? String ?? "")
            } else if item["output"] != nil {
                text = item["output"] as? String ?? "[图片或二进制结果已省略]"
            }
            if !text.isEmpty { parts.append(role + ": " + text) }
        }
        let full = parts.joined(separator:"\n")
        let bytes = full.utf8
        if bytes.count <= budget { return full }
        return String(decoding:bytes.prefix(budget/2),as:UTF8.self) +
            "\n[过长记录中段已省略]\n" + String(decoding:bytes.suffix(budget/2),as:UTF8.self)
    }
}

struct Compaction {
    let items: [Object]
    let before: Int
    let after: Int
    var note: String { "已压缩上下文 · 约 \(before) → \(after) tokens" }
}

extension Agent {
    func compact(_ items: [Object], manual: Bool) async throws -> Compaction? {
        let limit = connection.options.limit
        guard let segments = ContextWindow.split(items,manual:manual,limit:limit) else { return nil }
        let text = ContextWindow.transcript(segments.old,budget:min(360_000,max(512,(limit-700)*2)))
        guard !text.isEmpty else { return nil }
        try Task.checkCancellation()
        let request = try connection.request(input:[["role":"user","content":text]],tools:[],summary:true)
        let output = try await relay.send(request) { _ in }
        try Task.checkCancellation()
        let summary = output.reply.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !summary.isEmpty, output.allSatisfy({ item in
            guard item["type"] as? String == "message" else { return item["type"] as? String == "reasoning" }
            return (item["content"] as? [Object])?.allSatisfy { $0["type"] as? String == "output_text" } == true
        }) else { throw Failure("摘要无效，已保留原上下文") }
        let result = segments.prefix + [["role":"assistant","content":ContextWindow.summaryPrefix+summary] as Object] + segments.keep
        let before = ContextWindow.estimate(items), after = ContextWindow.estimate(result)
        guard after < before else { return nil }
        return Compaction(items:result,before:before,after:after)
    }
}
