import SwiftUI

/// Used in both a persisted card and the interactive gate_resolve sheet.
struct BotDecisionChoices: View {
    let gate: BotGate
    @Binding var answer: String

    var body: some View {
        Text(gate.mode.title).font(.caption).foregroundStyle(.secondary)
        ForEach(gate.options,id:\.self) { option in
            let multiple = gate.mode == .multiple
            let selected = multiple ? answer.components(separatedBy:"\n").contains(option) : answer == option
            Button {
                if multiple {
                    var choices = Set(answer.components(separatedBy:"\n"))
                    if selected { choices.remove(option) } else { choices.insert(option) }
                    answer = gate.options.filter(choices.contains).joined(separator:"\n")
                } else { answer = option }
            } label: {
                HStack {
                    Image(systemName:multiple ? (selected ? "checkmark.square.fill" : "square") :
                                              (selected ? "largecircle.fill.circle" : "circle"))
                    Text(verbatim:option).multilineTextAlignment(.leading)
                    if gate.recommended == option { Text("推荐").font(.caption.bold()).foregroundStyle(mint) }
                }
            }.buttonStyle(.borderless)
        }
        if gate.mode == .free {
            TextField("输入决定",text:$answer,axis:.vertical).lineLimit(2...10)
                .accessibilityIdentifier("bot-gate-answer")
        }
    }
}
