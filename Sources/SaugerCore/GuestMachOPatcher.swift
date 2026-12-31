import Foundation

/// Structured summary of Mach-O transformations performed while preparing a guest binary
/// for `dlopen` loading inside an isolated runtime container.
struct GuestMachOPatchReport: Codable, Equatable, Sendable {
    let extractedFromFat: Bool
    let originalFileType: UInt32
    let patchedFileType: UInt32
    let pagezeroShrunk: Bool
    let insertedIdDylib: Bool
    let installName: String?
    let strippedCodeSignature: Bool
    let deduplicatedDylibCount: Int
    let normalizedArm64eSubtype: Bool
    let preservedMainEntryOffset: UInt64?
    let originalByteCount: Int
    let patchedByteCount: Int
}

/// Pure-Swift Mach-O universal (Fat) extractor, signature stripper, and executable-to-dylib
/// patcher with strict bounds checking and zero third-party / OpenSSL / ZSign dependencies.
enum GuestMachOPatcher {
    static let mhMagic64: UInt32 = 0xFEEDFACF
    static let fatMagic: UInt32 = 0xCAFEBABE
    static let fatCigam: UInt32 = 0xBEBAFECA
    static let fatMagic64: UInt32 = 0xCAFEBABF
    static let fatCigam64: UInt32 = 0xBFBAFECA

    static let cpuTypeArm64: UInt32 = 0x0100000C
    static let cpuSubtypeMask: UInt32 = 0x00FFFFFF
    static let cpuSubtypeArm64All: UInt32 = 0
    static let cpuSubtypeArm64V8: UInt32 = 1
    static let cpuSubtypeArm64e: UInt32 = 2
    static let cpuSubtypeLib64: UInt32 = 0x80000000

    static let mhExecute: UInt32 = 2
    static let mhDylib: UInt32 = 6
    static let mhBundle: UInt32 = 8

    static let mhFlagNoReexportedDylibs: UInt32 = 0x00100000
    static let mhFlagPIE: UInt32 = 0x00200000

    static let lcSymtab: UInt32 = 0x02
    static let lcDysymtab: UInt32 = 0x0B
    static let lcLoadDylib: UInt32 = 0x0C
    static let lcIdDylib: UInt32 = 0x0D
    static let lcSegment64: UInt32 = 0x19
    static let lcRPath: UInt32 = 0x8000001C
    static let lcCodeSignature: UInt32 = 0x1D
    static let lcSegmentSplitInfo: UInt32 = 0x1E
    static let lcReexportDylib: UInt32 = 0x8000001F
    static let lcDyldInfo: UInt32 = 0x22
    static let lcDyldInfoOnly: UInt32 = 0x80000022
    static let lcLoadUpwardDylib: UInt32 = 0x80000023
    static let lcFunctionStarts: UInt32 = 0x26
    static let lcDataInCode: UInt32 = 0x29
    static let lcLoadWeakDylib: UInt32 = 0x80000018
    static let lcMain: UInt32 = 0x80000028
    static let lcDyldExportsTrie: UInt32 = 0x80000033
    static let lcDyldChainedFixups: UInt32 = 0x80000034

    static let shrunkPagezeroVMAddr: UInt64 = 0x100000000 - 0x4000 // 0xFFFFC000
    static let shrunkPagezeroVMSize: UInt64 = 0x4000
    private static let maxLoadCommands: Int = 4096
    private static let maxFatArchCount: Int = 32
    private static let arm64PageAlign: UInt64 = 0x4000

    struct FatSliceInfo: Equatable, Sendable {
        let offset: Int
        let size: Int
        let cpuType: UInt32
        let cpuSubtype: UInt32
    }

    private struct RawLoadCommand {
        let cmd: UInt32
        let originalOffset: Int
        var bytes: Data
    }

    // MARK: - Universal (Fat) Header Parsing & arm64 Extraction

    /// Parses a Fat header (32-bit or 64-bit, big- or little-endian) and selects the preferred
    /// arm64 slice (preferring standard arm64 over arm64e).
    /// Returns `nil` if `data` is NOT a Fat binary (e.g. already a thin Mach-O).
    /// Throws if `data` has a Fat magic but is malformed, out of bounds, or lacks an arm64 slice.
    static func parseFatArm64SliceRange(_ data: Data, totalFileSize: Int? = nil) throws -> FatSliceInfo? {
        guard data.count >= 8 else { return nil }
        let fileSize = totalFileSize ?? data.count
        guard fileSize >= data.count else {
            throw Failure("Fat 二进制声明大小小于实际读取长度。")
        }

        let firstBE = readBE32(data, at: 0)
        let isFat32BE = firstBE == fatMagic
        let isFat32LE = firstBE == fatCigam
        let isFat64BE = firstBE == fatMagic64
        let isFat64LE = firstBE == fatCigam64
        guard isFat32BE || isFat32LE || isFat64BE || isFat64LE else {
            return nil
        }

        let isBigEndian = isFat32BE || isFat64BE
        let is64 = isFat64BE || isFat64LE
        let nfatArch = Int(isBigEndian ? readBE32(data, at: 4) : readLE32(data, at: 4))
        guard nfatArch >= 1, nfatArch <= maxFatArchCount else {
            throw Failure("Fat 二进制架构数量无效（\(nfatArch)）。")
        }

        let archEntrySize = is64 ? 32 : 20
        let headerEnd = 8 + nfatArch * archEntrySize
        guard headerEnd <= data.count, headerEnd <= fileSize else {
            throw Failure("Fat 二进制架构表截断或越界。")
        }

        var candidates = [FatSliceInfo]()
        for i in 0..<nfatArch {
            let base = 8 + i * archEntrySize
            let cpuType = isBigEndian ? readBE32(data, at: base) : readLE32(data, at: base)
            let cpuSubtype = isBigEndian ? readBE32(data, at: base + 4) : readLE32(data, at: base + 4)
            let sliceOffU64: UInt64
            let sliceSizeU64: UInt64
            if is64 {
                sliceOffU64 = isBigEndian ? readBE64(data, at: base + 8) : readLE64(data, at: base + 8)
                sliceSizeU64 = isBigEndian ? readBE64(data, at: base + 16) : readLE64(data, at: base + 16)
            } else {
                sliceOffU64 = UInt64(isBigEndian ? readBE32(data, at: base + 8) : readLE32(data, at: base + 8))
                sliceSizeU64 = UInt64(isBigEndian ? readBE32(data, at: base + 12) : readLE32(data, at: base + 12))
            }

            guard sliceOffU64 >= UInt64(headerEnd),
                  sliceSizeU64 >= 32,
                  sliceOffU64 <= UInt64(fileSize),
                  sliceSizeU64 <= UInt64(fileSize) - sliceOffU64,
                  sliceOffU64 <= UInt64(Int.max),
                  sliceSizeU64 <= UInt64(Int.max) else {
                throw Failure("Fat 二进制切片偏移或长度损坏（索引 \(i)）。")
            }

            if cpuType == cpuTypeArm64 {
                candidates.append(FatSliceInfo(
                    offset: Int(sliceOffU64),
                    size: Int(sliceSizeU64),
                    cpuType: cpuType,
                    cpuSubtype: cpuSubtype
                ))
            }
        }

        guard !candidates.isEmpty else {
            throw Failure("Fat 二进制缺少 64 位 arm64 架构切片。")
        }

        // Prefer standard arm64 (ALL=0, V8=1) over arm64e (2).
        let sorted = candidates.sorted { lhs, rhs in
            let lRank = arm64SubtypePriority(lhs.cpuSubtype & cpuSubtypeMask)
            let rRank = arm64SubtypePriority(rhs.cpuSubtype & cpuSubtypeMask)
            return lRank < rRank
        }
        return sorted[0]
    }

    private static func arm64SubtypePriority(_ baseSubtype: UInt32) -> Int {
        switch baseSubtype {
        case cpuSubtypeArm64All: return 0
        case cpuSubtypeArm64V8: return 1
        case cpuSubtypeArm64e: return 2
        default: return 3
        }
    }

    /// Extracts a thin 64-bit arm64 Mach-O slice from either a thin arm64 Mach-O or a Fat binary.
    /// Rejects non-arm64 binaries, corrupted offsets, or non-Mach-O inputs.
    static func extractArm64Slice(_ data: Data) throws -> (data: Data, wasFat: Bool, normalizedSubtype: Bool) {
        guard data.count >= 32 else {
            throw Failure("Mach-O 二进制过短（不足 32 字节头部）。")
        }

        if let fatSlice = try parseFatArm64SliceRange(data) {
            guard fatSlice.offset + fatSlice.size <= data.count else {
                throw Failure("Fat 二进制 arm64 切片超出文件边界。")
            }
            var slice = Data(data[fatSlice.offset..<(fatSlice.offset + fatSlice.size)])
            try validateThinArm64Header(slice)
            let normalized = normalizeArm64eSubtypeIfNeeded(&slice)
            return (slice, true, normalized)
        }

        try validateThinArm64Header(data)
        return (data, false, false)
    }

    // MARK: - Code Signature Stripping

    /// Cleanly removes an existing trailing `LC_CODE_SIGNATURE` load command and truncates
    /// the signature payload from `__LINKEDIT`. Idempotent on unsigned Mach-O binaries.
    static func stripCodeSignature(_ data: Data) throws -> (data: Data, stripped: Bool) {
        try validateThinArm64Header(data)
        let (commands, oldSizeofcmds, _) = try parseLoadCommands(data)

        guard let sigIndex = commands.firstIndex(where: { $0.cmd == lcCodeSignature }) else {
            return (data, false)
        }
        let sigCmd = commands[sigIndex]
        guard sigCmd.bytes.count == 16 else {
            throw Failure("LC_CODE_SIGNATURE 加载命令大小无效（\(sigCmd.bytes.count)）。")
        }
        let sigDataOff = Int(readLE32(sigCmd.bytes, at: 8))
        let sigDataSize = Int(readLE32(sigCmd.bytes, at: 12))
        let headerEnd = 32 + oldSizeofcmds
        guard sigDataOff >= headerEnd,
              sigDataSize >= 0,
              sigDataOff <= data.count,
              sigDataSize <= data.count - sigDataOff else {
            throw Failure("LC_CODE_SIGNATURE 数据偏移或长度越界。")
        }

        // Ensure there are no duplicate LC_CODE_SIGNATURE commands.
        let sigCount = commands.filter { $0.cmd == lcCodeSignature }.count
        guard sigCount == 1 else {
            throw Failure("Mach-O 包含多个 LC_CODE_SIGNATURE 命令，结构异常。")
        }

        // Locate __LINKEDIT and confirm LC_CODE_SIGNATURE sits at its tail without overlapping other tables.
        guard let linkeditIdx = commands.firstIndex(where: { isSegment($0, named: "__LINKEDIT") }) else {
            throw Failure("Mach-O 缺少 __LINKEDIT 段，无法安全剥离旧签名。")
        }
        let linkeditFileOff = readLE64(commands[linkeditIdx].bytes, at: 40)
        let linkeditFileSize = readLE64(commands[linkeditIdx].bytes, at: 48)
        let sigEnd = UInt64(sigDataOff + sigDataSize)
        guard UInt64(sigDataOff) >= linkeditFileOff,
              sigEnd <= linkeditFileOff + linkeditFileSize,
              (linkeditFileOff + linkeditFileSize) - sigEnd < 16 else {
            throw Failure("LC_CODE_SIGNATURE 不在 __LINKEDIT 尾部，拒绝破坏性截断。")
        }

        // Verify no other __LINKEDIT metadata table extends past sigDataOff.
        try verifyNoLinkeditTablePast(offset: sigDataOff, in: commands)

        // Rebuild load command table without LC_CODE_SIGNATURE.
        var kept = commands
        kept.remove(at: sigIndex)
        guard let newLinkeditIdx = kept.firstIndex(where: { isSegment($0, named: "__LINKEDIT") }) else {
            throw Failure("重建加载命令表时丢失 __LINKEDIT 段。")
        }

        let newFileEnd = sigDataOff
        let newLinkeditFileSize = UInt64(newFileEnd) - linkeditFileOff
        let newLinkeditVMSize = max(
            arm64PageAlign,
            ((newLinkeditFileSize + arm64PageAlign - 1) / arm64PageAlign) * arm64PageAlign
        )
        writeLE64(&kept[newLinkeditIdx].bytes, newLinkeditVMSize, at: 32)
        writeLE64(&kept[newLinkeditIdx].bytes, newLinkeditFileSize, at: 48)

        var out = Data(data.prefix(newFileEnd))
        let newCmdTable = concatCommands(kept)
        guard newCmdTable.count <= oldSizeofcmds else {
            throw Failure("剥离旧签名后加载命令表长度异常增大。")
        }
        out.replaceSubrange(32..<(32 + newCmdTable.count), with: newCmdTable)
        if newCmdTable.count < oldSizeofcmds {
            out.replaceSubrange((32 + newCmdTable.count)..<(32 + oldSizeofcmds),
                                with: [UInt8](repeating: 0, count: oldSizeofcmds - newCmdTable.count))
        }
        writeLE32(&out, UInt32(kept.count), at: 16)
        writeLE32(&out, UInt32(newCmdTable.count), at: 20)
        return (out, true)
    }

    // MARK: - Main Executable -> Guest Dylib Patching

    /// Transforms an arm64 (thin or Fat) guest app executable into a `dlopen`-loadable
    /// `MH_DYLIB` while preserving `LC_MAIN` and enforcing strict header bounds.
    static func patchExecutableToDylib(
        _ inputData: Data,
        installName: String? = nil
    ) throws -> (data: Data, report: GuestMachOPatchReport) {
        let originalByteCount = inputData.count
        let (thinData, wasFat, normalizedFromFat) = try extractArm64Slice(inputData)
        try validateThinArm64Header(thinData)

        let originalFileType = readLE32(thinData, at: 12)
        guard originalFileType == mhExecute || originalFileType == mhDylib else {
            throw Failure("不支持的 Mach-O 文件类型（filetype=\(originalFileType)），仅支持 MH_EXECUTE 或 MH_DYLIB。")
        }

        // Strip any existing LC_CODE_SIGNATURE first so header padding and __LINKEDIT tail are clean.
        let (unsignedData, strippedSig) = try stripCodeSignature(thinData)
        let (commands, oldSizeofcmds, minSectionOffset) = try parseLoadCommands(unsignedData)

        // Preserve LC_MAIN offset for diagnostics / Phase 2 entry lookup.
        var mainEntryOffset: UInt64?
        for cmd in commands where cmd.cmd == lcMain && cmd.bytes.count >= 16 {
            mainEntryOffset = readLE64(cmd.bytes, at: 8)
            break
        }

        // Deduplicate duplicate dylib dependency load commands while preserving order.
        var seenDylibPaths = Set<String>()
        var deduped = [RawLoadCommand]()
        deduped.reserveCapacity(commands.count + 1)
        var dedupCount = 0
        var existingInstallName: String?

        for var command in commands {
            if isDylibDependencyCommand(command.cmd) {
                let path = try readDylibCommandPath(command.bytes)
                if !seenDylibPaths.insert(path).inserted {
                    dedupCount += 1
                    continue
                }
            } else if command.cmd == lcIdDylib {
                existingInstallName = try readDylibCommandPath(command.bytes)
            }

            // Shrink __PAGEZERO to prevent dlopen address space exhaustion.
            if isSegment(command, named: "__PAGEZERO") {
                writeLE64(&command.bytes, shrunkPagezeroVMAddr, at: 24)
                writeLE64(&command.bytes, shrunkPagezeroVMSize, at: 32)
            }
            deduped.append(command)
        }
        let pagezeroShrunk = commands.contains { isSegment($0, named: "__PAGEZERO") }

        // Insert LC_ID_DYLIB if absent, verifying header padding fits safely before minSectionOffset.
        var insertedIdDylib = false
        var finalInstallName = existingInstallName
        if existingInstallName == nil {
            let safeInstallName = try normalizeInstallName(installName)
            let idCmdBytes = buildIdDylibCommand(installName: safeInstallName)
            let currentCmdBytes = deduped.reduce(0) { $0 + $1.bytes.count }
            let neededEnd = 32 + currentCmdBytes + idCmdBytes.count
            guard neededEnd <= minSectionOffset else {
                let available = max(0, minSectionOffset - (32 + currentCmdBytes))
                throw Failure("Mach-O 头部空闲空间不足，无法安全插入 LC_ID_DYLIB（需要 \(idCmdBytes.count) 字节，仅剩 \(available) 字节）。")
            }
            deduped.append(RawLoadCommand(cmd: lcIdDylib, originalOffset: 0, bytes: idCmdBytes))
            insertedIdDylib = true
            finalInstallName = safeInstallName
        }

        let newCmdTable = concatCommands(deduped)
        guard 32 + newCmdTable.count <= minSectionOffset else {
            throw Failure("重排后的加载命令表越界覆盖首段数据（需要 \(32 + newCmdTable.count) 字节，首节偏移 \(minSectionOffset)）。")
        }

        var out = unsignedData
        out.replaceSubrange(32..<(32 + newCmdTable.count), with: newCmdTable)
        if newCmdTable.count < oldSizeofcmds {
            out.replaceSubrange((32 + newCmdTable.count)..<(32 + oldSizeofcmds),
                                with: [UInt8](repeating: 0, count: oldSizeofcmds - newCmdTable.count))
        }

        // Update Mach-O header: MH_DYLIB, clear MH_PIE, set MH_NO_REEXPORTED_DYLIBS.
        let normalizedHere = normalizeArm64eSubtypeIfNeeded(&out)
        let oldFlags = readLE32(out, at: 24)
        let newFlags = (oldFlags & ~mhFlagPIE) | mhFlagNoReexportedDylibs
        writeLE32(&out, mhDylib, at: 12)
        writeLE32(&out, UInt32(deduped.count), at: 16)
        writeLE32(&out, UInt32(newCmdTable.count), at: 20)
        writeLE32(&out, newFlags, at: 24)

        let report = GuestMachOPatchReport(
            extractedFromFat: wasFat,
            originalFileType: originalFileType,
            patchedFileType: mhDylib,
            pagezeroShrunk: pagezeroShrunk,
            insertedIdDylib: insertedIdDylib,
            installName: finalInstallName,
            strippedCodeSignature: strippedSig,
            deduplicatedDylibCount: dedupCount,
            normalizedArm64eSubtype: normalizedFromFat || normalizedHere,
            preservedMainEntryOffset: mainEntryOffset,
            originalByteCount: originalByteCount,
            patchedByteCount: out.count
        )
        return (out, report)
    }

    // MARK: - Nested Framework & Dylib Preparation

    /// Prepares a nested `.framework` binary or standalone `.dylib` for re-signing:
    /// extracts thin arm64 slice, strips old `LC_CODE_SIGNATURE`, and normalizes `arm64e` subtype
    /// with `CPU_SUBTYPE_LIB64` when needed for `dlopen` compatibility.
    static func prepareNestedLibrary(_ inputData: Data) throws -> (data: Data, report: GuestMachOPatchReport) {
        let originalByteCount = inputData.count
        let (thinData, wasFat, normalizedFromFat) = try extractArm64Slice(inputData)
        try validateThinArm64Header(thinData)

        let fileType = readLE32(thinData, at: 12)
        guard fileType == mhDylib || fileType == mhBundle else {
            throw Failure("嵌套库不是受支持的 Mach-O 动态库类型（filetype=\(fileType)）。")
        }

        var (unsignedData, strippedSig) = try stripCodeSignature(thinData)
        let normalizedHere = normalizeArm64eSubtypeIfNeeded(&unsignedData)
        let (commands, _, _) = try parseLoadCommands(unsignedData)
        let existingInstallName = try commands.first(where: { $0.cmd == lcIdDylib }).map {
            try readDylibCommandPath($0.bytes)
        }

        let report = GuestMachOPatchReport(
            extractedFromFat: wasFat,
            originalFileType: fileType,
            patchedFileType: fileType,
            pagezeroShrunk: false,
            insertedIdDylib: false,
            installName: existingInstallName,
            strippedCodeSignature: strippedSig,
            deduplicatedDylibCount: 0,
            normalizedArm64eSubtype: normalizedFromFat || normalizedHere,
            preservedMainEntryOffset: nil,
            originalByteCount: originalByteCount,
            patchedByteCount: unsignedData.count
        )
        return (unsignedData, report)
    }

    /// Reads all non-system dylib dependency install names (`LC_LOAD_DYLIB` / weak / reexport / upward)
    /// from an unsigned or signed thin arm64 Mach-O binary.
    static func readDylibDependencies(_ data: Data) throws -> [String] {
        try validateThinArm64Header(data)
        let (commands, _, _) = try parseLoadCommands(data)
        var deps = [String]()
        for command in commands where isDylibDependencyCommand(command.cmd) {
            deps.append(try readDylibCommandPath(command.bytes))
        }
        return deps
    }

    /// Ensures each requested `LC_RPATH` entry exists in an unsigned thin arm64 Mach-O binary,
    /// inserting missing entries strictly within existing header padding before the first section.
    static func ensureRPaths(_ data: Data, requiredRPaths: [String]) throws -> Data {
        try validateThinArm64Header(data)
        let (commands, oldSizeofcmds, minSectionOffset) = try parseLoadCommands(data)
        var existing = Set<String>()
        for command in commands where command.cmd == lcRPath {
            if let path = try? readRPathCommandPath(command.bytes) {
                existing.insert(path)
            }
        }

        var updated = commands
        var addedAny = false
        for rawPath in requiredRPaths {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.utf8.count <= 255,
                  !trimmed.contains("\0"),
                  trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw Failure("非法的 LC_RPATH 路径：\(rawPath)")
            }
            if existing.contains(trimmed) { continue }
            let cmdBytes = buildRPathCommand(path: trimmed)
            updated.append(RawLoadCommand(cmd: lcRPath, originalOffset: 0, bytes: cmdBytes))
            existing.insert(trimmed)
            addedAny = true
        }
        guard addedAny else { return data }

        let newCmdTable = concatCommands(updated)
        guard 32 + newCmdTable.count <= minSectionOffset else {
            throw Failure("Mach-O 头部空闲空间不足，无法安全追加 LC_RPATH（需要 \(32 + newCmdTable.count) 字节，首节偏移 \(minSectionOffset)）。")
        }

        var out = data
        out.replaceSubrange(32..<(32 + newCmdTable.count), with: newCmdTable)
        if newCmdTable.count < oldSizeofcmds {
            out.replaceSubrange((32 + newCmdTable.count)..<(32 + oldSizeofcmds),
                                with: [UInt8](repeating: 0, count: oldSizeofcmds - newCmdTable.count))
        }
        writeLE32(&out, UInt32(updated.count), at: 16)
        writeLE32(&out, UInt32(newCmdTable.count), at: 20)
        return out
    }

    // MARK: - Internal Helpers

    private static func validateThinArm64Header(_ data: Data) throws {
        guard data.count >= 32 else {
            throw Failure("Mach-O 二进制过短（不足 32 字节）。")
        }
        guard readLE32(data, at: 0) == mhMagic64 else {
            throw Failure("输入不是 64 位小端 Mach-O（缺少 0xFEEDFACF 魔数）。")
        }
        guard readLE32(data, at: 4) == cpuTypeArm64 else {
            throw Failure("输入 Mach-O 架构不是 arm64。")
        }
        let ncmds = Int(readLE32(data, at: 16))
        let sizeofcmds = Int(readLE32(data, at: 20))
        guard ncmds > 0, ncmds <= maxLoadCommands, sizeofcmds >= 8, 32 + sizeofcmds <= data.count else {
            throw Failure("Mach-O 加载命令头（ncmds / sizeofcmds）无效或越界。")
        }
    }

    private static func normalizeArm64eSubtypeIfNeeded(_ data: inout Data) -> Bool {
        let subtype = readLE32(data, at: 8)
        let base = subtype & cpuSubtypeMask
        if base == cpuSubtypeArm64e && (subtype & cpuSubtypeLib64) == 0 {
            writeLE32(&data, subtype | cpuSubtypeLib64, at: 8)
            return true
        }
        return false
    }

    private static func parseLoadCommands(_ data: Data) throws -> (commands: [RawLoadCommand], sizeofcmds: Int, minSectionOffset: Int) {
        let ncmds = Int(readLE32(data, at: 16))
        let sizeofcmds = Int(readLE32(data, at: 20))
        let cmdsEnd = 32 + sizeofcmds
        guard ncmds > 0, ncmds <= maxLoadCommands, cmdsEnd <= data.count else {
            throw Failure("Mach-O 加载命令表超出文件范围。")
        }

        var commands = [RawLoadCommand]()
        commands.reserveCapacity(ncmds)
        var offset = 32
        var minSectionOffset = data.count

        for _ in 0..<ncmds {
            guard offset + 8 <= cmdsEnd else {
                throw Failure("Mach-O 加载命令越界。")
            }
            let cmd = readLE32(data, at: offset)
            let cmdsize = Int(readLE32(data, at: offset + 4))
            guard cmdsize >= 8, cmdsize % 8 == 0, offset + cmdsize <= cmdsEnd else {
                throw Failure("Mach-O 加载命令大小未对齐或越界（cmd=0x\(String(format: "%X", cmd)), size=\(cmdsize)）。")
            }

            let raw = Data(data[offset..<(offset + cmdsize)])
            if cmd == lcSegment64 {
                guard cmdsize >= 72 else { throw Failure("LC_SEGMENT_64 长度不足 72 字节。") }
                let segName = readFixedString16(raw, at: 8)
                let fileOff = readLE64(raw, at: 40)
                let fileSize = readLE64(raw, at: 48)
                let nsects = Int(readLE32(raw, at: 64))
                guard nsects >= 0, nsects <= (cmdsize - 72) / 80 else {
                    throw Failure("LC_SEGMENT_64 节数量越界（段 \(segName)）。")
                }
                if segName != "__TEXT" && fileOff > 0 && fileSize > 0 && fileOff < UInt64(minSectionOffset) {
                    minSectionOffset = Int(fileOff)
                }
                for s in 0..<nsects {
                    let secBase = 72 + s * 80
                    let secOff = Int(readLE32(raw, at: secBase + 48))
                    if secOff > 0 && secOff < minSectionOffset {
                        minSectionOffset = secOff
                    }
                }
            }

            commands.append(RawLoadCommand(cmd: cmd, originalOffset: offset, bytes: raw))
            offset += cmdsize
        }

        guard offset == cmdsEnd else {
            throw Failure("Mach-O 加载命令总长度与 sizeofcmds 不一致。")
        }
        return (commands, sizeofcmds, minSectionOffset)
    }

    private static func verifyNoLinkeditTablePast(offset limit: Int, in commands: [RawLoadCommand]) throws {
        func checkRange(_ off: Int, _ size: Int, label: String) throws {
            guard size > 0 else { return }
            guard off >= 0, off <= limit, size <= limit - off else {
                throw Failure("Mach-O \(label) 延伸超过 LC_CODE_SIGNATURE 起始偏移，拒绝截断。")
            }
        }
        for c in commands {
            let b = c.bytes
            switch c.cmd {
            case lcSymtab where b.count >= 24:
                let symoff = Int(readLE32(b, at: 8))
                let nsyms = Int(readLE32(b, at: 12))
                let stroff = Int(readLE32(b, at: 16))
                let strsize = Int(readLE32(b, at: 20))
                try checkRange(symoff, nsyms * 16, label: "LC_SYMTAB.syms")
                try checkRange(stroff, strsize, label: "LC_SYMTAB.strings")
            case lcDysymtab where b.count >= 80:
                let indirectOff = Int(readLE32(b, at: 56))
                let nIndirect = Int(readLE32(b, at: 60))
                try checkRange(indirectOff, nIndirect * 4, label: "LC_DYSYMTAB.indirect")
            case lcDyldInfo, lcDyldInfoOnly:
                guard b.count >= 48 else { break }
                for (idx, pos) in [(0, 8), (1, 16), (2, 24), (3, 32), (4, 40)] {
                    try checkRange(Int(readLE32(b, at: pos)), Int(readLE32(b, at: pos + 4)), label: "LC_DYLD_INFO[\(idx)]")
                }
            case lcFunctionStarts, lcDataInCode, lcSegmentSplitInfo, lcDyldExportsTrie, lcDyldChainedFixups:
                guard b.count >= 16 else { break }
                try checkRange(Int(readLE32(b, at: 8)), Int(readLE32(b, at: 12)), label: "linkedit_data(0x\(String(format: "%X", c.cmd)))")
            default:
                break
            }
        }
    }

    private static func isSegment(_ command: RawLoadCommand, named name: String) -> Bool {
        guard command.cmd == lcSegment64, command.bytes.count >= 72 else { return false }
        return readFixedString16(command.bytes, at: 8) == name
    }

    private static func isDylibDependencyCommand(_ cmd: UInt32) -> Bool {
        cmd == lcLoadDylib || cmd == lcLoadWeakDylib || cmd == lcReexportDylib || cmd == lcLoadUpwardDylib
    }

    private static func readDylibCommandPath(_ cmdBytes: Data) throws -> String {
        guard cmdBytes.count >= 24 else {
            throw Failure("Mach-O dylib 加载命令长度不足 24 字节。")
        }
        let nameOff = Int(readLE32(cmdBytes, at: 8))
        guard nameOff >= 24, nameOff < cmdBytes.count else {
            throw Failure("Mach-O dylib 路径偏移无效。")
        }
        let slice = cmdBytes[nameOff...].prefix { $0 != 0 }
        guard let path = String(bytes: slice, encoding: .utf8), !path.isEmpty else {
            throw Failure("Mach-O dylib 路径字符串无效。")
        }
        return path
    }

    private static func readRPathCommandPath(_ cmdBytes: Data) throws -> String {
        guard cmdBytes.count >= 12 else {
            throw Failure("Mach-O LC_RPATH 命令长度不足 12 字节。")
        }
        let nameOff = Int(readLE32(cmdBytes, at: 8))
        guard nameOff >= 12, nameOff < cmdBytes.count else {
            throw Failure("Mach-O LC_RPATH 路径偏移无效。")
        }
        let slice = cmdBytes[nameOff...].prefix { $0 != 0 }
        guard let path = String(bytes: slice, encoding: .utf8), !path.isEmpty else {
            throw Failure("Mach-O LC_RPATH 路径字符串无效。")
        }
        return path
    }

    private static func buildRPathCommand(path: String) -> Data {
        let pathBytes = Array(path.utf8) + [0]
        let rawSize = 12 + pathBytes.count
        let alignedSize = ((rawSize + 7) / 8) * 8
        var cmd = Data(capacity: alignedSize)
        appendLE32(&cmd, lcRPath)
        appendLE32(&cmd, UInt32(alignedSize))
        appendLE32(&cmd, 12)
        cmd.append(contentsOf: pathBytes)
        if alignedSize > rawSize {
            cmd.append(contentsOf: [UInt8](repeating: 0, count: alignedSize - rawSize))
        }
        return cmd
    }

    private static func normalizeInstallName(_ raw: String?) throws -> String {
        let trimmed = (raw ?? "guest.dylib").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 255,
              !trimmed.contains(".."),
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Failure("非法的 LC_ID_DYLIB installName。")
        }
        if trimmed.hasPrefix("@rpath/") || trimmed.hasPrefix("@loader_path/")
            || trimmed.hasPrefix("@executable_path/") || trimmed.hasPrefix("/") {
            return trimmed
        }
        return "@rpath/\(trimmed)"
    }

    private static func buildIdDylibCommand(installName: String) -> Data {
        let nameBytes = Array(installName.utf8) + [0]
        let rawSize = 24 + nameBytes.count
        let alignedSize = ((rawSize + 7) / 8) * 8
        var cmd = Data(capacity: alignedSize)
        appendLE32(&cmd, lcIdDylib)
        appendLE32(&cmd, UInt32(alignedSize))
        appendLE32(&cmd, 24)         // dylib.name.offset
        appendLE32(&cmd, 2)          // dylib.timestamp
        appendLE32(&cmd, 0x00010000) // current_version = 1.0.0
        appendLE32(&cmd, 0x00010000) // compatibility_version = 1.0.0
        cmd.append(contentsOf: nameBytes)
        if alignedSize > rawSize {
            cmd.append(contentsOf: [UInt8](repeating: 0, count: alignedSize - rawSize))
        }
        return cmd
    }

    private static func concatCommands(_ commands: [RawLoadCommand]) -> Data {
        let total = commands.reduce(0) { $0 + $1.bytes.count }
        var out = Data(capacity: total)
        for c in commands { out.append(c.bytes) }
        return out
    }

    private static func readFixedString16(_ data: Data, at offset: Int) -> String {
        let end = min(offset + 16, data.count)
        let slice = data[offset..<end].prefix { $0 != 0 }
        return String(bytes: slice, encoding: .utf8) ?? ""
    }

    private static func readLE32(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    private static func readLE64(_ data: Data, at offset: Int) -> UInt64 {
        data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    private static func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        data.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func writeLE32(_ data: inout Data, _ value: UInt32, at offset: Int) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
    }

    private static func writeLE64(_ data: inout Data, _ value: UInt64, at offset: Int) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { data.replaceSubrange(offset..<(offset + 8), with: $0) }
    }
}
