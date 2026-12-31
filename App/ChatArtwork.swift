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
                ChatGPTMark()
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

// ChatGPT/OpenAI vector from https://github.com/lobehub/lobe-icons/blob/master/packages/static-svg/icons/openai.svg
// The original 24×24 even-odd path is baked into Swift so both Xcode and xtool ship it.
/*
MIT License

Copyright (c) 2023 LobeHub

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/
private struct ChatGPTMark: View {
    private static let outline: Path = {
        var p = Path()
        p.move(to: CGPoint(x: 9.205000, y: 8.658000))
        p.addLine(to: CGPoint(x: 9.205000, y: 6.398000))
        p.addCurve(to: CGPoint(x: 9.443000, y: 5.970000), control1: CGPoint(x: 9.205000, y: 6.208000), control2: CGPoint(x: 9.277000, y: 6.065000))
        p.addLine(to: CGPoint(x: 13.986000, y: 3.354000))
        p.addCurve(to: CGPoint(x: 16.103000, y: 2.831000), control1: CGPoint(x: 14.605000, y: 2.997000), control2: CGPoint(x: 15.342000, y: 2.831000))
        p.addCurve(to: CGPoint(x: 20.765000, y: 7.397000), control1: CGPoint(x: 18.957000, y: 2.831000), control2: CGPoint(x: 20.765000, y: 5.043000))
        p.addCurve(to: CGPoint(x: 20.741000, y: 7.944000), control1: CGPoint(x: 20.765000, y: 7.564000), control2: CGPoint(x: 20.765000, y: 7.754000))
        p.addLine(to: CGPoint(x: 16.031000, y: 5.185000))
        p.addCurve(to: CGPoint(x: 15.175000, y: 5.185000), control1: CGPoint(x: 15.769877, y: 5.018771), control2: CGPoint(x: 15.436123, y: 5.018771))
        p.addLine(to: CGPoint(x: 9.205000, y: 8.658000))
        p.addLine(to: CGPoint(x: 9.205000, y: 8.658000))
        p.closeSubpath()
        p.move(to: CGPoint(x: 19.814000, y: 17.458000))
        p.addLine(to: CGPoint(x: 19.814000, y: 12.060000))
        p.addCurve(to: CGPoint(x: 19.385000, y: 11.323000), control1: CGPoint(x: 19.814000, y: 11.727000), control2: CGPoint(x: 19.671000, y: 11.490000))
        p.addLine(to: CGPoint(x: 13.415000, y: 7.850000))
        p.addLine(to: CGPoint(x: 15.365000, y: 6.732000))
        p.addCurve(to: CGPoint(x: 15.841000, y: 6.732000), control1: CGPoint(x: 15.509437, y: 6.636967), control2: CGPoint(x: 15.696563, y: 6.636967))
        p.addLine(to: CGPoint(x: 20.384000, y: 9.349000))
        p.addCurve(to: CGPoint(x: 22.573000, y: 13.297000), control1: CGPoint(x: 21.693000, y: 10.109000), control2: CGPoint(x: 22.573000, y: 11.727000))
        p.addCurve(to: CGPoint(x: 19.813000, y: 17.460000), control1: CGPoint(x: 22.573000, y: 15.105000), control2: CGPoint(x: 21.503000, y: 16.770000))
        p.addLine(to: CGPoint(x: 19.814000, y: 17.458000))
        p.closeSubpath()
        p.move(to: CGPoint(x: 7.802000, y: 12.703000))
        p.addLine(to: CGPoint(x: 5.852000, y: 11.561000))
        p.addCurve(to: CGPoint(x: 5.613000, y: 11.133000), control1: CGPoint(x: 5.685000, y: 11.466000), control2: CGPoint(x: 5.613000, y: 11.323000))
        p.addLine(to: CGPoint(x: 5.613000, y: 5.899000))
        p.addCurve(to: CGPoint(x: 10.204000, y: 1.427000), control1: CGPoint(x: 5.613000, y: 3.354000), control2: CGPoint(x: 7.563000, y: 1.427000))
        p.addCurve(to: CGPoint(x: 12.916000, y: 2.355000), control1: CGPoint(x: 11.204000, y: 1.427000), control2: CGPoint(x: 12.131000, y: 1.760000))
        p.addLine(to: CGPoint(x: 8.230000, y: 5.067000))
        p.addCurve(to: CGPoint(x: 7.802000, y: 5.804000), control1: CGPoint(x: 7.945000, y: 5.233000), control2: CGPoint(x: 7.802000, y: 5.471000))
        p.addLine(to: CGPoint(x: 7.802000, y: 12.702000))
        p.addLine(to: CGPoint(x: 7.802000, y: 12.703000))
        p.closeSubpath()
        p.move(to: CGPoint(x: 12.000000, y: 15.128000))
        p.addLine(to: CGPoint(x: 9.205000, y: 13.558000))
        p.addLine(to: CGPoint(x: 9.205000, y: 10.228000))
        p.addLine(to: CGPoint(x: 12.000000, y: 8.658000))
        p.addLine(to: CGPoint(x: 14.795000, y: 10.228000))
        p.addLine(to: CGPoint(x: 14.795000, y: 13.558000))
        p.addLine(to: CGPoint(x: 12.000000, y: 15.128000))
        p.closeSubpath()
        p.move(to: CGPoint(x: 13.796000, y: 22.358000))
        p.addCurve(to: CGPoint(x: 11.084000, y: 21.431000), control1: CGPoint(x: 12.796000, y: 22.358000), control2: CGPoint(x: 11.869000, y: 22.026000))
        p.addLine(to: CGPoint(x: 15.770000, y: 18.719000))
        p.addCurve(to: CGPoint(x: 16.198000, y: 17.982000), control1: CGPoint(x: 16.055000, y: 18.553000), control2: CGPoint(x: 16.198000, y: 18.315000))
        p.addLine(to: CGPoint(x: 16.198000, y: 11.084000))
        p.addLine(to: CGPoint(x: 18.172000, y: 12.226000))
        p.addCurve(to: CGPoint(x: 18.410000, y: 12.654000), control1: CGPoint(x: 18.339000, y: 12.321000), control2: CGPoint(x: 18.410000, y: 12.464000))
        p.addLine(to: CGPoint(x: 18.410000, y: 17.887000))
        p.addCurve(to: CGPoint(x: 13.796000, y: 22.359000), control1: CGPoint(x: 18.410000, y: 20.432000), control2: CGPoint(x: 16.436000, y: 22.359000))
        p.addLine(to: CGPoint(x: 13.796000, y: 22.358000))
        p.closeSubpath()
        p.move(to: CGPoint(x: 8.159000, y: 17.055000))
        p.addLine(to: CGPoint(x: 3.615000, y: 14.438000))
        p.addCurve(to: CGPoint(x: 1.427000, y: 10.490000), control1: CGPoint(x: 2.307000, y: 13.677000), control2: CGPoint(x: 1.427000, y: 12.060000))
        p.addCurve(to: CGPoint(x: 4.210000, y: 6.327000), control1: CGPoint(x: 1.420692, y: 8.665182), control2: CGPoint(x: 2.521358, y: 7.018730))
        p.addLine(to: CGPoint(x: 4.210000, y: 11.750000))
        p.addCurve(to: CGPoint(x: 4.638000, y: 12.488000), control1: CGPoint(x: 4.210000, y: 12.083000), control2: CGPoint(x: 4.353000, y: 12.321000))
        p.addLine(to: CGPoint(x: 10.585000, y: 15.937000))
        p.addLine(to: CGPoint(x: 8.635000, y: 17.055000))
        p.addCurve(to: CGPoint(x: 8.159000, y: 17.055000), control1: CGPoint(x: 8.490642, y: 17.150297), control2: CGPoint(x: 8.303358, y: 17.150297))
        p.addLine(to: CGPoint(x: 8.159000, y: 17.055000))
        p.closeSubpath()
        p.move(to: CGPoint(x: 7.897000, y: 20.955000))
        p.addCurve(to: CGPoint(x: 3.235000, y: 16.436000), control1: CGPoint(x: 5.209000, y: 20.955000), control2: CGPoint(x: 3.235000, y: 18.934000))
        p.addCurve(to: CGPoint(x: 3.282000, y: 15.866000), control1: CGPoint(x: 3.235000, y: 16.246000), control2: CGPoint(x: 3.259000, y: 16.056000))
        p.addLine(to: CGPoint(x: 7.968000, y: 18.576000))
        p.addCurve(to: CGPoint(x: 8.824000, y: 18.576000), control1: CGPoint(x: 8.254000, y: 18.743000), control2: CGPoint(x: 8.539000, y: 18.743000))
        p.addLine(to: CGPoint(x: 14.794000, y: 15.128000))
        p.addLine(to: CGPoint(x: 14.794000, y: 17.388000))
        p.addCurve(to: CGPoint(x: 14.557000, y: 17.816000), control1: CGPoint(x: 14.794000, y: 17.578000), control2: CGPoint(x: 14.724000, y: 17.721000))
        p.addLine(to: CGPoint(x: 10.014000, y: 20.432000))
        p.addCurve(to: CGPoint(x: 7.897000, y: 20.955000), control1: CGPoint(x: 9.395000, y: 20.789000), control2: CGPoint(x: 8.658000, y: 20.955000))
        p.addLine(to: CGPoint(x: 7.897000, y: 20.955000))
        p.closeSubpath()
        p.move(to: CGPoint(x: 13.796000, y: 23.785000))
        p.addCurve(to: CGPoint(x: 19.623000, y: 19.029000), control1: CGPoint(x: 16.621534, y: 23.785228), control2: CGPoint(x: 19.057133, y: 21.797291))
        p.addCurve(to: CGPoint(x: 24.000000, y: 13.296000), control1: CGPoint(x: 22.287000, y: 18.339000), control2: CGPoint(x: 24.000000, y: 15.840000))
        p.addCurve(to: CGPoint(x: 22.002000, y: 8.848000), control1: CGPoint(x: 24.000000, y: 11.631000), control2: CGPoint(x: 23.287000, y: 10.014000))
        p.addCurve(to: CGPoint(x: 22.192000, y: 7.350000), control1: CGPoint(x: 22.121000, y: 8.348000), control2: CGPoint(x: 22.192000, y: 7.849000))
        p.addCurve(to: CGPoint(x: 16.246000, y: 1.403000), control1: CGPoint(x: 22.192000, y: 3.949000), control2: CGPoint(x: 19.433000, y: 1.403000))
        p.addCurve(to: CGPoint(x: 14.366000, y: 1.713000), control1: CGPoint(x: 15.604000, y: 1.403000), control2: CGPoint(x: 14.986000, y: 1.498000))
        p.addCurve(to: CGPoint(x: 10.205000, y: 0.000000), control1: CGPoint(x: 13.255998, y: 0.620409), control2: CGPoint(x: 11.762507, y: 0.005569))
        p.addCurve(to: CGPoint(x: 4.378000, y: 4.757000), control1: CGPoint(x: 7.379160, y: -0.000131), control2: CGPoint(x: 4.943453, y: 1.988312))
        p.addCurve(to: CGPoint(x: 0.000000, y: 10.490000), control1: CGPoint(x: 1.713000, y: 5.447000), control2: CGPoint(x: 0.000000, y: 7.945000))
        p.addCurve(to: CGPoint(x: 1.998000, y: 14.938000), control1: CGPoint(x: 0.000000, y: 12.156000), control2: CGPoint(x: 0.713000, y: 13.773000))
        p.addCurve(to: CGPoint(x: 1.808000, y: 16.437000), control1: CGPoint(x: 1.879000, y: 15.438000), control2: CGPoint(x: 1.808000, y: 15.938000))
        p.addCurve(to: CGPoint(x: 7.754000, y: 22.383000), control1: CGPoint(x: 1.808000, y: 19.838000), control2: CGPoint(x: 4.567000, y: 22.383000))
        p.addCurve(to: CGPoint(x: 9.634000, y: 22.074000), control1: CGPoint(x: 8.396000, y: 22.383000), control2: CGPoint(x: 9.014000, y: 22.288000))
        p.addCurve(to: CGPoint(x: 13.796000, y: 23.787000), control1: CGPoint(x: 10.744130, y: 23.167014), control2: CGPoint(x: 12.238104, y: 23.781905))
        p.addLine(to: CGPoint(x: 13.796000, y: 23.785000))
        p.closeSubpath()
        return p
    }()

    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            context.translateBy(x: (size.width - side) / 2, y: (size.height - side) / 2)
            context.scaleBy(x: side / 24, y: side / 24)
            context.fill(Self.outline, with: .foreground, style: FillStyle(eoFill: true))
        }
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
