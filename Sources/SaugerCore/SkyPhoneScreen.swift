import Foundation

/// A full-screen UIKit scene pins the device direction independently of
/// image shape. Native bounds always describe the portrait digitizer.
struct SkyPanel: Equatable, Sendable {
    let orientation: SkyOrientation
    let width: Int
    let height: Int

    init?(orientation: SkyOrientation, native: CGSize, screen: CGRect, scene: CGRect, pad: Bool) {
        guard screen == scene, screen.origin == .zero, native.width > 0, native.height > native.width,
              let x = Int(exactly:native.width), let y = Int(exactly:native.height),
              pad || orientation == .portrait else { return nil }
        self.orientation = orientation
        width = orientation == .portrait ? x : y
        height = orientation == .portrait ? y : x
        guard screen.width > 0, screen.height > 0,
              abs(screen.height * CGFloat(width) / screen.width - CGFloat(height)) < 1 else { return nil }
    }

    // Compare actual scene corners in UIScreen.fixedCoordinateSpace. A
    // bounding box alone cannot distinguish opposite quarter turns or mirrors.
    func matchesScene(_ bounds: CGRect, fixed: CGRect, convert: (CGPoint) -> CGPoint) -> Bool {
        guard bounds.origin == .zero, fixed.origin == .zero,
              fixed.width > 0, fixed.height > fixed.width else { return false }
        let w = fixed.width, h = fixed.height
        let size = orientation == .portrait ? fixed.size : CGSize(width:h,height:w)
        guard bounds.size == size else { return false }
        for corner in [CGPoint.zero, CGPoint(x:size.width,y:0), CGPoint(x:0,y:size.height),
                       CGPoint(x:size.width,y:size.height)] {
            let expected: CGPoint
            switch orientation {
            case .portrait: expected = corner
            case .landscapeLeft: expected = CGPoint(x:w - corner.y,y:corner.x)
            case .landscapeRight: expected = CGPoint(x:corner.y,y:h - corner.x)
            }
            let actual = convert(corner)
            guard abs(expected.x - actual.x) < 0.25, abs(expected.y - actual.y) < 0.25 else { return false }
        }
        return true
    }

    // CGImagePropertyOrientation 1 is already upright. For a portrait
    // surface, accept only the quarter turn corroborated by the scene.
    func acceptsBuffer(width x: Int, height y: Int, exif: Int) -> Bool {
        if exif == 1 { return x == width && y == height }
        guard x == height, y == width else { return false }
        return (orientation == .landscapeLeft && exif == 8) ||
               (orientation == .landscapeRight && exif == 6)
    }
}

enum SkySource: String, CaseIterable {
    case manual = "选取图片", display = "系统实时共享", paired = "本机配对截图"
}

/// Keeps the latest complete display sample in memory only. An authorization
/// token cannot survive source changes, stop, revocation or a new picker.
struct SkyScreenBuffer {
    private(set) var token: UUID?
    private(set) var latest: Data?
    private var timestamp = -Double.infinity
    private var sentAt = -Double.infinity
    private var sent: Data?

    mutating func begin() -> UUID {
        self = Self()
        let id = UUID()
        token = id
        return id
    }
    mutating func clear() { self = Self() }
    mutating func discardSamples() {
        let previous = token
        clear()
        token = previous
    }
    func current(at time: Double) throws -> Data {
        guard token != nil, let latest, (0...1.5).contains(time - timestamp) else { throw SkyIssue.displayExpired }
        return latest
    }
    mutating func offer(_ data: Data, at time: Double, id: UUID) -> Bool {
        guard token == id, time.isFinite, time > timestamp, !data.isEmpty, data.count <= 4_194_304 else { return false }
        timestamp = time
        latest = data
        return true
    }
    mutating func outbound(at time: Double, id: UUID) -> Data? {
        guard token == id, let latest, latest != sent, time >= timestamp, time - sentAt >= 2 else { return nil }
        sent = latest
        sentAt = time
        return latest
    }
}

@MainActor protocol SkyScreenCapture: AnyObject {
    var failure: SkyIssue? { get }
    func checkSharing() throws
    func discardSamples()
    func awaitRender() async throws
    func start(frame: @escaping (Data,Double) -> Void, ended: @escaping () -> Void) throws
    func close()
    func requireControlEvidence() throws
    func controlSample() throws -> SkyDisplaySample
    func signature(of jpeg: Data) throws -> SkyDisplaySignature
}

extension SkyScreenCapture {
    func discardSamples() {}
    var failure: SkyIssue? { nil }
    func awaitRender() async throws { try checkSharing() }
    func requireControlEvidence() throws { throw SkyIssue.unsupported }
    func controlSample() throws -> SkyDisplaySample { throw SkyIssue.displayExpired }
    func signature(of jpeg: Data) throws -> SkyDisplaySignature { throw SkyIssue.unsupported }
}

/// Both images are rendered locally into the same sRGB grid. Check every tile
/// as well as the whole picture: a masked dialog must not disappear in a mean.
struct SkyDisplaySignature {
    static let columns = 128, rows = 224
    private let pixels: [UInt8]

    init(rgba: [UInt8]) throws {
        guard rgba.count == Self.columns * Self.rows * 4 else { throw SkyIssue.obscured }
        var detail = 0
        for row in stride(from:0,to:Self.rows,by:8) {
            for column in stride(from:0,to:Self.columns,by:8) {
                var low = 255, high = 0
                for y in row..<(row + 8) {
                    for x in column..<(column + 8) {
                        let index = (y * Self.columns + x) * 4
                        let value = (Int(rgba[index]) + Int(rgba[index+1]) + Int(rgba[index+2])) / 3
                        low = min(low,value)
                        high = max(high,value)
                    }
                }
                // Conservatively reject flat black regions, including redaction.
                guard high > 6 else { throw SkyIssue.obscured }
                if high - low > 30 { detail += 1 }
            }
        }
        guard detail >= 8 else { throw SkyIssue.obscured }
        pixels = rgba
    }

    func agrees(with other: Self) -> Bool {
        var total = 0
        for row in stride(from:0,to:Self.rows,by:8) {
            for column in stride(from:0,to:Self.columns,by:8) {
                var difference = 0
                for y in row..<(row + 8) {
                    for x in column..<(column + 8) {
                        let index = (y * Self.columns + x) * 4
                        for channel in index..<(index+3) {
                            let delta = abs(Int(pixels[channel]) - Int(other.pixels[channel]))
                            if delta > 60 { return false }
                            difference += delta
                        }
                    }
                }
                if difference > 8 * 8 * 3 * 8 { return false }
                total += difference
            }
        }
        return total <= Self.columns * Self.rows * 3 * 3
    }
}

struct SkyDisplaySample {
    let stream: UUID
    let time: Double
    let width: Int
    let height: Int
    let jpeg: Data
    let signature: SkyDisplaySignature
    private(set) var orientation: SkyOrientation = .portrait

    func check(now: Double, paired: SkyFrame) throws {
        guard width == paired.width, height == paired.height, orientation == paired.orientation,
              orientation.accepts(width:width,height:height) else {
            throw SkyIssue.displayGeometry
        }
        guard (0...1.5).contains(now - time), abs(time - paired.time) <= 1.5,
              !jpeg.isEmpty, jpeg.count <= 4_194_304 else { throw SkyIssue.displayExpired }
    }
}

/// Pin the authenticated route and oriented geometry before presenting the
/// picker. No bytes from this paired screenshot survive in the target.
struct SkyDisplayTarget {
    let session: UUID
    let orientation: SkyOrientation
    let width: Int
    let height: Int

    init(_ local: SkyFrame, now: Double) throws {
        try local.check(now)
        orientation = local.orientation
        session = local.session
        width = local.width
        height = local.height
    }
}

/// Use the pair only as an independent local witness and input transport.
/// SkyFrame.time is the time of that independent sample. The original display
/// time is checked separately and is never refreshed by an idle event.
@MainActor final class SkyDisplayDevice: SkyDevice {
    private let pair: SkyDevice
    private let capture: SkyScreenCapture
    private let authorize: () throws -> Void
    private let now: () -> Double
    private var identity: (stream: UUID, session: UUID, width: Int, height: Int, orientation: SkyOrientation)?
    private var last: SkyFrame?
    private var lastDisplayTime = -Double.infinity
    private var displayAfter: Double

    init(pair: SkyDevice, capture: SkyScreenCapture,
         target: SkyDisplayTarget? = nil, stream: UUID? = nil,
         now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         authorize: @escaping () throws -> Void) {
        self.pair = pair
        self.displayAfter = now()
        if let target, let stream { identity = (stream,target.session,target.width,target.height,target.orientation) }
        self.capture = capture
        self.now = now
        self.authorize = authorize
    }

    private func check(_ display: SkyDisplaySample, _ paired: SkyFrame) throws {
        try Task.checkCancellation()
        try authorize()
        try display.check(now:now(),paired:paired)
        guard display.time >= lastDisplayTime else { throw SkyIssue.displayExpired }
        if let identity {
            guard identity.stream == display.stream, identity.session == paired.session,
                  identity.orientation == display.orientation,
                  identity.width == display.width, identity.height == display.height else { throw SkyIssue.displayGeometry }
        }
    }

    func frame(after time: Double) async throws -> SkyFrame {
        try Task.checkCancellation()
        try authorize()
        let local = try await pair.frame(after:time)
        try await capture.awaitRender()
        try local.check(now())
        guard local.time > time else { throw SkyIssue.stale }
        let display = try capture.controlSample()
        try check(display,local)
        // A local screenshot must not re-date a setup frame or a frame that
        // preceded the input receipt. Idle notifications are not samples.
        guard display.time > displayAfter else { throw SkyIssue.displayExpired }
        guard try capture.signature(of:local.jpeg).agrees(with:display.signature) else { throw SkyIssue.displayMismatch }
        try verifyCurrent(display,local)
        lastDisplayTime = display.time
        if identity == nil { identity = (display.stream,local.session,display.width,display.height,display.orientation) }
        let verified = SkyFrame(id:local.id,session:local.session,time:local.time,jpeg:display.jpeg,
                                width:display.width,height:display.height,orientation:display.orientation)
        last = verified
        return verified
    }

    // JPEG decoding or a binding lookup can overlap a newer frame on the
    // sample queue. Never use a superseded image to start a model request.
    private func verifyCurrent(_ display: SkyDisplaySample, _ local: SkyFrame) throws {
        try check(display,local)
        let latest = try capture.controlSample()
        try check(latest,local)
        guard latest.stream == display.stream, latest.time == display.time,
              latest.jpeg == display.jpeg else { throw SkyIssue.stale }
    }

    func verifyUpload(_ frame: SkyFrame) throws {
        guard let last, last.id == frame.id, last.matches(frame), last.time == frame.time else { throw SkyIssue.stale }
        let current = try capture.controlSample()
        try check(current,frame)
        guard current.jpeg == frame.jpeg else { throw SkyIssue.stale }
    }

    func deliver(_ step: SkyStep, on frame: SkyFrame, check: @escaping @MainActor () throws -> Void) async throws {
        try check()
        try step.validate(for:frame)
        try frame.checkDelivery(now())
        let display = try capture.controlSample()
        try self.check(display,frame)
        guard let last, last.id == frame.id, last.matches(frame), last.time == frame.time,
              display.jpeg == frame.jpeg else { throw SkyIssue.stale }
        self.last = nil
        try await pair.deliver(step,on:frame) {
            try check()
            let current = try self.capture.controlSample()
            try self.check(current,frame)
            guard current.jpeg == frame.jpeg else { throw SkyIssue.stale }
        }
        displayAfter = now()
    }
}
