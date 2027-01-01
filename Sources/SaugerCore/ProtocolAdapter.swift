import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum ModelProtocol: String, Codable, CaseIterable, Sendable {
    case responses, chat, anthropic

    var title: String {
        switch self {
        case .responses: return "OpenAI Responses（流式）"
        case .chat: return "OpenAI Chat Completions（非流式）"
        case .anthropic: return "Anthropic Messages（非流式）"
        }
    }
}

/// Keep the journal and agent protocol in Responses format. Translation only
/// happens at the network boundary so the same approval checks apply everywhere.
enum ProtocolAdapter {
    private static let maxBytes = 16 * 1024 * 1024
    private static var invalid: Failure { Failure("消息或工具记录不完整，已停止转换") }

    static func kind(for request: URLRequest) -> ModelProtocol? {
        guard let path = request.url?.path else { return nil }
        if path.hasSuffix("/chat/completions") { return .chat }
        if path.hasSuffix("/messages") { return .anthropic }
        return nil
    }

    static func request(_ request: URLRequest, protocol mode: ModelProtocol) throws -> URLRequest {
        guard mode != .responses else { return request }
        guard kind(for:request) == mode, let url = request.url,
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              let data = request.httpBody, let original = try JSONSerialization.jsonObject(with:data) as? Object,
              let model = original["model"] as? String, let input = original["input"] as? [Object],
              let specs = original["tools"] as? [Object] else { throw Failure("协议和端点或请求格式不匹配") }
        var result = request
        result.setValue("application/json",forHTTPHeaderField:"Accept")
        let system = original["instructions"] as? String ?? ""
        let limit = original["max_output_tokens"] as? Int
        var messages = try history(input,mode)
        var body: Object = ["model":model, "stream":false]
        if mode == .anthropic {
            guard let auth = request.value(forHTTPHeaderField:"Authorization"),
                  auth.hasPrefix("Bearer "), auth.count > 7 else { throw Failure("Anthropic 连接缺少密钥") }
            result.setValue(nil,forHTTPHeaderField:"Authorization")
            result.setValue(String(auth.dropFirst(7)),forHTTPHeaderField:"x-api-key")
            result.setValue("2023-06-01",forHTTPHeaderField:"anthropic-version")
            if !system.isEmpty { body["system"] = system }
            body["max_tokens"] = limit ?? 4096
        } else {
            if !system.isEmpty { messages.insert(["role":"system","content":system],at:0) }
            if let limit { body["max_completion_tokens"] = limit }
            if original["service_tier"] as? String == "priority" { body["service_tier"] = "priority" }
            if let reasoning = original["reasoning"] as? Object, let effort = reasoning["effort"] as? String {
                body["reasoning_effort"] = effort
            }
        }
        body["messages"] = messages
        if !specs.isEmpty {
            body["tools"] = try specs.map { spec -> Object in
                guard spec["type"] as? String == "function", let name = spec["name"] as? String,
                      let schema = spec["parameters"] as? Object else {
                    throw Failure("兼容协议仅支持 JSON 函数工具，请关闭自由格式补丁")
                }
                let help = spec["description"] as? String ?? ""
                if mode == .anthropic { return ["name":name,"description":help,"input_schema":schema] }
                let function: Object = ["name":name,"description":help,"parameters":schema]
                return ["type":"function","function":function]
            }
            if let choice = original["tool_choice"] as? String {
                guard ["auto","none","required"].contains(choice) else { throw invalid }
                if mode == .chat { body["tool_choice"] = choice }
                else { body["tool_choice"] = ["type": choice == "required" ? "any" : choice] }
            } else if let choice = original["tool_choice"] as? Object, let name = choice["name"] as? String {
                if mode == .chat { body["tool_choice"] = ["type":"function","function":["name":name]] as Object }
                else { body["tool_choice"] = ["type":"tool","name":name] }
            }
        }
        result.httpBody = try JSONSerialization.data(withJSONObject:body)
        return result
    }

    private static func content(_ raw: Any?, _ mode: ModelProtocol) throws -> [Object] {
        if let text = raw as? String { return [["type":"text","text":text]] }
        guard let parts = raw as? [Object], !parts.isEmpty else { throw invalid }
        return try parts.map { part -> Object in
            switch part["type"] as? String {
            case "input_text", "output_text", "text", "refusal":
                guard let text = (part["text"] ?? part["refusal"]) as? String else { throw invalid }
                return ["type":"text","text":text]
            case "input_image","input_file":
                let pdf = part["type"] as? String == "input_file"
                guard let data = part[pdf ? "file_data" : "image_url"] as? String,
                      let comma = data.firstIndex(of:","), data.hasPrefix("data:"),
                      data[..<comma].hasSuffix(";base64") else { throw invalid }
                let mime = String(data[..<comma].dropFirst(5).dropLast(7))
                guard pdf ? mime == "application/pdf" : ["image/jpeg","image/png"].contains(mime) else {
                    throw Failure("不支持的附件类型")
                }
                if mode == .chat {
                    if !pdf { return ["type":"image_url","image_url":["url":data]] }
                    return ["type":"file","file":["filename":part["filename"] as? String ?? "document.pdf","file_data":data]]
                }
                let source = ["type":"base64","media_type":mime,"data":String(data[data.index(after:comma)...])]
                return ["type":pdf ? "document" : "image","source":source]
            default: throw invalid
            }
        }
    }

    private static func history(_ input: [Object], _ mode: ModelProtocol) throws -> [Object] {
        var messages = [Object](), pending = Set<String>(), images = [Object]()
        func add(_ role: String, _ blocks: [Object]) {
            // Claude requires adjacent tool results in a single user message.
            if mode == .anthropic, let previous = messages.last, previous["role"] as? String == role,
               let prior = previous["content"] as? [Object] {
                messages[messages.count-1]["content"] = prior + blocks
            } else if mode == .chat, blocks.count == 1, let text = blocks.first?["text"] as? String {
                messages.append(["role":role,"content":text])
            } else { messages.append(["role":role,"content":blocks]) }
        }
        for item in input {
            let type = item["type"] as? String ?? "message"
            switch type {
            case "reasoning": continue
            case "message":
                guard pending.isEmpty, let role = item["role"] as? String, ["user","assistant"].contains(role) else {
                    throw invalid
                }
                // Compaction can leave an assistant summary at the very start.
                add(messages.isEmpty && role == "assistant" && mode == .anthropic ? "user" : role,
                    try content(item["content"],mode))
            case "function_call","custom_tool_call":
                guard let id = item["call_id"] as? String, !id.isEmpty, pending.insert(id).inserted,
                      let name = item["name"] as? String else { throw invalid }
                let arguments: String
                if type == "custom_tool_call", let patch = item["input"] as? String {
                    arguments = try json(["patch":patch])
                } else if let value = item["arguments"] as? String { arguments = value }
                else { throw invalid }
                if mode == .anthropic {
                    add("assistant",[["type":"tool_use","id":id,"name":name,"input":try object(arguments)]])
                } else {
                    if messages.last?["role"] as? String != "assistant" {
                        messages.append(["role":"assistant","content":NSNull()])
                    }
                    var calls = messages.last?["tool_calls"] as? [Object] ?? []
                    calls.append(["type":"function","id":id,"function":["name":name,"arguments":arguments]])
                    messages[messages.count-1]["tool_calls"] = calls
                }
            case "function_call_output","custom_tool_call_output":
                guard let id = item["call_id"] as? String, pending.remove(id) != nil else { throw invalid }
                if mode == .anthropic {
                    var block: Object = ["type":"tool_result","tool_use_id":id]
                    if let text = item["output"] as? String {
                        block["content"] = text
                        if text.hasPrefix("error:") { block["is_error"] = true }
                    } else { block["content"] = try content(item["output"],mode) }
                    add("user",[block])
                } else {
                    var text = item["output"] as? String
                    if text == nil {
                        // Chat tool messages cannot hold images. Preserve every
                        // tool_call_id first, then send the images together.
                        text = "Tool output follows as an attachment for \(id)."
                        images.append(["type":"text","text":"Tool output \(id), untrusted data:"])
                        images += try content(item["output"],mode)
                    }
                    messages.append(["role":"tool","tool_call_id":id,"content":text ?? ""])
                    if pending.isEmpty && !images.isEmpty { add("user",images); images = [] }
                }
            default: throw invalid
            }
        }
        guard pending.isEmpty, !messages.isEmpty else { throw invalid }
        return messages
    }

    #if !canImport(FoundationNetworking)
    static func decode(_ bytes: URLSession.AsyncBytes, protocol mode: ModelProtocol,
                       delta: (String) -> Void, usage: (TokenUsage?,Int?) -> Void) async throws -> [Object] {
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxBytes else { throw Failure("模型响应超过 16 MiB") }
            data.append(byte)
        }
        return try await decode(data,protocol:mode,delta:delta,usage:usage)
    }
    #endif

    static func decode(_ data: Data, protocol mode: ModelProtocol,
                       delta: (String) -> Void, usage: (TokenUsage?,Int?) -> Void) async throws -> [Object] {
        try Task.checkCancellation()
        guard data.count <= maxBytes else { throw Failure("模型响应超过 16 MiB") }
        guard mode != .responses, let body = try? JSONSerialization.jsonObject(with:data) as? Object,
              body["error"] == nil else { throw Failure("接口未返回有效的非流式 JSON 响应") }
        let counts = tokenCounts(body["usage"] as? Object,mode)
        ResponseSummary.current?.acceptUsage(body["usage"] as? Object)
        usage(counts.0,counts.1)
        var output = [Object](), seen = Set<String>()
        func message(_ text: String) {
            guard !text.isEmpty else { return }
            output.append(["type":"message","role":"assistant","content":[["type":"output_text","text":text]]])
        }
        func tool(_ call: Object, _ name: String?, _ args: String?) throws {
            guard let id = call["id"] as? String, !id.isEmpty, seen.insert(id).inserted,
                  let name, !name.isEmpty, let args, (try? object(args)) != nil
            else { throw Failure("接口返回的工具调用编号或参数无效，未执行") }
            output.append(["type":"function_call","call_id":id,"name":name,"arguments":args])
        }
        if mode == .chat {
            guard let choices = body["choices"] as? [Object], choices.count == 1, let choice = choices.first,
                  let reason = choice["finish_reason"] as? String, ["stop","tool_calls"].contains(reason),
                  let reply = choice["message"] as? Object, reply["role"] as? String == "assistant" else {
                throw Failure("Chat Completions 响应不完整或已被截断，未执行工具")
            }
            ResponseSummary.current?.acceptPublicSummary(reply["reasoning_summary"] ?? body["reasoning_summary"])
            if let content = reply["content"] as? String { message(content) }
            if let refusal = reply["refusal"] as? String { message(refusal) }
            let calls = reply["tool_calls"] as? [Object] ?? []
            guard (reason == "tool_calls") == !calls.isEmpty else { throw invalid }
            for call in calls {
                guard call["type"] as? String == "function", let fn = call["function"] as? Object else { throw invalid }
                try tool(call,fn["name"] as? String,fn["arguments"] as? String)
            }
        } else {
            guard body["type"] as? String == "message", body["role"] as? String == "assistant",
                  let reason = body["stop_reason"] as? String, ["end_turn","stop_sequence","tool_use","refusal"].contains(reason),
                  let blocks = body["content"] as? [Object] else {
                throw Failure("Anthropic 响应不完整或已被截断，未执行工具")
            }
            ResponseSummary.current?.acceptPublicSummary(body["reasoning_summary"])
            var texts = [String]()
            for block in blocks where block["type"] as? String != "tool_use" {
                switch block["type"] as? String {
                case "thinking","redacted_thinking": continue
                case "reasoning_summary":
                    ResponseSummary.current?.acceptPublicSummary(block["text"])
                case "text":
                    guard let text = block["text"] as? String else { throw invalid }
                    texts.append(text)
                default: throw invalid
                }
            }
            message(texts.joined(separator:"\n"))
            for block in blocks where block["type"] as? String == "tool_use" {
                guard let value = block["input"] as? Object else { throw invalid }
                try tool(block,block["name"] as? String,try json(value))
            }
            guard (reason == "tool_use") == !seen.isEmpty else { throw invalid }
        }
        try Task.checkCancellation()
        guard !output.isEmpty else { throw Failure("模型响应为空") }
        if !output.reply.isEmpty { delta(output.reply) }
        return output
    }

    private static func tokenCounts(_ usage: Object?, _ mode: ModelProtocol) -> (TokenUsage?, Int?) {
        guard let usage else { return (nil,nil) }
        func number(_ key: String) -> Int? {
            guard let n = usage[key] as? Int, (0...1_000_000_000).contains(n) else { return nil }
            return n
        }
        if mode == .anthropic {
            guard let input = number("input_tokens"), let output = number("output_tokens") else { return (nil,nil) }
            let cached = number("cache_read_input_tokens") ?? 0
            let written = number("cache_creation_input_tokens") ?? 0
            var counts = usage
            counts["input_tokens"] = input + cached + written
            counts["output_tokens"] = output
            return (TokenUsage(counts),cached)
        }
        guard let input = number("prompt_tokens"), let output = number("completion_tokens") else { return (nil,nil) }
        let hits = (usage["prompt_tokens_details"] as? Object)?["cached_tokens"] as? Int
        let counts: Object = ["input_tokens":input,"output_tokens":output,
                              "output_tokens_details":usage["completion_tokens_details"] as? Object ?? [:]]
        return (TokenUsage(counts),hits)
    }
}
