import Foundation

enum Device: String, CaseIterable {
    case iPhone, iPad

    var pad: Bool { self == .iPad }
    var width: Double { pad ? 1194 : 402 }
    var height: Double { pad ? 834 : 874 }
    var bezel: Double { pad ? 32 : 12 }
    var corner: Double { pad ? 20 : 56 }
    var top: Double { pad ? 26 : 62 }
    var bottom: Double { pad ? 24 : 34 }
    var canvasWidth: Double { pad ? 1410 : 528 }
    var canvasHeight: Double { pad ? 1044 : 988 }
    var x: Double { (canvasWidth - width) / 2 }
    var y: Double { (canvasHeight - height) / 2 }
    var titleY: Double { pad ? 156 : 179 }
    var titleSize: Double { pad ? 28 : 23 }
    var numberY: Double { pad ? 274 : 300 }
    var numberSize: Double { pad ? 190 : 164 }
    var controlsY: Double { pad ? 623 : 653 }
    var radius: Double { pad ? 50 : 44 }
    var spread: Double { pad ? 93 : 75 }
    var resetY: Double { pad ? 738 : 765 }
    var resetSize: Double { pad ? 20 : 17 }
    static let background = "F3F5F8"
    static let ink = "103455"
    static let accent = "096CE7"
}

enum Action: String, CaseIterable {
    case minus, plus, reset

    var label: String {
        switch self {
        case .minus: "减一"
        case .plus: "加一"
        case .reset: "重置"
        }
    }

    func center(_ device: Device) -> (Double, Double) {
        let offset = self == .minus ? -device.spread : self == .plus ? device.spread : 0
        return (device.width / 2 + offset, self == .reset ? device.resetY : device.controlsY)
    }

    func update(_ value: Int) -> Int {
        switch self {
        case .minus: max(value - 1, -999_999_999)
        case .plus: min(value + 1, 999_999_999)
        case .reset: 0
        }
    }
}

// A small shared vector display list. Coordinates are points relative to the screen.
enum Outline {
    case box(Double, Double, Double, Double, Double)
    case oval(Double, Double, Double, Double)
    case line([Double])
    case cubic([Double])
    case label(String, Double, Double, Double, Int)
}

struct Paint: ExpressibleByStringLiteral {
    let colors: [String]
    let horizontal: Bool

    init(stringLiteral color: String) { self.init([color]) }
    init(_ colors: [String], horizontal: Bool = false) {
        self.colors = colors
        self.horizontal = horizontal
    }
}

struct Mark {
    let outline: Outline
    let paint: Paint
    let opacity: Double
    let stroke: Double
}

struct Drawing {
    var marks: [Mark] = []

    mutating func add(_ outline: Outline, _ paint: Paint, _ opacity: Double = 1, stroke: Double = 0) {
        marks.append(Mark(outline: outline, paint: paint, opacity: opacity, stroke: stroke))
    }

    mutating func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double,
                      _ paint: Paint, _ opacity: Double = 1) {
        add(.box(x, y, w, h, r), paint, opacity)
    }

    mutating func oval(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double,
                       _ paint: Paint, _ opacity: Double = 1) {
        add(.oval(x, y, rx, ry), paint, opacity)
    }

    mutating func line(_ points: [Double], _ paint: Paint, _ stroke: Double = 0, _ opacity: Double = 1) {
        add(.line(points), paint, opacity, stroke: stroke)
    }

    mutating func curve(_ points: [Double], _ paint: Paint, _ stroke: Double = 0, _ opacity: Double = 1) {
        add(.cubic(points), paint, opacity, stroke: stroke)
    }
}

extension Device {
    var housing: Drawing {
        var d = Drawing()
        let w = width, h = height, b = bezel
        let metal = Paint(["54585D","F6F7F9","A3A9AF","777C82","B8BDC2","F7F8FA","626970"])
        let rail = Paint(["72777C","F2F2F2","B4B8BC","64696C"], horizontal: true)
        if pad {
            for i in [32.0, 87.0] { d.box(i, -b-2.8, 47, 5, 2, metal) }
            d.box(-b-2.8, 23, 5, 52, 2, rail)
        } else {
            for (y, length) in [(147.0,34.0), (216,66), (300,66)] {
                d.box(-b-3.1, y, 5, length, 2.4, rail)
            }
            d.box(w+b-2, 245, 5, 102, 2.4, rail)
        }
        func shell(_ inset: Double, _ paint: Paint) {
            let t = b-inset
            d.box(-t, -t, w+2*t, h+2*t, corner+t, paint)
        }
        shell(0, "52565A")
        shell(0.7, metal)
        shell(2, Paint(["A1A1A1","F6F6F6","A2A6A9","F5F6F8","919496"], horizontal: true))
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
        } else {
            d.box(w/2-36, -6.1, 72, 2.2, 1.1, "242527")
        }
        return d
    }

    var status: Drawing {
        var d = Drawing()
        let w = width, h = height, mid = w / 2
        let ink: Paint = "080E16"
        let sy = pad ? 14.0 : 31.0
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
        let homeWidth = pad ? 316.0 : 140
        d.box(mid-homeWidth/2, h-13, homeWidth, 5, 2.5, "0D1720")
        return d
    }

    func control(_ action: Action) -> Drawing {
        var d = Drawing()
        let r = radius
        if action == .reset {
            let x = pad ? -28.0 : -24, y = 0.0
            let ink: Paint = "245576"
            d.curve([x-7,y-3, x-5,y-10, x+7,y-9, x+7,y, x+7,y+8.8, x-4,y+10, x-7,y+3], ink, 1.9)
            d.line([x-7,y-8, x-7,y-3, x-2,y-3], ink, 1.9)
            d.add(.label(action.label, 12, 0, resetSize, 550), ink)
        } else {
            let plus = action == .plus
            d.oval(0, 0, r, r, plus ? Paint(["1984FF","0561D9"]) : Paint(["FFFFFF","F6FCFF"]))
            d.add(.oval(0, 0, r-0.6, r-0.6), "FFFFFF", plus ? 0.2 : 0.95, stroke: 1)
            let size = r * 0.33
            d.line([-size,0, size,0], plus ? "FFFFFF" : "135688", 4.4)
            if plus { d.line([0,-size, 0,size], "FFFFFF", 4.4) }
        }
        return d
    }
}
