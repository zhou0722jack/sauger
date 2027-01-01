import Foundation

/// Closed, data-only formats. Neither labels nor identifiers are interpreted
/// as Markdown, URLs, scripts, files, actions or SwiftUI symbol names.
enum ChatVisual: Equatable {
    case chart(Plot)
    case graph(Graph)
    case prototype(Screen)

    static let guidance = """
    For requested inline visuals use fenced Markdown: chart with {"type":"bar","title":"T","labels":["A","B"],"values":[1,2]} (bar/line/pie), mermaid flowchart TD or LR with A[Label] -->|edge| B[Label] per line (use architecture fence for architecture), or prototype with {"title":"T","items":[{"type":"heading","text":"Hi"}]} (heading/text/card/input/button/toggle/image, toggle may set on:true). Plain data only, no scripts or URLs.
    """

    enum Format: String {
        case chart, mermaid, flowchart, architecture, prototype
        var name: String {
            switch self {
            case .chart: return "图表"
            case .mermaid, .flowchart: return "流程图"
            case .architecture: return "架构图"
            case .prototype: return "界面原型"
            }
        }

        func parse(_ source: String) throws -> ChatVisual {
            guard source.utf8.count <= 32_768 else { throw Failure("内容超出本机预览大小") }
            switch self {
            case .chart:
                let plot = try JSONDecoder().decode(Plot.self, from: Data(source.utf8))
                return .chart(try plot.checked())
            case .prototype:
                let screen = try JSONDecoder().decode(Screen.self, from: Data(source.utf8))
                guard valid(screen.title), (1...48).contains(screen.items.count),
                      screen.items.allSatisfy({ valid($0.text, limit: 600) }) else { throw invalid }
                return .prototype(screen)
            case .mermaid, .flowchart, .architecture:
                let lines = source.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty && !$0.hasPrefix("%%") }
                if self == .mermaid, lines.first?.split(separator: " ").first == "pie" {
                    return .chart(try Plot.pie(lines))
                }
                return .graph(try Graph(lines, architecture: self == .architecture))
            }
        }
    }

    static func format(_ language: String) -> Format? {
        Format(rawValue: language.lowercased())
    }

    private static let invalid = Failure("格式有误或超出本机预览范围")
    private static func valid(_ text: String, limit: Int = 100) -> Bool {
        text.count <= limit && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    struct Screen: Decodable, Equatable {
        struct Item: Decodable, Equatable {
            enum Kind: String, Decodable { case heading, text, card, input, button, toggle, image }
            let type: Kind
            let text: String
            let on: Bool?
        }
        let title: String
        let items: [Item]
    }

    struct Plot: Decodable, Equatable {
        enum Kind: String, Decodable { case bar, line, pie }
        let type: Kind
        let title: String?
        let labels: [String]
        let values: [Double]

        func checked() throws -> Self {
            guard title.map({ valid($0) }) ?? true, (1...64).contains(values.count),
                  labels.count == values.count, Set(labels).count == labels.count,
                  labels.allSatisfy({ valid($0, limit: 48) }),
                  values.allSatisfy({ $0.isFinite && abs($0) <= 1e15 && ($0 == 0 || abs($0) >= 1e-12) }) else {
                throw invalid
            }
            if type == .pie {
                guard values.count <= 16, values.allSatisfy({ $0 >= 0 }), values.contains(where: { $0 > 0 })
                else { throw invalid }
            }
            return self
        }

        static func pie(_ lines: [String]) throws -> Plot {
            var header = lines[0].dropFirst(3).trimmingCharacters(in: .whitespaces)
            if header.hasPrefix("showData") { header = header.dropFirst(8).trimmingCharacters(in: .whitespaces) }
            guard header.isEmpty || header.hasPrefix("title ") else { throw invalid }
            var title = header.isEmpty ? nil : String(header.dropFirst(6))
            var labels = [String](), values = [Double]()
            for line in lines.dropFirst() {
                if line.hasPrefix("title "), title == nil { title = String(line.dropFirst(6)); continue }
                guard let colon = line.lastIndex(of: ":"),
                      let value = Double(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)) else {
                    throw invalid
                }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces)
                guard name.first == "\"", name.last == "\"" else { throw invalid }
                labels.append(String(name.dropFirst().dropLast()))
                values.append(value)
            }
            return try Plot(type: .pie, title: title, labels: labels, values: values).checked()
        }
    }

    struct Graph: Equatable {
        struct Node: Equatable {
            let id: String
            var text: String
            var decision: Bool
        }
        struct Edge: Equatable {
            let from, to: Int
            let label: String?
        }
        let horizontal: Bool
        let architecture: Bool
        let nodes: [Node]
        let edges: [Edge]
        let levels: [[Int]]

        init(_ lines: [String], architecture: Bool) throws {
            self.architecture = architecture
            var statements = lines.flatMap { $0.split(separator: ";") }
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !statements.isEmpty, statements.count <= 100 else { throw invalid }
            let header = statements[0].split(whereSeparator: \.isWhitespace)
            if header.count == 2 && ["graph", "flowchart", "architecture"].contains(header[0]) {
                guard ["TD", "TB", "LR"].contains(header[1]) else { throw invalid }
                horizontal = header[1] == "LR"
                statements.removeFirst()
            } else { horizontal = false }

            var nodes = [Node](), edges = [Edge]()
            func node(_ raw: String) throws -> Int {
                let name = raw.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
                guard !name.isEmpty, name.count <= 64 else { throw invalid }
                let suffix = raw.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
                var label = String(name)
                if let first = suffix.first {
                    let pairs: [Character: Character] = ["[": "]", "(": ")", "{": "}"]
                    guard let closing = pairs[first], suffix.last == closing else { throw invalid }
                    label = String(suffix.dropFirst().dropLast())
                    if label.first == "\"", label.last == "\"" { label = String(label.dropFirst().dropLast()) }
                    guard valid(label, limit: 80) else { throw invalid }
                }
                let value = Node(id: String(name), text: label, decision: suffix.first == "{")
                if let index = nodes.firstIndex(where: { $0.id == name }) {
                    if !suffix.isEmpty { nodes[index] = value }
                    return index
                }
                guard nodes.count < 48 else { throw invalid }
                nodes.append(value)
                return nodes.count - 1
            }

            for statement in statements {
                let chain = statement.components(separatedBy: "-->")
                var previous: Int?
                for element in chain {
                    var part = element.trimmingCharacters(in: .whitespaces)
                    var label: String?
                    if previous != nil, part.first == "|" {
                        guard let end = part.dropFirst().firstIndex(of: "|") else { throw invalid }
                        let text = String(part[..<end].dropFirst())
                        guard valid(text, limit: 32) else { throw invalid }
                        label = text
                        part = part[part.index(after: end)...].trimmingCharacters(in: .whitespaces)
                    }
                    let current = try node(part)
                    if let previous {
                        guard previous != current, edges.count < 80 else { throw invalid }
                        edges.append(Edge(from: previous, to: current, label: label))
                    }
                    previous = current
                }
            }
            guard !edges.isEmpty else { throw invalid }
            self.nodes = nodes
            self.edges = edges
            // Stable topological layers. Break a cycle at its first remaining
            // node so the renderer can draw the return edge explicitly.
            var remaining = Set(nodes.indices)
            var layers = [[Int]]()
            while let first = remaining.min() {
                let targets = Set(edges.filter { remaining.contains($0.from) }.map(\.to))
                let ready = remaining.subtracting(targets).sorted()
                let layer = ready.isEmpty ? [first] : ready
                layers.append(layer)
                remaining.subtract(layer)
            }
            levels = layers
        }
    }
}
