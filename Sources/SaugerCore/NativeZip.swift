import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// A bounded ZIP32 writer. Store mode keeps memory use predictable for assets
/// and preserves regular-file mode bits including executable permissions.
struct NativeZip {
    private struct Record {
        let name: Data
        let header: Data
        let offset: UInt32
        let mode: UInt32
    }
    private let file: FileHandle
    private let url: URL
    private var names = Set<String>()
    private var records = [Record]()
    private var cursor: UInt32 = 0
    private static let table: [UInt32] = (0..<256).map { index in
        var v = UInt32(index)
        for _ in 0..<8 { v = v & 1 == 1 ? (v >> 1) ^ 0xedb88320 : v >> 1 }
        return v
    }
    private static func crc(_ data: Data) -> UInt32 {
        ~data.reduce(UInt32.max) { ($0 >> 8) ^ table[Int(UInt8(truncatingIfNeeded:$0) ^ $1)] }
    }

    init(_ url: URL) throws {
        self.url = url
        try Data().write(to:url,options:.withoutOverwriting)
        file = try FileHandle(forWritingTo:url)
    }

    mutating func add(_ path: String, _ data: Data, executable: Bool = false) throws {
        try NativeBuild.checkCancellation()
        let name = Data(path.utf8)
        guard path.hasPrefix("Payload/"), !path.contains("\\"), !path.contains(":"),
              path.rangeOfCharacter(from:.controlCharacters) == nil,
              !path.components(separatedBy:"/").contains(where:{ $0.isEmpty || $0.hasPrefix(".") }),
              name.count <= 512, names.insert(path.lowercased()).inserted else {
            throw Failure("非法或重复的 IPA 路径")
        }
        guard records.count < 2048, data.count <= 64<<20, Int(cursor) + data.count <= 96<<20
        else { throw Failure("IPA 超出 2048 文件、单文件 64 MiB、总量 96 MiB 限制") }
        var header = Data()
        header.u16(20); header.u16(0x800); header.u16(0) // UTF-8, stored
        header.u16(0); header.u16(33) // 1980-01-01
        header.u32(Self.crc(data))
        header.u32(UInt32(data.count)); header.u32(UInt32(data.count))
        header.u16(UInt16(name.count)); header.u16(0)
        var local = Data()
        local.u32(0x04034b50); local.append(header); local.append(name)
        records.append(Record(name:name,header:header,offset:cursor,mode:executable ? 0o100755 : 0o100644))
        try file.write(contentsOf:local)
        try file.write(contentsOf:data)
        cursor += UInt32(local.count + data.count)
    }

    func finish() throws -> Int {
        try NativeBuild.checkCancellation()
        guard !records.isEmpty else { throw Failure("空 IPA") }
        var end = Data()
        for record in records {
            end.u32(0x02014b50); end.u16(0x0314); end.append(record.header)
            end.u16(0); end.u16(0); end.u16(0)
            end.u32(record.mode << 16); end.u32(record.offset); end.append(record.name)
        }
        let size = end.count
        end.u32(0x06054b50); end.u32(0)
        end.u16(UInt16(records.count)); end.u16(UInt16(records.count))
        end.u32(UInt32(size)); end.u32(cursor); end.u16(0)
        try file.write(contentsOf:end)
        try file.close()
        let bytes = try Data(contentsOf:url, options:.mappedIfSafe)
        guard bytes.count == Int(cursor) + end.count, bytes.suffix(end.count) == end else {
            throw Failure("IPA 中央目录校验失败")
        }
        for (i,r) in records.enumerated() {
            try NativeBuild.checkCancellation()
            let start = Int(r.offset), body = start + 30 + r.name.count
            let limit = Int(i+1 == records.count ? cursor : records[i+1].offset)
            guard bytes[start..<(start+4)] == Data([80,75,3,4]), bytes[start+4..<start+30] == r.header,
                  bytes[start+30..<body] == r.name,
                  Self.crc(bytes[body..<limit]) == r.header.withUnsafeBytes({
                      UInt32(littleEndian:$0.loadUnaligned(fromByteOffset:10,as:UInt32.self))
                  }) else { throw Failure("IPA 文件校验失败") }
        }
        return records.count
    }

    static func digest(_ data: Data) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
        #else
        return PureSHA256.hex(data)
        #endif
    }
}

private extension Data {
    mutating func u16(_ v: UInt16) { Swift.withUnsafeBytes(of:v.littleEndian) { append(contentsOf:$0) } }
    mutating func u32(_ v: UInt32) { Swift.withUnsafeBytes(of:v.littleEndian) { append(contentsOf:$0) } }
}
