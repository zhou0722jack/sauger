import Foundation
import XCTest
@testable import SaugerCore

final class SimulatorRuntimeTests: XCTestCase {
    private func makeWorkspace(mode: Workspace.Mode = .project) throws -> Workspace {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sim-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try Workspace(root, mode: mode)
    }

    private func write(_ ws: Workspace, _ path: String, _ content: String) throws {
        let file = try ws.url(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: file)
    }

    func testCounterRotatesAndSwitchesModelsWithoutLosingState() throws {
        let ws = try makeWorkspace()
        try write(ws, "CounterApp.swift", """
        import SwiftUI
        @main struct CounterApp: App {
            var body: some Scene { WindowGroup { CounterView() } }
        }
        struct CounterView: View {
            @State private var count = 0
            var body: some View {
                VStack {
                    Text("计数：\\(count)")
                    Button("加一") { count += 1 }
                    Button("减一") { count -= 1 }
                    Button("重置") { count = 0 }
                    SecureField("密码", text: .constant(""))
                }
            }
        }
        """)
        let entry = try XCTUnwrap(try SimulatorScanner.scan(workspace: ws).first)
        let session = try SimulatorSession(workspace: ws, entry: entry)
        var value = 0
        for pad in [false, true] {
            for landscape in [false, true] {
                let device = SimulatorDevice(pad: pad, landscape: landscape)
                let size = CGSize(width: 340, height: 478)
                let scale = device.scale(in: size)
                XCTAssertLessThanOrEqual(device.canvasWidth * scale, size.width + 0.001)
                XCTAssertLessThanOrEqual(device.canvasHeight * scale, size.height + 0.001)
                XCTAssertEqual(device.width > device.height, landscape)
                XCTAssertFalse(device.housing.marks.isEmpty)
                XCTAssertEqual(device.status.marks.contains {
                    if case .box(_, _, let w, let h, _) = $0.outline { return (w == 126 && h == 37) || (h == 126 && w == 37) }
                    return false
                }, !pad)
                for (action, expected) in [("加一",value+1), ("减一",value), ("重置",0), ("加一",1)] {
                    let before = SimulatorInspection(try XCTUnwrap(session.snapshot))
                    XCTAssertTrue(before.labels.contains("计数：\(value)"))
                    let button = try XCTUnwrap(before.buttons.first { $0.value == action })
                    session.tapButton(actionID: button.key)
                    value = expected
                    let after = SimulatorInspection(try XCTUnwrap(session.snapshot))
                    XCTAssertTrue(after.labels.contains("计数：\(expected)"))
                    XCTAssertTrue(after.inputs.isEmpty)
                }
            }
        }
    }

    func testRuntimeApprovalIsolationAndRedactedUTF8Pages() async throws {
        let ws = try makeWorkspace()
        let isolated = try makeWorkspace(mode: .botIsolated)
        for action in AppRuntimeTool.panelActions {
            do {
                _ = try await AppRuntimeTool.run(["action":action], workspace: ws, shellEnabled: true,
                    approve: { _,_ in throw Failure("denied") })
                XCTFail("approval ignored")
            } catch { XCTAssertEqual(error.localizedDescription, "denied") }
            do {
                _ = try await AppRuntimeTool.run(["action":action], workspace: isolated, shellEnabled: true,
                    approve: { _,_ in XCTFail("isolated command reached approval") })
                XCTFail("isolation ignored")
            } catch { XCTAssertTrue(error.localizedDescription.contains("隔离")) }
        }
        let registry = LocalRunSessionRegistry()
        let run = registry.create(action: "preview_run", mode: .interactivePreview, stage: .preparing,
            workspaceRoot: ws.root, projectName: "demo", targetPath: ".", bundleID: "", initialLog: "开始🚀 password=hidden 结束")
        var offset = 0, result = ""
        while offset < run.logs.utf8.count {
            let page = try registry.logs(runID: run.id, workspaceRoot: ws.root, offset: offset, limit: 5)
            XCTAssertGreaterThan(page.nextOffset, offset)
            result += page.slice
            offset = page.nextOffset
        }
        XCTAssertEqual(result, run.logs)
        XCTAssertFalse(result.contains("hidden"))
        XCTAssertThrowsError(try registry.logs(runID: run.id, workspaceRoot: isolated.root))
    }

    private func collectTexts(in node: SimViewNode) -> [String] {
        var result = [String]()
        switch node.kind {
        case .text(let s): result.append(s)
        case .label(let t, _): result.append(t)
        case .button(_, let title, let children):
            if let title { result.append(title) }
            children.forEach { result.append(contentsOf: collectTexts(in: $0)) }
        case .vStack(_, _, let c), .hStack(_, _, let c), .zStack(_, let c),
             .scrollView(_, let c), .list(let c), .form(let c), .section(_, _, let c),
             .navigationStack(_, let c), .group(let c), .tabView(_, _, let c):
            c.forEach { result.append(contentsOf: collectTexts(in: $0)) }
        case .navigationLink(let lbl, let dest):
            result.append(lbl)
            dest.forEach { result.append(contentsOf: collectTexts(in: $0)) }
        case .toggle(let t, _, _), .stepper(let t, _, _, _, _, _, _, _), .picker(let t, _, _, _):
            result.append(t)
        case .unsupported(let name, _):
            result.append("UNSUPPORTED:\(name)")
        default: break
        }
        return result
    }

    private func findButtonActionID(titled title: String, in node: SimViewNode) -> String? {
        switch node.kind {
        case .button(let id, let t, let children):
            if t == title { return id }
            if children.contains(where: { collectTexts(in: $0).contains(title) }) { return id }
        case .vStack(_, _, let c), .hStack(_, _, let c), .zStack(_, let c),
             .scrollView(_, let c), .list(let c), .form(let c), .section(_, _, let c),
             .navigationStack(_, let c), .group(let c), .tabView(_, _, let c):
            for child in c {
                if let found = findButtonActionID(titled: title, in: child) { return found }
            }
        default: break
        }
        return nil
    }

    private func findBindingKey(placeholder: String, in node: SimViewNode) -> String? {
        switch node.kind {
        case .textField(let ph, _, _, let key) where ph == placeholder:
            return key
        case .vStack(_, _, let c), .hStack(_, _, let c), .zStack(_, let c),
             .scrollView(_, let c), .list(let c), .form(let c), .section(_, _, let c),
             .navigationStack(_, let c), .group(let c), .tabView(_, _, let c):
            for child in c {
                if let found = findBindingKey(placeholder: placeholder, in: child) { return found }
            }
        default: break
        }
        return nil
    }

    private func findToggleBindingKey(titled title: String, in node: SimViewNode) -> String? {
        switch node.kind {
        case .toggle(let t, _, let key) where t == title:
            return key
        case .vStack(_, _, let c), .hStack(_, _, let c), .zStack(_, let c),
             .scrollView(_, let c), .list(let c), .form(let c), .section(_, _, let c),
             .navigationStack(_, let c), .group(let c), .tabView(_, _, let c):
            for child in c {
                if let found = findToggleBindingKey(titled: title, in: child) { return found }
            }
        default: break
        }
        return nil
    }

    // MARK: - 1. Real HelloSwiftUI Example From Repository

    func testHelloSwiftUIExampleParsesAndRenders() throws {
        let ws = try makeWorkspace()
        let repoExample = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Examples/NativeBuild/HelloSwiftUI")
        let appSwift = try String(contentsOf: repoExample.appendingPathComponent("App.swift"), encoding: .utf8)
        let infoPlist = try String(contentsOf: repoExample.appendingPathComponent("Info.plist"), encoding: .utf8)
        try write(ws, "HelloSwiftUI/App.swift", appSwift)
        try write(ws, "HelloSwiftUI/Info.plist", infoPlist)

        let entries = try SimulatorScanner.scan(workspace: ws)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.kind, .swiftUIApp)
        XCTAssertEqual(entry.rootTypeName, "HelloSauger")
        XCTAssertTrue(entry.supportsInteractivePreview)

        let session = try SimulatorSession(workspace: ws, entry: entry)
        XCTAssertFalse(session.hasErrors)
        guard case .swiftUI(let root, let title) = session.snapshot else {
            XCTFail("Expected SwiftUI rendered snapshot")
            return
        }
        XCTAssertEqual(title, "HelloSauger")
        XCTAssertTrue(collectTexts(in: root).contains("Hello, Sauger!"))
    }

    // MARK: - 2. Interactive SwiftUI App: State, Actions, Binding, Subview, ForEach & Rerun

    func testInteractiveSwiftUIAppRespondsToButtonsInputsToggleAndRerun() throws {
        let ws = try makeWorkspace()
        let code = """
        import SwiftUI

        @main
        struct CounterApp: App {
            var body: some Scene {
                WindowGroup {
                    ContentView()
                }
            }
        }

        struct ContentView: View {
            @State private var count = 0
            @State private var draft = "Sauger"
            @State private var showExtra = false
            @State private var items = ["第一项"]

            var body: some View {
                NavigationStack {
                    VStack(spacing: 12) {
                        Text("你好，\\(draft)！")
                            .font(.title)
                            .bold()
                        Text("计数：\\(count)")
                        HStack {
                            Button("加一") {
                                increment()
                            }
                            Button("添加事项") {
                                items.append("任务 \\(count)")
                                print("已添加", count)
                            }
                        }
                        TextField("输入名称", text: $draft)
                        Toggle("显示详情", isOn: $showExtra)
                        if showExtra {
                            StatusBadge(count: $count)
                        }
                        ForEach(items, id: \\.self) { item in
                            Text("• \\(item)")
                        }
                    }
                    .padding()
                    .navigationTitle("交互示例")
                }
            }

            func increment() {
                count += 1
                print("count =", count)
            }
        }

        struct StatusBadge: View {
            @Binding var count: Int
            var body: some View {
                Text("绑定计数：\\(count)")
            }
        }
        """
        try write(ws, "App.swift", code)
        let entry = try XCTUnwrap(try SimulatorScanner.scan(workspace: ws).first)
        XCTAssertEqual(entry.kind, .swiftUIApp)

        let session = try SimulatorSession(workspace: ws, entry: entry)
        XCTAssertFalse(session.hasErrors)
        guard case .swiftUI(let initialRoot, _) = session.snapshot else {
            XCTFail("Expected initial SwiftUI snapshot"); return
        }
        let initialTexts = collectTexts(in: initialRoot)
        XCTAssertTrue(initialTexts.contains("你好，Sauger！"))
        XCTAssertTrue(initialTexts.contains("计数：0"))
        XCTAssertTrue(initialTexts.contains("• 第一项"))
        XCTAssertFalse(initialTexts.contains("绑定计数：0"))

        // Tap "加一" twice
        let incID = try XCTUnwrap(findButtonActionID(titled: "加一", in: initialRoot))
        session.tapButton(actionID: incID)
        session.tapButton(actionID: incID)
        guard case .swiftUI(let afterInc, _) = session.snapshot else { XCTFail(); return }
        XCTAssertTrue(collectTexts(in: afterInc).contains("计数：2"))
        XCTAssertEqual(session.consoleLogs, ["count = 1", "count = 2"])

        // Edit TextField binding
        let nameKey = try XCTUnwrap(findBindingKey(placeholder: "输入名称", in: afterInc))
        session.setText(bindingKey: nameKey, value: "iPad")
        guard case .swiftUI(let afterName, _) = session.snapshot else { XCTFail(); return }
        XCTAssertTrue(collectTexts(in: afterName).contains("你好，iPad！"))

        // Flip Toggle -> reveals subview with @Binding count == 2
        let toggleKey = try XCTUnwrap(findToggleBindingKey(titled: "显示详情", in: afterName))
        session.setBool(bindingKey: toggleKey, value: true)
        guard case .swiftUI(let afterToggle, _) = session.snapshot else { XCTFail(); return }
        XCTAssertTrue(collectTexts(in: afterToggle).contains("绑定计数：2"))

        // Tap "添加事项" -> appends item to ForEach
        let addID = try XCTUnwrap(findButtonActionID(titled: "添加事项", in: afterToggle))
        session.tapButton(actionID: addID)
        guard case .swiftUI(let afterAdd, _) = session.snapshot else { XCTFail(); return }
        XCTAssertTrue(collectTexts(in: afterAdd).contains("• 任务 2"))
        XCTAssertEqual(session.consoleLogs.last, "已添加 2")

        // Modify source code and rerun fresh session
        try write(ws, "App.swift", code.replacingOccurrences(of: "你好，", with: "欢迎，"))
        let rerun = try SimulatorSession(workspace: ws, entry: entry)
        guard case .swiftUI(let rerunRoot, _) = rerun.snapshot else { XCTFail(); return }
        XCTAssertTrue(collectTexts(in: rerunRoot).contains("欢迎，Sauger！"))
    }

    // MARK: - 3. Interactive UIKit UIViewController App

    func testInteractiveUIKitControllerRunsLifecycleAndSelectors() throws {
        let ws = try makeWorkspace()
        let code = """
        import UIKit

        class CounterViewController: UIViewController {
            private var taps = 0
            private let titleLabel = UILabel()
            private let countLabel = UILabel()
            private let button = UIButton(type: .system)
            private let toggle = UISwitch()
            private let stack = UIStackView()

            override func viewDidLoad() {
                super.viewDidLoad()
                title = "UIKit 计数器"
                view.backgroundColor = .white
                titleLabel.text = "Hello UIKit"
                countLabel.text = "点击次数：0"
                button.setTitle("点击加一", for: .normal)
                button.addTarget(self, action: #selector(handleTap), for: .touchUpInside)
                toggle.isOn = false
                toggle.addTarget(self, action: #selector(handleSwitch), for: .valueChanged)
                stack.axis = .vertical
                stack.spacing = 12
                stack.addArrangedSubview(titleLabel)
                stack.addArrangedSubview(countLabel)
                stack.addArrangedSubview(button)
                stack.addArrangedSubview(toggle)
                view.addSubview(stack)
            }

            @objc func handleTap() {
                taps += 1
                countLabel.text = "点击次数：\\(taps)"
                print("uikit tap", taps)
            }

            @objc func handleSwitch() {
                if toggle.isOn {
                    titleLabel.text = "夜间模式已开启"
                } else {
                    titleLabel.text = "Hello UIKit"
                }
            }
        }
        """
        try write(ws, "ViewController.swift", code)
        let entry = try XCTUnwrap(try SimulatorScanner.scan(workspace: ws).first)
        XCTAssertEqual(entry.kind, .uikitApp)
        XCTAssertEqual(entry.rootTypeName, "CounterViewController")

        let session = try SimulatorSession(workspace: ws, entry: entry)
        XCTAssertFalse(session.hasErrors)
        guard case .uikit(let scene) = session.snapshot else {
            XCTFail("Expected UIKit scene snapshot"); return
        }
        XCTAssertEqual(scene.navigationTitle, "UIKit 计数器")
        guard case .stackView(_, _, _, let children) = scene.widgets.first?.kind else {
            XCTFail("Expected root UIStackView"); return
        }
        guard case .button(let btnTitle, _, _, _, let tapActionID) = children[2].kind,
              let actionID = tapActionID else {
            XCTFail("Expected UIButton with #selector action"); return
        }
        XCTAssertEqual(btnTitle, "点击加一")

        // Tap UIButton -> invokes @objc handleTap()
        session.tapButton(actionID: actionID)
        guard case .uikit(let afterTap) = session.snapshot,
              case .stackView(_, _, _, let updatedChildren) = afterTap.widgets.first?.kind,
              case .label(let updatedText, _, _, _, _, _) = updatedChildren[1].kind else {
            XCTFail("Expected updated UILabel text"); return
        }
        XCTAssertEqual(updatedText, "点击次数：1")
        XCTAssertEqual(session.consoleLogs, ["uikit tap 1"])

        // Toggle UISwitch -> invokes @objc handleSwitch()
        session.setBool(bindingKey: "toggle", value: true)
        guard case .uikit(let afterSwitch) = session.snapshot,
              case .stackView(_, _, _, let switchChildren) = afterSwitch.widgets.first?.kind,
              case .label(let titleText, _, _, _, _, _) = switchChildren[0].kind else {
            XCTFail("Expected updated titleLabel after switch toggle"); return
        }
        XCTAssertEqual(titleText, "夜间模式已开启")
    }

    // MARK: - 4. Honesty: Unsupported Frameworks, Syntax Errors, Non-UI C Projects & Bot Isolation

    func testHonestDiagnosticsForUnsupportedFrameworksSyntaxErrorsAndNonUIProjects() throws {
        let ws = try makeWorkspace()
        try write(ws, "HelloC/main.c", "int main(void) { return 0; }")
        try write(ws, "Broken/App.swift", "import SwiftUI\nstruct Broken: View { var body: some View { Text(\"hi\") ")
        try write(ws, "ARApp/App.swift", """
        import SwiftUI
        import ARKit

        struct ARDemo: View {
            var body: some View {
                VStack {
                    ARView()
                }
            }
        }
        """)

        let entries = try SimulatorScanner.scan(workspace: ws)
        let helloC = try XCTUnwrap(entries.first { $0.folderPath == "HelloC" })
        XCTAssertEqual(helloC.kind, .nativeNonUI)
        XCTAssertFalse(helloC.supportsInteractivePreview)
        XCTAssertThrowsError(try SimulatorSession(workspace: ws, entry: helloC))

        let broken = try XCTUnwrap(entries.first { $0.folderPath == "Broken" })
        let brokenSession = try SimulatorSession(workspace: ws, entry: broken)
        XCTAssertTrue(brokenSession.hasErrors)
        XCTAssertNil(brokenSession.snapshot)

        let arEntry = try XCTUnwrap(entries.first { $0.folderPath == "ARApp" })
        let arSession = try SimulatorSession(workspace: ws, entry: arEntry)
        XCTAssertTrue(arSession.diagnostics.contains { $0.severity == .warning && $0.message.contains("ARKit") })
        XCTAssertTrue(arSession.diagnostics.contains { $0.severity == .warning && $0.message.contains("ARView") })
        if case .swiftUI(let root, _) = arSession.snapshot {
            XCTAssertTrue(collectTexts(in: root).contains("UNSUPPORTED:ARView"))
        } else {
            XCTFail("Expected honest placeholder view for ARView")
        }
    }

    func testBotIsolatedWorkspaceRespectsPrivacyBoundariesInScanner() throws {
        let ws = try makeWorkspace(mode: .botIsolated)
        // Write a private bot file directly via FileManager (bypassing Workspace) to ensure scanner never exposes it.
        try Data("{\"secret\":\"do-not-read\"}".utf8).write(to: ws.root.appendingPathComponent("bot.json"))
        try write(ws, "Demo/App.swift", "import SwiftUI\nstruct BotDemo: View { var body: some View { Text(\"Bot OK\") } }")

        let entries = try SimulatorScanner.scan(workspace: ws)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].rootTypeName, "BotDemo")
        XCTAssertFalse(entries[0].sourceFiles.contains { $0.contains("bot.json") })
    }

    // MARK: - 5. Layout, Narrow Screen Back Mode, Conflict Coordination & Capability Honesty

    func testSimulatorLayoutAndConflictCoordination() {
        let projectA = SplitPaneTransition.TerminalOpenTarget(rootPath: "/p/A", fingerprint: "fpA", mode: .project, scopeTitle: "A")
        let projectB = SplitPaneTransition.TerminalOpenTarget(rootPath: "/p/B", fingerprint: "fpB", mode: .project, scopeTitle: "B")
        let simIdleA = SplitRightPaneState.simulator(rootPath: "/p/A", fingerprint: "fpA", mode: .project, scopeTitle: "A", building: false)
        let simBuildingA = SplitRightPaneState.simulator(rootPath: "/p/A", fingerprint: "fpA", mode: .project, scopeTitle: "A", building: true)

        // Wide screen (iPad 1024pt): side-by-side embedded left chat + right simulator.
        let wideMetrics = WorkspaceLayoutMetrics.compute(
            width: 1024, collapsed: false, trayWanted: false, hasTool: false,
            botPanelWanted: false, browserWanted: false, rightPane: simIdleA
        )
        XCTAssertTrue(wideMetrics.wide)
        XCTAssertTrue(wideMetrics.simulatorEmbedded)
        XCTAssertFalse(wideMetrics.simulatorFullScreenCompact)
        XCTAssertTrue(wideMetrics.split)
        XCTAssertGreaterThan(wideMetrics.eachSplitPaneWidth, 350)

        // Narrow screen (iPhone 390pt): full-width simulator with back button, preserving chat underneath.
        let narrowMetrics = WorkspaceLayoutMetrics.compute(
            width: 390, collapsed: false, trayWanted: false, hasTool: false,
            botPanelWanted: false, browserWanted: false, rightPane: simIdleA
        )
        XCTAssertFalse(narrowMetrics.wide)
        XCTAssertTrue(narrowMetrics.simulatorEmbedded)
        XCTAssertTrue(narrowMetrics.simulatorFullScreenCompact)
        XCTAssertEqual(narrowMetrics.eachSplitPaneWidth, 390, accuracy: 0.001)

        // Repeated click focuses existing simulator without resetting.
        for pane in [simIdleA, simBuildingA] {
            XCTAssertEqual(
                SplitPaneTransition.decideOpenSimulator(target: projectA, brokenBindingReason: nil, currentRightPane: pane),
                .focusExisting(dismissRightPanels: true, hideBrowser: true)
            )
        }

        // Running terminal / busy split chat blocks opening simulator; idle ones are replaced cleanly.
        let runningTerm = SplitRightPaneState.terminal(rootPath: "/p/A", fingerprint: "fpA", mode: .project, scopeTitle: "A", running: true)
        if case .blocked = SplitPaneTransition.decideOpenSimulator(target: projectA, brokenBindingReason: nil, currentRightPane: runningTerm) {
        } else { XCTFail("Expected running terminal to block opening simulator") }

        let idleTerm = SplitRightPaneState.terminal(rootPath: "/p/A", fingerprint: "fpA", mode: .project, scopeTitle: "A", running: false)
        XCTAssertEqual(
            SplitPaneTransition.decideOpenSimulator(target: projectA, brokenBindingReason: nil, currentRightPane: idleTerm),
            .openNew(replaceIdleChat: false, replaceIdleTerminal: true, dismissRightPanels: true, hideBrowser: true)
        )

        // Building simulator blocks switching directories or replacing with terminal/split chat; idle simulator closes on directory switch.
        if case .blocked = SplitPaneTransition.decideDirectorySwitch(currentRightPane: simBuildingA, nextTarget: projectB) {
        } else { XCTFail("Expected building simulator to block directory switch") }

        XCTAssertEqual(
            SplitPaneTransition.decideDirectorySwitch(currentRightPane: simIdleA, nextTarget: projectB),
            .closeIdleSimulator
        )
        XCTAssertEqual(
            SplitPaneTransition.decideOpenTerminal(target: projectA, brokenBindingReason: nil, currentRightPane: simIdleA),
            .replaceIdleSimulator(dismissRightPanels: true, hideBrowser: true)
        )
        XCTAssertEqual(
            SplitPaneTransition.decideOpenSplitChat(currentRightPane: simIdleA),
            .replaceIdleSimulator
        )

        // Broken Bot binding blocks opening simulator fail-closed.
        if case .blocked(let reason) = SplitPaneTransition.decideOpenSimulator(
            target: nil, brokenBindingReason: "绑定目录已丢失，未静默回落。", currentRightPane: .none
        ) {
            XCTAssertTrue(reason.contains("静默回落"))
        } else {
            XCTFail("Expected broken binding to block simulator")
        }

        // Capability report honestly states platform boundary & Nyxian path comparison.
        let report = SimulatorCapabilityReport.inspect()
        XCTAssertTrue(report.interactivePreviewSupported)
        XCTAssertFalse(report.inAppNativeBinaryRunAllowed)
        XCTAssertTrue(report.nyxianPathComparison.contains("export"))
        XCTAssertTrue(report.nyxianPathComparison.contains("LiveProcess"))
    }
}
