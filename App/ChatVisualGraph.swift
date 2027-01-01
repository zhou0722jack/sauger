import SwiftUI

struct ChatGraph: View {
    let graph: ChatVisual.Graph
    let large: Bool

    var body: some View {
        let layout = Layout(graph, large: large)
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(large ? .horizontal : [.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    ForEach(graph.edges.indices, id: \.self) { i in
                        connector(graph.edges[i], layout: layout)
                    }
                    ForEach(graph.nodes.indices, id: \.self) { i in
                        node(graph.nodes[i], layout: layout)
                            .position(layout.centers[i])
                    }
                }
                .frame(width: layout.size.width, height: layout.size.height)
                .accessibilityHidden(true)
            }
            .frame(height: large ? layout.size.height : min(layout.size.height, 360))
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(graph.edges.map(description).joined(separator: "\n"))
            if large {
                Divider()
                ForEach(graph.edges.indices, id: \.self) { i in
                    Text(verbatim: description(graph.edges[i])).font(.callout)
                        .padding(.horizontal).textSelection(.enabled)
                }
            }
        }.padding(.vertical, 6)
    }

    private func description(_ edge: ChatVisual.Graph.Edge) -> String {
        graph.nodes[edge.from].text + (edge.label.map { " — \($0)" } ?? "") + " → " + graph.nodes[edge.to].text
    }

    private func node(_ node: ChatVisual.Graph.Node, layout: Layout) -> some View {
        let color: Color = node.decision ? .orange : graph.architecture ? .indigo : .teal
        return HStack(spacing: 4) {
            if node.decision { Image(systemName: "questionmark.diamond") }
            else if graph.architecture { Image(systemName: "square.stack.3d.up") }
            Text(verbatim: node.text).multilineTextAlignment(.center).lineLimit(3).minimumScaleFactor(0.8)
        }
        .font(large ? .callout.weight(.medium) : .caption.weight(.medium))
        .padding(6)
        .frame(width: layout.box.width, height: layout.box.height)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
        .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(color, lineWidth: 1.3))
    }

    private func connector(_ edge: ChatVisual.Graph.Edge, layout: Layout) -> some View {
        let points = layout.route(edge)
        let end = points[points.count - 1]
        let prior = points[points.count - 2]
        let angle = atan2(end.y - prior.y, end.x - prior.x)
        let mid = points.count / 2
        let labelPoint = CGPoint(x: (points[mid - 1].x + points[mid].x) / 2,
                                 y: (points[mid - 1].y + points[mid].y) / 2)
        return ZStack(alignment: .topLeading) {
            Path { path in
                path.addLines(points)
                for turn in [-0.48, 0.48] {
                    path.move(to: end)
                    path.addLine(to: CGPoint(x: end.x - 8 * cos(angle + turn),
                                            y: end.y - 8 * sin(angle + turn)))
                }
            }
            .stroke(Color.secondary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            if let label = edge.label {
                Text(verbatim: label).font(large ? .caption : .caption2).lineLimit(2)
                    .multilineTextAlignment(.center).padding(3).frame(maxWidth: large ? 85 : 56)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                    .position(labelPoint)
            }
        }
    }

    private struct Layout {
        let size: CGSize
        let box: CGSize
        let centers: [CGPoint]
        let horizontal: Bool

        init(_ graph: ChatVisual.Graph, large: Bool) {
            horizontal = graph.horizontal
            box = large ? CGSize(width: 178, height: 84) : CGSize(width: 114, height: 60)
            let spread = CGFloat(graph.levels.map(\.count).max() ?? 1)
            let depth = CGFloat(graph.levels.count)
            let along = (horizontal ? box.width : box.height) + (large ? 95 : 66)
            let across = (horizontal ? box.height : box.width) + 28
            let width = spread * across + 32
            let height = depth * along
            size = horizontal ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
            var points = Array(repeating: CGPoint.zero, count: graph.nodes.count)
            for (i, level) in graph.levels.enumerated() {
                for (j, index) in level.enumerated() {
                    let a = (CGFloat(i) + 0.5) * along
                    let b = width / 2 + (CGFloat(j) - (CGFloat(level.count) - 1) / 2) * across
                    points[index] = horizontal ? CGPoint(x: a, y: b) : CGPoint(x: b, y: a)
                }
            }
            centers = points
        }

        // Adjacent ranks join across the gap. Loopbacks and long edges
        // go around the outside, keeping them out of intervening nodes.
        func route(_ edge: ChatVisual.Graph.Edge) -> [CGPoint] {
            let a = centers[edge.from], b = centers[edge.to]
            let x1 = horizontal ? a.y : a.x, x2 = horizontal ? b.y : b.x
            let y1 = horizontal ? a.x : a.y, y2 = horizontal ? b.x : b.y
            let half = (horizontal ? box.width : box.height) / 2
            let direction: CGFloat = y2 > y1 ? 1 : -1
            let from = y1 + direction * half, to = y2 - direction * half
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                horizontal ? CGPoint(x: y, y: x) : CGPoint(x: x, y: y)
            }
            if direction > 0 && to - from < 100 {
                let mid = (from + to) / 2
                return [point(x1, from), point(x1, mid), point(x2, mid), point(x2, to)]
            }
            let side: CGFloat = direction < 0 ? 16 : (horizontal ? size.height : size.width) - 16
            let near = from + 16 * direction, far = to - 16 * direction
            return [point(x1, from), point(x1, near), point(side, near),
                    point(side, far), point(x2, far), point(x2, to)]
        }
    }
}
