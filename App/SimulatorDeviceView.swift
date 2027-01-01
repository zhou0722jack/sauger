import SwiftUI

private extension Color {
    init(rgb: String) {
        let n = Int(rgb, radix: 16)!
        self.init(.sRGB, red: Double(n >> 16) / 255, green: Double(n >> 8 & 255) / 255,
                  blue: Double(n & 255) / 255, opacity: 1)
    }
}

private extension SimulatorOutline {
    var path: Path {
        switch self {
        case let .box(x, y, w, h, radius):
            return Path(roundedRect: CGRect(x: x, y: y, width: w, height: h),
                        cornerRadius: radius, style: .circular)
        case let .oval(x, y, rx, ry):
            return Path(ellipseIn: CGRect(x: x-rx, y: y-ry, width: 2*rx, height: 2*ry))
        case let .line(p), let .cubic(p):
            func point(_ i: Int) -> CGPoint { CGPoint(x: p[i], y: p[i+1]) }
            var path = Path()
            path.move(to: point(0))
            if case .line = self {
                for i in stride(from: 2, to: p.count, by: 2) { path.addLine(to: point(i)) }
            } else {
                for i in stride(from: 2, to: p.count, by: 6) {
                    path.addCurve(to: point(i+4), control1: point(i), control2: point(i+2))
                }
            }
            return path
        case .label:
            return Path()
        }
    }
}

// Canvas draws only the illustration and hardware. All app controls remain SwiftUI views.
private struct SimulatorArtwork: View {
    let drawing: SimulatorDrawing
    var origin = CGPoint.zero

    var body: some View {
        Canvas { context, _ in
            context.translateBy(x: origin.x, y: origin.y)
            for mark in drawing.marks {
                context.opacity = mark.opacity
                let colors = mark.paint.colors.map { Color(rgb: $0) }
                if case let .label(title, x, y, size, weight) = mark.outline {
                    let text = Text(verbatim: title)
                        .font(.system(size: size, weight: weight >= 600 ? .semibold : .medium))
                        .foregroundColor(colors[0])
                    context.draw(text, at: CGPoint(x: x, y: y))
                    continue
                }
                let path = mark.outline.path
                let box = path.boundingRect
                let start = CGPoint(x: box.minX, y: box.minY)
                let end = mark.paint.horizontal ? CGPoint(x: box.maxX, y: box.minY) :
                    CGPoint(x: box.minX, y: box.maxY)
                let fill: GraphicsContext.Shading = colors.count == 1 ? .color(colors[0]) :
                    .linearGradient(Gradient(colors: colors), startPoint: start, endPoint: end)
                if mark.stroke == 0 {
                    context.fill(path, with: fill)
                } else {
                    context.stroke(path, with: fill,
                                   style: StrokeStyle(lineWidth: mark.stroke, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct SimulatorDeviceView<Content: View, Controls: View>: View {
    let device: SimulatorDevice
    let native: Bool
    @ViewBuilder var content: () -> Content
    @ViewBuilder var controls: (Double) -> Controls

    var body: some View {
        GeometryReader { proxy in
            let layout = SimulatorLayout(device: device, size: proxy.size, bottomInset: proxy.safeAreaInsets.bottom)
            ZStack {
                SimulatorArtwork(drawing: device.housing, origin: CGPoint(x: device.x, y: device.y))
                    .shadow(color: Color(rgb: "152943").opacity(0.17), radius: 14, y: 13)
                    .shadow(color: Color(rgb: "122843").opacity(0.15), radius: 3, y: 3)
                ZStack {
                    Color.white
                    content()
                        .frame(width: native ? device.width : device.width - 2*device.side,
                               height: native ? device.height : device.height - device.top - device.bottom)
                        .clipped()
                        .contentShape(Rectangle())
                        .padding(.top, native ? 0 : device.top)
                        .padding(.bottom, native ? 0 : device.bottom)
                    SimulatorArtwork(drawing: device.status)
                }
                .frame(width: device.width, height: device.height)
                .clipShape(RoundedRectangle(cornerRadius: device.corner, style: .circular))
                .contentShape(RoundedRectangle(cornerRadius: device.corner, style: .circular))
                .accessibilityIdentifier(device.pad ? "simulator-device-ipad" : "simulator-device-iphone")
            }
            .frame(width: device.canvasWidth, height: device.canvasHeight)
            .scaleEffect(layout.scale)
            .position(x: layout.canvas.midX, y: layout.canvas.midY)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: layout.spacing) { controls(layout.diameter) }
                    .frame(minWidth: proxy.size.width)
            }
            .scrollDisabled(layout.row.width <= proxy.size.width)
            .scrollClipDisabled()
            .frame(width: proxy.size.width, height: layout.diameter)
            .position(x: layout.row.midX, y: layout.row.midY)
        }
        .background(Color(rgb: "F3F5F8"))
    }
}
