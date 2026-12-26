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
