import XCTest
import Foundation
#if os(Windows)
import WinSDK
#endif
@testable import SaugerCore

final class IPAContainerTests: XCTestCase {
    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // A structural fixture only. No runnable instructions, keys or signing operations.
    private func image(signatureField: Bool = false) -> Data {
        var bytes = Data(count: 512)
        func put(_ at: Int, _ word: UInt32) {
            withUnsafeBytes(of: word.littleEndian) { bytes.replaceSubrange(at..<at+4, with: $0) }
        }
        put(0, 0xfeedfacf); put(4, 0x0100000c); put(12, 2)
        put(16, signatureField ? 4 : 3); put(20, signatureField ? 216 : 200)
        put(32, 0x19); put(36, 152); put(96, 1)
        bytes.replaceSubrange(104..<110, with: "__text".utf8)
        put(144, 4); put(152, 256)
        put(184, 0x32); put(188, 24); put(192, 2); put(196, 17 << 16)
        put(208, 0x80000028); put(212, 24); put(216, 256)
        if signatureField { put(232, 0x1d); put(236, 16); put(240, 300); put(244, 16) }
        return bytes
    }

    private func fixture(_ dir: URL, executable: String = "Demo", binary: Data? = nil,
                         secondApp: Bool = false) throws -> URL {
        let url = dir.appendingPathComponent(UUID().uuidString + ".ipa")
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "local.sauger.demo", "CFBundlePackageType": "APPL",
            "CFBundleExecutable": executable, "CFBundleVersion": "2", "CFBundleShortVersionString": "1.0"
        ], format: .binary, options: 0)
        var zip = try NativeZip(url)
        try zip.add("Payload/Demo.app/Demo", binary ?? image(), executable: true)
        try zip.add("Payload/Demo.app/Info.plist", plist)
        if secondApp { try zip.add("Payload/Other.app/Info.plist", plist) }
        _ = try zip.finish()
        return url
    }

    @MainActor func testSimulatorPinsExactProjectExportAndImportedVersion() async throws {
        let base = try tempRoot()
        let root = base.appendingPathComponent("Project")
        let folder = "NativeBuild-\(UUID().uuidString)"
        let output = root.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let ws = try Workspace(root)
        let store = IPAContainerStore(base: base.appendingPathComponent("storage"))
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let targets = SimulatorTargets(root: root, fingerprint: id, defaults: defaults)
        let url = try fixture(output)
        let digest = NativeZip.digest(try Data(contentsOf: url))
        let historic = try await store.importPickedFile(url, in: ws)
        let registry = LocalRunSessionRegistry()
        let run = registry.create(action: "export_unsigned_ipa", mode: .unsignedExport, stage: .completed,
            workspaceRoot: ws.root, projectName: "Demo", targetPath: ".", bundleID: historic.bundleID)
        _ = registry.update(runID: run.id, workspaceRoot: ws.root) {
            $0.ok = true
            $0.artifactPath = folder + "/" + url.lastPathComponent
            $0.artifactSHA256 = digest
        }
        XCTAssertTrue(try targets.tests().isEmpty)
        let turn = UUID()
        var command = ["action":"ipa_test_upsert", "run_id":run.id, "name":"Demo", "bundle_id":"wrong.app", "sha256":digest]
        do {
            _ = try await targets.perform(command, in: ws, turn: turn, grant: nil, store: store, registry: registry) { true }
            XCTFail("wrong bundle")
        } catch { XCTAssertTrue(try targets.tests().isEmpty) }
        command["bundle_id"] = historic.bundleID
        _ = try await targets.perform(command, in: ws, turn: turn, grant: nil, store: store, registry: registry) { true }
        let item = try XCTUnwrap(try targets.tests().first)
        XCTAssertNotEqual(item.ipaID, historic.id)
        XCTAssertNil(item.exportID)
        XCTAssertEqual(item.version, "1.0")
        XCTAssertEqual(item.build, "2")
        XCTAssertThrowsError(try item.resolve(in: [historic]))
        let verified = try await store.verifiedTest(item, in: ws)
        XCTAssertEqual(verified.sha256, digest)
        let newer = try await store.importPickedFile(fixture(base, binary: image(signatureField: true)), in: ws)
        XCTAssertNotEqual(newer.sha256, digest)
        command["run_id"] = nil
        command["ipa_id"] = newer.id.uuidString
        let grant = IPAListGrant(turn: turn, digests: [newer.id:newer.sha256])
        for (current, sha) in [(turn, digest), (UUID(), newer.sha256)] {
            command["sha256"] = sha
            do {
                _ = try await targets.perform(command, in: ws, turn: current, grant: grant, store: store) { true }
                XCTFail("incorrect digest or turn")
            } catch { XCTAssertEqual(try targets.tests(), [item]) }
        }
        _ = try await targets.perform(command, in: ws, turn: turn, grant: grant, store: store) { true }
        XCTAssertEqual(try targets.tests().map(\.ipaID), [newer.id])
        let library = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: base.appendingPathComponent("storage"),
            includingPropertiesForKeys: nil).first { FileManager.default.fileExists(atPath: $0.appendingPathComponent(newer.id.uuidString).path) })
        let file = library.appendingPathComponent(newer.id.uuidString).appendingPathComponent("record.json")
        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object)
        metadata["build"] = "999"
        try JSONSerialization.data(withJSONObject: metadata).write(to: file)
        let forged = try JSONDecoder().decode(IPAContainer.self, from: Data(contentsOf: file))
        let forgedTest = try SimulatorTargets.Test(name: "Fake", copy: forged, bundleID: forged.bundleID, sha256: forged.sha256)
        do {
            _ = try await store.verifiedTest(forgedTest, in: ws)
            XCTFail("metadata was trusted over actual IPA")
        } catch { XCTAssertTrue(error.localizedDescription.contains("IPA 内容")) }
        try await store.delete(newer.id, in: ws)
        let copies = try await store.list(in: ws)
        XCTAssertThrowsError(try targets.tests()[0].resolve(in: copies))
        _ = try await targets.perform(["action":"ipa_test_remove", "name":"Demo"], in: ws, turn: turn, grant: nil) { true }
        XCTAssertTrue(try targets.tests().isEmpty)
        XCTAssertEqual(copies.count, 2)
    }

    func testProjectAliasDigestAndReplacementGuards() async throws {
        let fm = FileManager.default
        let base = try tempRoot()
        let root = base.appendingPathComponent("项目 空格")
        let alias = base.appendingPathComponent("var")
        let folder = "NativeBuild-\(UUID().uuidString)"
        let output = root.appendingPathComponent(folder)
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        let project = try Workspace(alias)
        let url = try fixture(output)
        let path = folder + "/" + url.lastPathComponent
        let digest = NativeZip.digest(try Data(contentsOf: url))
        let store = IPAContainerStore(base: base.appendingPathComponent("storage"))
        let item = try await store.importProjectArtifact(relativePath: path, expectedDigest: digest, in: project)
        XCTAssertTrue(item.matchesBuildRecord)
        let registry = LocalRunSessionRegistry()
        let run = registry.create(action: "export_unsigned_ipa", mode: .unsignedExport, stage: .completed,
            workspaceRoot: project.root, projectName: "Demo", targetPath: ".", bundleID: item.bundleID)
        let record = try XCTUnwrap(registry.update(runID: run.id, workspaceRoot: project.root) {
            $0.ok = true
            $0.artifactPath = path
            $0.artifactSHA256 = digest
        })
        let snapshot = try await store.snapshot(record, in: project)
        XCTAssertEqual(NativeZip.digest(try Data(contentsOf: snapshot.url)), digest)
        do { _ = try await LocalInstallPackage.verified(record, in: project); XCTFail("unsigned install") }
        catch { XCTAssertTrue(error.localizedDescription.contains("独立验签")) }
        let hard = output.appendingPathComponent("hard.ipa")
        #if os(Windows)
        // Foundation's Windows linkItem creates a symbolic link, not a hard link.
        let linked = hard.path.withCString(encodedAs: UTF16.self) { dest in
            url.path.withCString(encodedAs: UTF16.self) { source in CreateHardLinkW(dest, source, nil) }
        }
        XCTAssertTrue(linked)
        #else
        try fm.linkItem(at: url, to: hard)
        #endif
        do { _ = try await store.importProjectArtifact(relativePath: path, expectedDigest: digest, in: project); XCTFail("hard link") }
        catch { XCTAssertTrue(error.localizedDescription.contains("导入项目原包")) }
        try fm.removeItem(at: hard)
        try Data(repeating: 7, count: 1024).write(to: url, options: .atomic)
        do { _ = try await store.snapshot(record, in: project); XCTFail("replaced export") }
        catch { XCTAssertTrue(error.localizedDescription.contains("SHA-256")) }
        let moved = base.appendingPathComponent("moved")
        try fm.moveItem(at: output, to: moved)
        try fm.createSymbolicLink(at: output, withDestinationURL: moved)
        do { _ = try await store.importProjectArtifact(relativePath: path, expectedDigest: nil, in: project); XCTFail("symlink") }
        catch { XCTAssertTrue(error.localizedDescription.contains("链接")) }
        XCTAssertThrowsError(try IPAStage.run("暂存") {
            throw NSError(domain: NSPOSIXErrorDomain, code: 13, userInfo: [NSFilePathErrorKey: "/private/secret"])
        }) { error in
            XCTAssertTrue(error.localizedDescription.contains("errno=13"))
            XCTAssertFalse(error.localizedDescription.contains("secret"))
        }
    }

    func testPickerProjectIsolationReexportDeletionAndTamper() async throws {
        let dir = try tempRoot()
        let project = dir.appendingPathComponent("Project")
        let other = dir.appendingPathComponent("Other")
        let name = "NativeBuild-" + UUID().uuidString
        let out = project.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let a = try Workspace(project), b = try Workspace(other)
        let base = dir.appendingPathComponent("Private")
        let registry = LocalRunSessionRegistry()
        let store = IPAContainerStore(base: base, registry: registry)
        let source = try fixture(out)
        let original = try Data(contentsOf: source)
        let run = registry.create(action: "export_unsigned_ipa", mode: .unsignedExport, stage: .completed,
                                  workspaceRoot: a.root, projectName: "Demo", targetPath: ".", bundleID: "local.sauger.demo")
        let build = registry.update(runID: run.id, workspaceRoot: a.root) {
            $0.artifactPath = name + "/" + source.lastPathComponent
            $0.artifactSHA256 = NativeZip.digest(original)
        }
        let products = try await store.products(in: a)
        XCTAssertEqual(products.count, 1)
        let product = try XCTUnwrap(products.first)
        do { _ = try await store.add(product, in: b); XCTFail("cross-workspace import") }
        catch { XCTAssertTrue(error.localizedDescription.contains("不属于当前项目")) }
        let first = try await store.add(product, in: a)
        let second = try await store.importPickedFile(source, in: a)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertTrue(first.matchesBuildRecord)
        XCTAssertFalse(second.matchesBuildRecord)
        XCTAssertFalse(second.hasSignatureCommand)
        XCTAssertEqual(second.minimumLabel, "17.0.0")
        let reloaded = try await IPAContainerStore(base: base).list(in: a)
        XCTAssertEqual(Set(reloaded.map(\.id)), [first.id, second.id])
        let otherRecords = try await store.list(in: b)
        XCTAssertTrue(otherRecords.isEmpty)
        do { try await store.delete(first.id, in: b); XCTFail("cross-workspace delete") } catch {}
        do { _ = try await store.export(first, in: b); XCTFail("cross-workspace read") } catch {}
        try await store.verify(first, in: a)
        let copy = try await store.export(first, in: a)
        XCTAssertEqual(try Data(contentsOf: copy.url), original)
        try await store.delete(first.id, in: a)
        XCTAssertEqual(try Data(contentsOf: source), original)
        let root = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent(second.id.uuidString).path) })
        let stored = root.appendingPathComponent(second.id.uuidString).appendingPathComponent("original.ipa")
        var changed = original
        changed[64] ^= 1
        try changed.write(to: stored)
        do { _ = try await store.export(second, in: a); XCTFail("tampered export") } catch {}
        try changed.write(to: source)
        do { _ = try await store.add(product, in: a); XCTFail("changed build") }
        catch { XCTAssertTrue(error.localizedDescription.contains("SHA-256")) }
        try await store.delete(second.id, in: a)
        let final = try await store.list(in: a)
        XCTAssertTrue(final.isEmpty)
        XCTAssertEqual(try registry.record(runID: run.id, workspaceRoot: a.root), build)
    }

    func testVisibleCopySelectionAndAllThreeArtifactRoots() async throws {
        let fm = FileManager.default
        let dir = try tempRoot()
        let docs = dir.appendingPathComponent("Documents")
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        let projects = try ProjectStore(documents: docs)
        let project = try await projects.createProject("Counter", initialCommitAuthor: nil)
        let workspace = try Workspace(project.url)
        let other = try await projects.createProject("CounterTwo", initialCommitAuthor: nil)
        let otherWorkspace = try Workspace(other.url)
        let registry = LocalRunSessionRegistry()
        let store = IPAContainerStore(base: dir.appendingPathComponent("Support"), registry: registry)
        var paths = Set<String>()
        var copies: [IPAContainer] = []
        for prefix in ["IPA/", "Builds/", ""] {
            let anchor = prefix.isEmpty ? project.url : project.containerURL
            let bucket = prefix + "NativeBuild-" + UUID().uuidString
            let folder = anchor.appendingPathComponent(bucket)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = try fixture(folder)
            let path = bucket + "/" + file.lastPathComponent
            paths.insert(path)
            let bytes = try Data(contentsOf: file)
            let digest = NativeZip.digest(bytes)
            let run = registry.create(action: "export_unsigned_ipa", mode: .unsignedExport, stage: .completed,
                workspaceRoot: workspace.root, projectName: "Counter", targetPath: ".", bundleID: "local.sauger.demo")
            let record = try XCTUnwrap(registry.update(runID: run.id, workspaceRoot: workspace.root) {
                $0.ok = true
                $0.artifactPath = path
                $0.artifactSHA256 = digest
            })
            let snapshot = try await store.snapshot(record, in: workspace)
            XCTAssertEqual(try Data(contentsOf: snapshot.url), bytes)
            let stored = try await store.importProjectArtifact(relativePath: path, expectedDigest: digest, in: workspace)
            let exported = try await store.export(stored, in: workspace)
            XCTAssertEqual(try Data(contentsOf: exported.url), bytes)
            copies.append(stored)
            do {
                _ = try await store.export(stored, in: otherWorkspace)
                XCTFail("same main directory name must not share copies")
            } catch {}
        }
        let products = try await store.products(in: workspace)
        XCTAssertEqual(Set(products.map(\.id)), paths)
        XCTAssertEqual(Set(copies.map(\.id)).count, 3)
        let selected = copies[1]
        let folder = project.containerURL.appendingPathComponent("IPA/\(selected.id.uuidString)")
        let metadata = folder.appendingPathComponent("record.json")
        let original = try Data(contentsOf: metadata)
        try JSONEncoder().encode(copies[0]).write(to: metadata, options: .atomic)
        do {
            _ = try await store.export(selected, in: workspace)
            XCTFail("must not use a replaced selection even for identical IPA bytes")
        } catch { XCTAssertTrue(error.localizedDescription.contains("副本已变化")) }
        try original.write(to: metadata, options: .atomic)
        let relocated = dir.appendingPathComponent("unrelated-record")
        try fm.moveItem(at: metadata, to: relocated)
        try fm.createSymbolicLink(at: metadata, withDestinationURL: relocated)
        let remaining = try await store.list(in: workspace)
        XCTAssertFalse(remaining.contains { $0.id == selected.id })
        do {
            _ = try await store.export(selected, in: workspace)
            XCTFail("linked metadata")
        } catch {}
        try await store.verify(copies[0], in: workspace)
        try await store.verify(copies[2], in: workspace)
        XCTAssertEqual(try Data(contentsOf: relocated), original)
    }

    func testUntrustedPathsAndFailedImportLeaveNoCopy() async throws {
        let dir = try tempRoot()
        let project = dir.appendingPathComponent("Project")
        let output = project.appendingPathComponent("NativeBuild-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let workspace = try Workspace(project)
        let privateFolder = dir.appendingPathComponent("Library")
        let store = IPAContainerStore(base: privateFolder)
        let invalid = try fixture(output, executable: "../Demo")
        do { _ = try await store.importPickedFile(invalid, in: workspace); XCTFail("invalid executable") } catch {}
        let records = try await store.list(in: workspace)
        XCTAssertTrue(records.isEmpty)
        let overlapping = IPAContainerStore(base: project.appendingPathComponent("Library"))
        do { _ = try await overlapping.list(in: workspace); XCTFail("library in project") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("Library").path))
        #if !os(Windows)
        let link = output.appendingPathComponent("Linked.ipa")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try fixture(dir))
        do { _ = try await store.importPickedFile(link, in: workspace); XCTFail("symlink") } catch {}
        let products = try await store.products(in: workspace)
        XCTAssertEqual(products.map(\.id), [output.lastPathComponent + "/" + invalid.lastPathComponent])
        #endif
    }

    func testStructuralChecksAndSignedFieldIsNotVerification() throws {
        let dir = try tempRoot()
        func inspect(_ url: URL) throws -> IPAContainer {
            try IPAContainer.inspect(url, origin: .picker, expectedDigest: nil)
        }
        let signedField = image(signatureField: true)
        XCTAssertThrowsError(try NativeMachO(signedField, kind: .executable))
        XCTAssertTrue(try inspect(fixture(dir, binary: signedField)).hasSignatureCommand)
        XCTAssertThrowsError(try inspect(fixture(dir, executable: "../Demo")))
        XCTAssertThrowsError(try inspect(fixture(dir, binary: Data([1,2,3]))))
        XCTAssertThrowsError(try inspect(fixture(dir, secondApp: true)))
        var simulator = image()
        simulator[192] = 7
        XCTAssertThrowsError(try inspect(fixture(dir, binary: simulator)))
        var badSignature = signedField
        badSignature[241] = 255
        XCTAssertThrowsError(try inspect(fixture(dir, binary: badSignature)))
    }

    func testRejectCorruptionLinksHeaderMismatchTraversalAndBudgets() throws {
        let dir = try tempRoot()
        let archive = try fixture(dir)
        let data = try Data(contentsOf: archive)
        let tampered = dir.appendingPathComponent("Bad.ipa")
        let central = try XCTUnwrap(data.range(of: Data([0x50,0x4b,1,2]))?.lowerBound)
        func reject(_ mutate: (inout Data) -> Void, file: StaticString = #filePath, line: UInt = #line) {
            var copy = data
            mutate(&copy)
            XCTAssertNoThrow(try copy.write(to: tampered))
            XCTAssertThrowsError(try IPAContainer.inspect(tampered, origin: .picker, expectedDigest: nil),
                                 file: file, line: line)
        }
        reject { $0[64] ^= 1 }
        reject { $0[central + 41] = 0xa1 }
        reject { $0[30] ^= 1 }
        reject { $0[28] = 255; $0[29] = 255 }
        reject { $0[6] |= 1; $0[central + 8] |= 1 }
        reject { $0[central + 42] += 1 }
        reject { $0[30] = 47; $0[central + 46] = 47 }
        reject { $0[30..<33] = Data("../".utf8); $0[central+46..<central+49] = Data("../".utf8) }
        for limits in [SafeZipExtractor.Limits(maxArchiveBytes: 10), .init(maxEntries: 1),
                       .init(maxFileBytes: 100), .init(maxTotalBytes: 512)] {
            XCTAssertThrowsError(try SafeZipExtractor.inspectFiles(archive, limits: limits, prefixLimit: { _ in 0 }) { _, _, _ in })
        }
        try Data(count: 21).write(to: tampered)
        XCTAssertThrowsError(try SafeZipExtractor.inspectFiles(tampered, limits: .init(), prefixLimit: { _ in 0 }) { _, _, _ in })
    }

    func testLocalUIKitArchiveWhenProvided() throws {
        guard let path = ProcessInfo.processInfo.environment["SAUGER_CONTAINER_FIXTURE"] else {
            throw XCTSkip("Optional locally compiled UIKit IPA")
        }
        let archive = URL(fileURLWithPath: path)
        let item = try IPAContainer.inspect(archive, origin: .picker, expectedDigest: nil)
        XCTAssertEqual(item.bundleID, "local.sauger.sample")
        XCTAssertEqual(item.minimumLabel, "17.0.0")
        XCTAssertEqual(item.fileCount, 2)
        XCTAssertFalse(item.hasSignatureCommand)
    }

    // The supplied release is opened read-only. All writes use unique test or export directories.
    func testSauger110ReleaseRoundTripWhenProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["SAUGER_CONTAINER_RELEASE"] else {
            throw XCTSkip("Optional read-only Sauger 1.1.0 release IPA")
        }
        let expected = "9badb6120bceca0244b7758f07e1b6d954eefd96ab39a256798bf0a117c983c2"
        let source = URL(fileURLWithPath: path)
        let root = try tempRoot()
        let base = root.appendingPathComponent("Library")
        let project = root.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let ws = try Workspace(project)
        let store = IPAContainerStore(base: base)
        let item = try await store.importPickedFile(source, in: ws)
        let reloaded = try await IPAContainerStore(base: base).list(in: ws)
        XCTAssertEqual(reloaded, [item])
        XCTAssertEqual(item.bundleID, "local.sauger.mobile")
        XCTAssertEqual(item.name, "Sauger")
        XCTAssertEqual(item.executable, "Sauger")
        XCTAssertEqual(item.version, "1.1.0")
        XCTAssertEqual(item.build, "18")
        XCTAssertEqual(item.minimumLabel, "17.0.0")
        XCTAssertEqual(item.fileCount, 408)
        XCTAssertEqual(item.byteCount, 136_488_406)
        XCTAssertEqual(item.sha256, expected)
        XCTAssertFalse(item.hasSignatureCommand)
        XCTAssertFalse(item.matchesBuildRecord)
        try await store.verify(item, in: ws)
        let snapshot = try await store.export(item, in: ws)
        try await store.delete(item.id, in: ws)
        let after = try await store.list(in: ws)
        XCTAssertTrue(after.isEmpty)
        XCTAssertNotEqual(snapshot.url, source)
        let original = try FileHandle(forReadingFrom: source)
        let exported = try FileHandle(forReadingFrom: snapshot.url)
        defer { try? original.close(); try? exported.close() }
        var checked = 0
        while let block = try original.read(upToCount: 256 << 10), !block.isEmpty {
            let copy = try exported.read(upToCount: block.count)
            guard copy == block else { return XCTFail("IPA differs at byte \(checked)") }
            checked += block.count
        }
        XCTAssertEqual(checked, item.byteCount)
        XCTAssertEqual(try exported.seekToEnd(), UInt64(checked))
        #if os(Linux)
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sha256sum")
        process.arguments = [snapshot.url.path]
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let digest = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(digest.hasPrefix(expected + " "))
        print("Exported file SHA-256 = \(digest.prefix(64))")
        #endif
        withExtendedLifetime(snapshot) {}
        print("Verified \(item.name) \(item.version) (\(item.build)), \(item.fileCount) files, \(checked) identical bytes")
    }
}
