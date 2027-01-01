import Foundation
import Darwin
import SwiftUI
import UniformTypeIdentifiers
import DeviceHubPersistence

enum SkyPairingFileIssue: Error, LocalizedError {
    case unreadable, size, format, usb, malformedRemote, peer, incomplete, mismatch, product, changed, locked

    var errorDescription: String? {
        switch self {
        case .unreadable: return "无法读取所选文件。请在「文件」中确认已下载，并重新选择。"
        case .size: return "配对记录须为 1 到 131072 字节的本机记录。"
        case .format: return "无法识别配对文件。请选用 DeviceHub v1 单设备 JSON 或远程配对 plist。"
        case .usb: return "这是普通 USB 配对文件，缺少远程配对信息。请用「本地生成配对文件」进行系统带码配对。"
        case .malformedRemote: return "远程配对 plist 字段缺失或格式有误。请重新选择或使用本机带码配对。"
        case .peer: return "文件中的设备信息与本机配对不符，未替换原记录。请核对文件或在本机重新配对。"
        case .incomplete: return "记录缺少已完成的系统配对或包含多台设备。请改用本机带码配对。"
        case .mismatch: return "记录的控制端身份与设备记录不一致，未替换已有配对。"
        case .product: return "所选记录与本机型号不符或无法核对。请用本机带码配对。"
        case .changed: return "原记录已变化或身份不一致。未覆盖，请断开并核实本机记录。"
        case .locked: return "无法保存到本机专用钥匙串。请解锁后重试。"
        }
    }
}

// idevice 0.1.68 serializes the controller's key pair. Discard it, keeping
// only peer hints that can veto a mismatch during independent PIN pairing.
struct SkyPairingHints: Sendable, CustomReflectable {
    let mixed: Bool
    let binary: Bool
    private let udid: String?
    private let peerIRK: PeerAlternateIRK?
    var customMirror: Mirror { Mirror(self,children:["value":"<redacted>"]) }

    init(_ fields: [String:Any], binary: Bool) throws {
        let keys = Set(fields.keys)
        let usb = !keys.isDisjoint(with:["HostID","SystemBUID","HostCertificate","HostPrivateKey",
                                        "RootCertificate","RootPrivateKey","DeviceCertificate","EscrowBag"])
        guard !keys.isDisjoint(with:["identifier","public_key","private_key","alt_irk"]) else {
            throw usb ? SkyPairingFileIssue.usb : .format
        }
        func blob(_ key: String) -> Bool {
            guard let data = fields[key] as? Data else { return false }
            return data.count == 32 && data.contains(where:{ $0 != 0 })
        }
        guard let id = fields["identifier"] as? String, UUID(uuidString:id) != nil,
              blob("public_key"), blob("private_key") else { throw SkyPairingFileIssue.malformedRemote }
        if let value = fields["alt_irk"] {
            guard let data = value as? Data, let irk = try? PeerAlternateIRK(data:data) else {
                throw SkyPairingFileIssue.malformedRemote
            }
            peerIRK = irk
        } else { peerIRK = nil }
        if let value = fields["ProductType"] {
            guard let model = value as? String, model == SkyPairingDocument.localProduct() else {
                throw SkyPairingFileIssue.product
            }
        }
        if let value = fields["UDID"] ?? fields["UniqueDeviceID"] {
            guard let id = value as? String, (1...128).contains(id.utf8.count),
                  fields["UniqueDeviceID"] == nil || fields["UniqueDeviceID"] as? String == id,
                  id.utf8.allSatisfy({ (33...126).contains($0) }) else { throw SkyPairingFileIssue.malformedRemote }
            udid = id
        } else { udid = nil }
        self.mixed = usb
        self.binary = binary
    }

    func check(_ target: TargetPairingRecord) throws {
        if let udid, udid != target.deviceID.rawValue { throw SkyPairingFileIssue.peer }
        if let peerIRK, peerIRK != target.peerAlternateIRK { throw SkyPairingFileIssue.peer }
    }

    var explanation: String {
        let kind = mixed ? "USB 与远程混合" : "远程配对"
        let encoding = binary ? "二进制" : "XML"
        let match = udid == nil && peerIRK == nil ? "无法核对文件所属设备。" : ""
        return "已识别\(kind) plist（\(encoding)）。缺少经验证的目标设备公钥和配对完成记录，无法直接导入。\(match)是否停止当前连接，通过系统带码配对生成本机记录？"
    }
}

enum SkyPairingImport: Sendable {
    case deviceHub(Data)
    case needsPairing(SkyPairingHints)

    static func inspect(_ data: Data) throws -> Self {
        do { return .deviceHub(try SkyPairingDocument.checked(data)) }
        catch SkyPairingFileIssue.format {
            var format = PropertyListSerialization.PropertyListFormat.xml
            guard let fields = try? PropertyListSerialization.propertyList(from:data,format:&format) as? [String:Any],
                  format == .xml || format == .binary else { throw SkyPairingFileIssue.format }
            return .needsPairing(try SkyPairingHints(fields,binary:format == .binary))
        }
    }

    var confirmation: String {
        switch self {
        case .deviceHub: return "停止当前连接，验证本机画面与输入后保存配对？"
        case .needsPairing(let hints): return hints.explanation
        }
    }
}

/// DeviceHubKit/KeychainPairingStore.swift uses schema 1, milliseconds since
/// 1970. Decode through the actual validated models, never reuse a file as a
/// USB lockdown record or infer the peer from a controller-only plist.
struct SkyPairingDocument: Codable, Sendable {
    let schemaVersion: Int
    let controller: ControllerIdentity
    let targets: [TargetPairingRecord]

    fileprivate static func localProduct() -> String? {
        var system = utsname()
        guard uname(&system) == 0 else { return nil }
        return withUnsafeBytes(of:&system.machine) {
            String(bytes:$0.prefix(while:{ $0 != 0 }),encoding:.ascii)
        }
    }

    static func checked(_ data: Data) throws -> Data {
        try checked(data,product:localProduct())
    }

    // A model match alone never authenticates a device. The verified route,
    // Pair Verify and the peer's authenticated RSD identity remain mandatory.
    static func checked(_ data: Data, product: String?) throws -> Data {
        guard (1...131072).contains(data.count) else { throw SkyPairingFileIssue.size }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        guard let document = try? decoder.decode(Self.self,from:data), document.schemaVersion == 1 else {
            throw SkyPairingFileIssue.format
        }
        guard document.targets.count == 1, let target = document.targets.first,
              case .committedAfterM6 = target.completion else { throw SkyPairingFileIssue.incomplete }
        guard try document.controller.fingerprint() == target.hostIdentityFingerprint else {
            throw SkyPairingFileIssue.mismatch
        }
        guard let product, !product.isEmpty, product == target.productType else { throw SkyPairingFileIssue.product }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let canonical = try encoder.encode(document)
        guard canonical.count <= 131072 else { throw SkyPairingFileIssue.size }
        return canonical
    }

    static func load(_ url: URL) throws -> SkyPairingImport {
        guard url.isFileURL else { throw SkyPairingFileIssue.unreadable }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // A Files provider can materialize a different URL during coordination.
        // Its metadata (especially fileSize) is not authoritative before then.
        var coordinationError: NSError?
        var result: Result<SkyPairingImport,Error>?
        NSFileCoordinator().coordinate(readingItemAt:url,options:[],error:&coordinationError) { local in
            result = Result { try readLocal(local) }
        }
        guard coordinationError == nil, let result else { throw SkyPairingFileIssue.unreadable }
        return try result.get()
    }

    static func readLocal(_ url: URL) throws -> SkyPairingImport {
        guard url.isFileURL else { throw SkyPairingFileIssue.unreadable }
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path,O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw SkyPairingFileIssue.unreadable }
        let file = FileHandle(fileDescriptor:descriptor,closeOnDealloc:true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor,&info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw SkyPairingFileIssue.unreadable
        }
        guard info.st_size <= 131072 else { throw SkyPairingFileIssue.size }
        var bytes = Data()
        while let part = try file.read(upToCount:131073 - bytes.count), !part.isEmpty {
            bytes.append(part)
            guard bytes.count <= 131072 else { throw SkyPairingFileIssue.size }
        }
        return try SkyPairingImport.inspect(bytes)
    }
}

/// A candidate from JSON stays in memory. A new PIN exchange must durably
/// acknowledge verified M5 before M6, so it uses a separate device-only item.
/// The live vault is untouched until authenticated RSD, frame and input checks.
final class SkyPairingCandidate: KeychainDriving, @unchecked Sendable {
    private let lock = NSLock()
    private let descriptor: KeychainItemDescriptor
    private let storage: any KeychainDriving
    private var original: Data?
    private let staging: KeychainItemDescriptor?
    private var hints: SkyPairingHints?
    private var data: Data?
    private var promoted = false
    private var cancelled = false
    private var rejection: SkyPairingFileIssue?

    static func pendingKey(_ service: String) -> KeychainItemDescriptor {
        .pairingVault(service:service + ".pending")
    }

    init(pairing hints: SkyPairingHints, service: String, storage: any KeychainDriving = SecurityKeychainDriver()) throws {
        descriptor = .pairingVault(service:service)
        staging = Self.pendingKey(service)
        self.storage = storage
        self.hints = hints
        original = try storage.read(descriptor)
        if let original, let existing = try Self.target(original) { try hints.check(existing) }
    }

    init(data: Data, service: String, storage: any KeychainDriving = SecurityKeychainDriver()) throws {
        descriptor = .pairingVault(service:service)
        staging = nil
        let checked = try SkyPairingDocument.checked(data)
        self.data = checked
        self.storage = storage
        original = try storage.read(descriptor)
        if let original, let existing = try Self.target(original),
           try Self.target(checked)?.deviceID != existing.deviceID {
            throw SkyPairingFileIssue.changed
        }
    }

    private static func target(_ data: Data) throws -> TargetPairingRecord? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let record = try decoder.decode(SkyPairingDocument.self,from:data)
        guard record.schemaVersion == 1, record.targets.count <= 1 else { throw SkyPairingFileIssue.changed }
        return record.targets.first
    }

    var replacesRecord: Bool {
        lock.lock(); defer { lock.unlock() }
        guard let original else { return false }
        return (try? Self.target(original)) != nil
    }

    var fileIssue: SkyPairingFileIssue? { lock.withLock { rejection } }

    // Invalidate before disconnecting. Late persistence callbacks must not
    // recreate a cancelled item, even if a second selection uses the same URL.
    func discard() {
        lock.lock(); defer { lock.unlock() }
        guard !promoted, !cancelled else { return }
        cancelled = true
        hints = nil
        if let staging, data != nil { try? storage.delete(staging) }
        data = nil
    }

    func read(_ key: KeychainItemDescriptor) throws -> Data? {
        guard descriptor == key else { throw SkyPairingFileIssue.mismatch }
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw SkyPairingFileIssue.changed }
        return data
    }
    func update(_ value: Data, for key: KeychainItemDescriptor) throws {
        guard descriptor == key else { throw SkyPairingFileIssue.mismatch }
        lock.lock(); defer { lock.unlock() }
        guard !cancelled, data != nil else { throw SkyPairingFileIssue.changed }
        if promoted {
            try storage.update(value,for:key)
        } else if let staging, let hints {
            do {
                guard let target = try Self.target(value) else { throw SkyPairingFileIssue.incomplete }
                try hints.check(target)
                guard target.productType == SkyPairingDocument.localProduct() else { throw SkyPairingFileIssue.product }
                if let original, let prior = try Self.target(original), prior.deviceID != target.deviceID {
                    throw SkyPairingFileIssue.changed
                }
                try storage.update(value,for:staging)
                rejection = nil
            } catch {
                rejection = error as? SkyPairingFileIssue ?? .locked
                throw error
            }
        }
        data = value
    }
    func delete(_ key: KeychainItemDescriptor) throws { throw SkyPairingFileIssue.changed }
    func add(_ value: Data, for key: KeychainItemDescriptor) throws {
        lock.lock(); defer { lock.unlock() }
        guard descriptor == key, let staging, !cancelled, data == nil,
              try Self.target(value) == nil else { throw SkyPairingFileIssue.changed }
        try storage.add(value,for:staging)
        data = value
    }

    func promote(authenticated: Bool, verifiedRoute: Bool, ready: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        guard authenticated, verifiedRoute, ready, !promoted, !cancelled, let data else {
            throw SkyPairingFileIssue.mismatch
        }
        guard try storage.read(descriptor) == original else { throw SkyPairingFileIssue.changed }
        _ = try SkyPairingDocument.checked(data)
        if let staging {
            guard try storage.read(staging) == data else { throw SkyPairingFileIssue.changed }
            try storage.delete(staging)
        }
        if original == nil { try storage.add(data,for:descriptor) }
        else { try storage.update(data,for:descriptor) }
        promoted = true
        hints = nil
        original = nil
    }

    func persistence() -> PairingPersistenceClient {
        let pairing = staging != nil
        let store = KeychainPairingStore(driver:self,descriptor:descriptor) {
            guard pairing else { throw SkyPairingFileIssue.incomplete }
            return try SystemControllerIdentityGenerator.generate()
        }
        // Bind every endpoint to the isolated store. Only the explicitly
        // confirmed PIN path may generate an identity and accept verified M5.
        var client = PairingPersistenceClient.live(descriptor:descriptor)
        client.loadOrCreateControllerIdentity = { try await store.loadOrCreateControllerIdentity() }
        client.pairingRecords = { try await store.pairingRecords() }
        client.recoveryDecisions = { try await store.recoveryDecisions() }
        client.enrichFromAuthenticatedRSD = { try await store.enrichFromAuthenticatedRSD($0,for:$1) }
        client.commitM6 = { try await store.commitM6(for:$0,committedAt:$1) }
        client.forgetTarget = { _ in throw SkyPairingFileIssue.changed }
        client.saveVerifiedM5 = {
            guard pairing else { throw SkyPairingFileIssue.changed }
            return try await store.saveVerifiedM5($0)
        }
        return client
    }
}

// A provider may finish a read after cancellation and another selection of
// the very same URL. Only the latest request may present a confirmation.
struct SkyPairingSelection {
    struct Request: Identifiable {
        let id = UUID()
        let url: URL
    }
    var choosing = false
    private(set) var request: Request?

    mutating func open() {
        request = nil
        choosing = true
    }

    mutating func finish(_ url: URL? = nil) {
        choosing = false
        request = url.map(Request.init(url:))
    }

    mutating func consume(_ id: UUID) -> Bool {
        guard request?.id == id else { return false }
        request = nil
        return true
    }
}

struct SkyPairingFilePicker: View {
    @ObservedObject var device: SkyNativeDevice
    @ObservedObject var phone: SkyPhoneSession
    let onPicking: (Bool) -> Void
    @State private var selection = SkyPairingSelection()
    @State private var confirm = false
    @State private var pending: SkyPairingImport?

    var body: some View {
        Button("导入配对文件") {
            pending = nil
            device.clearError()
            onPicking(true)
            selection.open()
        }
        .accessibilityIdentifier("skyphone-import")
        .fileImporter(isPresented:$selection.choosing,allowedContentTypes:[.json,.propertyList,.data],allowsMultipleSelection:false) { result in
            onPicking(false)
            switch result {
            case .success(let files): selection.finish(files.first)
            case .failure(let error):
                selection.finish()
                if (error as? CocoaError)?.code != .userCancelled { device.fileError(.unreadable) }
            }
        } onCancellation: {
            selection.finish()
            pending = nil
            onPicking(false)
        }
        .task(id:selection.request?.id) {
            guard let request = selection.request else { return }
            let result = await Task.detached(priority:.userInitiated) {
                Result { try SkyPairingDocument.load(request.url) }
            }.value
            guard !Task.isCancelled, selection.consume(request.id) else { return }
            switch result {
            case .success(let selection):
                pending = selection
                confirm = true
            case .failure(let error):
                device.fileError(error as? SkyPairingFileIssue ?? .unreadable)
            }
        }
        .confirmationDialog(pending?.confirmation ?? "",isPresented:$confirm,
                            titleVisibility:.visible,presenting:pending) { choice in
            switch choice {
            case .deviceHub(let bytes):
                Button("验证并导入") {
                    pending = nil
                    device.importRecord(bytes) { phone.revoke() }
                }
            case .needsPairing(let hints):
                Button("改用系统带码配对") {
                    pending = nil
                    device.generate(matching:hints) { phone.revoke() }
                }
            }
            Button("取消",role:.cancel) { pending = nil }
        }
        .onChange(of:confirm) { _, shown in if !shown { pending = nil } }
    }
}
