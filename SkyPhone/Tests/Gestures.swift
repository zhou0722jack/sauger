import Foundation
import CellUse
import DeviceHubCore

/// Offline integration exercise. Uses the upstream delivery engine and a local
/// event sink with DeviceHubCore's mapper. No native transport is linked.
@main struct Gestures {
    @MainActor static func main() async throws {
        let frame = SkyFrame(id:UUID(),session:UUID(),time:1,jpeg:Data([1]),width:20,height:40)
        let id = frame.id
        var events = [PhoneInputEvent]()
        func run(_ step: SkyStep) async throws {
            events = []
            try step.validate(for:frame)
            try await SkyNativeGestures.perform(step,valid:{true},send:{ events.append($0) })
        }
        try await run(SkyStep(observation:id,kind:.tap,x:0.3,y:0.7))
        precondition(events == [.tap(x:0.3,y:0.7)])
        try await run(SkyStep(observation:id,kind:.hold,x:0.3,y:0.4,seconds:0.45))
        precondition(events == [.touch(x:0.3,y:0.4,phase:.began),.touch(x:0.3,y:0.4,phase:.ended)])
        for kind: SkyStep.Kind in [.swipe,.scroll,.drag] {
            try await run(SkyStep(observation:id,kind:kind,x:0.5,y:0.75,endX:0.5,endY:0.25,seconds:0.2))
            precondition(events.first == .touch(x:0.5,y:0.75,phase:.began))
            precondition(events.last == .touch(x:0.5,y:0.25,phase:.ended))
            // A swipe ends on its last movement. Scroll and drag lift separately.
            precondition(events.count == (kind == .swipe ? 13 : 14))
            for (index, event) in events.dropFirst().dropLast().enumerated() {
                let t = Double(index + 1) / 12
                let fraction = kind == .scroll ? t * (2 - t) : t
                precondition(event == .touch(x:0.5,y:0.75 - 0.5 * fraction,phase:.moved))
            }
        }
        try await run(SkyStep(observation:id,kind:.type,text:"Ab9"))
        precondition(events == [.character("A"),.character("b"),.character("9")])
        events = []
        do {
            try await SkyNativeGestures.perform(SkyStep(observation:id,kind:.type,text:"AB"),
                                                valid:{ events.isEmpty },send:{ events.append($0) })
            preconditionFailure("Context change was ignored")
        } catch PhoneInputDelivery.Failure.contextChanged {
            precondition(events == [.character("A"),.releaseAll])
        }
        for orientation in [SkyOrientation.portrait,.landscapeLeft,.landscapeRight] {
            let wide = orientation != .portrait
            let shot = SkyFrame(id:id,session:frame.session,time:1,jpeg:Data([1]),
                                width:wide ? 1024 : 768,height:wide ? 768 : 1024,orientation:orientation)
            func expected(_ x: Double, _ y: Double) -> TargetPixelPoint {
                switch orientation {
                case .portrait: return .init(x:767*x,y:1023*y)
                case .landscapeLeft: return .init(x:767*(1-y),y:1023*x)
                case .landscapeRight: return .init(x:767*y,y:1023*(1-x))
                }
            }
            let tap = try SkyNativeGestures.command(.tap(x:0.25,y:0.625),on:shot)
            precondition(tap == .tap(expected(0.25,0.625)))
            for kind: SkyStep.Kind in [.hold,.swipe,.scroll,.drag] {
                let hold = kind == .hold
                let step = SkyStep(observation:id,kind:kind,x:0.25,y:0.75,
                                   endX:hold ? nil : 0.625,endY:hold ? nil : 0.125,seconds:hold ? 0.45 : 0.2)
                try step.validate(for:shot)
                var contacts = [TouchCommand]()
                try await SkyNativeGestures.perform(step,valid:{true}) { event in
                    guard case .touch(let edge) = try SkyNativeGestures.command(event,on:shot) else {
                        preconditionFailure("Unexpected non-touch event")
                    }
                    contacts.append(edge)
                }
                precondition(contacts.first?.phase == .began && contacts.last?.phase == .ended)
                precondition(contacts.first?.point == expected(0.25,0.75))
                precondition(contacts.last?.point == (hold ? expected(0.25,0.75) : expected(0.625,0.125)))
                if !hold {
                    let t = kind == .scroll ? 0.75 : 0.5
                    precondition(contacts[6].point == expected(0.25 + 0.375*t,0.75 - 0.625*t))
                }
            }
            var commands = [DeviceCommand]()
            do {
                try await SkyNativeGestures.perform(SkyStep(observation:id,kind:.swipe,x:0.25,y:0.75,
                    endX:0.625,endY:0.125,seconds:0.2),valid:{ commands.isEmpty }) { event in
                        commands.append(try SkyNativeGestures.command(event,on:shot))
                    }
                preconditionFailure("Changed orientation continued a gesture")
            } catch PhoneInputDelivery.Failure.contextChanged {
                precondition(commands.count == 2 && commands.last == .releaseAllInput)
            }
        }
        print("Portrait and both landscape sides passed pinned mapper, tap, hold, swipe, scroll, drag, text and release")
    }
}
