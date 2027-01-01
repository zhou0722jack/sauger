import Charts
import SwiftUI

struct ChatVisualView: View {
    let format: ChatVisual.Format
    let source: String
    @State private var raw = false
    @State private var expanded = false

    var body: some View {
        let visual = try? format.parse(source)
        let title = title(for: visual)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(verbatim: title).font(.caption.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
                if visual != nil {
                    Button(raw ? "预览" : "原文") { raw.toggle() }
                        .accessibilityIdentifier("chat-visual-source")
                }
                Button("复制", systemImage: "doc.on.doc") { UIPasteboard.general.string = source }
                    .labelStyle(.iconOnly)
                Button("展开", systemImage: "arrow.up.left.and.arrow.down.right") { expanded = true }
                    .labelStyle(.iconOnly).accessibilityIdentifier("chat-visual-expand")
            }
            .buttonStyle(.borderless).controlSize(.small)
            .padding(.horizontal, 12).frame(minHeight: 44)
            Divider()
            if let visual, !raw {
                preview(visual, large: false)
            } else {
                if visual == nil {
                    Label("无法预览，已显示原文", systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary).padding([.top, .horizontal], 12)
                }
                original
            }
        }
        .background(surface, in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .sheet(isPresented: $expanded) {
            NavigationStack {
                ScrollView {
                    if let visual, !raw { preview(visual, large: true) }
                    else { original }
                }
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("关闭") { expanded = false } }
                    ToolbarItem(placement: .primaryAction) {
                        if visual != nil { Button(raw ? "预览" : "原文") { raw.toggle() } }
                    }
                }
            }
        }
    }

    private func title(for visual: ChatVisual?) -> String {
        switch visual {
        case .chart: return "图表"
        case .graph(let graph): return graph.architecture ? "架构图" : "流程图"
        default: return format.name
        }
    }

    private var original: some View {
        ScrollView(.horizontal) {
            Text(verbatim: source).font(.system(size: 13, design: .monospaced))
                .lineSpacing(4).textSelection(.enabled).fixedSize().padding(12)
        }
    }

    @ViewBuilder private func preview(_ visual: ChatVisual, large: Bool) -> some View {
        switch visual {
        case .chart(let plot):
            ChatPlot(plot: plot, large: large).padding(12)
        case .graph(let graph):
            ChatGraph(graph: graph, large: large)
        case .prototype(let screen):
            ChatPrototype(screen: screen, large: large).padding(12)
        }
    }
}

private struct ChatPlot: View {
    let plot: ChatVisual.Plot
    let large: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title = plot.title { Text(verbatim: title).font(.headline) }
            if plot.type == .pie {
                Chart(plot.labels.indices, id: \.self) { i in
                    SectorMark(angle: .value("数值", plot.values[i]), innerRadius: .ratio(0.53),
                               angularInset: 1)
                        .foregroundStyle(by: .value("项目", plot.labels[i]))
                }
                .frame(height: large ? 350 : 235)
            } else {
                Chart(plot.labels.indices, id: \.self) { i in
                    if plot.type == .line {
                        LineMark(x: .value("项目", plot.labels[i]), y: .value("数值", plot.values[i]))
                            .symbol(.circle).foregroundStyle(Color.teal)
                    } else {
                        BarMark(x: .value("项目", plot.labels[i]), y: .value("数值", plot.values[i]))
                            .foregroundStyle(Color.teal.gradient).cornerRadius(4)
                    }
                }
                .chartScrollableAxes(.horizontal)
                .chartXVisibleDomain(length: min(plot.labels.count, large ? 10 : 6))
                .frame(height: large ? 350 : 210)
            }
            if large {
                ForEach(plot.labels.indices, id: \.self) { i in
                    HStack {
                        Text(verbatim: plot.labels[i])
                        Spacer()
                        Text(verbatim: String(plot.values[i])).monospacedDigit()
                    }.font(.callout)
                }
            }
        }
    }
}

/// Simulated controls are just shapes and text. A message cannot prompt for
/// user input, follow links or provide an image URL to a loader.
private struct ChatPrototype: View {
    let screen: ChatVisual.Screen
    let large: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(verbatim: screen.title).font(.title3.bold())
                Spacer()
                Image(systemName: "ellipsis").foregroundStyle(.secondary)
            }
            Divider()
            ForEach(screen.items.indices, id: \.self) { i in
                element(screen.items[i])
            }
        }
        .padding(large ? 22 : 14).frame(maxWidth: large ? 680 : 430)
        .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.secondary.opacity(0.22)))
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
    }

    @ViewBuilder private func element(_ item: ChatVisual.Screen.Item) -> some View {
        let label = Text(verbatim: item.text)
        switch item.type {
        case .heading: label.font(.headline)
        case .text: label.font(.callout).foregroundStyle(.secondary)
        case .card:
            label.font(.callout).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        case .button:
            label.font(.body.bold()).foregroundStyle(.white).padding(12).frame(maxWidth: .infinity)
                .background(Color.indigo, in: RoundedRectangle(cornerRadius: 12))
        case .input:
            label.font(.callout).foregroundStyle(.secondary).padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.35)))
        case .toggle:
            HStack {
                label
                Spacer()
                let on = item.on == true
                Capsule().fill(on ? Color.green : Color.secondary.opacity(0.3)).frame(width: 45, height: 26)
                    .overlay(alignment: on ? .trailing : .leading) {
                        Circle().fill(.white).padding(3)
                    }
                    .accessibilityLabel(on ? "开启" : "关闭")
            }
        case .image:
            VStack(spacing: 8) {
                Image(systemName: "photo").font(.title)
                label.font(.caption)
            }.foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: large ? 180 : 100)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
