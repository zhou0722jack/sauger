import Foundation

extension BotGate {
    enum Mode: String, Codable, CaseIterable, Sendable {
        case single, multiple, free

        var title: String {
            switch self {
            case .single: return "单选"
            case .multiple: return "多选"
            case .free: return "自由回复"
            }
        }
    }

    // Legacy suggestions still allow arbitrary answers.
    var mode: Mode { responseMode ?? .free }

    func canonical(_ reply: String) throws -> String {
        guard mode != .free else { return reply }
        let values = reply.split(whereSeparator:\.isNewline).map { $0.trimmingCharacters(in:.whitespaces) }
        let selected = Set(values)
        guard !values.isEmpty, values.count == selected.count, selected.isSubset(of:Set(options)),
              mode == .multiple || values.count == 1 else {
            throw Failure("请按\(mode.title)要求从本题选项中作答，多选每行一项。")
        }
        return options.filter(selected.contains).joined(separator:"\n")
    }
}

extension BotGates {
    /// A deferral is local UI state. It neither clears a dependency nor grants work.
    static func deferAnswer(_ gate: BotGate, botID: String, store: BotStore = .shared) throws {
        try BotRuns(store:store).update(gate.runID) { run in
            guard run.botID == botID, let i = run.gates?.firstIndex(where:{ $0.id == gate.id && $0.pending }),
                  run.jobs.contains(where:{ $0.blockReason == gate.blockReason && $0.status == .blocked }) else {
                throw Failure("该问题已处理或等待条件已改变")
            }
            if run.gates?[i].deferredAt == nil { run.gates?[i].deferredAt = Date() }
        }
        try BotDelivery.sync(gate.runID,store:store)
    }
}
