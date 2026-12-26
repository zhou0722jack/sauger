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

struct AssistantPortrait: View {
    var body: some View {
        Canvas { ctx,size in
            ctx.scaleBy(x:size.width/48,y:size.height/48)
            func oval(_ x:CGFloat,_ y:CGFloat,_ w:CGFloat,_ h:CGFloat,_ color:Color) {
                ctx.fill(Path(ellipseIn:CGRect(x:x,y:y,width:w,height:h)),with:.color(color))
            }
            let chestnut = Color(red:0.41,green:0.255,blue:0.185)
            let cream = Color(red:1,green:0.938,blue:0.815)
            let coffee = Color(red:0.22,green:0.14,blue:0.105)
            oval(1,1,46,46,Color(red:0.78,green:0.898,blue:0.98))
            oval(4,12,12,13,chestnut)
            oval(32,9,11,13,chestnut)
            oval(3,8,41,38,chestnut)
            oval(6,18,21,20,cream)
            oval(21,16,21,20,cream)
            oval(14,24,22,14,cream)
            oval(12,23,4,5,coffee)
            oval(32,21,4,5,coffee)
            oval(20,27,7,4,coffee)
            oval(6,34,15,11,chestnut)
            oval(24,33,16,12,chestnut)
            oval(16,41,13,6,cream)
        }.clipShape(Circle()).accessibilityHidden(true)
    }
}
