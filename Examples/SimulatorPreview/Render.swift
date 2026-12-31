// Windows / Linux command-line renderer. Compile with Design.swift and Seascape.swift.
import Foundation

private struct SVG {
    var definitions = ""
    var serial = 0

    mutating func render(_ drawing: Drawing) -> String {
        var output = ""
        for mark in drawing.marks {
            let colors = mark.paint.colors
            var color = "#" + colors[0]
            if colors.count > 1 {
                serial += 1
                let axis = mark.paint.horizontal ? "x2=\"1\" y2=\"0\"" : "x2=\"0\" y2=\"1\""
                definitions += "<linearGradient id=\"g\(serial)\" \(axis)>"
                for (i, stop) in colors.enumerated() {
                    definitions += "<stop offset=\"\(Double(i)/Double(colors.count-1))\" stop-color=\"#\(stop)\"/>"
                }
                definitions += "</linearGradient>"
                color = "url(#g\(serial))"
            }
            var style = mark.stroke == 0 ? "fill=\"\(color)\"" :
                "fill=\"none\" stroke=\"\(color)\" stroke-width=\"\(mark.stroke)\""
            if mark.opacity < 1 { style += " opacity=\"\(mark.opacity)\"" }
            switch mark.outline {
            case let .box(x,y,w,h,r):
                output += "<rect x=\"\(x)\" y=\"\(y)\" width=\"\(w)\" height=\"\(h)\" rx=\"\(r)\" \(style)/>"
            case let .oval(x,y,rx,ry):
                output += "<ellipse cx=\"\(x)\" cy=\"\(y)\" rx=\"\(rx)\" ry=\"\(ry)\" \(style)/>"
            case let .line(points), let .cubic(points):
                let command: String
                if case .line = mark.outline { command = "L" } else { command = "C" }
                let tail = points.dropFirst(2).map { String($0) }.joined(separator: " ")
                let close = mark.stroke == 0 ? "Z" : ""
                output += "<path d=\"M\(points[0]) \(points[1])\(command)\(tail)\(close)\" \(style)/>"
            case let .label(text,x,y,size,weight):
                output += "<text x=\"\(x)\" y=\"\(y)\" font-size=\"\(size)\" font-weight=\"\(weight)\" \(style)>\(text)</text>"
            }
        }
        return output
    }
}

extension Device {
    func page() -> String {
        var svg = SVG()
        let frame = svg.render(housing), landscape = svg.render(seaside), chrome = svg.render(status)
        var controls = ""
        for action in Action.allCases {
            let (cx,cy) = action.center(self)
            let filter = action == .reset ? "" : " filter=\"url(#button)\""
            let hit = action == .reset ? "<rect x=\"-52\" y=\"-25\" width=\"104\" height=\"50\" fill=\"transparent\"/>" : ""
            controls += """
            <g id="\(action.rawValue)" role="button" tabindex="0" aria-label="\(action.label)" transform="translate(\(cx) \(cy))">
              <g class="face"\(filter)>\(hit)\(svg.render(control(action)))</g>
            </g>
            """
        }
        return """
        <!doctype html>
        <html lang="zh-CN">
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>计数器</title>
        <style>
        body{margin:0;background:#\(Self.background);overflow:hidden;user-select:none}
        svg{display:block;width:100vw;height:100dvh;stroke-linecap:round;stroke-linejoin:round;
            font-family:-apple-system,BlinkMacSystemFont,'Segoe UI','Microsoft YaHei',sans-serif;
            text-anchor:middle;dominant-baseline:central}
        [role=button]{cursor:pointer;touch-action:manipulation;-webkit-tap-highlight-color:transparent}
        [role=button]:focus-visible{outline:3px solid #145ea9;outline-offset:4px}
        .face{transition:transform .12s}
        [role=button]:active .face{transform:scale(.93)}
        @media(prefers-reduced-motion:reduce){.face{transition:none}}
        </style>
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 \(canvasWidth) \(canvasHeight)">
          <defs>
            <clipPath id="screen"><rect width="\(width)" height="\(height)" rx="\(corner)"/></clipPath>
            <filter id="shade" x="-30%" width="160%" y="-30%" height="160%">
              <feDropShadow dx="0" dy="13" stdDeviation="14" flood-color="#152943" flood-opacity=".17"/>
              <feDropShadow dx="0" dy="3" stdDeviation="3" flood-color="#122843" flood-opacity=".15"/>
            </filter>
            <filter id="button" x="-50%" y="-50%" width="200%" height="220%">
              <feDropShadow dx="0" dy="7" stdDeviation="9" flood-color="#146399" flood-opacity=".18"/>
              <feDropShadow dx="0" dy="1" stdDeviation="2" flood-color="#126393" flood-opacity=".07"/>
            </filter>
            \(svg.definitions)
          </defs>
          <g transform="translate(\(x) \(y))">
            <g filter="url(#shade)">\(frame)</g>
            <g clip-path="url(#screen)">
              \(landscape)
              <g fill="#\(Self.ink)">
                <text x="\(width/2)" y="\(titleY)" font-size="\(titleSize)" font-weight="600" letter-spacing="1.5">计数器</text>
                <text id="count" aria-live="polite" x="\(width/2)" y="\(numberY)" font-size="\(numberSize)" font-weight="600">0</text>
              </g>
              \(controls)
              <g pointer-events="none">\(chrome)</g>
            </g>
          </g>
        </svg>
        <script>
        const display = document.getElementById('count');
        let value = 0;
        for (const control of document.querySelectorAll('[role=button]')) {
          function activate() {
            value = control.id === 'reset' ? 0 : value + (control.id === 'plus' ? 1 : -1);
            value = Math.max(-999999999, Math.min(999999999, value));
            display.textContent = String(value).replace('-', '−');
            display.setAttribute('font-size', \(numberSize));
            const ratio = Math.min(1, \(width*0.84) / display.getComputedTextLength());
            display.setAttribute('font-size', ratio * \(numberSize));
          }
          control.addEventListener('click', activate);
          control.addEventListener('keydown', e => {
            if (e.key === ' ' || e.key === 'Enter') { e.preventDefault(); activate(); }
          });
        }
        </script>
        </html>
        """
    }
}

@main
struct Render {
    static func main() throws {
        for device in Device.allCases {
            let file = device.rawValue + ".html"
            try device.page().write(toFile: file, atomically: true, encoding: .utf8)
            print(file)
        }
    }
}
