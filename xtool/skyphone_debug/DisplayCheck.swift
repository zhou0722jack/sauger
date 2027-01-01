import Foundation

// Only a round and orientation tag cross the FFI. A stalled main thread
// cannot keep a previously valid foreground sample alive.
final class DisplayPulse: @unchecked Sendable {
    private let lock = NSLock()
    private var tick = -Double.infinity
    private var round: UInt32 = 1
    func update(_ value: UInt32, at time: Double) {
        lock.withLock {
            guard round != 0, time > tick else { return }
            tick = time
            round = value
        }
    }
    func read(at now: Double) -> UInt32 {
        lock.withLock { (0...0.25).contains(now - tick) ? round : 0 }
    }
    func revoke() { lock.withLock { round = 0 } }
}

struct DisplayPattern {
    let bits: UInt64
    let since: Double
    func light(_ index: Int) -> Bool { bits & (1 << index) != 0 }
    func matches(_ levels: [UInt8], time: Double, now: Double) -> Bool {
        guard levels.count == 64, time > since, (0...1.5).contains(now - time) else { return false }
        return levels.enumerated().allSatisfy { light($0.offset) ? $0.element > 170 : $0.element < 85 }
    }
}

// All coordinates are normalized against UIKit's fixed portrait space.
// Direction uses DeviceHub/device names, opposite to UIKit interface names.
struct DisplayLayout: Equatable {
    typealias Direction = SkyInspectionEvidence.Direction
    let direction: Direction
    let pad: Bool
    let fixed: CGSize
    let native: CGSize
    let scale: CGFloat
    let nativeScale: CGFloat
    let scene: CGSize
    let window: CGRect
    let sceneCorners: [CGPoint]
    let windowCorners: [CGPoint]

    var wide: Bool { direction == .left || direction == .right }
    var tag: UInt32 { direction == .left ? 4 : direction == .right ? 8 : 0 }
    private func oriented(_ size: CGSize) -> CGSize {
        wide ? CGSize(width:size.height,height:size.width) : size
    }
    var points: CGSize { oriented(fixed) }
    var rendered: CGSize {
        CGSize(width:(points.width * scale).rounded(),height:(points.height * scale).rounded())
    }
    var physical: CGSize { oriented(native) }
    static func corners(_ rect: CGRect) -> [CGPoint] {
        [CGPoint(x:rect.minX,y:rect.minY), CGPoint(x:rect.maxX,y:rect.minY),
         CGPoint(x:rect.minX,y:rect.maxY), CGPoint(x:rect.maxX,y:rect.maxY)]
    }

    func invalid() -> SkyInspectionIssue? {
        if direction == .unknown { return .orientation }
        if direction == .inverted { return .inverted }
        if wide && !pad { return .phoneLandscape }
        guard [fixed.width,fixed.height,native.width,native.height,scale,nativeScale].allSatisfy({
            $0.isFinite && $0 > 0
        }), native.width < native.height, fixed.width < fixed.height,
            native.width.rounded() == native.width, native.height.rounded() == native.height,
            abs(fixed.width * nativeScale - native.width) <= 1,
            abs(fixed.height * nativeScale - native.height) <= 1 else { return .scale }
        let tolerance = 0.5 / max(scale,nativeScale)
        for size in [scene,window.size] {
            guard abs(size.width - points.width) <= tolerance,
                  abs(size.height - points.height) <= tolerance else { return .window }
        }
        // Compare every corner, not just a converted bounding box. A mirror,
        // 180 degree rotation, translated or scaled split window cannot pass.
        let corners = Self.corners(CGRect(origin:.zero,size:points)).map { p in
            switch direction {
            case .left: return CGPoint(x:fixed.width - p.y,y:p.x)
            case .right: return CGPoint(x:p.y,y:fixed.height - p.x)
            default: return p
            }
        }
        for converted in [sceneCorners,windowCorners] {
            guard converted.count == 4, zip(converted,corners).allSatisfy({ a,b in
                abs(a.x-b.x) <= tolerance && abs(a.y-b.y) <= tolerance
            }) else { return .coordinates }
        }
        return nil
    }

    func accepts(_ pixels: CGSize, previous: CGSize?) -> Bool {
        (pixels == rendered || pixels == physical) && (previous == nil || previous == pixels)
    }

    func tile(_ index: Int) -> CGRect {
        let side = min(window.width,window.height) * 0.075
        return CGRect(x:window.width / 2 + CGFloat(index % 8 - 4) * side,
                      y:window.height / 2 + CGFloat(index / 8 - 4) * side,width:side,height:side)
    }

    // The transport supplies an already oriented PNG. Map the actual window
    // corners to the fixed panel, then back to the verified output orientation.
    func sample(_ index: Int, pixels: CGSize) -> CGRect {
        let rect = tile(index)
        let origin = windowCorners[0], x = windowCorners[1], y = windowCorners[2]
        let u = rect.midX / window.width, v = rect.midY / window.height
        let fx = (origin.x + u * (x.x - origin.x) + v * (y.x - origin.x)) / fixed.width
        let fy = (origin.y + u * (x.y - origin.y) + v * (y.y - origin.y)) / fixed.height
        let point: CGPoint
        switch direction {
        case .left: point = CGPoint(x:fy,y:1-fx)
        case .right: point = CGPoint(x:1-fy,y:fx)
        default: point = CGPoint(x:fx,y:fy)
        }
        return CGRect(x:(point.x * pixels.width).rounded() - 2,
                      y:(point.y * pixels.height).rounded() - 2,width:5,height:5)
    }
}

struct DisplaySettlement {
    private var previous: DisplayLayout?
    private var count = 0
    private(set) var failure = SkyInspectionIssue.unstable
    mutating func observe(_ layout: DisplayLayout, resizing: Bool) -> Bool {
        if let reason = resizing ? SkyInspectionIssue.resizing : layout.invalid() {
            previous = nil
            count = 0
            failure = reason
            return false
        }
        count = layout == previous ? count + 1 : 1
        previous = layout
        failure = .unstable
        return count >= 4
    }
}

// Bind the prompt and its single-use grant to the very same check.
struct DisplayConsent<Check: AnyObject> {
    private(set) var pending: Check?
    private(set) var token: UUID?
    mutating func request(_ check: Check) {
        if pending == nil { pending = check }
    }
    mutating func allow() -> Bool {
        guard pending != nil, token == nil else { return false }
        token = UUID()
        return true
    }
    mutating func cancel() { pending = nil; token = nil }
    func valid(_ grant: UUID, active: Bool) -> Bool { active && pending != nil && grant == token }
}

#if canImport(UIKit)
import UIKit
import SwiftUI
import DeviceHubCore

// Bind to the view that showed consent. Never pick an arbitrary key window
// from another scene, a sheet or a system picker.
@MainActor final class DisplayHost {
    weak var view: UIView?
}
struct DisplayAnchor: UIViewRepresentable {
    let host: DisplayHost
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        host.view = view
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { host.view = view }
}

@MainActor final class DisplayCheck: NSObject, SkyDisplayInspection {
    private weak var owner: SkyNativeDevice?
    private weak var window: UIWindow?
    private weak var scene: UIWindowScene?
    private weak var anchor: UIView?
    private let host: DisplayHost
    private weak var screen: UIScreen?
    private let cover = UIView()
    private let signal = DisplayPulse()
    private var link: CADisplayLink?
    private var pattern = DisplayPattern(bits:0,since:0)
    private var round: UInt32 = 2
    private var ticks = 0
    private var last = -Double.infinity
    private var started = 0.0
    private var frozen: DisplayLayout?
    private var firstPixels: CGSize?
    private(set) var evidence = SkyInspectionEvidence()
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    var pulse: @Sendable () -> UInt32 {
        { [signal] in signal.read(at:ProcessInfo.processInfo.systemUptime) }
    }

    init(host: DisplayHost) {
        let view = host.view
        let source = view?.window
        let origin = source?.windowScene
        self.host = host
        anchor = view
        window = source
        scene = origin
        screen = origin?.screen
        super.init()
    }

    func start(_ device: SkyNativeDevice, authorized: () -> Bool) async {
        guard authorized(), device.canForget else { return }
        guard let window, let scene else {
            device.inspect(self,refusal:.hostDetached)
            return
        }
        started = now
        evidence.step = .layout
        var settlement = DisplaySettlement()
        // Check only the bound host and full-screen geometry. Window order
        // and presentation metadata say nothing about the sampled pixels.
        while now - started < 2 {
            do { try await Task.sleep(for:.milliseconds(50)) } catch { return }
            guard !Task.isCancelled, authorized(), device.canForget else { return }
            guard now - started < 2 else { break }
            if let issue = unsafeEnvironment() { device.inspect(self,refusal:issue); return }
            let layout = geometry(window,scene)
            guard settlement.observe(layout,resizing:scene.effectiveGeometry.isInteractivelyResizing) else { continue }
            guard let display = scene.displayLink(target:self,selector:#selector(refresh(_:))) else {
                device.inspect(self,refusal:.refresh)
                return
            }
            frozen = layout
            cover.frame = window.bounds
            cover.backgroundColor = .systemGray6
            window.addSubview(cover)
            drawPattern(layout)
            link = display
            owner = device
            device.inspect(self,refusal:invalid())
            guard device.inspecting else { stop(); return }
            display.add(to:.main,forMode:.common)
            return
        }
        if authorized() { device.inspect(self,refusal:settlement.failure) }
    }

    private func unsafeEnvironment() -> SkyInspectionIssue? {
        let app = UIApplication.shared
        guard app.isProtectedDataAvailable else { return .locked }
        guard app.applicationState == .active else { return .foreground }
        guard let window, let scene, window.windowScene === scene else { return .hostDetached }
        guard host.view === anchor, anchor?.window === window else { return .anchorChanged }
        guard !window.isHidden, window.alpha == 1 else { return .hostHidden }
        guard scene.activationState == .foregroundActive, scene.session.role == .windowApplication else { return .sceneInactive }
        guard app.connectedScenes.filter({ $0.activationState == .foregroundActive }).count == 1 else { return .multipleScenes }
        guard let screen, scene.screen === screen else { return .screenChanged }
        guard screen.brightness > 0, screen.brightness <= 1 else { return .brightness }
        guard UIScreen.screens.count == 1, UIScreen.screens.first === screen, screen === UIScreen.main else { return .external }
        guard screen.mirrored == nil else { return .mirrored }
        guard !screen.isCaptured, scene.traitCollection.sceneCaptureState == .inactive else { return .captured }
        return nil
    }

    private func geometry(_ window: UIWindow, _ scene: UIWindowScene) -> DisplayLayout {
        let geometry = scene.effectiveGeometry
        let screen = scene.screen, fixed = screen.fixedCoordinateSpace, space = geometry.coordinateSpace
        let direction: DisplayLayout.Direction
        switch geometry.interfaceOrientation {
        case .portrait: direction = .portrait
        case .portraitUpsideDown: direction = .inverted
        case .landscapeLeft: direction = .right
        case .landscapeRight: direction = .left
        default: direction = .unknown
        }
        let result = DisplayLayout(direction:direction,pad:scene.traitCollection.userInterfaceIdiom == .pad,
            fixed:fixed.bounds.size,native:screen.nativeBounds.size,scale:screen.scale,nativeScale:screen.nativeScale,
            scene:space.bounds.size,window:window.bounds,
            sceneCorners:DisplayLayout.corners(space.bounds).map { space.convert($0,to:fixed) },
            windowCorners:DisplayLayout.corners(window.bounds).map { window.convert($0,to:fixed) })
        evidence.direction = direction
        evidence.grid = result.rendered == result.physical ? .standard : .scaled
        return result
    }

    private func invalid() -> SkyInspectionIssue? {
        if let issue = unsafeEnvironment() { return issue }
        guard let window, let scene, let frozen else { return .hostDetached }
        guard !scene.effectiveGeometry.isInteractivelyResizing else { return .resizing }
        guard geometry(window,scene) == frozen else { return .changed }
        guard cover.window === window, cover.superview === window else { return .coverDetached }
        guard cover.frame == window.bounds, cover.bounds.origin == .zero, cover.transform.isIdentity else { return .coverMoved }
        guard cover.alpha == 1, !cover.isHidden else { return .coverHidden }
        return now - started > 45 ? .expired : nil
    }

    @objc func refresh(_ link: CADisplayLink) {
        guard let owner, owner.inspecting, let frozen else { stop(); return }
        if let reason = invalid() { owner.stopInspection(reason); return }
        guard (0...0.25).contains(CACurrentMediaTime() - link.timestamp), link.timestamp > last,
              !last.isFinite || link.timestamp - last <= 0.25 else { owner.stopInspection(.refresh); return }
        last = link.timestamp
        ticks += 1
        signal.update(ticks >= 3 ? (frozen.tag | round) : 1,at:now)
    }

    private func drawPattern(_ layout: DisplayLayout) {
        evidence.step = round == 2 ? .first : .second
        ticks = 0
        signal.update(1,at:now)
        var bits: UInt64
        repeat { bits = .random(in:UInt64.min...UInt64.max) }
        while bits == pattern.bits || !(20...44).contains(bits.nonzeroBitCount)
        pattern = DisplayPattern(bits:bits,since:now)
        cover.subviews.forEach { $0.removeFromSuperview() }
        for index in 0..<64 {
            let square = UIView(frame:layout.tile(index))
            square.backgroundColor = UIColor(white:pattern.light(index) ? 0.88 : 0.12,alpha:1)
            cover.addSubview(square)
        }
        let button = UIButton(type:.system)
        button.setTitle("正在核对本机图案 · 点此取消",for:.normal)
        button.frame = CGRect(x:0,y:layout.tile(63).maxY + 8,width:cover.bounds.width,height:52)
        button.addTarget(self,action:#selector(cancel),for:.touchUpInside)
        cover.addSubview(button)
    }

    @objc private func cancel() { owner?.stopInspection(.cancelled) }

    func accept(_ image: CGImage, orientation: ScreenOrientation, time: Double, now: Double) throws -> Bool {
        if let reason = invalid() { throw reason }
        guard let frozen else { throw SkyInspectionIssue.changed }
        switch (frozen.direction,orientation) {
        case (.portrait,.portrait), (.left,.landscapeLeft), (.right,.landscapeRight): break
        default: throw SkyInspectionIssue.direction
        }
        let expected = frozen.tag | round
        guard signal.read(at:now) == expected, time > pattern.since,
              (0...1.5).contains(now - time) else { throw SkyInspectionIssue.expired }
        let pixels = CGSize(width:image.width,height:image.height)
        guard frozen.accepts(pixels,previous:firstPixels) else { throw SkyInspectionIssue.dimensions }
        guard let space = CGColorSpace(name:CGColorSpace.sRGB),
              let context = CGContext(data:nil,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,
                space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let pixel = context.data?.assumingMemoryBound(to:UInt8.self) else { throw SkyInspectionIssue.decode }
        var levels = [UInt8]()
        for index in 0..<64 {
            let sample = frozen.sample(index,pixels:pixels)
            guard CGRect(origin:.zero,size:pixels).contains(sample),
                  let crop = image.cropping(to:sample) else { throw SkyInspectionIssue.decode }
            context.clear(CGRect(x:0,y:0,width:1,height:1))
            context.draw(crop,in:CGRect(x:0,y:0,width:1,height:1))
            guard pixel[3] == 255, abs(Int(pixel[0])-Int(pixel[1])) < 24,
                  abs(Int(pixel[0])-Int(pixel[2])) < 24 else { throw SkyInspectionIssue.pattern }
            levels.append(pixel[0])
        }
        if let reason = invalid() { throw reason }
        let end = self.now
        guard signal.read(at:end) == expected, (0...1.5).contains(end-time) else { throw SkyInspectionIssue.expired }
        guard pattern.matches(levels,time:time,now:end) else { throw SkyInspectionIssue.pattern }
        if round == 3 { return true }
        firstPixels = pixels
        round = 3
        drawPattern(frozen)
        return false
    }

    func stop() {
        signal.revoke()
        link?.invalidate()
        link = nil
        cover.removeFromSuperview()
        owner = nil
    }
}
#endif
