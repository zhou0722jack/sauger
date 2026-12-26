import SwiftUI

/// A small continuous-line mark that stays crisp at sidebar scale.
struct ModelEmblem: View {
    var body: some View {
        Canvas { context,size in
            let d = min(size.width,size.height)
            context.translateBy(x:size.width/2,y:size.height/2)
            context.scaleBy(x:d/24,y:d/24)
            var line = Path()
            line.move(to:CGPoint(x:-4.9,y:2.8))
            line.addLine(to:CGPoint(x:-4.9,y:-5.1))
            line.addCurve(to:CGPoint(x:5.15,y:-7.4),control1:CGPoint(x:-4.9,y:-11.6),control2:CGPoint(x:2.45,y:-13.1))
            line.move(to:CGPoint(x:-4.9,y:-2.82))
            line.addLine(to:CGPoint(x:1.25,y:-6.37))
            for _ in 0..<6 {
                context.stroke(line,with:.foreground,style:StrokeStyle(lineWidth:1.38,lineCap:.round,lineJoin:.round))
                context.rotate(by:.degrees(60))
            }
        }.accessibilityHidden(true)
    }
}

/// Crisp vector glyph for the model family of a conversation or worktree.
struct ModelFamilyIcon: View {
    let modelID: String
    var accented: Bool = true

    private var family: ModelIconFamily {
        ModelIconFamily.classify(modelID)
    }

    var body: some View {
        Group {
            switch family {
            case .openai:
                ModelEmblem()
                    .foregroundStyle(accented ? Color(white: 0.22) : muted)
            case .gemini:
                GeminiArchMark(accented: accented)
            case .claude:
                ClaudeBurstMark()
                    .foregroundStyle(accented ? Color(red: 0.78, green: 0.42, blue: 0.24) : muted)
            case .deepseek:
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accented ? Color(red: 0.20, green: 0.43, blue: 0.84) : muted)
            case .qwen:
                Image(systemName: "sparkles")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accented ? Color(red: 0.44, green: 0.30, blue: 0.80) : muted)
            case .generic:
                ModelEmblem()
                    .foregroundStyle(muted)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct GeminiArchMark: View {
    let accented: Bool

    var body: some View {
        Canvas { context, size in
            let d = min(size.width, size.height)
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: d / 24, y: d / 24)
            var arch = Path()
            arch.move(to: CGPoint(x: -7.6, y: 8.4))
            arch.addCurve(to: CGPoint(x: -1.4, y: -8.6),
                          control1: CGPoint(x: -6.2, y: 2.0),
                          control2: CGPoint(x: -3.5, y: -5.8))
            arch.addQuadCurve(to: CGPoint(x: 1.4, y: -8.6), control: CGPoint(x: 0, y: -10.3))
            arch.addCurve(to: CGPoint(x: 7.6, y: 8.4),
                          control1: CGPoint(x: 3.5, y: -5.8),
                          control2: CGPoint(x: 6.2, y: 2.0))
            arch.addCurve(to: CGPoint(x: 3.8, y: 6.6),
                          control1: CGPoint(x: 6.1, y: 7.4),
                          control2: CGPoint(x: 4.9, y: 6.8))
            arch.addCurve(to: CGPoint(x: 0, y: 1.2),
                          control1: CGPoint(x: 2.3, y: 3.2),
                          control2: CGPoint(x: 1.2, y: 1.2))
            arch.addCurve(to: CGPoint(x: -3.8, y: 6.6),
                          control1: CGPoint(x: -1.2, y: 1.2),
                          control2: CGPoint(x: -2.3, y: 3.2))
            arch.addCurve(to: CGPoint(x: -7.6, y: 8.4),
                          control1: CGPoint(x: -4.9, y: 6.8),
                          control2: CGPoint(x: -6.1, y: 7.4))
            arch.closeSubpath()

            if accented {
                let gradient = Gradient(colors: [
                    Color(red: 0.24, green: 0.52, blue: 0.96),
                    Color(red: 0.56, green: 0.36, blue: 0.88),
                    Color(red: 0.91, green: 0.38, blue: 0.35),
                    Color(red: 0.95, green: 0.67, blue: 0.18)
                ])
                context.fill(arch, with: .linearGradient(
                    gradient,
                    startPoint: CGPoint(x: -8, y: 8),
                    endPoint: CGPoint(x: 8, y: -8)
                ))
            } else {
                context.fill(arch, with: .color(Color(white: 0.38)))
            }
        }
    }
}

private struct ClaudeBurstMark: View {
    var body: some View {
        Canvas { context, size in
            let d = min(size.width, size.height)
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: d / 24, y: d / 24)
            var ray = Path()
            ray.move(to: CGPoint(x: 0, y: -2.4))
            ray.addLine(to: CGPoint(x: 0, y: -9.2))
            for _ in 0..<8 {
                context.stroke(ray, with: .foreground,
                               style: StrokeStyle(lineWidth: 2.1, lineCap: .round))
                context.rotate(by: .degrees(45))
            }
        }
    }
}

/// Deterministic small square monogram badge for a project row in the sidebar.
struct ProjectMonogramBadge: View {
    let name: String

    private static let palette: [(bg: Color, fg: Color)] = [
        (Color(red: 0.56, green: 0.34, blue: 0.54), .white), // muted plum
        (Color(red: 0.25, green: 0.45, blue: 0.68), .white), // steel blue
        (Color(red: 0.16, green: 0.52, blue: 0.44), .white), // deep teal
        (Color(red: 0.66, green: 0.42, blue: 0.24), .white), // warm ochre
        (Color(red: 0.40, green: 0.37, blue: 0.68), .white), // muted indigo
        (Color(red: 0.35, green: 0.46, blue: 0.36), .white)  // sage green
    ]

    var body: some View {
        let pair = Self.palette[ProjectMonogram.paletteIndex(for: name, paletteCount: Self.palette.count)]
        Text(verbatim: ProjectMonogram.label(for: name))
            .font(.system(size: 9.5, weight: .bold, design: .rounded))
            .foregroundStyle(pair.fg)
            .minimumScaleFactor(0.75)
            .lineLimit(1)
            .frame(width: 20, height: 20)
            .background(pair.bg, in: RoundedRectangle(cornerRadius: 5.5, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Compact amber running ring shown on the trailing edge of an active worktree row.
struct WorktreeRunningRing: View {
    @State private var rotating = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.orange.opacity(0.22), lineWidth: 1.8)
            Circle()
                .trim(from: 0.08, to: 0.72)
                .stroke(Color(red: 0.85, green: 0.56, blue: 0.05),
                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                .rotationEffect(.degrees(rotating ? 360 : 0))
        }
        .frame(width: 14, height: 14)
        .onAppear {
            withAnimation(.linear(duration: 1.0).repeatForever(autoreverses: false)) {
                rotating = true
            }
        }
        .accessibilityHidden(true)
    }
}
