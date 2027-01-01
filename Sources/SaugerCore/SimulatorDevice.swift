import Foundation

// Logical screen, independent of the split size. Geometry and vector layers adapted
// from Examples/SimulatorPreview. The frame and screen share one affine transform.
struct SimulatorDevice: Equatable, Sendable {
    let pad: Bool
    let width: Double
    let height: Double
    let corner: Double
    let zoom: Double

    init(pad: Bool, landscape: Bool, custom: SimulatorCustomDevicePreset? = nil, zoom: Int = 85) {
        self.pad = custom?.isPadFamily ?? pad
        let a = custom?.widthPt ?? (pad ? 834 : 402)
        let b = custom?.heightPt ?? (pad ? 1194 : 874)
        width = landscape ? max(a,b) : min(a,b)
        height = landscape ? min(a,b) : max(a,b)
        corner = custom?.cornerRadiusPt ?? (pad ? 20 : 56)
        self.zoom = Double(min(100, max(25, zoom))) / 100
    }
    var sideways: Bool { !pad && width > height }
    var bezel: Double { pad ? 32 : 12 }
    var top: Double { pad ? 28 : (sideways ? 4 : 62) }
    var bottom: Double { pad || sideways ? 24 : 34 }
    var side: Double { sideways ? 62 : 0 }
    var x: Double { bezel + (pad ? 32 : 24) }
    var y: Double { x }
    var canvasWidth: Double { width + 2*x }
    var canvasHeight: Double { height + 2*y }
    func scale(in size: CGSize) -> Double {
        max(0, min(size.width / canvasWidth, size.height / canvasHeight) * zoom)
    }
}

/// Reserve the controls only once. At normal heights the 15% margin already fits them.
struct SimulatorLayout {
    let diameter: Double
    let spacing: Double
    let row: CGRect
    let canvas: CGRect
    let scale: Double

    init(device: SimulatorDevice, size: CGSize, bottomInset: Double) {
        let w = max(0, size.width), h = max(0, size.height - bottomInset)
        diameter = min(52, max(44, (w - 48) / 5))
        spacing = min(18, max(4, (w - diameter * 5 - 16) / 4))
        let width = diameter * 5 + spacing * 4
        row = CGRect(x: (w - width) / 2, y: max(0, h - diameter - 14), width: width, height: diameter)
        let available = max(0, row.minY - 8)
        scale = min(device.scale(in: CGSize(width: w, height: h)), available / device.canvasHeight)
        let cw = scale * device.canvasWidth, ch = scale * device.canvasHeight
        canvas = CGRect(x: (w - cw) / 2, y: (available - ch) / 2, width: cw, height: ch)
    }
}
// A small shared vector display list. Coordinates are points relative to the screen.
enum SimulatorOutline {
    case box(Double, Double, Double, Double, Double)
    case oval(Double, Double, Double, Double)
    case line([Double])
    case cubic([Double])
    case label(String, Double, Double, Double, Int)
}

struct SimulatorPaint: ExpressibleByStringLiteral {
    let colors: [String]
    let horizontal: Bool

    init(stringLiteral color: String) { self.init([color]) }
    init(_ colors: [String], horizontal: Bool = false) {
        self.colors = colors
        self.horizontal = horizontal
    }
}

struct SimulatorMark {
    let outline: SimulatorOutline
    let paint: SimulatorPaint
    let opacity: Double
    let stroke: Double
}

struct SimulatorDrawing {
    var marks: [SimulatorMark] = []

    mutating func add(_ outline: SimulatorOutline, _ paint: SimulatorPaint, _ opacity: Double = 1, stroke: Double = 0) {
        marks.append(SimulatorMark(outline: outline, paint: paint, opacity: opacity, stroke: stroke))
    }

    mutating func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double,
                      _ paint: SimulatorPaint, _ opacity: Double = 1) {
        add(.box(x, y, w, h, r), paint, opacity)
    }

    mutating func oval(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double,
                       _ paint: SimulatorPaint, _ opacity: Double = 1) {
        add(.oval(x, y, rx, ry), paint, opacity)
    }

    mutating func line(_ points: [Double], _ paint: SimulatorPaint, _ stroke: Double = 0, _ opacity: Double = 1) {
        add(.line(points), paint, opacity, stroke: stroke)
    }

    mutating func curve(_ points: [Double], _ paint: SimulatorPaint, _ stroke: Double = 0, _ opacity: Double = 1) {
        add(.cubic(points), paint, opacity, stroke: stroke)
    }
}

extension SimulatorDevice {
    var housing: SimulatorDrawing {
        var d = SimulatorDrawing()
        let w = width, h = height, b = bezel
        let metal = SimulatorPaint(["54585D","F6F7F9","A3A9AF","777C82","B8BDC2","F7F8FA","626970"])
        let rail = SimulatorPaint(["72777C","F2F2F2","B4B8BC","64696C"], horizontal: true)
        if pad {
            for i in [32.0, 87.0] { d.box(i, -b-2.8, 47, 5, 2, metal) }
            d.box(-b-2.8, 23, 5, 52, 2, rail)
        } else if sideways {
            for (x, length) in [(0.17,0.04), (0.25,0.075), (0.345,0.075)] {
                d.box(x*w, h+b-2, length*w, 5, 2.4, metal)
            }
            d.box(w*0.28, -b-3, w*0.12, 5, 2.4, metal)
        } else {
            for (y, length) in [(147.0,34.0), (216,66), (300,66)] {
                d.box(-b-3.1, y*h/874, 5, length*h/874, 2.4, rail)
            }
            d.box(w+b-2, h*0.28, 5, h*0.117, 2.4, rail)
        }
        func shell(_ inset: Double, _ paint: SimulatorPaint) {
            let t = b-inset
            d.box(-t, -t, w+2*t, h+2*t, corner+t, paint)
        }
        shell(0, "52565A")
        shell(0.7, metal)
        shell(2, SimulatorPaint(["A1A1A1","F6F6F6","A2A6A9","F5F6F8","919496"], horizontal: true))
        shell(3.4, metal)
        if !pad {
            for y in [92.0, h-95] {
                d.box(-b, y, 4.4, 4.2, 0, "686D72", 0.8)
                d.box(w+b-4.4, y, 4.4, 4.2, 0, "686D72", 0.8)
            }
            d.box(89, -b, 4, 4.5, 0, "73777D")
            d.box(w-93, h+b-4.5, 4, 4.5, 0, "73777D")
        }
        shell(4.5, "292B2D")
        shell(5.4, "050608")
        if pad {
            d.oval(w/2, -13.5, 5.4, 5.4, "181B21")
            d.oval(w/2, -13.5, 3.6, 3.6, "080913")
            d.oval(w/2+0.8, -14.2, 1.8, 1.5, "202C4A")
        } else if sideways {
            d.box(-6.1, h/2-36, 2.2, 72, 1.1, "242527")
        } else {
            d.box(w/2-36, -6.1, 72, 2.2, 1.1, "242527")
        }
        return d
    }

    var status: SimulatorDrawing {
        var d = SimulatorDrawing()
        let w = width, h = height, mid = w / 2
        let ink: SimulatorPaint = "080E16"
        if sideways {
            d.box(12, h/2-63, 37, 126, 18.5, "010102")
            d.oval(30.5, h/2-43, 7, 7, "101526")
            d.box(mid-70, h-13, 140, 5, 2.5, "0D1720")
            return d
        }
        let sy = pad ? 14.0 : 31.0
        if !pad && w < 346 {
            d.box(mid-52, 12, 104, 35, 17.5, "010102")
            d.oval(mid+35,29,5,5,"101526")
            d.add(.label("9:41", (mid-52)/2+6, sy, 13, 650), ink)
            d.box(w-(mid-52)/2-17,sy-4,21,9,3,ink)
            d.box(mid-58,h-13,116,5,2.5,ink)
            return d
        }
        d.add(.label("9:41", pad ? 36 : 68, sy, pad ? 14 : 17, 650), ink)
        if !pad {
            d.box(mid-63, 12, 126, 37, 18.5, "010102")
            d.oval(mid+43, 30.5, 7, 7, "0B0D12")
            d.oval(mid+43, 30.5, 4.9, 4.9, "090C1B")
            d.oval(mid+44.2, 29, 2.4, 1.8, "1B2442")
            d.oval(mid+41.8, 32.5, 1.7, 1, "121A36")
        }
        let battery = w - (pad ? 46 : 60)
        d.add(.box(battery, sy-6, 25, 12, 3.7), ink, 0.42, stroke: 1)
        d.box(battery+1.6, sy-4.4, 21.8, 8.8, 2.3, ink)
        d.box(battery+26.4, sy-2, 1.6, 4, 0.8, ink, 0.5)
        if pad { d.add(.label("100%", battery-25, sy, 13, 550), ink) }
        let wifi = battery - (pad ? 58 : 16)
        for i in 0...1 {
            let a = 7.4 - Double(i)*2.9, y = sy - 3 + Double(i)*3.2
            d.curve([wifi-a,y, wifi-a*0.45,y-a*0.46, wifi+a*0.45,y-a*0.46, wifi+a,y], ink, 2.4)
        }
        d.line([wifi-2.75,sy+3.3, wifi,sy+6.2, wifi+2.75,sy+3.3, wifi,sy+2.4], ink)
        if !pad {
            for i in 0...3 {
                let length = 4.2 + Double(i)*2.6
                d.box(wifi-33+Double(i)*5.1, sy+6-length, 3.7, length, 1.1, ink)
            }
        }
        let homeWidth = pad ? min(316.0, w*0.6) : 140
        d.box(mid-homeWidth/2, h-13, homeWidth, 5, 2.5, "0D1720")
        return d
    }

}
