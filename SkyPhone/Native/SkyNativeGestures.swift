import Foundation
import CellUse
import DeviceHubCore

@MainActor
enum SkyNativeGestures {
    // Interpolate gestures in displayed coordinates. Map each resulting
    // contact exactly once to DeviceHub's native portrait digitizer.
    static func command(_ event: PhoneInputEvent, on frame: SkyFrame) throws -> DeviceCommand {
        func point(_ x: Double, _ y: Double) throws -> TargetPixelPoint {
            let direction: ScreenOrientation
            switch frame.orientation {
            case .portrait: direction = .portrait
            case .landscapeLeft: direction = .landscapeLeft
            case .landscapeRight: direction = .landscapeRight
            }
            let size = Size2D(width:Double(frame.width),height:Double(frame.height))
            let native = direction.orientedSize(for:PixelSize(width:frame.width,height:frame.height))
            guard native.width > 1, native.height > native.width,
                  let mapped = RemoteCoordinateMapper.mapInitialTouch(
                    Point2D(x:x * size.width,y:y * size.height),
                    in:Viewport(origin:Point2D(x:0,y:0),size:size),
                    targetPixels:native,orientation:direction) else { throw SkyIssue.displayGeometry }
            return mapped
        }
        switch event {
        case let .tap(x,y): return .tap(try point(x,y))
        case let .touch(x,y,phase):
            let edge: TouchPhase = switch phase { case .began: .began; case .moved: .moved; case .ended: .ended }
            return .touch(TouchCommand(contactID:0,point:try point(x,y),phase:edge))
        case let .character(key): return .keyTap(.character(key),modifiers:[])
        case .releaseAll: return .releaseAllInput
        }
    }

    static func perform(_ step: SkyStep, valid: @MainActor () -> Bool,
                        send: @MainActor (PhoneInputEvent) async throws -> Void) async throws {
        switch step.kind {
        case .tap, .type, .scroll, .swipe:
            let action: PhoneAction
            if step.kind == .type, let text = step.text, SkyPastePermit.viaKeys(text) {
                action = .typeText(text)
            } else if step.kind == .tap, let x = step.x, let y = step.y {
                action = .tap(x:x,y:y)
            } else if step.kind == .swipe || step.kind == .scroll,
                      let x = step.x, let y = step.y, let ex = step.endX, let ey = step.endY,
                      let seconds = step.seconds {
                action = .swipe(fromX:x,fromY:y,toX:ex,toY:ey,duration:seconds)
            } else { throw SkyIssue.invalid }
            try await PhoneInputDelivery.deliver(action,settleVertical:step.kind == .scroll,
                                                 contextIsValid:{ valid() }, send:{ try await send($0) })
        case .hold, .drag:
            try await SkyPressGesture.perform(step,valid:valid,touch:{ x,y,phase in
                let event: PhoneInputEvent.Phase
                switch phase {
                case .began: event = .began
                case .moved: event = .moved
                case .ended: event = .ended
                }
                try await send(.touch(x:x,y:y,phase:event))
            },release:{ try? await send(.releaseAll) })
        case .home, .launch, .finish, .wait: throw SkyIssue.invalid
        }
    }
}
