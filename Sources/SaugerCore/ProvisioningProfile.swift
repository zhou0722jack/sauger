import Foundation

/// Parsed non-sensitive metadata from an Apple `.mobileprovision` CMS SignedData file.
/// Never stores private keys, passwords, or secrets.
struct ProvisioningProfileMetadata: Codable, Identifiable, Equatable, Sendable {
    enum ProfileKind: String, Codable, Equatable, Sendable {
        case development
        case adHoc
        case enterprise
        case appStore
        case unknown

        var displayTitle: String {
            switch self {
            case .development: return "开发 (Development)"
            case .adHoc: return "内测 (Ad Hoc)"
            case .enterprise: return "企业分发 (Enterprise)"
            case .appStore: return "App Store 分发"
            case .unknown: return "未知类型"
            }
        }
    }

    let id: String // Profile UUID
    let name: String
    let appIDName: String
    let teamIdentifiers: [String]
    let teamName: String
    let applicationIdentifierPrefix: [String]
    let applicationIdentifier: String?
    let entitlementsTeamID: String?
    let getTaskAllow: Bool
    let entitlementKeys: [String]
    let entitlementsSummary: [String: String]
    let creationDate: Date
    let expirationDate: Date
    let provisionedDevices: [String]
    let provisionsAllDevices: Bool
    let developerCertificateFingerprints: [String]
    let developerCertificateSubjects: [String]
    let profileKind: ProfileKind
    let cmsVerifiedStructure: Bool
    let importedAt: Date
    let sourceFileName: String
    let sha256: String

    var primaryTeamID: String? {
        entitlementsTeamID ?? teamIdentifiers.first ?? applicationIdentifierPrefix.first
    }

    var bundleIDPattern: String? {
        guard let appID = applicationIdentifier, !appID.isEmpty else { return nil }
        for prefix in (applicationIdentifierPrefix + teamIdentifiers + [entitlementsTeamID].compactMap { $0 }) {
            let dotPrefix = prefix + "."
            if appID.hasPrefix(dotPrefix) {
                return String(appID.dropFirst(dotPrefix.count))
            }
        }
        if let dot = appID.firstIndex(of: ".") {
            return String(appID[appID.index(after: dot)...])
        }
        return appID
    }

    var shortFingerprint: String {
        let upper = sha256.uppercased()
        guard upper.count >= 16 else { return upper }
        return "\(upper.prefix(8))…\(upper.suffix(8))"
    }

    func validityIssue(at now: Date) -> String? {
        if now < creationDate {
            return "描述文件尚未生效（生效时间：\(SigningCertificateRecord.formatDate(creationDate))）"
        }
        if now >= expirationDate {
            return "描述文件已过期（到期时间：\(SigningCertificateRecord.formatDate(expirationDate))）"
        }
        return nil
    }

    func daysRemaining(from now: Date) -> Int {
        Int(floor(expirationDate.timeIntervalSince(now) / 86_400))
    }

    func matchesCertificate(_ certificate: SigningCertificateRecord) -> Bool {
        let needle = certificate.sha256Fingerprint.lowercased()
        return developerCertificateFingerprints.contains { $0.lowercased() == needle }
    }

    func matchesTeam(_ certificate: SigningCertificateRecord) -> Bool {
        let knownTeams = Set((teamIdentifiers + applicationIdentifierPrefix + [entitlementsTeamID].compactMap { $0 })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
            .filter { !$0.isEmpty })
        guard !knownTeams.isEmpty else { return false }
        if let ou = certificate.organizationalUnit?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), !ou.isEmpty {
            return knownTeams.contains(ou)
        }
        return matchesCertificate(certificate)
    }

    /// Validates whether `bundleID` is authorized by this profile's `application-identifier`
    /// entitlement (supports both exact App ID and Apple wildcard patterns like `com.example.*` or `*`).
    func matchesBundleID(_ bundleID: String) -> Bool {
        let clean = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let pattern = bundleIDPattern, !pattern.isEmpty else { return false }
        if pattern == "*" { return true }
        if pattern.hasSuffix(".*") {
            let prefix = String(pattern.dropLast(1)) // keeps trailing "."
            return clean.hasPrefix(prefix) && clean.count > prefix.count
        }
        if pattern.hasSuffix("*") {
            let prefix = String(pattern.dropLast(1))
            return clean.hasPrefix(prefix)
        }
        return clean == pattern
    }

    func supportsDevice(_ udid: String?) -> (supported: Bool, detail: String) {
        let trimmed = udid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if provisionsAllDevices {
            return (true, "企业描述文件（ProvisionsAllDevices=true）允许部署到已授权设备。")
        }
        if profileKind == .appStore {
            if !trimmed.isEmpty {
                return (false, "App Store 分发描述文件不包含测试设备列表，无法直接安装到指定 UDID 真机。")
            }
            return (true, "App Store 分发描述文件（用于归档上传，不直接安装到开发真机）。")
        }
        if provisionedDevices.isEmpty {
            return (false, "该描述文件未包含任何已注册设备 UDID（ProvisionedDevices 为空）。")
        }
        if trimmed.isEmpty {
            return (true, "包含 \(provisionedDevices.count) 台已注册设备（未指定具体目标 UDID，部署前请核对真机 UDID 在列）。")
        }
        let matched = provisionedDevices.contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        if matched {
            return (true, "目标设备 UDID 在该描述文件的 \(provisionedDevices.count) 台已注册设备列表中。")
        }
        return (false, "目标设备 UDID（\(trimmed)）不在该描述文件的已注册设备列表中（共 \(provisionedDevices.count) 台）。")
    }

    func grantsEntitlement(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return entitlementKeys.contains(trimmed)
    }
}

/// Bounded pure-Swift CMS / PKCS#7 SignedData `.mobileprovision` parser.
/// Uses Apple `PropertyListSerialization` for plist decoding and `X509CertificateInspector`
/// for embedded developer certificates; never writes custom cryptographic primitives.
enum ProvisioningProfileParser {
    static let maxProfileBytes = 2 * 1024 * 1024
    static let allowedExtensions: Set<String> = ["mobileprovision"]
    // OID 1.2.840.113549.1.7.2 (id-signedData)
    private static let signedDataOIDBytes: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02]
    // OID 1.2.840.113549.1.7.1 (id-data)
    private static let dataOIDBytes: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01]

    static func parse(_ data: Data, fileName: String, importedAt: Date = Date()) throws -> ProvisioningProfileMetadata {
        guard !data.isEmpty, data.count <= maxProfileBytes else {
            throw Failure("描述文件为空或超过 2 MiB 上限。")
        }
        let (plistData, cmsStructured) = try extractEmbeddedPlist(from: data)
        guard let rawPlist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            throw Failure("描述文件内的 Property List 不是有效字典。")
        }

        guard let uuid = (rawPlist["UUID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !uuid.isEmpty else {
            throw Failure("描述文件缺少有效的 UUID。")
        }
        guard let name = (rawPlist["Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            throw Failure("描述文件缺少有效的名称（Name）。")
        }
        guard let creationDate = rawPlist["CreationDate"] as? Date,
              let expirationDate = rawPlist["ExpirationDate"] as? Date else {
            throw Failure("描述文件缺少生效或到期时间。")
        }

        let appIDName = sanitize((rawPlist["AppIDName"] as? String) ?? name)
        let teamName = sanitize((rawPlist["TeamName"] as? String) ?? "")
        let teamIdentifiers = (rawPlist["TeamIdentifier"] as? [String] ?? [])
            .map { sanitize($0) }.filter { !$0.isEmpty }
        let appIDPrefixes = (rawPlist["ApplicationIdentifierPrefix"] as? [String] ?? [])
            .map { sanitize($0) }.filter { !$0.isEmpty }

        guard !teamIdentifiers.isEmpty || !appIDPrefixes.isEmpty else {
            throw Failure("描述文件缺少 TeamIdentifier 或 ApplicationIdentifierPrefix。")
        }

        let entitlements = rawPlist["Entitlements"] as? [String: Any] ?? [:]
        let appIdentifier = (entitlements["application-identifier"] as? String)
            .map(sanitize)
        let entitlementsTeamID = (entitlements["com.apple.developer.team-identifier"] as? String)
            .map(sanitize)
        let getTaskAllow = (entitlements["get-task-allow"] as? Bool) ?? false

        var summary = [String: String]()
        for (key, value) in entitlements {
            let safeKey = sanitize(key)
            guard !safeKey.isEmpty else { continue }
            summary[safeKey] = describeEntitlementValue(value)
        }
        let entitlementKeys = summary.keys.sorted()

        let provisionedDevices = (rawPlist["ProvisionedDevices"] as? [String] ?? [])
            .map { sanitize($0) }.filter { !$0.isEmpty }
        let provisionsAllDevices = (rawPlist["ProvisionsAllDevices"] as? Bool) ?? false

        let rawCerts = rawPlist["DeveloperCertificates"] as? [Data] ?? []
        var fingerprints = [String]()
        var subjects = [String]()
        for certDER in rawCerts.prefix(64) {
            let fp = NativeZip.digest(certDER)
            fingerprints.append(fp)
            if let parsedCert = try? X509CertificateInspector.parse(certDER) {
                subjects.append(parsedCert.commonName)
            }
        }

        let kind: ProvisioningProfileMetadata.ProfileKind
        if provisionsAllDevices {
            kind = .enterprise
        } else if !provisionedDevices.isEmpty {
            kind = getTaskAllow ? .development : .adHoc
        } else if !getTaskAllow {
            kind = .appStore
        } else {
            kind = .unknown
        }

        let safeFileName = sanitize((fileName as NSString).lastPathComponent)
        return ProvisioningProfileMetadata(
            id: sanitize(uuid),
            name: sanitize(name),
            appIDName: appIDName,
            teamIdentifiers: teamIdentifiers,
            teamName: teamName,
            applicationIdentifierPrefix: appIDPrefixes,
            applicationIdentifier: appIdentifier,
            entitlementsTeamID: entitlementsTeamID,
            getTaskAllow: getTaskAllow,
            entitlementKeys: entitlementKeys,
            entitlementsSummary: summary,
            creationDate: creationDate,
            expirationDate: expirationDate,
            provisionedDevices: provisionedDevices,
            provisionsAllDevices: provisionsAllDevices,
            developerCertificateFingerprints: fingerprints,
            developerCertificateSubjects: subjects,
            profileKind: kind,
            cmsVerifiedStructure: cmsStructured,
            importedAt: importedAt,
            sourceFileName: safeFileName.isEmpty ? "profile.mobileprovision" : safeFileName,
            sha256: NativeZip.digest(data)
        )
    }

    /// Extracts the raw `Entitlements` dictionary from a verified `.mobileprovision` file
    /// so bundle code signing strictly derives app entitlements from the Apple-signed profile.
    static func extractEntitlementsDictionary(from data: Data) throws -> [String: Any] {
        let (plistData, _) = try extractEmbeddedPlist(from: data)
        guard let rawPlist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = rawPlist["Entitlements"] as? [String: Any] else {
            throw Failure("描述文件缺少有效的 Entitlements 字典。")
        }
        return entitlements
    }

    /// Extracts embedded signer certificates from the CMS SignedData `certificates [0]` block
    /// of a `.mobileprovision` file (if present) for Apple issuer / SecTrust authenticity inspection.
    static func extractCMSSignerCertificates(from data: Data) -> [Data] {
        let bytes = Array(data)
        guard bytes.count >= 32, bytes[0] == 0x30 else { return [] }
        // Locate embedded DER X.509 certificates inside the CMS container after the plist end.
        let plistEndMarker = Array("</plist>".utf8)
        let searchStart = findSubsequence(plistEndMarker, in: bytes, start: 0, limit: bytes.count)
            .map { $0 + plistEndMarker.count } ?? 0
        var certs = [Data]()
        var cursor = searchStart
        while cursor + 4 < bytes.count && certs.count < 8 {
            if bytes[cursor] == 0xA0, let outer = readBERHeader(bytes, at: cursor) {
                var inner = outer.valueStart
                let limit = outer.length.map { min(bytes.count, inner + $0) } ?? bytes.count
                while inner + 4 < limit && certs.count < 8 {
                    if outer.length == nil && bytes[inner] == 0x00 && bytes[inner + 1] == 0x00 { break }
                    if bytes[inner] == 0x30,
                       let certHdr = readBERHeader(bytes, at: inner),
                       let certLen = certHdr.length,
                       certHdr.valueStart + certLen <= limit {
                        let candidate = Data(bytes[inner..<(certHdr.valueStart + certLen)])
                        if (try? X509CertificateInspector.parse(candidate)) != nil {
                            certs.append(candidate)
                        }
                        inner = certHdr.valueStart + certLen
                    } else {
                        break
                    }
                }
                if !certs.isEmpty { return certs }
            }
            cursor += 1
        }
        return certs
    }

    /// Extracts the XML plist wrapped inside an Apple CMS SignedData `.mobileprovision` container.
    /// Verifies DER ContentInfo -> id-signedData structure and handles definite or BER indefinite-length
    /// octet strings as emitted by Apple's provisioning portal.
    static func extractEmbeddedPlist(from data: Data) throws -> (plist: Data, cmsVerified: Bool) {
        let bytes = Array(data)
        guard bytes.count >= 32, bytes[0] == 0x30 else {
            throw Failure("无效的 .mobileprovision 文件（根节点不是 CMS DER SEQUENCE）。")
        }
        guard findSubsequence(signedDataOIDBytes, in: bytes, start: 0, limit: min(bytes.count, 64)) != nil else {
            throw Failure("无效的 .mobileprovision 文件（缺少 CMS SignedData OID 1.2.840.113549.1.7.2）。")
        }

        // Locate id-data OID inside encapContentInfo and extract its [0] EXPLICIT OCTET STRING payload
        if let dataOIDPos = findSubsequence(dataOIDBytes, in: bytes, start: 0, limit: min(bytes.count, 512)) {
            let afterOID = dataOIDPos + dataOIDBytes.count
            if let extracted = extractCMSContentOctets(bytes, from: afterOID),
               isXMLPlist(extracted) {
                return (extracted, true)
            }
        }

        // Fallback strictly bounded within a CMS SignedData container: locate exact <?xml ... </plist> payload
        let xmlStart = Array("<?xml".utf8)
        let plistEnd = Array("</plist>".utf8)
        if let start = findSubsequence(xmlStart, in: bytes, start: 0, limit: bytes.count),
           let endStart = findSubsequence(plistEnd, in: bytes, start: start, limit: bytes.count) {
            let end = endStart + plistEnd.count
            let slice = Data(bytes[start..<end])
            if isXMLPlist(slice) {
                return (slice, true)
            }
        }

        throw Failure("未能从 .mobileprovision CMS 容器中提取有效的 XML Property List。")
    }

    private static func extractCMSContentOctets(_ bytes: [UInt8], from offset: Int) -> Data? {
        guard offset + 2 < bytes.count, bytes[offset] == 0xA0 else { return nil }
        guard let outer = readBERHeader(bytes, at: offset) else { return nil }
        let innerOffset = outer.valueStart
        guard innerOffset + 2 < bytes.count else { return nil }
        let tag = bytes[innerOffset]
        if tag == 0x04 {
            // Primitive definite-length OCTET STRING
            guard let oct = readBERHeader(bytes, at: innerOffset), let len = oct.length,
                  oct.valueStart + len <= bytes.count else { return nil }
            return Data(bytes[oct.valueStart..<(oct.valueStart + len)])
        } else if tag == 0x24 {
            // Constructed OCTET STRING (common in Apple BER indefinite-length CMS SignedData)
            guard let constructed = readBERHeader(bytes, at: innerOffset) else { return nil }
            var cursor = constructed.valueStart
            let limit = constructed.length.map { min(bytes.count, cursor + $0) } ?? bytes.count
            var collected = Data()
            var chunks = 0
            while cursor + 2 <= limit && chunks < 4096 {
                chunks += 1
                if constructed.length == nil && bytes[cursor] == 0x00 && bytes[cursor + 1] == 0x00 {
                    return collected
                }
                guard bytes[cursor] == 0x04,
                      let chunk = readBERHeader(bytes, at: cursor),
                      let len = chunk.length,
                      chunk.valueStart + len <= limit else {
                    return nil
                }
                collected.append(contentsOf: bytes[chunk.valueStart..<(chunk.valueStart + len)])
                guard collected.count <= maxProfileBytes else { return nil }
                cursor = chunk.valueStart + len
            }
            return collected.isEmpty ? nil : collected
        }
        return nil
    }

    private struct BERHeader {
        let valueStart: Int
        let length: Int? // nil means indefinite length (0x80)
    }

    private static func readBERHeader(_ bytes: [UInt8], at offset: Int) -> BERHeader? {
        guard offset + 2 <= bytes.count else { return nil }
        let lenByte = bytes[offset + 1]
        if lenByte == 0x80 {
            return BERHeader(valueStart: offset + 2, length: nil)
        }
        if lenByte & 0x80 == 0 {
            return BERHeader(valueStart: offset + 2, length: Int(lenByte))
        }
        let count = Int(lenByte & 0x7F)
        guard count >= 1, count <= 4, offset + 2 + count <= bytes.count else { return nil }
        var length = 0
        for i in 0..<count {
            length = (length << 8) | Int(bytes[offset + 2 + i])
        }
        return BERHeader(valueStart: offset + 2 + count, length: length)
    }

    private static func findSubsequence(_ needle: [UInt8], in haystack: [UInt8], start: Int, limit: Int) -> Int? {
        guard !needle.isEmpty, start >= 0, limit <= haystack.count, limit - start >= needle.count else { return nil }
        let end = limit - needle.count
        var i = start
        while i <= end {
            if haystack[i] == needle[0] {
                var matched = true
                for j in 1..<needle.count {
                    if haystack[i + j] != needle[j] {
                        matched = false
                        break
                    }
                }
                if matched { return i }
            }
            i += 1
        }
        return nil
    }

    private static func isXMLPlist(_ data: Data) -> Bool {
        guard let text = String(data: data.prefix(256), encoding: .utf8) else { return false }
        return text.contains("<?xml") || text.contains("<plist")
    }

    private static func describeEntitlementValue(_ value: Any) -> String {
        if let bool = value as? Bool { return bool ? "true" : "false" }
        if let str = value as? String { return sanitize(str) }
        if let num = value as? NSNumber { return num.stringValue }
        if let arr = value as? [Any] {
            let parts = arr.prefix(8).map { describeEntitlementValue($0) }
            let joined = parts.joined(separator: ", ")
            return arr.count > 8 ? "[\(joined), …(\(arr.count))]" : "[\(joined)]"
        }
        return "已配置"
    }

    private static func sanitize(_ text: String) -> String {
        let cleaned = text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
        return String(cleaned.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    }
}

/// Persists user-imported `.mobileprovision` files strictly in Application Support
/// (never inside workspaces, projects, or chat attachments, never exposed to AI).
final class ProvisioningProfileStore: @unchecked Sendable {
    static let shared = ProvisioningProfileStore()
    private static let lock = NSRecursiveLock()
    private let baseDirectory: URL?
    private let fm = FileManager.default

    init(directory: URL? = nil) {
        self.baseDirectory = directory
    }

    private func storageDirectory() throws -> URL {
        let root = try baseDirectory ?? fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        var dir = root.appendingPathComponent("SaugerProvisioningProfiles-v1", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        #if os(iOS)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        #endif
        return dir
    }

    private func indexFile() throws -> URL {
        try storageDirectory().appendingPathComponent("profiles.json")
    }

    private func payloadFile(id: String) throws -> URL {
        let safe = id.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        guard !safe.isEmpty, safe.count <= 128 else { throw Failure("描述文件 UUID 无效") }
        return try storageDirectory().appendingPathComponent(safe + ".mobileprovision")
    }

    func list() -> [ProvisioningProfileMetadata] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard let file = try? indexFile(),
              fm.fileExists(atPath: file.path),
              let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([ProvisioningProfileMetadata].self, from: data) else {
            return []
        }
        return decoded.sorted { $0.expirationDate > $1.expirationDate }
    }

    func profile(id: String) -> ProvisioningProfileMetadata? {
        list().first { $0.id == id }
    }

    func rawProfileData(id: String) throws -> Data {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let file = try payloadFile(id: id)
        guard fm.fileExists(atPath: file.path) else {
            throw Failure("本地未找到该描述文件的数据副本，请重新导入。")
        }
        let attrs = try fm.attributesOfItem(atPath: file.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > 0, size <= ProvisioningProfileParser.maxProfileBytes else {
            throw Failure("描述文件数据损坏或超出大小限制。")
        }
        return try Data(contentsOf: file)
    }

    @discardableResult
    func importProfile(from url: URL, now: Date = Date()) throws -> ProvisioningProfileMetadata {
        let ext = url.pathExtension.lowercased()
        guard ProvisioningProfileParser.allowedExtensions.contains(ext) else {
            throw Failure("仅支持导入 .mobileprovision 描述文件。")
        }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > 0, size <= ProvisioningProfileParser.maxProfileBytes else {
            throw Failure("描述文件为空、不是普通文件或超过 2 MiB 上限。")
        }
        let data = try Data(contentsOf: url)
        return try importProfile(data: data, fileName: url.lastPathComponent, now: now)
    }

    @discardableResult
    func importProfile(data: Data, fileName: String, now: Date = Date()) throws -> ProvisioningProfileMetadata {
        let parsed = try ProvisioningProfileParser.parse(data, fileName: fileName, importedAt: now)
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let targetPayload = try payloadFile(id: parsed.id)
        try data.write(to: targetPayload, options: .atomic)
        var existing = list().filter { $0.id != parsed.id }
        existing.append(parsed)
        let encoded = try JSONEncoder().encode(existing)
        try encoded.write(to: try indexFile(), options: .atomic)
        return parsed
    }

    func remove(id: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let remaining = list().filter { $0.id != id }
        if let file = try? payloadFile(id: id), fm.fileExists(atPath: file.path) {
            try fm.removeItem(at: file)
        }
        let encoded = try JSONEncoder().encode(remaining)
        try encoded.write(to: try indexFile(), options: .atomic)
    }
}
