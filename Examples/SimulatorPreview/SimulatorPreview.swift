import SwiftUI

private extension Color {
    init(rgb: String) {
        let n = Int(rgb, radix: 16)!
        self.init(.sRGB, red: Double(n >> 16) / 255, green: Double(n >> 8 & 255) / 255,
                  blue: Double(n & 255) / 255, opacity: 1)
    }
}

private extension Outline {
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
private struct Artwork: View {
    let drawing: Drawing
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

/// Renders one device. The app receives a safe, fixed-size layout proposal.
/// Use the background builder to paint edge to edge underneath the system bars.
/// Example: SimulatorPreview(.iPhone) { MyAppRootView() }
struct SimulatorPreview<Content: View, Background: View>: View {
    private let device: Device
    private let content: Content
    private let background: Background

    init(_ device: Device, @ViewBuilder background: () -> Background, @ViewBuilder content: () -> Content) {
        self.device = device
        self.background = background()
        self.content = content()
    }

    init(_ device: Device, @ViewBuilder content: () -> Content) where Background == Color {
        self.init(device, background: { Color.white }, content: content)
    }

    private var screen: some View {
        ZStack {
            background.allowsHitTesting(false)
            content
                .frame(width: device.width, height: device.height - device.top - device.bottom)
                .padding(.top, device.top)
                .padding(.bottom, device.bottom)
            Artwork(drawing: device.status)
        }
        .frame(width: device.width, height: device.height)
        .clipShape(RoundedRectangle(cornerRadius: device.corner, style: .circular))
    }

    var body: some View {
        GeometryReader { proxy in
            let scale = min(proxy.size.width / device.canvasWidth, proxy.size.height / device.canvasHeight)
            ZStack {
                Artwork(drawing: device.housing, origin: CGPoint(x: device.x, y: device.y))
                    .shadow(color: Color(rgb: "152943").opacity(0.17), radius: 14, y: 13)
                    .shadow(color: Color(rgb: "122843").opacity(0.15), radius: 3, y: 3)
                screen
            }
            .frame(width: device.canvasWidth, height: device.canvasHeight)
            .scaleEffect(scale)
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .background(Color(rgb: Device.background))
    }
}

private struct CounterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.93 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct CounterContent: View {
    let device: Device
    @State private var count = 0

    private func button(_ action: Action) -> some View {
        let reset = action == .reset
        let w = reset ? 104 : device.radius * 2
        let h = reset ? 50 : device.radius * 2
        let (x,y) = action.center(device)
        return Button {
            count = action.update(count)
        } label: {
            Color.clear
                .frame(width: w, height: h)
                .overlay {
                    Artwork(drawing: device.control(action), origin: CGPoint(x: w/2, y: h/2))
                }
                .shadow(color: .blue.opacity(reset ? 0 : 0.16), radius: 9, y: 7)
                .contentShape(RoundedRectangle(cornerRadius: h/2))
        }
        .accessibilityLabel(Text(action.label))
        .buttonStyle(CounterButtonStyle())
        .position(x: x, y: y-device.top)
    }

    var body: some View {
        ZStack {
            Text("计数器")
                .font(.system(size: device.titleSize, weight: .semibold))
                .tracking(1.5)
                .position(x: device.width/2, y: device.titleY-device.top)
            Text(verbatim: String(count).replacingOccurrences(of: "-", with: "−"))
                .font(.system(size: device.numberSize, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.25)
                .frame(width: device.width * 0.84)
                .position(x: device.width/2, y: device.numberY-device.top)
            ForEach(Action.allCases, id: \.rawValue) { button($0) }
        }
        .foregroundStyle(Color(rgb: Device.ink))
    }
}

struct CounterAppPreview: View {
    let device: Device

    var body: some View {
        SimulatorPreview(device, background: { Artwork(drawing: device.seaside) }) {
            CounterContent(device: device)
        }
    }
}

struct CounterAppPreviews: PreviewProvider {
    static var previews: some View {
        CounterAppPreview(device: .iPhone)
            .previewLayout(.fixed(width: Device.iPhone.canvasWidth, height: Device.iPhone.canvasHeight))
        CounterAppPreview(device: .iPad)
            .previewLayout(.fixed(width: Device.iPad.canvasWidth, height: Device.iPad.canvasHeight))
    }
}
