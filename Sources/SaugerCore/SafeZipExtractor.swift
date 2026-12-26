import Foundation
#if canImport(Compression)
import Compression
#endif

/// Bounded, security-hardened ZIP32/ZIP64 extractor supporting Store (0) and Deflate (8).
/// Protects against path traversal (Zip Slip), escaping symlinks, special files,
/// CRC corruption, and zip bombs.
enum SafeZipExtractor {
    struct Limits: Sendable {
        var maxArchiveBytes: Int64 = 512 * 1024 * 1024
        var maxEntries: Int = 60_000
        var maxFileBytes: Int64 = 64 * 1024 * 1024
        var maxTotalBytes: Int64 = 1024 * 1024 * 1024
        var maxSymlinkBytes: Int = 4096
    }

    struct Result: Equatable, Sendable {
        let extractedFiles: Int
        let extractedDirectories: Int
        let extractedSymlinks: Int
        let totalBytes: Int64
    }

    private struct CentralEntry {
        let name: String
        let compressionMethod: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let versionMadeBy: UInt16
        let externalAttributes: UInt32
        let generalPurposeFlag: UInt16

        var unixMode: UInt32 { (externalAttributes >> 16) & 0o177777 }
        var fileType: UInt32 { unixMode & 0o170000 }
        var isUnixCreator: Bool { (versionMadeBy >> 8) == 3 || (versionMadeBy >> 8) == 19 }
        var isSymlink: Bool { fileType == 0o120000 }
        var isDirectory: Bool { name.hasSuffix("/") || fileType == 0o040000 }
        var isSpecialFile: Bool {
            [0o010000, 0o020000, 0o060000, 0o140000].contains(fileType)
        }
        var isExecutable: Bool { (unixMode & 0o111) != 0 }
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        var v = UInt32(index)
        for _ in 0..<8 { v = (v & 1) == 1 ? (v >> 1) ^ 0xEDB88320 : (v >> 1) }
        return v
    }

    static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(UInt32.max) { ($0 >> 8) ^ crcTable[Int(UInt8(truncatingIfNeeded: $0) ^ $1)] }
    }

    static func extract(
        archive: URL,
        to destination: URL,
        limits: Limits = Limits(),
        onProgress: ((Int) -> Void)? = nil
    ) throws -> Result {
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: archive.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize >= 22, fileSize <= limits.maxArchiveBytes else {
            throw Failure("ZIP 压缩包无效、为空或超过大小限制")
        }

        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        guard Int64(data.count) == fileSize else {
            throw Failure("无法完整读取 ZIP 压缩包")
        }

        let entries = try parseCentralDirectory(data: data, limits: limits)
        guard !entries.isEmpty else {
            throw Failure("ZIP 压缩包为空")
        }

        try fm.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let canonicalDest = destination.resolvingSymlinksInPath()
        let destComponents = canonicalDest.pathComponents

        var seenPaths = Set<String>()
        var filesCount = 0
        var dirsCount = 0
        var symlinksCount = 0
        var totalBytes: Int64 = 0
        var pendingSymlinks = [(linkURL: URL, relativePath: String, target: String)]()

        for (index, entry) in entries.enumerated() {
            if index % 64 == 0 {
                try Task.checkCancellation()
                onProgress?(index)
            }
            if shouldIgnoreMetadataPath(entry.name) { continue }
            guard (entry.generalPurposeFlag & 0x1) == 0 else {
                throw Failure("不支持加密的 ZIP 压缩包")
            }
            guard !entry.isSpecialFile else {
                throw Failure("压缩包包含不允许的特殊设备文件：\(entry.name)")
            }

            let cleanPath = try sanitizeEntryPath(entry.name)
            let normalizedKey = cleanPath.lowercased()
            if entry.isDirectory {
                let dirURL = try safeDestinationURL(relative: cleanPath, under: canonicalDest, destComponents: destComponents)
                if !fm.fileExists(atPath: dirURL.path) {
                    try ensureNoSymlinkParent(for: dirURL, stopAt: canonicalDest)
                    try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
                    dirsCount += 1
                }
                continue
            }

            guard seenPaths.insert(normalizedKey).inserted else {
                throw Failure("压缩包存在重复路径：\(cleanPath)")
            }

            let targetURL = try safeDestinationURL(relative: cleanPath, under: canonicalDest, destComponents: destComponents)
            try ensureNoSymlinkParent(for: targetURL.deletingLastPathComponent(), stopAt: canonicalDest)
            if !fm.fileExists(atPath: targetURL.deletingLastPathComponent().path) {
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            }

            let remainingBudget = limits.maxTotalBytes - totalBytes
            let entryLimit = entry.isSymlink
                ? Int64(limits.maxSymlinkBytes)
                : min(limits.maxFileBytes, remainingBudget)
            guard entryLimit >= 0 else {
                throw Failure("解压后总大小超过限制，已中止")
            }

            let payload = try readEntryPayload(entry, from: data, maxOutputBytes: entryLimit)
            guard crc32(payload) == entry.crc32 else {
                throw Failure("压缩包文件 CRC32 校验失败：\(cleanPath)")
            }

            if entry.isSymlink {
                guard let linkTarget = String(data: payload, encoding: .utf8),
                      !linkTarget.isEmpty,
                      linkTarget.utf8.count <= limits.maxSymlinkBytes else {
                    throw Failure("压缩包包含无效的符号链接：\(cleanPath)")
                }
                if isKnownExternalAppleXcodeTestSymlink(relativePath: cleanPath, target: linkTarget) {
                    continue
                }
                try validateSymlinkTarget(linkTarget, linkRelativePath: cleanPath)
                pendingSymlinks.append((targetURL, cleanPath, linkTarget))
                symlinksCount += 1
            } else {
                totalBytes += Int64(payload.count)
                guard totalBytes <= limits.maxTotalBytes else {
                    throw Failure("解压后总大小超过限制，已中止")
                }
                try payload.write(to: targetURL, options: .withoutOverwriting)
                #if !os(Windows)
                if entry.isExecutable {
                    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetURL.path)
                } else {
                    try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: targetURL.path)
                }
                #endif
                filesCount += 1
            }
        }

        // Create validated symlinks after regular files/directories, then verify none escape.
        for item in pendingSymlinks {
            try Task.checkCancellation()
            try ensureNoSymlinkParent(for: item.linkURL.deletingLastPathComponent(), stopAt: canonicalDest)
            guard !fm.fileExists(atPath: item.linkURL.path) else {
                throw Failure("符号链接与已有路径冲突：\(item.relativePath)")
            }
            try fm.createSymbolicLink(atPath: item.linkURL.path, withDestinationPath: item.target)
            let resolved = item.linkURL.resolvingSymlinksInPath()
            guard resolved.pathComponents.starts(with: destComponents) else {
                throw Failure("检测到逃逸目标目录的恶意符号链接：\(item.relativePath)")
            }
        }

        // Final full-tree symlink confinement verification (handles chained symlinks).
        for item in pendingSymlinks {
            let resolved = item.linkURL.resolvingSymlinksInPath()
            guard resolved.pathComponents.starts(with: destComponents) else {
                throw Failure("符号链接解析超出安全目录：\(item.relativePath)")
            }
        }

        onProgress?(entries.count)
        return Result(
            extractedFiles: filesCount,
            extractedDirectories: dirsCount,
            extractedSymlinks: symlinksCount,
            totalBytes: totalBytes
        )
    }

    private static func shouldIgnoreMetadataPath(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed == "__MACOSX" || trimmed.hasPrefix("__MACOSX/") { return true }
        let last = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
        return last == ".DS_Store" || last.hasPrefix("._")
    }

    static func sanitizeEntryPath(_ raw: String) throws -> String {
        guard !raw.isEmpty,
              !raw.hasPrefix("/"),
              !raw.contains("\\"),
              !raw.contains("\0"),
              raw.rangeOfCharacter(from: .controlCharacters) == nil,
              raw.utf8.count <= 1024 else {
            throw Failure("压缩包包含非法路径：\(raw)")
        }
        let stripped = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        let parts = stripped.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else {
            throw Failure("压缩包包含空路径")
        }
        for part in parts {
            guard !part.isEmpty, part != ".", part != "..", !part.contains(":") else {
                throw Failure("检测到路径穿越或非法路径项：\(raw)")
            }
        }
        return parts.joined(separator: "/")
    }

    /// Apple's official Xcode iPhoneOS.sdk ships 4 platform-relative test framework symlinks
    /// pointing to `iPhoneOS.platform/Developer/Library/{Frameworks,PrivateFrameworks}/...`.
    /// Skipping these exact stubs prevents dangling/escaping symlinks in standalone installs
    /// while keeping every other escaping symlink strictly blocked.
    static func isKnownExternalAppleXcodeTestSymlink(relativePath: String, target: String) -> Bool {
        let exactAllowed: [String: String] = [
            "System/Library/Frameworks/XCTest.framework": "../../../../../Library/Frameworks/XCTest.framework",
            "System/Library/Frameworks/XCTestCore.framework": "../../../../../Library/PrivateFrameworks/XCTestCore.framework",
            "System/Library/Frameworks/XCUIAutomation.framework": "../../../../../Library/Frameworks/XCUIAutomation.framework",
            "System/Library/Frameworks/Testing.framework": "../../../../../Library/Frameworks/Testing.framework"
        ]
        if let expected = exactAllowed[relativePath] {
            return expected == target
        }
        if let slash = relativePath.firstIndex(of: "/") {
            let stripped = String(relativePath[relativePath.index(after: slash)...])
            if let expected = exactAllowed[stripped] {
                return expected == target
            }
        }
        return false
    }

    static func validateSymlinkTarget(_ target: String, linkRelativePath: String) throws {
        guard !target.isEmpty,
              !target.hasPrefix("/"),
              !target.contains("\\"),
              !target.contains("\0"),
              !target.contains(":"),
              target.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Failure("检测到不允许的绝对或异常符号链接：\(linkRelativePath) -> \(target)")
        }
        // Compute lexical path of target relative to the symlink's parent directory.
        var stack = linkRelativePath.split(separator: "/").dropLast().map(String.init)
        for component in target.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            if component == "." { continue }
            if component == ".." {
                guard !stack.isEmpty else {
                    throw Failure("检测到逃逸目录的符号链接：\(linkRelativePath) -> \(target)")
                }
                stack.removeLast()
            } else {
                stack.append(component)
            }
        }
        guard !stack.isEmpty else {
            throw Failure("符号链接不能指向根目录：\(linkRelativePath)")
        }
    }

    private static func safeDestinationURL(relative: String, under root: URL, destComponents: [String]) throws -> URL {
        var cursor = root
        for part in relative.split(separator: "/").map(String.init) {
            cursor = cursor.appendingPathComponent(part)
        }
        let standardized = cursor.standardizedFileURL
        guard standardized.pathComponents.starts(with: destComponents) else {
            throw Failure("解压目标路径超出安全目录：\(relative)")
        }
        return standardized
    }

    private static func ensureNoSymlinkParent(for url: URL, stopAt root: URL) throws {
        let fm = FileManager.default
        let rootParts = root.pathComponents
        var cursor = url
        while cursor.pathComponents.count > rootParts.count {
            if (try? fm.destinationOfSymbolicLink(atPath: cursor.path)) != nil {
                throw Failure("检测到通过符号链接目录写入：\(cursor.lastPathComponent)")
            }
            cursor = cursor.deletingLastPathComponent()
        }
    }

    // MARK: - Central Directory Parsing

    private static func readU16(_ data: Data, at offset: Int) throws -> UInt16 {
        guard offset >= 0, offset + 2 <= data.count else { throw Failure("ZIP 结构截断") }
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readU32(_ data: Data, at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { throw Failure("ZIP 结构截断") }
        return UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readU64(_ data: Data, at offset: Int) throws -> UInt64 {
        let lo = UInt64(try readU32(data, at: offset))
        let hi = UInt64(try readU32(data, at: offset + 4))
        return lo | (hi << 32)
    }

    private static func parseCentralDirectory(data: Data, limits: Limits) throws -> [CentralEntry] {
        let maxScan = min(data.count, 65_557)
        let startScan = data.count - maxScan
        var eocdOffset: Int?
        var pos = data.count - 22
        while pos >= startScan {
            if data[pos] == 0x50, data[pos + 1] == 0x4B, data[pos + 2] == 0x05, data[pos + 3] == 0x06 {
                let commentLen = Int(try readU16(data, at: pos + 20))
                if pos + 22 + commentLen == data.count {
                    eocdOffset = pos
                    break
                }
            }
            pos -= 1
        }
        guard let eocd = eocdOffset else {
            throw Failure("无效的 ZIP 文件（缺少中央目录结束标记）")
        }

        var entryCount = UInt64(try readU16(data, at: eocd + 10))
        var cdSize = UInt64(try readU32(data, at: eocd + 12))
        var cdOffset = UInt64(try readU32(data, at: eocd + 16))

        // Check ZIP64 EOCD Locator immediately preceding EOCD.
        if eocd >= 20, try readU32(data, at: eocd - 20) == 0x07064b50 {
            let zip64Offset = try readU64(data, at: eocd - 12)
            guard zip64Offset <= UInt64(data.count - 56),
                  try readU32(data, at: Int(zip64Offset)) == 0x06064b50 else {
                throw Failure("无效的 ZIP64 中央目录")
            }
            let z64 = Int(zip64Offset)
            if entryCount == 0xFFFF { entryCount = try readU64(data, at: z64 + 32) }
            if cdSize == 0xFFFFFFFF { cdSize = try readU64(data, at: z64 + 40) }
            if cdOffset == 0xFFFFFFFF { cdOffset = try readU64(data, at: z64 + 48) }
        }

        guard entryCount <= UInt64(limits.maxEntries) else {
            throw Failure("压缩包条目数超过 \(limits.maxEntries) 上限")
        }
        guard cdOffset <= UInt64(data.count), cdSize <= UInt64(data.count) - cdOffset else {
            throw Failure("ZIP 中央目录范围无效")
        }

        var cursor = Int(cdOffset)
        let end = cursor + Int(cdSize)
        var entries = [CentralEntry]()
        entries.reserveCapacity(Int(min(entryCount, 4096)))

        for _ in 0..<Int(entryCount) {
            guard cursor + 46 <= end,
                  try readU32(data, at: cursor) == 0x02014b50 else {
                throw Failure("ZIP 中央目录记录损坏")
            }
            let versionMadeBy = try readU16(data, at: cursor + 4)
            let flag = try readU16(data, at: cursor + 8)
            let method = try readU16(data, at: cursor + 10)
            let crc = try readU32(data, at: cursor + 16)
            var compSize = UInt64(try readU32(data, at: cursor + 20))
            var uncompSize = UInt64(try readU32(data, at: cursor + 24))
            let nameLen = Int(try readU16(data, at: cursor + 28))
            let extraLen = Int(try readU16(data, at: cursor + 30))
            let commentLen = Int(try readU16(data, at: cursor + 32))
            let extAttr = try readU32(data, at: cursor + 38)
            var localOffset = UInt64(try readU32(data, at: cursor + 42))

            let nameStart = cursor + 46
            let extraStart = nameStart + nameLen
            let nextRecord = extraStart + extraLen + commentLen
            guard nextRecord <= end else {
                throw Failure("ZIP 条目边界越界")
            }

            let nameData = data[nameStart..<extraStart]
            guard let name = String(data: nameData, encoding: .utf8) else {
                throw Failure("ZIP 文件名不是有效的 UTF-8 编码")
            }

            // Parse ZIP64 extra field if any size/offset sentinel is present.
            if uncompSize == 0xFFFFFFFF || compSize == 0xFFFFFFFF || localOffset == 0xFFFFFFFF {
                var ePos = extraStart
                let eEnd = extraStart + extraLen
                while ePos + 4 <= eEnd {
                    let headerID = try readU16(data, at: ePos)
                    let fieldSize = Int(try readU16(data, at: ePos + 2))
                    let bodyStart = ePos + 4
                    guard bodyStart + fieldSize <= eEnd else { break }
                    if headerID == 0x0001 {
                        var fPos = bodyStart
                        if uncompSize == 0xFFFFFFFF, fPos + 8 <= bodyStart + fieldSize {
                            uncompSize = try readU64(data, at: fPos); fPos += 8
                        }
                        if compSize == 0xFFFFFFFF, fPos + 8 <= bodyStart + fieldSize {
                            compSize = try readU64(data, at: fPos); fPos += 8
                        }
                        if localOffset == 0xFFFFFFFF, fPos + 8 <= bodyStart + fieldSize {
                            localOffset = try readU64(data, at: fPos)
                        }
                        break
                    }
                    ePos = bodyStart + fieldSize
                }
            }

            entries.append(CentralEntry(
                name: name,
                compressionMethod: method,
                crc32: crc,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: localOffset,
                versionMadeBy: versionMadeBy,
                externalAttributes: extAttr,
                generalPurposeFlag: flag
            ))
            cursor = nextRecord
        }

        return entries
    }

    private static func readEntryPayload(_ entry: CentralEntry, from data: Data, maxOutputBytes: Int64) throws -> Data {
        guard entry.uncompressedSize <= UInt64(max(0, maxOutputBytes)) else {
            throw Failure("单文件或总解压大小超过安全上限：\(entry.name)")
        }
        guard entry.localHeaderOffset <= UInt64(data.count - 30) else {
            throw Failure("ZIP 本地文件头偏移无效：\(entry.name)")
        }
        let local = Int(entry.localHeaderOffset)
        guard try readU32(data, at: local) == 0x04034b50 else {
            throw Failure("ZIP 本地文件头损坏：\(entry.name)")
        }
        let localNameLen = Int(try readU16(data, at: local + 26))
        let localExtraLen = Int(try readU16(data, at: local + 28))
        let payloadStart = local + 30 + localNameLen + localExtraLen
        guard entry.compressedSize <= UInt64(data.count - payloadStart) else {
            throw Failure("ZIP 压缩数据范围越界：\(entry.name)")
        }
        let compressed = data[payloadStart..<(payloadStart + Int(entry.compressedSize))]

        switch entry.compressionMethod {
        case 0:
            guard UInt64(compressed.count) == entry.uncompressedSize else {
                throw Failure("ZIP 未压缩文件大小不匹配：\(entry.name)")
            }
            return Data(compressed)
        case 8:
            let output = try inflateRawDeflate(compressed, expectedSize: Int(entry.uncompressedSize), maxOutputBytes: Int(maxOutputBytes))
            guard UInt64(output.count) == entry.uncompressedSize else {
                throw Failure("ZIP 解压后大小与声明不一致：\(entry.name)")
            }
            return output
        default:
            throw Failure("不支持的 ZIP 压缩算法（method=\(entry.compressionMethod)）：\(entry.name)")
        }
    }

    // MARK: - Raw RFC 1951 Deflate Inflate

    static func inflateRawDeflate(_ compressed: Data, expectedSize: Int, maxOutputBytes: Int) throws -> Data {
        #if canImport(Compression)
        return try inflateWithAppleCompression(compressed, expectedSize: expectedSize, maxOutputBytes: maxOutputBytes)
        #else
        return try PureDeflateInflater.inflate(compressed, maxOutputBytes: maxOutputBytes)
        #endif
    }

    #if canImport(Compression)
    private static func inflateWithAppleCompression(_ compressed: Data, expectedSize: Int, maxOutputBytes: Int) throws -> Data {
        if expectedSize == 0 && compressed.isEmpty { return Data() }
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        let dummy = stream.dst_ptr
        defer { dummy.deallocate() }
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw Failure("无法初始化 ZIP 解压流")
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { buffer.deallocate() }

        var output = Data()
        output.reserveCapacity(min(max(expectedSize, 0), maxOutputBytes))

        return try compressed.withUnsafeBytes { rawSrc -> Data in
            let srcBase = rawSrc.bindMemory(to: UInt8.self).baseAddress
            stream.src_ptr = srcBase ?? UnsafePointer<UInt8>(bitPattern: 1)!
            stream.src_size = compressed.count

            while true {
                stream.dst_ptr = buffer
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    guard output.count + produced <= maxOutputBytes else {
                        throw Failure("解压数据超出安全上限（疑似压缩炸弹）")
                    }
                    output.append(buffer, count: produced)
                }
                switch status {
                case COMPRESSION_STATUS_OK:
                    continue
                case COMPRESSION_STATUS_END:
                    return output
                default:
                    throw Failure("ZIP Deflate 解压失败，数据可能已损坏")
                }
            }
        }
    }
    #endif
}

#if !canImport(Compression)
/// Spec-compliant RFC 1951 raw DEFLATE decoder for non-Apple host test platforms (Windows/Linux).
private struct PureDeflateInflater {
    private let bytes: [UInt8]
    private var bytePos = 0
    private var bitBuf: UInt32 = 0
    private var bitCount = 0

    private struct Huffman {
        let maxBits: Int
        let counts: [Int]
        let symbols: [Int]

        init(lengths: [Int]) throws {
            let maxL = lengths.max() ?? 0
            guard maxL <= 15 else { throw Failure("Deflate Huffman 码长无效") }
            var counts = Array(repeating: 0, count: 16)
            for l in lengths where l > 0 { counts[l] += 1 }
            var left = 1
            for bits in 1...15 {
                left <<= 1
                left -= counts[bits]
                if left < 0 { throw Failure("Deflate Huffman 树溢出") }
            }
            var offsets = Array(repeating: 0, count: 16)
            for bits in 1..<15 { offsets[bits + 1] = offsets[bits] + counts[bits] }
            var symbols = Array(repeating: 0, count: lengths.count)
            for (sym, len) in lengths.enumerated() where len > 0 {
                symbols[offsets[len]] = sym
                offsets[len] += 1
            }
            self.maxBits = maxL
            self.counts = counts
            self.symbols = symbols
        }
    }

    private static let lengthBase = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
    ]
    private static let lengthExtra = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
    ]
    private static let distBase = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577
    ]
    private static let distExtra = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
    ]
    private static let codeLengthOrder = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15
    ]

    static func inflate(_ data: Data, maxOutputBytes: Int) throws -> Data {
        var decoder = PureDeflateInflater(bytes: Array(data))
        var out = [UInt8]()
        var isFinal = false
        while !isFinal {
            isFinal = try decoder.readBits(1) == 1
            let btype = try decoder.readBits(2)
            switch btype {
            case 0:
                decoder.alignToByte()
                let len = try decoder.readU16Aligned()
                let nlen = try decoder.readU16Aligned()
                guard (len ^ 0xFFFF) == nlen else { throw Failure("Deflate 未压缩块校验失败") }
                guard decoder.bytePos + Int(len) <= decoder.bytes.count else { throw Failure("Deflate 数据截断") }
                guard out.count + Int(len) <= maxOutputBytes else { throw Failure("解压数据超出安全上限") }
                out.append(contentsOf: decoder.bytes[decoder.bytePos..<(decoder.bytePos + Int(len))])
                decoder.bytePos += Int(len)
            case 1:
                var litLengths = Array(repeating: 0, count: 288)
                for i in 0...143 { litLengths[i] = 8 }
                for i in 144...255 { litLengths[i] = 9 }
                for i in 256...279 { litLengths[i] = 7 }
                for i in 280...287 { litLengths[i] = 8 }
                let distLengths = Array(repeating: 5, count: 32)
                try decoder.decodeBlock(
                    litTree: try Huffman(lengths: litLengths),
                    distTree: try Huffman(lengths: distLengths),
                    out: &out,
                    maxOutputBytes: maxOutputBytes
                )
            case 2:
                let hlit = try decoder.readBits(5) + 257
                let hdist = try decoder.readBits(5) + 1
                let hclen = try decoder.readBits(4) + 4
                guard hlit <= 286, hdist <= 30 else { throw Failure("Deflate 动态头无效") }
                var codeLens = Array(repeating: 0, count: 19)
                for i in 0..<hclen {
                    codeLens[Self.codeLengthOrder[i]] = try decoder.readBits(3)
                }
                let clTree = try Huffman(lengths: codeLens)
                var lengths = [Int]()
                lengths.reserveCapacity(hlit + hdist)
                while lengths.count < hlit + hdist {
                    let sym = try decoder.decodeSymbol(clTree)
                    if sym < 16 {
                        lengths.append(sym)
                    } else if sym == 16 {
                        guard let prev = lengths.last else { throw Failure("Deflate 重复码长无效") }
                        let count = try decoder.readBits(2) + 3
                        lengths.append(contentsOf: repeatElement(prev, count: count))
                    } else if sym == 17 {
                        let count = try decoder.readBits(3) + 3
                        lengths.append(contentsOf: repeatElement(0, count: count))
                    } else if sym == 18 {
                        let count = try decoder.readBits(7) + 11
                        lengths.append(contentsOf: repeatElement(0, count: count))
                    } else {
                        throw Failure("Deflate 码长符号无效")
                    }
                }
                guard lengths.count == hlit + hdist else { throw Failure("Deflate 码长表越界") }
                let litTree = try Huffman(lengths: Array(lengths[0..<hlit]))
                let distTree = try Huffman(lengths: Array(lengths[hlit..<(hlit + hdist)]))
                try decoder.decodeBlock(litTree: litTree, distTree: distTree, out: &out, maxOutputBytes: maxOutputBytes)
            default:
                throw Failure("Deflate 块类型无效")
            }
        }
        return Data(out)
    }

    private mutating func readBits(_ count: Int) throws -> Int {
        if count == 0 { return 0 }
        while bitCount < count {
            guard bytePos < bytes.count else { throw Failure("Deflate 比特流提前结束") }
            bitBuf |= UInt32(bytes[bytePos]) << bitCount
            bytePos += 1
            bitCount += 8
        }
        let mask = (UInt32(1) << count) - 1
        let value = Int(bitBuf & mask)
        bitBuf >>= count
        bitCount -= count
        return value
    }

    private mutating func alignToByte() {
        let discard = bitCount & 7
        bitBuf >>= discard
        bitCount -= discard
    }

    private mutating func readU16Aligned() throws -> UInt16 {
        let lo = try readBits(8)
        let hi = try readBits(8)
        return UInt16(lo | (hi << 8))
    }

    private mutating func decodeSymbol(_ tree: Huffman) throws -> Int {
        var code = 0
        var first = 0
        var index = 0
        for len in 1...tree.maxBits {
            code |= try readBits(1)
            let count = tree.counts[len]
            if code - count < first {
                return tree.symbols[index + (code - first)]
            }
            index += count
            first = (first + count) << 1
            code <<= 1
        }
        throw Failure("Deflate Huffman 解码失败")
    }

    private mutating func decodeBlock(
        litTree: Huffman,
        distTree: Huffman,
        out: inout [UInt8],
        maxOutputBytes: Int
    ) throws {
        while true {
            let sym = try decodeSymbol(litTree)
            if sym < 256 {
                guard out.count < maxOutputBytes else { throw Failure("解压数据超出安全上限") }
                out.append(UInt8(sym))
            } else if sym == 256 {
                return
            } else {
                let lenIdx = sym - 257
                guard lenIdx >= 0, lenIdx < Self.lengthBase.count else { throw Failure("Deflate 长度码无效") }
                let length = Self.lengthBase[lenIdx] + (try readBits(Self.lengthExtra[lenIdx]))
                let distSym = try decodeSymbol(distTree)
                guard distSym >= 0, distSym < Self.distBase.count else { throw Failure("Deflate 距离码无效") }
                let distance = Self.distBase[distSym] + (try readBits(Self.distExtra[distSym]))
                guard distance <= out.count else { throw Failure("Deflate 回溯距离越界") }
                guard out.count + length <= maxOutputBytes else { throw Failure("解压数据超出安全上限") }
                for _ in 0..<length {
                    out.append(out[out.count - distance])
                }
            }
        }
    }
}
#endif
