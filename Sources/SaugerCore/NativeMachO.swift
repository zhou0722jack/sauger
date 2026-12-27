import Foundation

/// Only thin arm64 iPhoneOS images are accepted. Never load project binaries.
struct NativeMachO {
    enum Kind: UInt32 { case object = 1, executable = 2, library = 6 }
    var dependencies = [String]()
    var frameworkPath = false
    var installName: String?
    var minimum = 0
    private(set) var hasSignatureCommand = false

    /// For archive inspection, data contains a bounded prefix. The extractor
    /// has already counted and CRC-checked every byte of the original file.
    init(_ data: Data, kind: Kind, inspectedFileSize: Int? = nil) throws {
        let forArchiveInspection = inspectedFileSize != nil
        let fileSize = inspectedFileSize ?? data.count
        let invalid = Failure(forArchiveInspection ? "需要完整的 iPhoneOS 单架构 arm64 应用主程序" : "需要完整、未签名的 iPhoneOS arm64 Mach-O (\(kind))")
        func word(_ pos: Int) -> UInt32 {
            data.withUnsafeBytes { UInt32(littleEndian:$0.loadUnaligned(fromByteOffset:pos,as:UInt32.self)) }
        }
        guard fileSize >= data.count, data.count >= 32, word(0) == 0xfeedfacf, word(4) == 0x0100000c,
              (forArchiveInspection ? [0, 1, 2].contains(word(8) & 0x00ffffff) : (word(8) & 0x00ffffff == 0)),
              word(12) == kind.rawValue,
              word(16) > 0, word(16) <= 4096, word(20) <= data.count - 32 else { throw invalid }
        let end = 32 + Int(word(20))
        var offset = 32, entry = -1, text: Range<Int>?
        for _ in 0..<word(16) {
            guard offset + 8 <= end else { throw invalid }
            let cmd = word(offset), size = Int(word(offset+4))
            guard size >= 8, size % 8 == 0, offset + size <= end else { throw invalid }
            func string(_ start: Int, _ limit: Int) throws -> String {
                guard start >= 0, start < limit, limit <= size else { throw invalid }
                let bytes = data[(offset+start)..<(offset+limit)].prefix { $0 != 0 }
                guard let name = String(bytes:bytes,encoding:.utf8), !name.isEmpty,
                      !name.contains(".."), !name.contains("\\"),
                      name.rangeOfCharacter(from:.controlCharacters) == nil else { throw invalid }
                return name
            }
            switch cmd {
            case 0x19: // LC_SEGMENT_64
                guard size >= 72, Int(word(offset+64)) <= (size-72)/80 else { throw invalid }
                for index in 0..<Int(word(offset+64)) {
                    let base = 72 + index*80
                    if try string(base,base+16) == "__text" {
                        let start = Int(word(offset+base+48)), length = Int(word(offset+base+40))
                        guard word(offset+base+44) == 0, start >= end, length <= fileSize-start else { throw invalid }
                        text = start..<(start+length)
                    }
                }
            case 0x32: // LC_BUILD_VERSION
                guard size >= 24, word(offset+8) == 2, minimum == 0 else { throw invalid }
                minimum = Int(word(offset+12))
            case 0x25: // LC_VERSION_MIN_IPHONEOS
                guard size >= 16, minimum == 0 else { throw invalid }
                minimum = Int(word(offset+8))
            case 0x80000028:
                guard size >= 24, word(offset+12) == 0 else { throw invalid }
                entry = Int(word(offset+8))
            case 0x1d:
                guard forArchiveInspection else { throw Failure("检测到 LC_CODE_SIGNATURE，仅接受未签名输入") }
                // Bounds only. Never infer validity, identity or permission to run from this command.
                guard !hasSignatureCommand, size == 16, word(offset+8) >= end,
                      word(offset+12) > 0, Int(word(offset+8)) + Int(word(offset+12)) <= fileSize else { throw invalid }
                hasSignatureCommand = true
            case 0x2d where kind == .object: // LC_LINKER_OPTION from imported modules
                guard size >= 16, word(offset+8) <= 16 else { throw invalid }
                var pos = 12
                for _ in 0..<word(offset+8) {
                    let option = try string(pos,size)
                    guard option.range(of:"^-?[A-Za-z0-9_+.]+$",options:.regularExpression) != nil,
                          !option.hasPrefix("-") || option.hasPrefix("-l") || option == "-framework"
                          || option == "-weak_framework" else { throw Failure("对象含不允许的自动链接选项") }
                    pos += option.utf8.count + 1
                }
            case 0x8000001c:
                guard size >= 16 else { throw invalid }
                let value = try string(Int(word(offset+8)),size)
                if value == "@executable_path/Frameworks" { frameworkPath = true }
                guard value.hasPrefix("@loader_path") || value.hasPrefix("@executable_path/") ||
                      value.hasPrefix("/usr/lib/") else { throw Failure("拒绝非应用内 rpath") }
            case 0xc, 0xd, 0x80000018, 0x8000001f, 0x80000023:
                guard size >= 24 else { throw invalid }
                let name = try string(Int(word(offset+8)),size)
                if cmd == 0xd { installName = name }
                else if !name.hasPrefix("/System/Library/") && !name.hasPrefix("/usr/lib/") {
                    dependencies.append(name)
                }
            default: break
            }
            offset += size
        }
        guard minimum > 0, offset == end else { throw invalid }
        if kind == .executable {
            guard text?.contains(entry) == true, entry % 4 == 0 else { throw invalid }
        }
        if kind == .library && installName == nil { throw invalid }
    }
}
