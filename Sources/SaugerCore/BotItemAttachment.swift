import Foundation

/// Only immutable references are in items-v1. Images never get re-encoded when
/// a status changes, and caller-provided filenames are never storage paths.
struct BotItemAttachment: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case screenshot, file, report, log
        var title: String {
            switch self {
            case .screenshot: return "截图"
            case .file: return "文件"
            case .report: return "报告"
            case .log: return "脱敏日志"
            }
        }
    }

    struct Draft: Identifiable, Sendable {
        let file: ChatAttachment
        let kind: Kind
        let pages: Int
        var id: UUID { file.id }

        init(_ input: ChatAttachment, as kind: Kind, pages: Int = 0) throws {
            guard kind != .screenshot || input.kind == .image,
                  input.kind != .pdf || (1...20).contains(pages) else { throw Failure("附件类型不匹配") }
            self.pages = pages
            if kind == .log || input.name.lowercased().hasSuffix(".log") {
                guard input.kind == .text else { throw Failure("日志需为 UTF-8 文本") }
                let cleaned = BotItemAttachment.redact(String(decoding:input.data,as:UTF8.self))
                file = try ChatAttachment(name:"脱敏日志.txt",data:Data(cleaned.utf8),kind:.text)
                self.kind = .log
            } else {
                file = input
                self.kind = kind
            }
        }
    }

    let id: UUID
    let name: String
    let size: Int
    let kind: Kind
    let shareOnHandoff: Bool
    private let format: String
    private let pages: Int

    fileprivate init(_ draft: Draft, shared: Bool) {
        id = UUID()
        name = draft.file.name
        size = draft.file.size
        kind = draft.kind
        shareOnHandoff = shared
        format = draft.file.kind.rawValue
        pages = draft.pages
    }

    fileprivate func key(_ itemID: String) -> String { "item-file-" + itemID + "-" + id.uuidString }

    func load(itemID: String, store: BotStore = .shared) throws -> ChatAttachment {
        guard let format = ChatAttachment.Kind(rawValue:format),
              let data = try store.load(key(itemID),as:Data.self), data.count == size else {
            throw Failure("本机附件已丢失或损坏")
        }
        return try ChatAttachment(name:name,data:data,kind:format,pages:pages,id:id)
    }

    private static func redact(_ text: String) -> String {
        // Suppress the entire remainder of a sensitive line, including quoted
        // values, Cookie fields and Basic auth. Preview before persisting.
        NativeRunRedactor.redact(text)
            .replacingOccurrences(of:#"(?im)(authorization|cookie|token|password|passphrase|secret|api[_-]?key|session[_-]?id|access[_-]?key)["']?\s*[:=][^\r\n]*"#,
                                  with:"$1: ***",options:.regularExpression)
            .replacingOccurrences(of:#"(?i)(https?://)[^/\s@]+@"#,with:"$1***@",options:.regularExpression)
            .replacingOccurrences(of:#"(?i)[\w.+-]+@[\w.-]+\.\w+"#,with:"***",options:.regularExpression)
            .replacingOccurrences(of:#"/(?:Users|home)/[^/\s]+"#,with:"<home>",options:.regularExpression)
    }
}

extension BotItems {
    static func comment(_ item: BotItem, text: String, attachments: [BotItemAttachment.Draft],
                        shareOnHandoff: Bool = false, store: BotStore = .shared) throws -> BotItem {
        guard !attachments.isEmpty else { return try comment(item,text:text,store:store) }
        try ChatAttachment.validate(attachments.map(\.file))
        var written = [String]()
        do {
            return try mutate(item.id,revision:item.revision,store:store) { card in
                let refs = attachments.map { BotItemAttachment($0,shared:shareOnHandoff) }
                let body = text.trimmingCharacters(in:.whitespacesAndNewlines)
                try card.record(.comment,body.isEmpty ? "添加附件" : body,attachments:refs)
                for (ref,draft) in zip(refs,attachments) {
                    let key = ref.key(card.id)
                    try store.save(draft.file.data,for:key)
                    written.append(key)
                }
            }
        } catch {
            for key in written { try? store.remove(key) }
            throw error
        }
    }
}
