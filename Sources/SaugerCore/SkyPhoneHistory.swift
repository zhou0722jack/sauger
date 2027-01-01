import Foundation

struct SkyReply: Codable, Identifiable, Equatable {
    let id: UUID
    let text: String
    let date: Date
    init(text: String) { id = UUID(); self.text = String(text.prefix(8192)); date = Date() }
}

/// A file exists only for an explicitly opted-in scope. No voice, input turns,
/// network metadata or raw profile identifiers are part of the saved records.
struct SkyReplyStore {
    private let directory: URL
    let file: URL
    init(root: URL, endpoint: String, profile: String, model: String, project: String?, chat: String?, bot: String?, secondary: Bool) throws {
        let fields: [String?] = [endpoint,profile,model,project,chat,bot,secondary ? "right" : "left"]
        let scope = AppleCodeSigningDigest.sha256(try JSONEncoder().encode(fields)).map { String(format:"%02x",$0) }.joined()
        directory = root.appendingPathComponent("SkyReplies",isDirectory:true)
        file = directory.appendingPathComponent(scope + ".json")
    }
    func load() throws -> [SkyReply]? {
        guard FileManager.default.fileExists(atPath:file.path) else { return nil }
        let data = try Data(contentsOf:file)
        guard data.count <= 8_388_608 else { throw SkyIssue.history }
        return Array(try JSONDecoder().decode([SkyReply].self,from:data).prefix(30))
    }
    func save(_ replies: [SkyReply]) throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let data = try JSONEncoder().encode(Array(replies.prefix(30)))
        guard data.count <= 8_388_608 else { throw SkyIssue.history }
        #if os(iOS)
        var dir = directory
        var properties = URLResourceValues()
        properties.isExcludedFromBackup = true
        try dir.setResourceValues(properties)
        try data.write(to:file,options:[.atomic,.completeFileProtection])
        #else
        try data.write(to:file,options:.atomic)
        #endif
    }
    func disable() throws {
        if FileManager.default.fileExists(atPath:file.path) { try FileManager.default.removeItem(at:file) }
    }
}

struct SkyTimings {
    private(set) var handshakeMS: Int?
    private(set) var responseMS: Int?
    private(set) var totalMS = 0
    private(set) var completed = 0
    private(set) var audioBytes = 0
    private var start: Double?
    mutating func begin(_ now: Double) { start = now }
    mutating func cancel() { start = nil }
    mutating func connected(_ elapsed: Double) { handshakeMS = Self.ms(elapsed) }
    mutating func sent(_ bytes: Int) { if (1...96_000).contains(bytes) { audioBytes += bytes } }
    mutating func end(_ now: Double) {
        guard let start else { return }
        let duration = Self.ms(now - start)
        self.start = nil
        completed += 1
        totalMS += duration
        responseMS = duration
    }
    private static func ms(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        return Int(min(3600,max(0,value)) * 1000)
    }
    var report: String {
        var items = ["完成 \(completed) 次"]
        if let handshakeMS { items.append("握手 \(handshakeMS) ms") }
        if let responseMS { items += ["最近 \(responseMS) ms","平均 \(totalMS / max(1,completed)) ms"] }
        if audioBytes > 0 { items.append("上行音频 \(audioBytes / 48) ms") }
        return items.joined(separator:" · ")
    }
}

struct SkyPastePermit {
    private let text: String
    private let revision: Int
    private let expires: Double
    init(_ text: String, revision: Int, now: Double) throws {
        guard Self.valid(text) else { throw SkyIssue.invalid }
        self.text = text
        self.revision = revision
        expires = now + 90
    }
    static func valid(_ text: String) -> Bool {
        (1...4096).contains(text.utf8.count) && !text.unicodeScalars.contains {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .lineSeparator ||
            $0.properties.generalCategory == .paragraphSeparator
        }
    }
    static func viaKeys(_ text: String) -> Bool {
        (1...32).contains(text.utf8.count) && text.utf8.allSatisfy { (32...126).contains($0) }
    }
    func allows(_ value: String, revision: Int, now: Double) -> Bool {
        text.utf8.elementsEqual(value.utf8) && revision == self.revision && now < expires
    }
}
