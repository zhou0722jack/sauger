import Foundation

private struct Texture {
    var seed: UInt64 = 71
    mutating func next() -> Double {
        seed = seed &* 6364136223846793005 &+ 1
        return Double(seed >> 40) / 16777216
    }
}

extension Device {
    var seaside: Drawing {
        var d = Drawing()
        var noise = Texture()
        let w = width, h = height, sea = pad ? 456.0 : 482.0
        d.box(0, 0, w, sea+1, 0, Paint(["8CC8FC","AEDFFF","D3F1FF","F0FBFF","FFF8E5"]))

        func cloud(_ x: Double, _ y: Double, _ s: Double, _ alpha: Double) {
            let outline: [Double] = [
                -112,0, -111,-4,-102,-6,-92,-6, -90,-16,-76,-21,-66,-17,
                -65,-31,-48,-37,-37,-32, -25,-70,21,-62,25,-30,
                37,-36,53,-29,55,-18, 71,-23,81,-15,83,-9,
                94,-10,98,-5,102,-4, 110,-4,116,-2,118,0,
                69,5,-62,6,-112,0
            ]
            let points = outline.enumerated().map { ($0.offset.isMultiple(of: 2) ? x : y) + $0.element*s }
            d.curve(points, Paint(["FFFFFF","FFFDF9","E4F5FF"]), 0, alpha)
            d.oval(x-20*s,y+7*s,72*s,1.7*s,"FFFFFF",alpha*0.72)
            d.oval(x+64*s,y+4*s,76*s,1.3*s,"FFFFFF",alpha*0.65)
        }
        cloud(w*0.93, sea-282, pad ? 1.85 : 0.72, 0.52)
        cloud(w*0.01, sea-204, pad ? 1.35 : 0.68, 0.72)
        cloud(w*0.14, sea-169, pad ? 0.9 : 0.38, 0.47)
        cloud(w*0.82, sea-114, pad ? 0.83 : 0.39, 0.61)
        cloud(w*0.99, sea-93, pad ? 1.32 : 0.72, 0.8)
        if pad {
            cloud(w*0.27, sea-290, 0.48, 0.44)
            cloud(w*0.65, sea-213, 0.42, 0.45)
        }

        func gull(_ x: Double, _ y: Double, _ s: Double, _ dy: Double) {
            d.curve([x-s,y-dy, x-s*0.6,y-dy, x-s*0.25,y-1, x,y+2,
                     x+s*0.2,y-2, x+s*0.5,y-5+dy, x+s,y-5+dy], "386884", 1.55, 0.86)
        }
        gull(w*0.74, sea-249, 8.5, 1)
        gull(w*0.79, sea-259, 6, 3.5)
        gull(w*0.805, sea-239, 4.6, 2.7)
        gull(w*0.22, sea-104, 5.5, 1)
        gull(w*0.26, sea-112, 3.6, 3)

        // Far ridgelines fade to the waterline. Short, irregular facets keep the
        // shore natural at both aspect ratios.
        func ridge(_ heights: [Double], _ base: Double, _ shades: [String], _ roughness: Double) {
            var points = [0.0, base]
            let count = Int(w/3)
            for i in 0...count {
                let fraction = Double(i)/Double(count)
                let t = fraction * Double(heights.count-1)
                let j = min(heights.count-2, Int(t))
                let rise = heights[j] + (t-Double(j)) * (heights[j+1]-heights[j])
                let texture = (noise.next()-0.5)*roughness + sin(t*6)*1.7 + cos(t*10)*1.3
                points += [w*fraction, base - max(0, rise+texture)]
            }
            points += [w,base]
            d.line(points, Paint(shades))
        }
        let factor = pad ? 1.5 : 1.0
        ridge([79,69,75,58,53,37,42,33,19,26,17,31,41,34,51,63,60,77,69].map { $0*factor },
              sea, ["AED7E9","E0F1F6"], 4)
        ridge([47,52,41,30,34,22,13,4,0,0,9,18,16,24,38,44,64].map { $0*factor },
              sea, ["7FBDDB","BDDFED"], 3)
        ridge([54,38,24,20,9,1,0,0,0,0,0,0,2,9,16,32,39].map { $0*factor },
              sea, ["589ABE","93C9DF"], 3)
        d.box(0, sea, w, h-sea, 0, Paint(["62C6DF","9DDFED","CEEFF9","E4F6FE","EDF8FF"]))
        d.box(0, sea, w, 1.1, 0, "FFFFFF", 0.78)

        for _ in 0..<(pad ? 700 : 260) {
            let x = noise.next()*w, t = noise.next()
            let y = sea + pow(t, 1.7)*220
            let length = (1+t*2) * (1+noise.next()*13)
            let bright = noise.next() > 0.35
            d.oval(x, y, length, 0.3+noise.next()*0.85, bright ? "FFFFFF" : "329EC8",
                   (bright ? 0.14 : 0.08)*(1-t))
        }
        for _ in 0..<74 {
            let t = noise.next(), y = sea + t*91
            let x = w*0.475 + (noise.next()-0.5)*(pad ? 230 : 106)*(0.6+t)
            d.oval(x,y,1+noise.next()*8,0.35+noise.next()*0.8,"FFFFF7",(1-t)*0.86)
        }

        func shore(_ x: Double, _ y: Double, _ length: Double, _ rise: Double) {
            let n = Int(abs(length)/2)
            var edge = [x,y]
            for i in 0...n {
                let t = Double(i)/Double(n)
                let elevation = max(0, 1-t + sin(7*t)*0.09 + sin(16*t)*0.04)
                let top = y - elevation*rise - noise.next()*4
                let xx = x+t*length
                edge += [xx,top]
                if noise.next() > 0.44 && t < 0.86 {
                    let tree = (2+noise.next()*10)*(1-t*0.75)
                    d.line([xx-3,top+3, xx,top-tree, xx+3,top+3], "317F86")
                }
                d.oval(xx,y+noise.next()*15*(1-t),noise.next()*11,0.7,"1B798A",0.26)
            }
            edge += [x+length,y]
            d.line(edge,Paint(["287786","42978C","176383"]))
            d.oval(x,y+0.6,abs(length)*1.07,1.1,"FAFFEB",0.92)
        }
        shore(w,sea+4,-w*0.205,pad ? 42 : 24)
        shore(0,sea+10,w*0.296,pad ? 54 : 32)
        shore(0,sea+19,w*0.158,pad ? 38 : 19)
        shore(w,sea+15,-w*0.119,pad ? 32 : 18)

        let mast = pad ? w*0.667 : w*0.704, water = sea+(pad ? 65 : 56)
        let scale = pad ? 1.28 : 1.0
        func sail(_ coordinates: [Double], _ paint: Paint) {
            let points = coordinates.enumerated().map { ($0.offset.isMultiple(of: 2) ? mast : water) + scale*$0.element }
            d.line(points, paint)
        }
        for i in 1...18 {
            let v = Double(i)
            let x = mast + (noise.next()-0.45)*7
            d.oval(x,water+v*2,scale*(21-v)*noise.next(),0.8,i<4 ? "0F6E8F" : "FFFDEB",0.52-v*0.022)
            d.oval(x+6,water+v*2.2,scale*(19-v)*0.39,0.7,"F98B58",0.55-v*0.03)
        }
        sail([-0.8,-66,0.8,-66,0.8,-5,-0.8,-5],"315366")
        sail([2,-62,23,-11,2,-11],Paint(["FF6038","FF9461"]))
        sail([2,-62,8,-32,2,-11],"FFB184")
        sail([-2,-54,-2,-11,-22,-11], "FFFEF6")
        sail([-2,-54,-13,-14,-22,-11],"DFEFF3")
        sail([0,-66,10,-64,0,-61],"FF6339")
        sail([-27,-8,26,-8,17,-1,-18,-1], "164768")
        sail([-26,-8,26,-8,21,-5,-23,-5], "FFF6E5")
        d.oval(mast-6,water,38*scale,1.2,"F4FCFE",0.94)
        return d
    }
}
