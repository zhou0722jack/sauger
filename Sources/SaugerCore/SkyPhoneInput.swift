import Foundation

/// Keep the clipboard revision until cleanup, but discard the actual text as
/// soon as a paste has been attempted. Never read external clipboard contents.
struct SkyPasteLease {
    private var permit: SkyPastePermit?
    private(set) var revision: Int?
    var staged: Bool { permit != nil }

    static func eligible(_ text: String) -> Bool {
        SkyPastePermit.valid(text) && !SkyPastePermit.viaKeys(text) &&
            !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty &&
            !text.unicodeScalars.contains { $0.properties.isBidiControl }
    }

    mutating func stage(_ text: String, revision: Int, now: Double) throws {
        self = Self()
        guard Self.eligible(text) else { throw SkyIssue.paste }
        permit = try SkyPastePermit(text,revision:revision,now:now)
        self.revision = revision
    }

    mutating func consume(_ value: String, revision: Int, now: Double) throws {
        defer { permit = nil }
        guard permit?.allows(value,revision:revision,now:now) == true else { throw SkyIssue.paste }
    }

    mutating func revoke(current: Int?) -> Bool {
        defer { self = Self() }
        return current != nil && revision == current
    }
}

/// A press always begins at the observed point. A drag includes pickup time,
/// then a timed path. Include transport latency in the requested duration.
@MainActor enum SkyPressGesture {
    enum Phase { case began, moved, ended }

    static func perform(_ step: SkyStep, valid: () -> Bool,
                        now: () -> Double = { ProcessInfo.processInfo.systemUptime },
                        sleep: (Double) async throws -> Void = { try await Task.sleep(for:.seconds($0)) },
                        touch: (Double,Double,Phase) async throws -> Void,
                        release: () async -> Void) async throws {
        guard let x = step.x, let y = step.y, let duration = step.seconds, step.text == nil,
              (0.01...0.99).contains(x), (0.055...0.95).contains(y) else { throw SkyIssue.invalid }
        let drag = step.kind == .drag
        if drag {
            guard let ex = step.endX, let ey = step.endY, (x != ex || y != ey),
                  (0.01...0.99).contains(ex), (0.055...0.95).contains(ey),
                  (0.2...1).contains(duration) else { throw SkyIssue.invalid }
        } else {
            guard step.kind == .hold, step.endX == nil, step.endY == nil,
                  (0.45...1.5).contains(duration) else { throw SkyIssue.invalid }
        }
        func check() throws {
            try Task.checkCancellation()
            guard valid() else { throw SkyIssue.stale }
        }
        try check()
        do {
            try await touch(x,y,.began)
            try check()
            try await sleep(drag ? 0.45 : duration)
            try check()
            if drag, let ex = step.endX, let ey = step.endY {
                let start = now()
                for index in 1...12 {
                    let fraction = Double(index)/12
                    let remaining = duration * fraction - (now() - start)
                    if remaining > 0 { try await sleep(remaining) }
                    try check()
                    try await touch(x+(ex-x)*fraction,y+(ey-y)*fraction,.moved)
                    try check()
                }
            }
            try await touch(step.endX ?? x,step.endY ?? y,.ended)
            try check()
        } catch {
            await release()
            throw error
        }
    }
}
