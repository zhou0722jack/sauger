import Foundation

/// Fractions belong to the unobstructed scene, never to a keyboard-sized screen.
/// Reprojecting a saved point during rotation or keyboard changes does not save it again.
struct SkyPhoneOverlayLayout {
    static let diameter: CGFloat = 56
    let safe: CGRect
    let keyboard: CGRect

    init(visible: CGRect, keyboard: CGRect = .null) {
        let inset = min(8, min(visible.width,visible.height) / 4)
        let area = visible.insetBy(dx:inset,dy:inset)
        let overlap = area.intersection(keyboard)
        if !overlap.isEmpty && overlap.maxY >= area.maxY && overlap.width >= area.width * 0.8 &&
            overlap.minY - area.minY >= Self.diameter + 8 {
            safe = CGRect(x:area.minX,y:area.minY,width:area.width,height:overlap.minY-area.minY-8)
            self.keyboard = .null
        } else {
            safe = area
            self.keyboard = overlap
        }
    }

    private var travel: CGSize {
        CGSize(width:max(0,safe.width-Self.diameter),height:max(0,safe.height-Self.diameter))
    }

    private func unit(_ n: CGFloat) -> CGFloat { n.isFinite ? min(1,max(0,n)) : 0.5 }

    func normalized(_ point: CGPoint) -> CGPoint {
        CGPoint(x:travel.width > 0 ? unit(0.5+(point.x-safe.midX)/travel.width) : 0.5,
                y:travel.height > 0 ? unit(0.5+(point.y-safe.midY)/travel.height) : 0.5)
    }

    func ball(_ position: CGPoint) -> CGRect {
        let x = safe.midX + (unit(position.x)-0.5)*travel.width
        let y = safe.midY + (unit(position.y)-0.5)*travel.height
        let d = Self.diameter
        let rect = CGRect(x:x-d/2,y:y-d/2,width:d,height:d)
        return avoidKeyboard(rect)
    }

    private func avoidKeyboard(_ rect: CGRect) -> CGRect {
        guard !keyboard.isNull, rect.intersects(keyboard) else { return rect }
        let candidates = [rect.offsetBy(dx:keyboard.minX-rect.maxX-6,dy:0),
                          rect.offsetBy(dx:keyboard.maxX-rect.minX+6,dy:0),
                          rect.offsetBy(dx:0,dy:keyboard.minY-rect.maxY-6),
                          rect.offsetBy(dx:0,dy:keyboard.maxY-rect.minY+6)]
        return candidates.filter(safe.contains).min {
            hypot($0.midX-rect.midX,$0.midY-rect.midY) < hypot($1.midX-rect.midX,$1.midY-rect.midY)
        } ?? rect
    }

    func panel(near ball: CGRect, size: CGSize) -> CGRect {
        let width = min(safe.width,size.width)
        let height = min(safe.height,size.height)
        let x = min(max(safe.minX,ball.midX-width/2),safe.maxX-width)
        let below = ball.maxY+8
        let above = ball.minY-8-height
        let choices = [CGRect(x:x,y:below,width:width,height:height),
                       CGRect(x:x,y:above,width:width,height:height),
                       CGRect(x:ball.minX-8-width,y:safe.midY-height/2,width:width,height:height),
                       CGRect(x:ball.maxX+8,y:safe.midY-height/2,width:width,height:height)]
        for rect in choices where safe.contains(rect) {
            let placed = avoidKeyboard(rect)
            if !placed.intersects(ball) && !placed.intersects(keyboard) { return placed }
        }
        let down = safe.maxY-below > ball.minY-8-safe.minY
        let h = min(height,max(0,down ? safe.maxY-below : ball.minY-8-safe.minY))
        return CGRect(x:x,y:down ? below : ball.minY-8-h,width:width,height:h)
    }

    static func hitsBall(_ point: CGPoint, in rect: CGRect) -> Bool {
        hypot(point.x-rect.midX,point.y-rect.midY) <= min(rect.width,rect.height)/2
    }
}

/// Binds both confirmations to one pending start, never to a subsequent tap.
struct SkyPhoneConsent: Equatable {
    private let scope: [String?]
    private let options: ModelOptions
    private let patch: Bool
    private let fast: Bool
    private let credential: Data
    let mode: SkyPhoneMode

    init(_ binding: SkyBinding, mode: SkyPhoneMode) {
        self.mode = mode
        let connection = binding.connection
        scope = [binding.chat,binding.bot,binding.project,binding.profileModel,
                 binding.secondary ? "right" : "left",connection.endpoint.absoluteString,connection.model]
        options = connection.options
        patch = connection.customPatch
        fast = connection.fast
        credential = Data(AppleCodeSigningDigest.sha256(Data(connection.key.utf8)))
    }
}

enum SkyPhoneMode: String, CaseIterable {
    case hybrid = "混合操控", display = "仅共享"

    var controls: Bool { self == .hybrid }
    static let preference = "skyphone.mode.v2"
    var identifier: String { controls ? "hybrid" : "view" }

    // The old source described pixels, not permission to use input. Never
    // interpret an unknown value or the former sharing option as control.
    static func restored(_ saved: String?, legacy: String?, supportsDevice: Bool) -> Self {
        guard supportsDevice else { return .display }
        if let saved { return saved == Self.hybrid.identifier ? .hybrid : .display }
        return legacy == nil || legacy == SkySource.paired.rawValue ? .hybrid : .display
    }
}

enum SkyPhonePermission {
    case voice, touch
    var action: String { self == .voice ? "允许听写与共享" : "允许本次操控" }
}

/// A settings sheet belongs to the normal content window. The non-key
/// window stays out of hit testing until the whole sheet has gone away,
/// including when its child picker covers the sheet or is dismissed.
struct SkyPhonePresentationGate {
    private(set) var current: UUID?
    private(set) var picking = false
    var showsOverlay: Bool { current == nil }

    mutating func begin() -> UUID? {
        guard current == nil else { return nil }
        let ticket = UUID()
        current = ticket
        return ticket
    }

    mutating func picker(_ active: Bool, ticket: UUID) {
        guard current == ticket else { return }
        picking = active
    }

    mutating func dismiss(_ ticket: UUID) {
        guard current == ticket else { return }
        current = nil
        picking = false
    }
}

/// Only a fresh, explicit start may span an OS confirmation. Never accept
/// readiness from a cancelled intent, a different station, or a background scene.
struct SkyPhoneStartGate {
    private(set) var pending: UUID?
    private var expires: TimeInterval = 0
    private var target: SkyPhoneConsent?
    private var voice = false
    private var touch = false

    mutating func begin(_ target: SkyPhoneConsent, now: TimeInterval) -> UUID {
        cancel()
        let id = UUID()
        pending = id
        self.target = target
        expires = now + 120
        return id
    }

    /// System startup permission is intentionally not an approval input.
    mutating func approve(_ permission: SkyPhonePermission, ticket id: UUID, now: TimeInterval, foreground: Bool) -> Bool {
        guard valid(id, now:now), foreground else { return false }
        switch permission {
        case .voice: voice = true
        case .touch:
            guard voice, target?.mode.controls == true else { return false }
            touch = true
        }
        return true
    }

    mutating func cancel() {
        pending = nil
        target = nil
        voice = false
        touch = false
    }

    mutating func consume(_ id: UUID, for consent: SkyPhoneConsent, now: TimeInterval, foreground: Bool, ready: Bool) -> Bool {
        guard voice, touch == consent.mode.controls, target == consent,
              valid(id,now:now), foreground, ready else { return false }
        cancel()
        return true
    }

    func valid(_ id: UUID, now: TimeInterval) -> Bool { pending == id && now < expires }
}
