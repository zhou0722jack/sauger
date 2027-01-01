import Foundation

// MARK: - Core Value, Color, Diagnostics & IR Models

enum SimValue: Equatable, Sendable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([SimValue])
    case null

    var asBool: Bool {
        switch self {
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .double(let d): return d != 0
        case .string(let s): return !s.isEmpty
        case .array(let a): return !a.isEmpty
        case .null: return false
        }
    }

    var asInt: Int {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(d)
        case .bool(let b): return b ? 1 : 0
        case .string(let s): return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        case .array(let a): return a.count
        case .null: return 0
        }
    }

    var asDouble: Double {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        case .bool(let b): return b ? 1 : 0
        case .string(let s): return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        case .array(let a): return Double(a.count)
        case .null: return 0
        }
    }

    var asString: String {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d):
            if d.isFinite && d.rounded() == d { return String(format: "%.1f", d) }
            return String(d)
        case .bool(let b): return b ? "true" : "false"
        case .array(let a): return "[" + a.map(\.asString).joined(separator: ", ") + "]"
        case .null: return "nil"
        }
    }
}

struct SimColor: Equatable, Sendable {
    let name: String?
    let red: Double
    let green: Double
    let blue: Double
    let opacity: Double

    static let clear = SimColor(name: "clear", red: 0, green: 0, blue: 0, opacity: 0)
    static let white = SimColor(name: "white", red: 1, green: 1, blue: 1, opacity: 1)
    static let black = SimColor(name: "black", red: 0, green: 0, blue: 0, opacity: 1)
    static let primary = SimColor(name: "primary", red: 0.09, green: 0.09, blue: 0.10, opacity: 1)
    static let secondary = SimColor(name: "secondary", red: 0.45, green: 0.45, blue: 0.48, opacity: 1)
    static let blue = SimColor(name: "blue", red: 0.0, green: 0.48, blue: 1.0, opacity: 1)
    static let systemBackground = SimColor(name: "systemBackground", red: 1, green: 1, blue: 1, opacity: 1)

    func withOpacity(_ value: Double) -> SimColor {
        SimColor(name: nil, red: red, green: green, blue: blue, opacity: max(0, min(1, value)))
    }

    static func named(_ raw: String) -> SimColor? {
        let key = raw.hasPrefix(".") ? String(raw.dropFirst()) : raw
        switch key {
        case "white", "systemBackground": return .white
        case "secondarySystemBackground", "systemGroupedBackground":
            return SimColor(name: key, red: 0.95, green: 0.95, blue: 0.97, opacity: 1)
        case "tertiarySystemBackground":
            return SimColor(name: key, red: 0.92, green: 0.92, blue: 0.94, opacity: 1)
        case "black", "label", "primary": return .primary
        case "secondary", "secondaryLabel": return .secondary
        case "clear": return .clear
        case "blue", "systemBlue", "accentColor": return .blue
        case "red", "systemRed": return SimColor(name: key, red: 1.0, green: 0.23, blue: 0.19, opacity: 1)
        case "green", "systemGreen": return SimColor(name: key, red: 0.20, green: 0.78, blue: 0.35, opacity: 1)
        case "orange", "systemOrange": return SimColor(name: key, red: 1.0, green: 0.58, blue: 0.0, opacity: 1)
        case "yellow", "systemYellow": return SimColor(name: key, red: 1.0, green: 0.80, blue: 0.0, opacity: 1)
        case "purple", "systemPurple": return SimColor(name: key, red: 0.69, green: 0.32, blue: 0.87, opacity: 1)
        case "pink", "systemPink": return SimColor(name: key, red: 1.0, green: 0.18, blue: 0.33, opacity: 1)
        case "indigo", "systemIndigo": return SimColor(name: key, red: 0.35, green: 0.34, blue: 0.84, opacity: 1)
        case "teal", "systemTeal": return SimColor(name: key, red: 0.19, green: 0.69, blue: 0.78, opacity: 1)
        case "mint", "systemMint": return SimColor(name: key, red: 0.0, green: 0.78, blue: 0.75, opacity: 1)
        case "cyan", "systemCyan": return SimColor(name: key, red: 0.20, green: 0.68, blue: 0.90, opacity: 1)
        case "brown", "systemBrown": return SimColor(name: key, red: 0.64, green: 0.52, blue: 0.37, opacity: 1)
        case "gray", "systemGray": return SimColor(name: key, red: 0.56, green: 0.56, blue: 0.58, opacity: 1)
        case "systemGray2": return SimColor(name: key, red: 0.68, green: 0.68, blue: 0.70, opacity: 1)
        case "systemGray5": return SimColor(name: key, red: 0.90, green: 0.90, blue: 0.92, opacity: 1)
        case "systemGray6": return SimColor(name: key, red: 0.95, green: 0.95, blue: 0.97, opacity: 1)
        default: return nil
        }
    }
}

struct SimulatorDiagnostic: Identifiable, Equatable, Sendable {
    enum Severity: String, Equatable, Sendable {
        case error
        case warning
        case info

        var label: String {
            switch self {
            case .error: return "错误"
            case .warning: return "提示"
            case .info: return "信息"
            }
        }
    }

    let id: String
    let severity: Severity
    let file: String
    let line: Int
    let message: String

    init(severity: Severity, file: String, line: Int, message: String) {
        self.id = "\(severity.rawValue):\(file):\(line):\(message)"
        self.severity = severity
        self.file = file
        self.line = line
        self.message = message
    }

    var formatted: String {
        let loc = line > 0 ? "\(file):\(line)" : file
        return "[\(severity.label)] \(loc) · \(message)"
    }
}

enum SimFont: Equatable, Sendable {
    case largeTitle, title, title2, title3, headline, subheadline, body, callout, footnote, caption, caption2
    case system(size: Double, weight: String?, monospaced: Bool)
}

struct SimPadding: Equatable, Sendable {
    var top: Double
    var bottom: Double
    var leading: Double
    var trailing: Double

    static let standard = SimPadding(top: 16, bottom: 16, leading: 16, trailing: 16)
    static func all(_ value: Double) -> SimPadding {
        SimPadding(top: value, bottom: value, leading: value, trailing: value)
    }
}

struct SimAlertSpec: Equatable, Sendable {
    let title: String
    let message: String?
    let bindingKey: String
}

struct SimSheetSpec: Equatable, Sendable {
    let bindingKey: String
    let content: [SimViewNode]
}

struct SimModifier: Equatable, Sendable {
    var font: SimFont?
    var bold: Bool = false
    var italic: Bool = false
    var foregroundColor: SimColor?
    var backgroundColor: SimColor?
    var tintColor: SimColor?
    var padding: SimPadding?
    var frameWidth: Double?
    var frameHeight: Double?
    var frameMaxWidthInfinity: Bool = false
    var frameMaxHeightInfinity: Bool = false
    var frameAlignment: String?
    var cornerRadius: Double?
    var opacity: Double?
    var disabled: Bool = false
    var navigationTitle: String?
    var buttonStyle: String?
    var multilineAlignment: String?
    var borderColor: SimColor?
    var borderWidth: Double?
    var shadowRadius: Double?
    var clipCircle: Bool = false
    var clipCapsule: Bool = false
    var tabItemTitle: String?
    var tabItemSystemImage: String?
    var tagValue: String?
    var alert: SimAlertSpec?
    var sheet: SimSheetSpec?
}

struct SimPickerOption: Equatable, Sendable {
    let label: String
    let tag: String
}

indirect enum SimViewKind: Equatable, Sendable {
    case vStack(alignment: String, spacing: Double?, children: [SimViewNode])
    case hStack(alignment: String, spacing: Double?, children: [SimViewNode])
    case zStack(alignment: String, children: [SimViewNode])
    case scrollView(horizontal: Bool, children: [SimViewNode])
    case list(children: [SimViewNode])
    case form(children: [SimViewNode])
    case section(header: String?, footer: String?, children: [SimViewNode])
    case navigationStack(title: String?, children: [SimViewNode])
    case navigationLink(label: String, destination: [SimViewNode])
    case tabView(bindingKey: String?, selection: String?, children: [SimViewNode])
    case group(children: [SimViewNode])
    case text(String)
    case label(title: String, systemImage: String)
    case systemImage(String)
    case workspaceImage(relativePath: String, name: String)
    case button(actionID: String, title: String?, labelChildren: [SimViewNode])
    case textField(placeholder: String, text: String, secure: Bool, bindingKey: String?)
    case textEditor(text: String, bindingKey: String?)
    case toggle(title: String, isOn: Bool, bindingKey: String?)
    case slider(value: Double, min: Double, max: Double, step: Double?, bindingKey: String?)
    case stepper(title: String, value: Double, min: Double?, max: Double?, step: Double, bindingKey: String?, incActionID: String?, decActionID: String?)
    case picker(title: String, selection: String, options: [SimPickerOption], bindingKey: String?)
    case progressView(label: String?, value: Double?, total: Double?)
    case divider
    case spacer
    case color(SimColor)
    case shape(kind: String, cornerRadius: Double, fill: SimColor?, stroke: SimColor?, lineWidth: Double)
    case empty
    case unsupported(name: String, detail: String)
}

struct SimViewNode: Identifiable, Equatable, Sendable {
    let id: String
    let kind: SimViewKind
    let style: SimModifier
}

struct SimUIKitWidget: Identifiable, Equatable, Sendable {
    indirect enum Kind: Equatable, Sendable {
        case label(text: String, fontSize: Double?, bold: Bool, color: SimColor?, alignment: String, lines: Int)
        case button(title: String, titleColor: SimColor?, backgroundColor: SimColor?, cornerRadius: Double?, actionID: String?)
        case textField(placeholder: String, text: String, bindingKey: String, actionID: String?)
        case toggle(isOn: Bool, bindingKey: String, actionID: String?)
        case slider(value: Double, min: Double, max: Double, bindingKey: String, actionID: String?)
        case stepper(value: Double, min: Double, max: Double, step: Double, bindingKey: String, actionID: String?)
        case segmentedControl(items: [String], selectedIndex: Int, bindingKey: String, actionID: String?)
        case progressView(progress: Double)
        case activityIndicator(animating: Bool)
        case imageView(systemName: String?, resourcePath: String?, tint: SimColor?)
        case stackView(vertical: Bool, spacing: Double, alignment: String, children: [SimUIKitWidget])
        case containerView(backgroundColor: SimColor?, cornerRadius: Double?, children: [SimUIKitWidget])
    }

    let id: String
    let kind: Kind
    let isHidden: Bool
    let isEnabled: Bool
    let alpha: Double
}

struct SimUIKitScene: Equatable, Sendable {
    let controllerName: String
    let navigationTitle: String?
    let backgroundColor: SimColor
    let widgets: [SimUIKitWidget]
}

enum SimRenderedSnapshot: Equatable, Sendable {
    case swiftUI(root: SimViewNode, title: String?)
    case uikit(SimUIKitScene)
}

// MARK: - Swift Lexer

private enum SwiftTokKind: Equatable {
    case ident(String)
    case string(String)
    case int(Int)
    case double(Double)
    case op(String)
    case lParen, rParen, lBrace, rBrace, lBracket, rBracket
    case newline
    case eof
}

private struct SwiftTok: Equatable {
    let kind: SwiftTokKind
    let line: Int
}

private enum SwiftLexer {
    static func tokenize(_ source: String, file: String, diagnostics: inout [SimulatorDiagnostic]) -> [SwiftTok] {
        var tokens = [SwiftTok]()
        let chars = Array(source)
        var i = 0
        var line = 1

        func peek(_ offset: Int = 0) -> Character? {
            let idx = i + offset
            return idx < chars.count ? chars[idx] : nil
        }

        while i < chars.count {
            let c = chars[i]
            if c == "\r" {
                i += 1
                continue
            }
            if c == "\n" {
                if tokens.last?.kind != .newline {
                    tokens.append(SwiftTok(kind: .newline, line: line))
                }
                line += 1
                i += 1
                continue
            }
            if c == " " || c == "\t" {
                i += 1
                continue
            }
            // Comments
            if c == "/" && peek(1) == "/" {
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && peek(1) == "*" {
                let startLine = line
                i += 2
                var depth = 1
                while i < chars.count && depth > 0 {
                    if chars[i] == "\n" { line += 1 }
                    if chars[i] == "/" && peek(1) == "*" { depth += 1; i += 2 }
                    else if chars[i] == "*" && peek(1) == "/" { depth -= 1; i += 2 }
                    else { i += 1 }
                }
                if depth > 0 {
                    diagnostics.append(SimulatorDiagnostic(severity: .error, file: file, line: startLine, message: "块注释未闭合"))
                }
                continue
            }
            // String literals (supports multiline """ and nested \(...) interpolations)
            if c == "\"" {
                let startLine = line
                let isMultiline = peek(1) == "\"" && peek(2) == "\""
                i += isMultiline ? 3 : 1
                if isMultiline && peek() == "\n" { line += 1; i += 1 }
                var raw = ""
                var closed = false
                var interpDepth = 0
                while i < chars.count {
                    let ch = chars[i]
                    if isMultiline && interpDepth == 0 && ch == "\"" && peek(1) == "\"" && peek(2) == "\"" {
                        i += 3
                        closed = true
                        break
                    }
                    if !isMultiline && interpDepth == 0 && ch == "\"" {
                        i += 1
                        closed = true
                        break
                    }
                    if !isMultiline && interpDepth == 0 && ch == "\n" {
                        break
                    }
                    if ch == "\\" && i + 1 < chars.count {
                        let next = chars[i + 1]
                        if next == "(" {
                            interpDepth += 1
                            raw.append("\\(")
                            i += 2
                            continue
                        } else if interpDepth == 0 {
                            switch next {
                            case "n": raw.append("\n")
                            case "t": raw.append("\t")
                            case "r": raw.append("\r")
                            case "\"": raw.append("\"")
                            case "\\": raw.append("\\")
                            default: raw.append(next)
                            }
                            i += 2
                            continue
                        }
                    }
                    if interpDepth > 0 {
                        if ch == "(" { interpDepth += 1 }
                        else if ch == ")" { interpDepth -= 1 }
                        else if ch == "\"" {
                            // Nested string inside interpolation
                            raw.append(ch)
                            i += 1
                            while i < chars.count {
                                let inner = chars[i]
                                raw.append(inner)
                                i += 1
                                if inner == "\\" && i < chars.count {
                                    raw.append(chars[i])
                                    i += 1
                                    continue
                                }
                                if inner == "\"" { break }
                            }
                            continue
                        }
                    }
                    if ch == "\n" { line += 1 }
                    raw.append(ch)
                    i += 1
                }
                if !closed {
                    diagnostics.append(SimulatorDiagnostic(severity: .error, file: file, line: startLine, message: "字符串字面量未闭合"))
                }
                tokens.append(SwiftTok(kind: .string(raw), line: startLine))
                continue
            }
            // Numbers
            if c.isNumber {
                let startLine = line
                var num = ""
                var hasDot = false
                while i < chars.count {
                    let ch = chars[i]
                    if ch.isNumber || ch == "_" {
                        if ch != "_" { num.append(ch) }
                        i += 1
                    } else if ch == "." && !hasDot && peek(1)?.isNumber == true {
                        hasDot = true
                        num.append(ch)
                        i += 1
                    } else {
                        break
                    }
                }
                if hasDot, let d = Double(num) {
                    tokens.append(SwiftTok(kind: .double(d), line: startLine))
                } else if let n = Int(num) {
                    tokens.append(SwiftTok(kind: .int(n), line: startLine))
                } else {
                    tokens.append(SwiftTok(kind: .double(Double(num) ?? 0), line: startLine))
                }
                continue
            }
            // Identifiers
            if c.isLetter || c == "_" {
                let startLine = line
                var word = ""
                while i < chars.count && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_") {
                    word.append(chars[i])
                    i += 1
                }
                tokens.append(SwiftTok(kind: .ident(word), line: startLine))
                continue
            }
            // Backticked identifier
            if c == "`" {
                let startLine = line
                i += 1
                var word = ""
                while i < chars.count && chars[i] != "`" && chars[i] != "\n" {
                    word.append(chars[i])
                    i += 1
                }
                if i < chars.count && chars[i] == "`" { i += 1 }
                tokens.append(SwiftTok(kind: .ident(word), line: startLine))
                continue
            }
            // Delimiters
            switch c {
            case "(": tokens.append(SwiftTok(kind: .lParen, line: line)); i += 1; continue
            case ")": tokens.append(SwiftTok(kind: .rParen, line: line)); i += 1; continue
            case "{": tokens.append(SwiftTok(kind: .lBrace, line: line)); i += 1; continue
            case "}": tokens.append(SwiftTok(kind: .rBrace, line: line)); i += 1; continue
            case "[": tokens.append(SwiftTok(kind: .lBracket, line: line)); i += 1; continue
            case "]": tokens.append(SwiftTok(kind: .rBracket, line: line)); i += 1; continue
            default: break
            }
            // Multi-char operators
            let three = i + 2 < chars.count ? String(chars[i...(i + 2)]) : ""
            if three == "..." || three == "..<" {
                tokens.append(SwiftTok(kind: .op(three), line: line))
                i += 3
                continue
            }
            let two = i + 1 < chars.count ? String(chars[i...(i + 1)]) : ""
            if ["==", "!=", "<=", ">=", "&&", "||", "+=", "-=", "*=", "/=", "->", "??"].contains(two) {
                tokens.append(SwiftTok(kind: .op(two), line: line))
                i += 2
                continue
            }
            tokens.append(SwiftTok(kind: .op(String(c)), line: line))
            i += 1
        }
        tokens.append(SwiftTok(kind: .eof, line: line))
        return tokens
    }
}

// MARK: - Parsed Declarations

private struct SimPropDecl {
    let name: String
    let isState: Bool
    let isBinding: Bool
    let defaultExpr: [SwiftTok]
    let computedBody: [SwiftTok]?
    let line: Int
}

private struct SimFuncDecl {
    let name: String
    let params: [String]
    let body: [SwiftTok]
    let isObjC: Bool
    let line: Int
}

private struct SimAppDecl {
    let name: String
    let file: String
    let line: Int
    let bodyTokens: [SwiftTok]
}

private struct SimSwiftUIViewDecl {
    let name: String
    let file: String
    let line: Int
    let props: [SimPropDecl]
    let methods: [String: SimFuncDecl]
    let bodyTokens: [SwiftTok]
}

private struct SimUIKitControllerDecl {
    let name: String
    let file: String
    let line: Int
    let props: [SimPropDecl]
    let methods: [String: SimFuncDecl]
}

private struct SimParsedProgram {
    enum Mode { case swiftUI, uikit }
    let mode: Mode
    let entryName: String
    let appDecl: SimAppDecl?
    let rootViewName: String?
    let views: [String: SimSwiftUIViewDecl]
    let uikitControllers: [String: SimUIKitControllerDecl]
    let localizedStrings: [String: String]
    let resourceImages: [String: String]
    let diagnostics: [SimulatorDiagnostic]

    var hasErrors: Bool {
        diagnostics.contains { $0.severity == .error }
    }
}

// MARK: - Source Program Parser

private enum SimProgramParser {
    private static let supportedImports: Set<String> = [
        "Swift", "SwiftUI", "UIKit", "Foundation", "CoreGraphics", "Observation", "Combine"
    ]

    static func parse(workspace: Workspace, entry: SimulatorEntry) throws -> SimParsedProgram {
        guard entry.supportsInteractivePreview else {
            throw Failure("「\(entry.displayName)」不包含可交互预览的 SwiftUI 或 UIKit 入口（类型为 \(entry.kind.displayTitle)）。请改用「原生检查」或「导出未签名 IPA」。")
        }

        let swiftFiles = entry.sourceFiles.filter { $0.lowercased().hasSuffix(".swift") }
        guard !swiftFiles.isEmpty else {
            throw Failure("未找到可解析的 Swift 源文件。")
        }

        var diagnostics = [SimulatorDiagnostic]()
        var apps = [SimAppDecl]()
        var views = [String: SimSwiftUIViewDecl]()
        var controllers = [String: SimUIKitControllerDecl]()
        var totalBytes = 0

        let files = [entry.entryFile] + swiftFiles.filter { $0 != entry.entryFile }
        for relPath in files.prefix(8) {
            try Task.checkCancellation()
            let content = try workspace.read(relPath)
            totalBytes += content.utf8.count
            guard totalBytes <= 2 * 1024 * 1024 else {
                throw Failure("源码体积超过交互预览上限（2 MiB）")
            }
            let shortFile = (relPath as NSString).lastPathComponent
            let tokens = SwiftLexer.tokenize(content, file: shortFile, diagnostics: &diagnostics)
            extractDeclarations(
                tokens: tokens,
                file: shortFile,
                apps: &apps,
                views: &views,
                controllers: &controllers,
                diagnostics: &diagnostics
            )
        }

        let localized = loadLocalizedStrings(workspace: workspace, folder: entry.folderPath)
        let resourceImages = scanResourceImages(workspace: workspace, folder: entry.folderPath)

        // Never substitute an unrelated declaration for a removed or invalid named page.
        let entryFile = (entry.entryFile as NSString).lastPathComponent
        if entry.kind == .uikitApp {
            let target = entry.rootTypeName.flatMap { controllers[$0] }
            guard let target, target.file == entryFile else {
                diagnostics.append(SimulatorDiagnostic(
                    severity: .error,
                    file: (entry.entryFile as NSString).lastPathComponent,
                    line: 1,
                    message: "未解析到有效的 UIViewController 入口类"
                ))
                return SimParsedProgram(
                    mode: .uikit,
                    entryName: entry.displayName,
                    appDecl: nil,
                    rootViewName: nil,
                    views: views,
                    uikitControllers: controllers,
                    localizedStrings: localized,
                    resourceImages: resourceImages,
                    diagnostics: diagnostics
                )
            }
            return SimParsedProgram(
                mode: .uikit,
                entryName: target.name,
                appDecl: nil,
                rootViewName: target.name,
                views: views,
                uikitControllers: controllers,
                localizedStrings: localized,
                resourceImages: resourceImages,
                diagnostics: diagnostics
            )
        }

        let selectedApp = entry.kind == .swiftUIApp ? apps.first { $0.name == entry.rootTypeName && $0.file == entryFile } : nil
        let selectedView = entry.kind == .swiftUIView ? views.values.first { $0.name == entry.rootTypeName && $0.file == entryFile } : nil

        if selectedApp == nil && selectedView == nil {
            diagnostics.append(SimulatorDiagnostic(
                severity: .error,
                file: (entry.entryFile as NSString).lastPathComponent,
                line: 1,
                message: "未解析到 SwiftUI App 或 View 声明（缺少 body 属性或大括号不匹配）"
            ))
        }

        return SimParsedProgram(
            mode: .swiftUI,
            entryName: selectedApp?.name ?? selectedView?.name ?? entry.displayName,
            appDecl: selectedApp,
            rootViewName: selectedView?.name,
            views: views,
            uikitControllers: controllers,
            localizedStrings: localized,
            resourceImages: resourceImages,
            diagnostics: diagnostics
        )
    }

    private static func loadLocalizedStrings(workspace: Workspace, folder: String) -> [String: String] {
        var result = [String: String]()
        let prefix = folder == "." ? "" : folder + "/"
        let candidates = [
            prefix + "Resources/zh-Hans.lproj/Localizable.strings",
            prefix + "Resources/en.lproj/Localizable.strings",
            prefix + "Resources/Base.lproj/Localizable.strings"
        ]
        guard let regex = try? NSRegularExpression(pattern: #""((?:\\.|[^"\\])*)"\s*=\s*"((?:\\.|[^"\\])*)";"#) else {
            return result
        }
        for path in candidates.reversed() {
            guard let text = try? workspace.read(path) else { continue }
            let ns = text as NSString
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                guard match.numberOfRanges >= 3 else { continue }
                let key = ns.substring(with: match.range(at: 1))
                let val = ns.substring(with: match.range(at: 2))
                result[key] = val
            }
        }
        return result
    }

    private static func scanResourceImages(workspace: Workspace, folder: String) -> [String: String] {
        var map = [String: String]()
        let base = folder == "." ? "Resources" : folder + "/Resources"
        guard let items = try? workspace.list(base) else { return map }
        let exts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic"]
        for item in items where !item.hasSuffix("/") {
            let fileName = (item as NSString).lastPathComponent
            let ext = (fileName as NSString).pathExtension.lowercased()
            guard exts.contains(ext) else { continue }
            let stem = (fileName as NSString).deletingPathExtension
            map[fileName] = item
            if map[stem] == nil { map[stem] = item }
        }
        return map
    }

    private static func extractDeclarations(
        tokens: [SwiftTok],
        file: String,
        apps: inout [SimAppDecl],
        views: inout [String: SimSwiftUIViewDecl],
        controllers: inout [String: SimUIKitControllerDecl],
        diagnostics: inout [SimulatorDiagnostic]
    ) {
        var i = 0
        var braceBalance = 0
        for t in tokens {
            if t.kind == .lBrace { braceBalance += 1 }
            else if t.kind == .rBrace { braceBalance -= 1 }
        }
        if braceBalance != 0 {
            diagnostics.append(SimulatorDiagnostic(
                severity: .error,
                file: file,
                line: tokens.last?.line ?? 1,
                message: "语法错误：大括号 { } 不匹配"
            ))
            return
        }

        while i < tokens.count {
            let tok = tokens[i]
            if case .ident("import") = tok.kind, i + 1 < tokens.count, case .ident(let module) = tokens[i + 1].kind {
                if !supportedImports.contains(module) {
                    diagnostics.append(SimulatorDiagnostic(
                        severity: .warning,
                        file: file,
                        line: tok.line,
                        message: "框架「\(module)」不在交互预览支持范围内；涉及该框架的逻辑将受限，请使用原生检查或导出未签名 IPA"
                    ))
                } else if module == "Combine" || module == "Observation" {
                    diagnostics.append(SimulatorDiagnostic(
                        severity: .info,
                        file: file,
                        line: tok.line,
                        message: "检测到 import \(module)：交互预览优先支持 @State / @Binding / 基础属性状态"
                    ))
                }
                i += 2
                continue
            }

            if case .ident(let kw) = tok.kind, kw == "struct" || kw == "class" {
                let declLine = tok.line
                guard i + 1 < tokens.count, case .ident(let typeName) = tokens[i + 1].kind else {
                    i += 1
                    continue
                }
                // Find opening brace and inheritance list
                var j = i + 2
                var conformances = [String]()
                if j < tokens.count && tokens[j].kind == .op(":") {
                    j += 1
                    while j < tokens.count && tokens[j].kind != .lBrace && tokens[j].kind != .eof {
                        if case .ident(let base) = tokens[j].kind {
                            conformances.append(base)
                        }
                        j += 1
                    }
                } else {
                    while j < tokens.count && tokens[j].kind != .lBrace && tokens[j].kind != .eof {
                        j += 1
                    }
                }
                guard j < tokens.count && tokens[j].kind == .lBrace else {
                    i += 1
                    continue
                }
                let closeIdx = findMatching(tokens, openIndex: j, open: .lBrace, close: .rBrace)
                let memberTokens = Array(tokens[(j + 1)..<closeIdx])
                let members = parseTypeMembers(memberTokens, file: file, diagnostics: &diagnostics)

                if conformances.contains("App") {
                    if let body = members.bodyTokens {
                        apps.append(SimAppDecl(name: typeName, file: file, line: declLine, bodyTokens: body))
                    } else {
                        diagnostics.append(SimulatorDiagnostic(
                            severity: .error,
                            file: file,
                            line: declLine,
                            message: "App「\(typeName)」缺少 var body: some Scene 实现"
                        ))
                    }
                } else if conformances.contains("View") {
                    if let body = members.bodyTokens {
                        views[typeName] = SimSwiftUIViewDecl(
                            name: typeName,
                            file: file,
                            line: declLine,
                            props: members.props,
                            methods: members.methods,
                            bodyTokens: body
                        )
                    } else {
                        diagnostics.append(SimulatorDiagnostic(
                            severity: .error,
                            file: file,
                            line: declLine,
                            message: "View「\(typeName)」缺少 var body: some View 实现"
                        ))
                    }
                } else if conformances.contains("UIViewController") {
                    controllers[typeName] = SimUIKitControllerDecl(
                        name: typeName,
                        file: file,
                        line: declLine,
                        props: members.props,
                        methods: members.methods
                    )
                }
                i = closeIdx + 1
                continue
            }
            i += 1
        }
    }

    private struct ParsedMembers {
        var props: [SimPropDecl] = []
        var methods: [String: SimFuncDecl] = [:]
        var bodyTokens: [SwiftTok]?
    }

    private static func parseTypeMembers(
        _ tokens: [SwiftTok],
        file: String,
        diagnostics: inout [SimulatorDiagnostic]
    ) -> ParsedMembers {
        var result = ParsedMembers()
        var i = 0
        var pendingAttrs = Set<String>()

        while i < tokens.count {
            let tok = tokens[i]
            if tok.kind == .newline || tok.kind == .op(";") {
                i += 1
                continue
            }
            if tok.kind == .op("@"), i + 1 < tokens.count, case .ident(let attr) = tokens[i + 1].kind {
                pendingAttrs.insert(attr)
                i += 2
                if i < tokens.count && tokens[i].kind == .lParen {
                    i = findMatching(tokens, openIndex: i, open: .lParen, close: .rParen) + 1
                }
                continue
            }
            if case .ident(let mod) = tok.kind,
               ["private", "fileprivate", "internal", "public", "open", "override", "final", "static", "lazy", "weak", "mutating", "nonmutating"].contains(mod) {
                if mod == "private" && i + 1 < tokens.count && tokens[i + 1].kind == .lParen {
                    i = findMatching(tokens, openIndex: i + 1, open: .lParen, close: .rParen) + 1
                } else {
                    i += 1
                }
                continue
            }
            // func declaration
            if case .ident("func") = tok.kind {
                let funcLine = tok.line
                let isObjC = pendingAttrs.contains("objc") || pendingAttrs.contains("IBAction")
                pendingAttrs.removeAll()
                guard i + 1 < tokens.count, case .ident(let funcName) = tokens[i + 1].kind else {
                    i += 1
                    continue
                }
                var j = i + 2
                var params = [String]()
                if j < tokens.count && tokens[j].kind == .lParen {
                    let rp = findMatching(tokens, openIndex: j, open: .lParen, close: .rParen)
                    params = extractParamNames(Array(tokens[(j + 1)..<rp]))
                    j = rp + 1
                }
                while j < tokens.count && tokens[j].kind != .lBrace && tokens[j].kind != .eof {
                    j += 1
                }
                if j < tokens.count && tokens[j].kind == .lBrace {
                    let rb = findMatching(tokens, openIndex: j, open: .lBrace, close: .rBrace)
                    let body = Array(tokens[(j + 1)..<rb])
                    result.methods[funcName] = SimFuncDecl(name: funcName, params: params, body: body, isObjC: isObjC, line: funcLine)
                    i = rb + 1
                } else {
                    i = j + 1
                }
                continue
            }
            // var / let property or body
            if case .ident(let kw) = tok.kind, kw == "var" || kw == "let" {
                let propLine = tok.line
                let isState = pendingAttrs.contains("State") || pendingAttrs.contains("StateObject")
                let isBinding = pendingAttrs.contains("Binding")
                pendingAttrs.removeAll()
                guard i + 1 < tokens.count, case .ident(let propName) = tokens[i + 1].kind else {
                    i += 1
                    continue
                }
                var j = i + 2
                var eqIndex: Int?
                var braceIndex: Int?
                var parenDepth = 0
                var bracketDepth = 0
                while j < tokens.count {
                    let k = tokens[j].kind
                    if k == .lParen { parenDepth += 1 }
                    else if k == .rParen { parenDepth -= 1 }
                    else if k == .lBracket { bracketDepth += 1 }
                    else if k == .rBracket { bracketDepth -= 1 }
                    else if parenDepth == 0 && bracketDepth == 0 {
                        if k == .op("=") && eqIndex == nil {
                            eqIndex = j
                        } else if k == .lBrace {
                            braceIndex = j
                            break
                        } else if (k == .newline || k == .op(";")) {
                            break
                        }
                    }
                    j += 1
                }
                if let brace = braceIndex, eqIndex == nil {
                    let rb = findMatching(tokens, openIndex: brace, open: .lBrace, close: .rBrace)
                    let block = Array(tokens[(brace + 1)..<rb])
                    if propName == "body" {
                        result.bodyTokens = block
                    } else {
                        result.props.append(SimPropDecl(
                            name: propName,
                            isState: isState,
                            isBinding: isBinding,
                            defaultExpr: [],
                            computedBody: block,
                            line: propLine
                        ))
                    }
                    i = rb + 1
                } else if let eq = eqIndex {
                    // Collect initializer expression (may include trailing closure like { ... }())
                    var end = eq + 1
                    var p = 0, b = 0, br = 0
                    while end < tokens.count {
                        let k = tokens[end].kind
                        if k == .lParen { p += 1 }
                        else if k == .rParen { p -= 1 }
                        else if k == .lBracket { b += 1 }
                        else if k == .rBracket { b -= 1 }
                        else if k == .lBrace { br += 1 }
                        else if k == .rBrace {
                            if br == 0 { break }
                            br -= 1
                        } else if p == 0 && b == 0 && br == 0 && (k == .newline || k == .op(";")) {
                            break
                        }
                        end += 1
                    }
                    let expr = Array(tokens[(eq + 1)..<end])
                    result.props.append(SimPropDecl(
                        name: propName,
                        isState: isState,
                        isBinding: isBinding,
                        defaultExpr: expr,
                        computedBody: nil,
                        line: propLine
                    ))
                    i = end
                } else {
                    result.props.append(SimPropDecl(
                        name: propName,
                        isState: isState,
                        isBinding: isBinding,
                        defaultExpr: [],
                        computedBody: nil,
                        line: propLine
                    ))
                    i = j + 1
                }
                continue
            }
            // Skip nested blocks cleanly
            if tok.kind == .lBrace {
                pendingAttrs.removeAll()
                i = findMatching(tokens, openIndex: i, open: .lBrace, close: .rBrace) + 1
                continue
            }
            pendingAttrs.removeAll()
            i += 1
        }
        return result
    }

    private static func extractParamNames(_ tokens: [SwiftTok]) -> [String] {
        var names = [String]()
        let groups = splitTopLevel(tokens, separator: .op(","))
        for group in groups {
            let trimmed = group.filter { $0.kind != .newline }
            guard let colon = trimmed.firstIndex(where: { $0.kind == .op(":") }) else { continue }
            let left = trimmed[..<colon].compactMap { tok -> String? in
                if case .ident(let s) = tok.kind { return s }
                return nil
            }
            if let internalName = left.last, internalName != "_" {
                names.append(internalName)
            }
        }
        return names
    }
}

private func findMatching(_ tokens: [SwiftTok], openIndex: Int, open: SwiftTokKind, close: SwiftTokKind) -> Int {
    var depth = 0
    var i = openIndex
    while i < tokens.count {
        if tokens[i].kind == open { depth += 1 }
        else if tokens[i].kind == close {
            depth -= 1
            if depth == 0 { return i }
        }
        i += 1
    }
    return max(openIndex, tokens.count - 1)
}

private func splitTopLevel(_ tokens: [SwiftTok], separator: SwiftTokKind) -> [[SwiftTok]] {
    var parts = [[SwiftTok]]()
    var current = [SwiftTok]()
    var p = 0, b = 0, br = 0
    for tok in tokens {
        if tok.kind == .lParen { p += 1 }
        else if tok.kind == .rParen { p -= 1 }
        else if tok.kind == .lBracket { b += 1 }
        else if tok.kind == .rBracket { b -= 1 }
        else if tok.kind == .lBrace { br += 1 }
        else if tok.kind == .rBrace { br -= 1 }
        else if p == 0 && b == 0 && br == 0 && tok.kind == separator {
            parts.append(current)
            current = []
            continue
        }
        current.append(tok)
    }
    if !current.isEmpty { parts.append(current) }
    return parts
}

// MARK: - Live Interactive Preview Session

/// Stateful sandboxed interactive preview session for SwiftUI & UIKit user projects.
/// All execution is pure-Swift, bounded, confined to `Workspace` snapshots, and 100% honest about unsupported constructs.
final class SimulatorSession {
    private enum ActionTarget {
        case swiftUI(scopePrefix: String, viewName: String, locals: [String: SimValue], bindingMap: [String: String], tokens: [SwiftTok])
        case uikitSelector(controllerName: String, methodName: String)
    }

    private struct UIKitWidgetState {
        var id: String
        var className: String
        var text: String = ""
        var placeholder: String = ""
        var title: String = ""
        var fontSize: Double?
        var bold: Bool = false
        var textColor: SimColor?
        var titleColor: SimColor?
        var backgroundColor: SimColor?
        var tintColor: SimColor?
        var alignment: String = "leading"
        var lines: Int = 1
        var cornerRadius: Double?
        var isOn: Bool = false
        var value: Double = 0
        var minValue: Double = 0
        var maxValue: Double = 1
        var stepValue: Double = 1
        var progress: Double = 0
        var animating: Bool = false
        var items: [String] = []
        var selectedIndex: Int = 0
        var systemImage: String?
        var resourceImage: String?
        var stackVertical: Bool = true
        var stackSpacing: Double = 12
        var stackAlignment: String = "center"
        var isHidden: Bool = false
        var isEnabled: Bool = true
        var alpha: Double = 1
        var children: [String] = []
        var tapActionMethod: String?
        var valueChangedMethod: String?
    }

    private let program: SimParsedProgram
    private let workspace: Workspace
    private var stateStore: [String: SimValue] = [:]
    private var initializedScopes: Set<String> = []
    private var actions: [String: ActionTarget] = [:]
    private var uikitWidgets: [String: UIKitWidgetState] = [:]
    private var uikitRootChildren: [String] = []
    private var uikitBackground: SimColor = .systemBackground
    private var uikitNavTitle: String?
    private var uikitPropValues: [String: SimValue] = [:]
    private var stepBudget = 4000
    private var budgetExceeded = false

    private(set) var diagnostics: [SimulatorDiagnostic]
    private(set) var consoleLogs: [String] = []
    private(set) var snapshot: SimRenderedSnapshot?

    var frameworkTitle: String {
        program.mode == .swiftUI ? "SwiftUI 交互预览" : "UIKit 交互预览"
    }

    var entryName: String { program.entryName }

    var hasErrors: Bool {
        diagnostics.contains { $0.severity == .error }
    }

    init(workspace: Workspace, entry: SimulatorEntry) throws {
        self.workspace = workspace
        self.program = try SimProgramParser.parse(workspace: workspace, entry: entry)
        self.diagnostics = program.diagnostics
        if !program.hasErrors {
            initializeAndRender()
        }
    }

    func reset() {
        stateStore.removeAll()
        initializedScopes.removeAll()
        actions.removeAll()
        uikitWidgets.removeAll()
        uikitRootChildren.removeAll()
        uikitPropValues.removeAll()
        uikitBackground = .systemBackground
        uikitNavTitle = nil
        consoleLogs.removeAll()
        diagnostics = program.diagnostics
        if !program.hasErrors {
            initializeAndRender()
        }
    }

    // MARK: - Interactive Dispatch

    func tapButton(actionID: String) {
        guard let target = actions[actionID] else { return }
        stepBudget = 4000
        budgetExceeded = false
        switch target {
        case .swiftUI(let scopePrefix, let viewName, let locals, let bindingMap, let tokens):
            guard let view = program.views[viewName] else { return }
            var localVars = locals
            _ = execStatements(
                tokens,
                scopePrefix: scopePrefix,
                view: view,
                locals: &localVars,
                bindingMap: bindingMap,
                uikitController: nil
            )
            renderSwiftUI()
        case .uikitSelector(let controllerName, let methodName):
            guard let controller = program.uikitControllers[controllerName],
                  let method = controller.methods[methodName] else { return }
            var locals = [String: SimValue]()
            _ = execStatements(
                method.body,
                scopePrefix: "uikit",
                view: nil,
                locals: &locals,
                bindingMap: [:],
                uikitController: controller
            )
            renderUIKit(controller: controller)
        }
    }

    func setText(bindingKey: String, value: String) {
        if program.mode == .uikit, var widget = uikitWidgets[bindingKey] {
            widget.text = value
            uikitWidgets[bindingKey] = widget
            if let method = widget.valueChangedMethod, let name = program.rootViewName {
                tapButton(actionID: registerUIKitAction(controller: name, method: method))
            } else if let name = program.rootViewName, let c = program.uikitControllers[name] {
                renderUIKit(controller: c)
            }
            return
        }
        stateStore[bindingKey] = .string(value)
        renderSwiftUI()
    }

    func setBool(bindingKey: String, value: Bool) {
        if program.mode == .uikit, var widget = uikitWidgets[bindingKey] {
            widget.isOn = value
            uikitWidgets[bindingKey] = widget
            if let method = widget.valueChangedMethod, let name = program.rootViewName {
                tapButton(actionID: registerUIKitAction(controller: name, method: method))
            } else if let name = program.rootViewName, let c = program.uikitControllers[name] {
                renderUIKit(controller: c)
            }
            return
        }
        stateStore[bindingKey] = .bool(value)
        renderSwiftUI()
    }

    func setDouble(bindingKey: String, value: Double) {
        if program.mode == .uikit, var widget = uikitWidgets[bindingKey] {
            widget.value = value
            uikitWidgets[bindingKey] = widget
            if let method = widget.valueChangedMethod, let name = program.rootViewName {
                tapButton(actionID: registerUIKitAction(controller: name, method: method))
            } else if let name = program.rootViewName, let c = program.uikitControllers[name] {
                renderUIKit(controller: c)
            }
            return
        }
        if case .int = stateStore[bindingKey] {
            stateStore[bindingKey] = .int(Int(value.rounded()))
        } else {
            stateStore[bindingKey] = .double(value)
        }
        renderSwiftUI()
    }

    func setSelection(bindingKey: String, value: String) {
        if program.mode == .uikit, var widget = uikitWidgets[bindingKey] {
            widget.selectedIndex = Int(value) ?? 0
            uikitWidgets[bindingKey] = widget
            if let method = widget.valueChangedMethod, let name = program.rootViewName {
                tapButton(actionID: registerUIKitAction(controller: name, method: method))
            } else if let name = program.rootViewName, let c = program.uikitControllers[name] {
                renderUIKit(controller: c)
            }
            return
        }
        if case .int = stateStore[bindingKey], let intVal = Int(value) {
            stateStore[bindingKey] = .int(intVal)
        } else {
            stateStore[bindingKey] = .string(value)
        }
        renderSwiftUI()
    }

    func clearLogs() {
        consoleLogs.removeAll()
    }

    // MARK: - Initialization & Rendering

    private func initializeAndRender() {
        stepBudget = 4000
        budgetExceeded = false
        switch program.mode {
        case .swiftUI:
            renderSwiftUI()
        case .uikit:
            guard let name = program.rootViewName, let controller = program.uikitControllers[name] else { return }
            initializeUIKit(controller: controller)
            renderUIKit(controller: controller)
        }
    }

    private func renderSwiftUI() {
        actions.removeAll()
        stepBudget = 4000
        budgetExceeded = false
        var nodeCounter = 0

        let rootNodes: [SimViewNode]
        if let app = program.appDecl {
            let sceneContent = extractWindowGroupBody(from: app.bodyTokens)
            rootNodes = evalViewSequence(
                sceneContent,
                scopePrefix: "app",
                view: nil,
                locals: [:],
                bindingMap: [:],
                depth: 0,
                counter: &nodeCounter
            )
        } else if let viewName = program.rootViewName, let view = program.views[viewName] {
            rootNodes = renderViewInstance(
                view,
                scopePrefix: "root",
                passedProps: [:],
                bindingMap: [:],
                depth: 0,
                counter: &nodeCounter
            )
        } else {
            rootNodes = []
        }

        let rootNode: SimViewNode
        if rootNodes.count == 1 {
            rootNode = rootNodes[0]
        } else {
            rootNode = SimViewNode(
                id: "root-group",
                kind: .vStack(alignment: "center", spacing: 12, children: rootNodes),
                style: SimModifier()
            )
        }
        snapshot = .swiftUI(root: rootNode, title: program.entryName)
    }

    private func extractWindowGroupBody(from tokens: [SwiftTok]) -> [SwiftTok] {
        for idx in tokens.indices {
            if case .ident("WindowGroup") = tokens[idx].kind {
                var j = idx + 1
                if j < tokens.count && tokens[j].kind == .lParen {
                    j = findMatching(tokens, openIndex: j, open: .lParen, close: .rParen) + 1
                }
                while j < tokens.count && tokens[j].kind == .newline { j += 1 }
                if j < tokens.count && tokens[j].kind == .lBrace {
                    let rb = findMatching(tokens, openIndex: j, open: .lBrace, close: .rBrace)
                    return Array(tokens[(j + 1)..<rb])
                }
            }
        }
        return tokens
    }

    private func ensureViewInitialized(
        _ view: SimSwiftUIViewDecl,
        scopePrefix: String,
        passedProps: [String: SimValue],
        bindingMap: [String: String]
    ) {
        if !initializedScopes.contains(scopePrefix) {
            initializedScopes.insert(scopePrefix)
            for prop in view.props where prop.isState {
                let key = "\(scopePrefix).\(prop.name)"
                if stateStore[key] == nil {
                    let initial = evalExpr(
                        prop.defaultExpr,
                        scopePrefix: scopePrefix,
                        view: view,
                        locals: passedProps,
                        bindingMap: bindingMap,
                        uikitController: nil
                    )
                    stateStore[key] = initial
                }
            }
        }
    }

    private func renderViewInstance(
        _ view: SimSwiftUIViewDecl,
        scopePrefix: String,
        passedProps: [String: SimValue],
        bindingMap: [String: String],
        depth: Int,
        counter: inout Int
    ) -> [SimViewNode] {
        guard depth < 12 else {
            addDiagnostic(.warning, file: view.file, line: view.line, message: "视图嵌套深度超过限制（12 层），已停止递归展开")
            return [SimViewNode(id: "depth-\(counter)", kind: .unsupported(name: view.name, detail: "视图递归过深"), style: SimModifier())]
        }
        ensureViewInitialized(view, scopePrefix: scopePrefix, passedProps: passedProps, bindingMap: bindingMap)
        var locals = [String: SimValue]()
        for prop in view.props where !prop.isState && !prop.isBinding && prop.computedBody == nil {
            if let passed = passedProps[prop.name] {
                locals[prop.name] = passed
            } else if !prop.defaultExpr.isEmpty {
                locals[prop.name] = evalExpr(
                    prop.defaultExpr,
                    scopePrefix: scopePrefix,
                    view: view,
                    locals: locals,
                    bindingMap: bindingMap,
                    uikitController: nil
                )
            }
        }
        for (k, v) in passedProps where locals[k] == nil {
            locals[k] = v
        }
        return evalViewSequence(
            view.bodyTokens,
            scopePrefix: scopePrefix,
            view: view,
            locals: locals,
            bindingMap: bindingMap,
            depth: depth + 1,
            counter: &counter
        )
    }

    // MARK: - SwiftUI ViewBuilder Evaluator

    private func consumeStep(file: String = "Preview", line: Int = 0) -> Bool {
        stepBudget -= 1
        if stepBudget <= 0 {
            if !budgetExceeded {
                budgetExceeded = true
                addDiagnostic(.warning, file: file, line: line, message: "执行步数达到安全上限，已中止后续求值以防死循环")
            }
            return false
        }
        return true
    }

    private func evalViewSequence(
        _ tokens: [SwiftTok],
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String],
        depth: Int,
        counter: inout Int
    ) -> [SimViewNode] {
        var nodes = [SimViewNode]()
        var localEnv = locals
        var i = 0
        while i < tokens.count && consumeStep(file: view?.file ?? "App.swift", line: tokens[i].line) {
            let tok = tokens[i]
            if tok.kind == .newline || tok.kind == .op(";") || tok.kind == .eof {
                i += 1
                continue
            }
            // Local let/var inside body
            if case .ident(let kw) = tok.kind, kw == "let" || kw == "var",
               i + 2 < tokens.count, case .ident(let name) = tokens[i + 1].kind {
                var eq = i + 2
                while eq < tokens.count && tokens[eq].kind != .op("=") && tokens[eq].kind != .newline { eq += 1 }
                if eq < tokens.count && tokens[eq].kind == .op("=") {
                    let end = findStatementEnd(tokens, from: eq + 1)
                    let expr = Array(tokens[(eq + 1)..<end])
                    localEnv[name] = evalExpr(expr, scopePrefix: scopePrefix, view: view, locals: localEnv, bindingMap: bindingMap, uikitController: nil)
                    i = end
                    continue
                }
            }
            // Conditional if / else if / else
            if case .ident("if") = tok.kind {
                let (branchNodes, nextIndex) = evalViewConditional(
                    tokens,
                    start: i,
                    scopePrefix: scopePrefix,
                    view: view,
                    locals: localEnv,
                    bindingMap: bindingMap,
                    depth: depth,
                    counter: &counter
                )
                nodes.append(contentsOf: branchNodes)
                i = nextIndex
                continue
            }
            // Return keyword before view
            if case .ident("return") = tok.kind {
                i += 1
                continue
            }
            // Parse single view expression + trailing modifier chain
            let (parsedNodes, nextIndex) = parseSingleViewExpr(
                tokens,
                start: i,
                scopePrefix: scopePrefix,
                view: view,
                locals: localEnv,
                bindingMap: bindingMap,
                depth: depth,
                counter: &counter
            )
            nodes.append(contentsOf: parsedNodes)
            i = max(i + 1, nextIndex)
        }
        return nodes
    }

    private func evalViewConditional(
        _ tokens: [SwiftTok],
        start: Int,
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String],
        depth: Int,
        counter: inout Int
    ) -> ([SimViewNode], Int) {
        var i = start
        var matched = false
        var resultNodes = [SimViewNode]()
        while i < tokens.count {
            if case .ident("if") = tokens[i].kind {
                i += 1
                var brace = i
                var p = 0
                while brace < tokens.count {
                    if tokens[brace].kind == .lParen { p += 1 }
                    else if tokens[brace].kind == .rParen { p -= 1 }
                    else if p == 0 && tokens[brace].kind == .lBrace { break }
                    brace += 1
                }
                guard brace < tokens.count && tokens[brace].kind == .lBrace else { break }
                let condTokens = Array(tokens[i..<brace])
                let rb = findMatching(tokens, openIndex: brace, open: .lBrace, close: .rBrace)
                let body = Array(tokens[(brace + 1)..<rb])
                if !matched {
                    let cond = evalExpr(condTokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil).asBool
                    if cond {
                        matched = true
                        resultNodes = evalViewSequence(body, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, depth: depth, counter: &counter)
                    }
                }
                i = rb + 1
                while i < tokens.count && tokens[i].kind == .newline { i += 1 }
                if i < tokens.count, case .ident("else") = tokens[i].kind {
                    i += 1
                    while i < tokens.count && tokens[i].kind == .newline { i += 1 }
                    if i < tokens.count, case .ident("if") = tokens[i].kind {
                        continue
                    }
                    if i < tokens.count && tokens[i].kind == .lBrace {
                        let elseEnd = findMatching(tokens, openIndex: i, open: .lBrace, close: .rBrace)
                        let elseBody = Array(tokens[(i + 1)..<elseEnd])
                        if !matched {
                            resultNodes = evalViewSequence(elseBody, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, depth: depth, counter: &counter)
                        }
                        i = elseEnd + 1
                    }
                }
                break
            } else {
                break
            }
        }
        return (resultNodes, i)
    }

    private struct CallArg {
        let label: String?
        let tokens: [SwiftTok]
    }

    private func parseCallArgs(_ tokens: [SwiftTok]) -> [CallArg] {
        let parts = splitTopLevel(tokens, separator: .op(","))
        return parts.compactMap { part -> CallArg? in
            let clean = trimNewlines(part)
            guard !clean.isEmpty else { return nil }
            if clean.count >= 2, case .ident(let lbl) = clean[0].kind, clean[1].kind == .op(":") {
                return CallArg(label: lbl, tokens: Array(clean.dropFirst(2)))
            }
            return CallArg(label: nil, tokens: clean)
        }
    }

    private func parseSingleViewExpr(
        _ tokens: [SwiftTok],
        start: Int,
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String],
        depth: Int,
        counter: inout Int
    ) -> ([SimViewNode], Int) {
        let line = tokens[start].line
        let file = view?.file ?? "App.swift"
        guard case .ident(let headName) = tokens[start].kind else {
            return ([], start + 1)
        }

        // Check for Color.blue style expression
        var i = start + 1
        var colorLiteral: SimColor?
        if headName == "Color", i + 1 < tokens.count, tokens[i].kind == .op("."),
           case .ident(let colorName) = tokens[i + 1].kind {
            colorLiteral = SimColor.named(colorName)
            i += 2
        }

        var args = [CallArg]()
        if colorLiteral == nil && i < tokens.count && tokens[i].kind == .lParen {
            let rp = findMatching(tokens, openIndex: i, open: .lParen, close: .rParen)
            args = parseCallArgs(Array(tokens[(i + 1)..<rp]))
            i = rp + 1
        }

        // Collect trailing closures: primary `{ ... }` and optional labeled trailing closures like `label: { ... }`, `destination: { ... }`, `header: { ... }`
        var primaryClosure: [SwiftTok]?
        var labeledClosures = [String: [SwiftTok]]()
        let savedAfterParen = i
        var probe = i
        while probe < tokens.count && tokens[probe].kind == .newline { probe += 1 }
        if probe < tokens.count && tokens[probe].kind == .lBrace {
            let rb = findMatching(tokens, openIndex: probe, open: .lBrace, close: .rBrace)
            primaryClosure = Array(tokens[(probe + 1)..<rb])
            i = rb + 1
            while true {
                var nextProbe = i
                while nextProbe < tokens.count && tokens[nextProbe].kind == .newline { nextProbe += 1 }
                if nextProbe + 2 < tokens.count,
                   case .ident(let cLabel) = tokens[nextProbe].kind,
                   tokens[nextProbe + 1].kind == .op(":"),
                   tokens[nextProbe + 2].kind == .lBrace {
                    let endBrace = findMatching(tokens, openIndex: nextProbe + 2, open: .lBrace, close: .rBrace)
                    labeledClosures[cLabel] = Array(tokens[(nextProbe + 3)..<endBrace])
                    i = endBrace + 1
                } else {
                    break
                }
            }
        } else {
            i = savedAfterParen
        }

        // Parse modifier chain `.foo(...)`
        var modifiers = [(name: String, args: [CallArg], closure: [SwiftTok]?, labeled: [String: [SwiftTok]], line: Int)]()
        while true {
            var m = i
            while m < tokens.count && tokens[m].kind == .newline { m += 1 }
            guard m + 1 < tokens.count, tokens[m].kind == .op("."),
                  case .ident(let modName) = tokens[m + 1].kind else { break }
            let modLine = tokens[m + 1].line
            var cursor = m + 2
            var mArgs = [CallArg]()
            if cursor < tokens.count && tokens[cursor].kind == .lParen {
                let rp = findMatching(tokens, openIndex: cursor, open: .lParen, close: .rParen)
                mArgs = parseCallArgs(Array(tokens[(cursor + 1)..<rp]))
                cursor = rp + 1
            }
            var mClosure: [SwiftTok]?
            var mLabeled = [String: [SwiftTok]]()
            var cp = cursor
            while cp < tokens.count && tokens[cp].kind == .newline { cp += 1 }
            if cp < tokens.count && tokens[cp].kind == .lBrace {
                let rb = findMatching(tokens, openIndex: cp, open: .lBrace, close: .rBrace)
                mClosure = Array(tokens[(cp + 1)..<rb])
                cursor = rb + 1
                while true {
                    var lp = cursor
                    while lp < tokens.count && tokens[lp].kind == .newline { lp += 1 }
                    if lp + 2 < tokens.count,
                       case .ident(let lbl) = tokens[lp].kind,
                       tokens[lp + 1].kind == .op(":"),
                       tokens[lp + 2].kind == .lBrace {
                        let rb2 = findMatching(tokens, openIndex: lp + 2, open: .lBrace, close: .rBrace)
                        mLabeled[lbl] = Array(tokens[(lp + 3)..<rb2])
                        cursor = rb2 + 1
                    } else {
                        break
                    }
                }
            }
            modifiers.append((modName, mArgs, mClosure, mLabeled, modLine))
            i = cursor
        }

        // Handle ForEach expansion directly into multiple nodes
        if headName == "ForEach" {
            let expanded = evalForEach(
                args: args,
                closure: primaryClosure ?? [],
                scopePrefix: scopePrefix,
                view: view,
                locals: locals,
                bindingMap: bindingMap,
                depth: depth,
                counter: &counter
            )
            return (expanded, i)
        }

        // Check custom SwiftUI View struct declared in project
        if let customView = program.views[headName] {
            var passed = [String: SimValue]()
            var childBindings = [String: String]()
            for (idx, arg) in args.enumerated() {
                let targetName: String
                if let label = arg.label {
                    targetName = label
                } else if idx < customView.props.count {
                    targetName = customView.props[idx].name
                } else {
                    continue
                }
                if let bKey = resolveBindingKey(arg.tokens, scopePrefix: scopePrefix, bindingMap: bindingMap) {
                    childBindings[targetName] = bKey
                } else {
                    passed[targetName] = evalExpr(arg.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil)
                }
            }
            counter += 1
            let subScope = "\(scopePrefix).\(headName)_\(counter)"
            var subNodes = renderViewInstance(
                customView,
                scopePrefix: subScope,
                passedProps: passed,
                bindingMap: childBindings,
                depth: depth,
                counter: &counter
            )
            if !modifiers.isEmpty {
                let style = applyModifiers(modifiers, initial: SimModifier(), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, depth: depth, counter: &counter)
                if subNodes.count == 1 {
                    subNodes[0] = SimViewNode(id: subNodes[0].id, kind: subNodes[0].kind, style: mergeModifier(base: subNodes[0].style, overlay: style))
                } else {
                    counter += 1
                    subNodes = [SimViewNode(id: "sub-\(counter)", kind: .group(children: subNodes), style: style)]
                }
            }
            return (subNodes, i)
        }

        // Build built-in SwiftUI node
        counter += 1
        let nodeID = "n\(counter)-\(headName)"
        var style = SimModifier()
        var shapeFill: SimColor?
        var shapeStroke: SimColor?
        var shapeLineWidth: Double = 1

        // Extract shape modifiers (.fill / .stroke) before generic modifiers
        var remainingMods = modifiers
        if ["Rectangle", "RoundedRectangle", "Circle", "Capsule"].contains(headName) {
            var filtered = [(name: String, args: [CallArg], closure: [SwiftTok]?, labeled: [String: [SwiftTok]], line: Int)]()
            for mod in modifiers {
                if mod.name == "fill", let first = mod.args.first {
                    shapeFill = evalColor(first.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap)
                } else if mod.name == "stroke", let first = mod.args.first {
                    shapeStroke = evalColor(first.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap)
                    if let lw = mod.args.first(where: { $0.label == "lineWidth" }) {
                        shapeLineWidth = evalExpr(lw.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil).asDouble
                    }
                } else {
                    filtered.append(mod)
                }
            }
            remainingMods = filtered
        }

        style = applyModifiers(remainingMods, initial: style, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, depth: depth, counter: &counter)

        func evalChildren(_ toks: [SwiftTok]?) -> [SimViewNode] {
            guard let toks else { return [] }
            return evalViewSequence(toks, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, depth: depth, counter: &counter)
        }

        func argValue(_ label: String?, index: Int? = nil) -> SimValue? {
            if let label, let found = args.first(where: { $0.label == label }) {
                return evalExpr(found.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil)
            }
            if let index, index < args.count, args[index].label == nil {
                return evalExpr(args[index].tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil)
            }
            return nil
        }

        func argTokens(_ label: String?, index: Int? = nil) -> [SwiftTok]? {
            if let label, let found = args.first(where: { $0.label == label }) { return found.tokens }
            if let index, index < args.count { return args[index].tokens }
            return nil
        }

        let kind: SimViewKind
        switch headName {
        case "VStack", "LazyVStack":
            let align = dotName(args.first(where: { $0.label == "alignment" })?.tokens) ?? "center"
            let spacing = argValue("spacing")?.asDouble
            kind = .vStack(alignment: align, spacing: spacing, children: evalChildren(primaryClosure))
        case "HStack", "LazyHStack":
            let align = dotName(args.first(where: { $0.label == "alignment" })?.tokens) ?? "center"
            let spacing = argValue("spacing")?.asDouble
            kind = .hStack(alignment: align, spacing: spacing, children: evalChildren(primaryClosure))
        case "ZStack":
            let align = dotName(args.first(where: { $0.label == "alignment" })?.tokens) ?? "center"
            kind = .zStack(alignment: align, children: evalChildren(primaryClosure))
        case "ScrollView":
            let axis = dotName(args.first?.tokens) ?? "vertical"
            kind = .scrollView(horizontal: axis == "horizontal", children: evalChildren(primaryClosure))
        case "List":
            kind = .list(children: evalChildren(primaryClosure))
        case "Form":
            kind = .form(children: evalChildren(primaryClosure))
        case "Section":
            let headerText = argValue(nil, index: 0)?.asString ?? argValue("header")?.asString ?? firstTextIn(evalChildren(labeledClosures["header"]))
            let footerText = firstTextIn(evalChildren(labeledClosures["footer"]))
            kind = .section(header: headerText, footer: footerText, children: evalChildren(primaryClosure))
        case "NavigationStack", "NavigationView":
            let children = evalChildren(primaryClosure)
            let navTitle = findNavigationTitle(in: children) ?? style.navigationTitle
            kind = .navigationStack(title: navTitle, children: children)
        case "NavigationLink":
            let title = argValue(nil, index: 0)?.asString ?? firstTextIn(evalChildren(labeledClosures["label"])) ?? "详情"
            let destTokens = labeledClosures["destination"] ?? primaryClosure ?? []
            kind = .navigationLink(label: title, destination: evalChildren(destTokens))
        case "TabView":
            let bKey = argTokens("selection").flatMap { resolveBindingKey($0, scopePrefix: scopePrefix, bindingMap: bindingMap) }
            let sel = bKey.flatMap { stateStore[$0]?.asString }
            kind = .tabView(bindingKey: bKey, selection: sel, children: evalChildren(primaryClosure))
        case "Group":
            kind = .group(children: evalChildren(primaryClosure))
        case "Text":
            let isVerbatim = args.first?.label == "verbatim"
            let raw = (isVerbatim ? argValue("verbatim") : argValue(nil, index: 0))?.asString ?? ""
            let display = isVerbatim ? raw : (program.localizedStrings[raw] ?? raw)
            kind = .text(display)
        case "Label":
            let title = argValue(nil, index: 0)?.asString ?? ""
            let sym = argValue("systemImage")?.asString ?? "star"
            kind = .label(title: title, systemImage: sym)
        case "Image":
            if let sym = argValue("systemName")?.asString {
                kind = .systemImage(sym)
            } else if let name = argValue(nil, index: 0)?.asString {
                if let path = program.resourceImages[name] {
                    kind = .workspaceImage(relativePath: path, name: name)
                } else {
                    addDiagnostic(.warning, file: file, line: line, message: "未在 Resources/ 中找到图片资源「\(name)」")
                    kind = .systemImage("photo")
                }
            } else {
                kind = .systemImage("photo")
            }
        case "Button":
            let actionTokens: [SwiftTok]
            let labelNodes: [SimViewNode]
            let title: String?
            if let actionArg = args.first(where: { $0.label == "action" }) {
                actionTokens = stripClosureBraces(actionArg.tokens)
                labelNodes = evalChildren(labeledClosures["label"] ?? primaryClosure)
                title = nil
            } else if let labelClosure = labeledClosures["label"] {
                actionTokens = primaryClosure ?? []
                labelNodes = evalChildren(labelClosure)
                title = nil
            } else {
                title = argValue(nil, index: 0)?.asString
                let sym = argValue("systemImage")?.asString
                actionTokens = primaryClosure ?? []
                if let sym, let title {
                    labelNodes = [SimViewNode(id: nodeID + "-lbl", kind: .label(title: title, systemImage: sym), style: SimModifier())]
                } else {
                    labelNodes = []
                }
            }
            let actID = "act-\(counter)"
            if let view {
                actions[actID] = .swiftUI(scopePrefix: scopePrefix, viewName: view.name, locals: locals, bindingMap: bindingMap, tokens: actionTokens)
            }
            kind = .button(actionID: actID, title: labelNodes.isEmpty ? (title ?? "按钮") : nil, labelChildren: labelNodes)
        case "TextField", "SecureField":
            let placeholder = argValue(nil, index: 0)?.asString ?? ""
            let bKey = argTokens("text").flatMap { resolveBindingKey($0, scopePrefix: scopePrefix, bindingMap: bindingMap) }
            let textVal = bKey.flatMap { stateStore[$0]?.asString } ?? ""
            kind = .textField(placeholder: placeholder, text: textVal, secure: headName == "SecureField", bindingKey: bKey)
        case "TextEditor":
            let bKey = argTokens("text").flatMap { resolveBindingKey($0, scopePrefix: scopePrefix, bindingMap: bindingMap) }
            let textVal = bKey.flatMap { stateStore[$0]?.asString } ?? ""
            kind = .textEditor(text: textVal, bindingKey: bKey)
        case "Toggle":
            let title = argValue(nil, index: 0)?.asString ?? firstTextIn(evalChildren(primaryClosure)) ?? "开关"
            let bKey = argTokens("isOn").flatMap { resolveBindingKey($0, scopePrefix: scopePrefix, bindingMap: bindingMap) }
            let isOn = bKey.flatMap { stateStore[$0]?.asBool } ?? false
            kind = .toggle(title: title, isOn: isOn, bindingKey: bKey)
        case "Slider":
            let bKey = argTokens("value").flatMap { resolveBindingKey($0, scopePrefix: scopePrefix, bindingMap: bindingMap) }
            let val = bKey.flatMap { stateStore[$0]?.asDouble } ?? 0
            let (minV, maxV) = parseRangeBounds(argTokens("in"), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap) ?? (0, 1)
            let step = argValue("step")?.asDouble
            kind = .slider(value: val, min: minV, max: maxV, step: step, bindingKey: bKey)
        case "Stepper":
            let title = argValue(nil, index: 0)?.asString ?? "步进"
            let bKey = argTokens("value").flatMap { resolveBindingKey($0, scopePrefix: scopePrefix, bindingMap: bindingMap) }
            let val = bKey.flatMap { stateStore[$0]?.asDouble } ?? 0
            let bounds = parseRangeBounds(argTokens("in"), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap)
            let step = argValue("step")?.asDouble ?? 1
            var incID: String?
            var decID: String?
            if let incArg = args.first(where: { $0.label == "onIncrement" }), let view {
                counter += 1
                let id = "act-inc-\(counter)"
                actions[id] = .swiftUI(scopePrefix: scopePrefix, viewName: view.name, locals: locals, bindingMap: bindingMap, tokens: stripClosureBraces(incArg.tokens))
                incID = id
            }
            if let decArg = args.first(where: { $0.label == "onDecrement" }), let view {
                counter += 1
                let id = "act-dec-\(counter)"
                actions[id] = .swiftUI(scopePrefix: scopePrefix, viewName: view.name, locals: locals, bindingMap: bindingMap, tokens: stripClosureBraces(decArg.tokens))
                decID = id
            }
            kind = .stepper(title: title, value: val, min: bounds?.0, max: bounds?.1, step: step, bindingKey: bKey, incActionID: incID, decActionID: decID)
        case "Picker":
            let title = argValue(nil, index: 0)?.asString ?? "选择"
            let bKey = argTokens("selection").flatMap { resolveBindingKey($0, scopePrefix: scopePrefix, bindingMap: bindingMap) }
            let sel = bKey.flatMap { stateStore[$0]?.asString } ?? ""
            let optionNodes = evalChildren(primaryClosure)
            let options = optionNodes.compactMap { node -> SimPickerOption? in
                guard case .text(let label) = node.kind else { return nil }
                return SimPickerOption(label: label, tag: node.style.tagValue ?? label)
            }
            kind = .picker(title: title, selection: sel, options: options, bindingKey: bKey)
        case "ProgressView":
            let label = argValue(nil, index: 0)?.asString
            let val = argValue("value")?.asDouble
            let total = argValue("total")?.asDouble
            kind = .progressView(label: label, value: val, total: total)
        case "Divider":
            kind = .divider
        case "Spacer":
            kind = .spacer
        case "EmptyView":
            kind = .empty
        case "Color":
            if let colorLiteral {
                kind = .color(colorLiteral)
            } else if let r = argValue("red")?.asDouble, let g = argValue("green")?.asDouble, let b = argValue("blue")?.asDouble {
                let op = argValue("opacity")?.asDouble ?? 1
                kind = .color(SimColor(name: nil, red: r, green: g, blue: b, opacity: op))
            } else if let w = argValue("white")?.asDouble {
                let op = argValue("opacity")?.asDouble ?? 1
                kind = .color(SimColor(name: nil, red: w, green: w, blue: w, opacity: op))
            } else {
                kind = .color(.clear)
            }
        case "Rectangle", "RoundedRectangle", "Circle", "Capsule":
            let cr = argValue("cornerRadius")?.asDouble ?? (headName == "RoundedRectangle" ? 12 : 0)
            kind = .shape(kind: headName, cornerRadius: cr, fill: shapeFill, stroke: shapeStroke, lineWidth: shapeLineWidth)
        default:
            addDiagnostic(.warning, file: file, line: line, message: "暂不支持的 SwiftUI 视图「\(headName)」，已以占位提示展示")
            kind = .unsupported(name: headName, detail: "交互预览暂不支持此视图")
        }

        return ([SimViewNode(id: nodeID, kind: kind, style: style)], i)
    }

    private func evalForEach(
        args: [CallArg],
        closure: [SwiftTok],
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String],
        depth: Int,
        counter: inout Int
    ) -> [SimViewNode] {
        guard let firstArg = args.first else { return [] }
        let items: [SimValue]
        if let bounds = parseRangeBounds(firstArg.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap) {
            let lower = Int(bounds.0)
            let isClosed = firstArg.tokens.contains { $0.kind == .op("...") }
            let upper = isClosed ? Int(bounds.1) : Int(bounds.1) - 1
            if upper >= lower {
                let capped = min(upper, lower + 199)
                items = (lower...capped).map { .int($0) }
            } else {
                items = []
            }
        } else {
            let val = evalExpr(firstArg.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil)
            if case .array(let arr) = val {
                items = Array(arr.prefix(200))
            } else {
                items = []
            }
        }

        // Parse optional closure param: `item in ...`
        var paramName = "$0"
        var bodyTokens = closure
        if let inIdx = closure.firstIndex(where: { $0.kind == .ident("in") }), inIdx <= 4 {
            let header = closure[..<inIdx].compactMap { tok -> String? in
                if case .ident(let s) = tok.kind { return s }
                return nil
            }
            if let first = header.first { paramName = first }
            bodyTokens = Array(closure[(inIdx + 1)...])
        }

        var output = [SimViewNode]()
        for (idx, item) in items.enumerated() {
            guard consumeStep() else { break }
            var loopLocals = locals
            loopLocals[paramName] = item
            loopLocals["$0"] = item
            let childNodes = evalViewSequence(
                bodyTokens,
                scopePrefix: "\(scopePrefix).for\(idx)",
                view: view,
                locals: loopLocals,
                bindingMap: bindingMap,
                depth: depth,
                counter: &counter
            )
            output.append(contentsOf: childNodes)
        }
        return output
    }

    private func applyModifiers(
        _ modifiers: [(name: String, args: [CallArg], closure: [SwiftTok]?, labeled: [String: [SwiftTok]], line: Int)],
        initial: SimModifier,
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String],
        depth: Int,
        counter: inout Int
    ) -> SimModifier {
        var mod = initial
        for item in modifiers {
            func val(_ label: String?, idx: Int? = nil) -> SimValue? {
                if let label, let found = item.args.first(where: { $0.label == label }) {
                    return evalExpr(found.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil)
                }
                if let idx, idx < item.args.count, item.args[idx].label == nil {
                    return evalExpr(item.args[idx].tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil)
                }
                return nil
            }
            switch item.name {
            case "font":
                if let toks = item.args.first?.tokens {
                    mod.font = parseFont(toks, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap)
                }
            case "bold":
                mod.bold = val(nil, idx: 0)?.asBool ?? true
            case "italic":
                mod.italic = true
            case "foregroundColor", "foregroundStyle":
                if let toks = item.args.first?.tokens {
                    mod.foregroundColor = evalColor(toks, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap)
                }
            case "background":
                if let toks = item.args.first?.tokens {
                    mod.backgroundColor = evalColor(toks, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap)
                }
            case "tint", "accentColor":
                if let toks = item.args.first?.tokens {
                    mod.tintColor = evalColor(toks, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap)
                }
            case "padding":
                if item.args.isEmpty {
                    mod.padding = .standard
                } else if item.args.count == 1, let num = val(nil, idx: 0)?.asDouble, num > 0 {
                    mod.padding = .all(num)
                } else if let edge = dotName(item.args.first?.tokens) {
                    let amount = item.args.count > 1 ? (val(nil, idx: 1)?.asDouble ?? 16) : 16
                    var pad = mod.padding ?? SimPadding(top: 0, bottom: 0, leading: 0, trailing: 0)
                    switch edge {
                    case "horizontal": pad.leading = amount; pad.trailing = amount
                    case "vertical": pad.top = amount; pad.bottom = amount
                    case "top": pad.top = amount
                    case "bottom": pad.bottom = amount
                    case "leading": pad.leading = amount
                    case "trailing": pad.trailing = amount
                    default: pad = .all(amount)
                    }
                    mod.padding = pad
                } else {
                    mod.padding = .standard
                }
            case "frame":
                if let w = val("width")?.asDouble { mod.frameWidth = w }
                if let h = val("height")?.asDouble { mod.frameHeight = h }
                if let mw = item.args.first(where: { $0.label == "maxWidth" }),
                   mw.tokens.contains(where: { $0.kind == .ident("infinity") }) {
                    mod.frameMaxWidthInfinity = true
                }
                if let mh = item.args.first(where: { $0.label == "maxHeight" }),
                   mh.tokens.contains(where: { $0.kind == .ident("infinity") }) {
                    mod.frameMaxHeightInfinity = true
                }
                if let align = dotName(item.args.first(where: { $0.label == "alignment" })?.tokens) {
                    mod.frameAlignment = align
                }
            case "cornerRadius":
                mod.cornerRadius = val(nil, idx: 0)?.asDouble ?? 8
            case "clipShape":
                if let toks = item.args.first?.tokens {
                    if toks.contains(where: { $0.kind == .ident("Circle") }) { mod.clipCircle = true }
                    else if toks.contains(where: { $0.kind == .ident("Capsule") }) { mod.clipCapsule = true }
                    else if toks.contains(where: { $0.kind == .ident("RoundedRectangle") }) { mod.cornerRadius = 12 }
                }
            case "opacity":
                mod.opacity = val(nil, idx: 0)?.asDouble
            case "disabled":
                mod.disabled = val(nil, idx: 0)?.asBool ?? false
            case "navigationTitle":
                mod.navigationTitle = val(nil, idx: 0)?.asString
            case "buttonStyle":
                mod.buttonStyle = dotName(item.args.first?.tokens)
            case "multilineTextAlignment":
                mod.multilineAlignment = dotName(item.args.first?.tokens)
            case "border":
                if let first = item.args.first {
                    mod.borderColor = evalColor(first.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap)
                }
                mod.borderWidth = val("width")?.asDouble ?? 1
            case "shadow":
                mod.shadowRadius = val("radius")?.asDouble ?? 4
            case "tag":
                mod.tagValue = val(nil, idx: 0)?.asString
            case "tabItem":
                if let closure = item.closure {
                    let children = evalViewSequence(closure, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, depth: depth, counter: &counter)
                    for child in children {
                        switch child.kind {
                        case .label(let title, let sym):
                            mod.tabItemTitle = title
                            mod.tabItemSystemImage = sym
                        case .text(let title):
                            mod.tabItemTitle = title
                        case .systemImage(let sym):
                            mod.tabItemSystemImage = sym
                        default: break
                        }
                    }
                }
            case "alert":
                if let bArg = item.args.first(where: { $0.label == "isPresented" }),
                   let bKey = resolveBindingKey(bArg.tokens, scopePrefix: scopePrefix, bindingMap: bindingMap),
                   stateStore[bKey]?.asBool == true {
                    let title = val(nil, idx: 0)?.asString ?? "提示"
                    let msg = item.labeled["message"].flatMap { firstTextIn(evalViewSequence($0, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, depth: depth, counter: &counter)) }
                    mod.alert = SimAlertSpec(title: title, message: msg, bindingKey: bKey)
                }
            case "sheet":
                if let bArg = item.args.first(where: { $0.label == "isPresented" }),
                   let bKey = resolveBindingKey(bArg.tokens, scopePrefix: scopePrefix, bindingMap: bindingMap),
                   stateStore[bKey]?.asBool == true,
                   let closure = item.closure {
                    let content = evalViewSequence(closure, scopePrefix: scopePrefix + ".sheet", view: view, locals: locals, bindingMap: bindingMap, depth: depth, counter: &counter)
                    mod.sheet = SimSheetSpec(bindingKey: bKey, content: content)
                }
            case "lineLimit", "textFieldStyle", "pickerStyle", "listStyle", "navigationBarTitleDisplayMode",
                 "accessibilityIdentifier", "accessibilityLabel", "accessibilityHint", "fixedSize",
                 "autocorrectionDisabled", "textInputAutocapitalization", "fontWeight", "monospacedDigit",
                 "monospaced", "resizable", "scaledToFit", "scaledToFill", "aspectRatio", "controlSize",
                 "ignoresSafeArea", "preferredColorScheme", "animation":
                // Safe non-breaking visual hints
                break
            default:
                addDiagnostic(.info, file: view?.file ?? "App.swift", line: item.line, message: "修饰符 .\(item.name) 在交互预览中被忽略")
            }
        }
        return mod
    }

    private func mergeModifier(base: SimModifier, overlay: SimModifier) -> SimModifier {
        var m = base
        if let v = overlay.font { m.font = v }
        if overlay.bold { m.bold = true }
        if overlay.italic { m.italic = true }
        if let v = overlay.foregroundColor { m.foregroundColor = v }
        if let v = overlay.backgroundColor { m.backgroundColor = v }
        if let v = overlay.tintColor { m.tintColor = v }
        if let v = overlay.padding { m.padding = v }
        if let v = overlay.frameWidth { m.frameWidth = v }
        if let v = overlay.frameHeight { m.frameHeight = v }
        if overlay.frameMaxWidthInfinity { m.frameMaxWidthInfinity = true }
        if overlay.frameMaxHeightInfinity { m.frameMaxHeightInfinity = true }
        if let v = overlay.frameAlignment { m.frameAlignment = v }
        if let v = overlay.cornerRadius { m.cornerRadius = v }
        if let v = overlay.opacity { m.opacity = v }
        if overlay.disabled { m.disabled = true }
        if let v = overlay.navigationTitle { m.navigationTitle = v }
        if let v = overlay.buttonStyle { m.buttonStyle = v }
        if let v = overlay.multilineAlignment { m.multilineAlignment = v }
        if let v = overlay.borderColor { m.borderColor = v }
        if let v = overlay.borderWidth { m.borderWidth = v }
        if let v = overlay.shadowRadius { m.shadowRadius = v }
        if overlay.clipCircle { m.clipCircle = true }
        if overlay.clipCapsule { m.clipCapsule = true }
        if let v = overlay.tabItemTitle { m.tabItemTitle = v }
        if let v = overlay.tabItemSystemImage { m.tabItemSystemImage = v }
        if let v = overlay.tagValue { m.tagValue = v }
        if let v = overlay.alert { m.alert = v }
        if let v = overlay.sheet { m.sheet = v }
        return m
    }

    // MARK: - UIKit Lifecycle & Widget Evaluator

    private func initializeUIKit(controller: SimUIKitControllerDecl) {
        for prop in controller.props {
            if let widget = detectUIKitWidgetInit(name: prop.name, tokens: prop.defaultExpr, controller: controller) {
                uikitWidgets[prop.name] = widget
            } else if !prop.defaultExpr.isEmpty {
                uikitPropValues[prop.name] = evalExpr(prop.defaultExpr, scopePrefix: "uikit", view: nil, locals: [:], bindingMap: [:], uikitController: controller)
            }
        }
        if let viewDidLoad = controller.methods["viewDidLoad"] {
            var locals = [String: SimValue]()
            _ = execStatements(
                viewDidLoad.body,
                scopePrefix: "uikit",
                view: nil,
                locals: &locals,
                bindingMap: [:],
                uikitController: controller
            )
        }
    }

    private func detectUIKitWidgetInit(
        name: String,
        tokens: [SwiftTok],
        controller: SimUIKitControllerDecl
    ) -> UIKitWidgetState? {
        let clean = trimNewlines(tokens)
        guard let first = clean.first, case .ident(let cls) = first.kind else { return nil }
        let known: Set<String> = [
            "UILabel", "UIButton", "UITextField", "UISwitch", "UISlider", "UIStepper",
            "UISegmentedControl", "UIProgressView", "UIActivityIndicatorView",
            "UIImageView", "UIStackView", "UIView"
        ]
        guard known.contains(cls) else { return nil }
        var state = UIKitWidgetState(id: name, className: cls)
        if cls == "UISegmentedControl", clean.count > 2, clean[1].kind == .lParen {
            let rp = findMatching(clean, openIndex: 1, open: .lParen, close: .rParen)
            let args = parseCallArgs(Array(clean[2..<rp]))
            if let itemsArg = args.first(where: { $0.label == "items" }) ?? args.first {
                if case .array(let arr) = evalExpr(itemsArg.tokens, scopePrefix: "uikit", view: nil, locals: [:], bindingMap: [:], uikitController: controller) {
                    state.items = arr.map(\.asString)
                }
            }
        }
        if cls == "UIStackView", clean.count > 2, clean[1].kind == .lParen {
            let rp = findMatching(clean, openIndex: 1, open: .lParen, close: .rParen)
            let args = parseCallArgs(Array(clean[2..<rp]))
            if let arranged = args.first(where: { $0.label == "arrangedSubviews" }) {
                let ids = arranged.tokens.compactMap { tok -> String? in
                    if case .ident(let s) = tok.kind, uikitWidgets[s] != nil { return s }
                    return nil
                }
                state.children.append(contentsOf: ids)
            }
        }
        return state
    }

    private func registerUIKitAction(controller: String, method: String) -> String {
        let id = "uikit:\(controller):\(method)"
        actions[id] = .uikitSelector(controllerName: controller, methodName: method)
        return id
    }

    private func renderUIKit(controller: SimUIKitControllerDecl) {
        actions.removeAll()
        var visited = Set<String>()

        func buildWidget(_ id: String) -> SimUIKitWidget? {
            guard !visited.contains(id), let w = uikitWidgets[id] else { return nil }
            visited.insert(id)
            let tapID = w.tapActionMethod.map { registerUIKitAction(controller: controller.name, method: $0) }
            let valID = w.valueChangedMethod.map { registerUIKitAction(controller: controller.name, method: $0) }
            let kind: SimUIKitWidget.Kind
            switch w.className {
            case "UILabel":
                kind = .label(text: w.text, fontSize: w.fontSize, bold: w.bold, color: w.textColor, alignment: w.alignment, lines: w.lines)
            case "UIButton":
                kind = .button(title: w.title.isEmpty ? "按钮" : w.title, titleColor: w.titleColor, backgroundColor: w.backgroundColor, cornerRadius: w.cornerRadius, actionID: tapID)
            case "UITextField":
                kind = .textField(placeholder: w.placeholder, text: w.text, bindingKey: w.id, actionID: valID)
            case "UISwitch":
                kind = .toggle(isOn: w.isOn, bindingKey: w.id, actionID: valID)
            case "UISlider":
                kind = .slider(value: w.value, min: w.minValue, max: w.maxValue, bindingKey: w.id, actionID: valID)
            case "UIStepper":
                kind = .stepper(value: w.value, min: w.minValue, max: w.maxValue, step: w.stepValue, bindingKey: w.id, actionID: valID)
            case "UISegmentedControl":
                kind = .segmentedControl(items: w.items.isEmpty ? ["选项 1", "选项 2"] : w.items, selectedIndex: w.selectedIndex, bindingKey: w.id, actionID: valID)
            case "UIProgressView":
                kind = .progressView(progress: w.progress)
            case "UIActivityIndicatorView":
                kind = .activityIndicator(animating: w.animating)
            case "UIImageView":
                kind = .imageView(systemName: w.systemImage, resourcePath: w.resourceImage, tint: w.tintColor)
            case "UIStackView":
                let children = w.children.compactMap(buildWidget)
                kind = .stackView(vertical: w.stackVertical, spacing: w.stackSpacing, alignment: w.stackAlignment, children: children)
            default:
                let children = w.children.compactMap(buildWidget)
                kind = .containerView(backgroundColor: w.backgroundColor, cornerRadius: w.cornerRadius, children: children)
            }
            return SimUIKitWidget(id: w.id, kind: kind, isHidden: w.isHidden, isEnabled: w.isEnabled, alpha: w.alpha)
        }

        let roots: [SimUIKitWidget]
        if !uikitRootChildren.isEmpty {
            roots = uikitRootChildren.compactMap(buildWidget)
        } else {
            roots = uikitWidgets.keys.sorted().compactMap(buildWidget)
        }

        snapshot = .uikit(SimUIKitScene(
            controllerName: controller.name,
            navigationTitle: uikitNavTitle,
            backgroundColor: uikitBackground,
            widgets: roots
        ))
    }

    // MARK: - Statement Executor (Button Actions, Helper Funcs, UIKit Methods)

    private struct ExecFlow {
        var didReturn: Bool = false
        var returnValue: SimValue?
    }

    private func execStatements(
        _ tokens: [SwiftTok],
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: inout [String: SimValue],
        bindingMap: [String: String],
        uikitController: SimUIKitControllerDecl?
    ) -> ExecFlow {
        var i = 0
        while i < tokens.count && consumeStep(file: view?.file ?? uikitController?.file ?? "Preview", line: tokens[i].line) {
            let tok = tokens[i]
            if tok.kind == .newline || tok.kind == .op(";") || tok.kind == .eof {
                i += 1
                continue
            }

            // return
            if case .ident("return") = tok.kind {
                let end = findStatementEnd(tokens, from: i + 1)
                let expr = trimNewlines(Array(tokens[(i + 1)..<end]))
                let val = expr.isEmpty ? nil : evalExpr(expr, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
                return ExecFlow(didReturn: true, returnValue: val)
            }

            // if / else if / else
            if case .ident("if") = tok.kind {
                var cur = i
                var matched = false
                while cur < tokens.count, case .ident("if") = tokens[cur].kind {
                    cur += 1
                    var brace = cur
                    var p = 0
                    while brace < tokens.count {
                        if tokens[brace].kind == .lParen { p += 1 }
                        else if tokens[brace].kind == .rParen { p -= 1 }
                        else if p == 0 && tokens[brace].kind == .lBrace { break }
                        brace += 1
                    }
                    guard brace < tokens.count && tokens[brace].kind == .lBrace else { break }
                    let condTokens = Array(tokens[cur..<brace])
                    let rb = findMatching(tokens, openIndex: brace, open: .lBrace, close: .rBrace)
                    let body = Array(tokens[(brace + 1)..<rb])
                    if !matched && evalExpr(condTokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController).asBool {
                        matched = true
                        let flow = execStatements(body, scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
                        if flow.didReturn { return flow }
                    }
                    cur = rb + 1
                    while cur < tokens.count && tokens[cur].kind == .newline { cur += 1 }
                    if cur < tokens.count, case .ident("else") = tokens[cur].kind {
                        cur += 1
                        while cur < tokens.count && tokens[cur].kind == .newline { cur += 1 }
                        if cur < tokens.count, case .ident("if") = tokens[cur].kind {
                            continue
                        }
                        if cur < tokens.count && tokens[cur].kind == .lBrace {
                            let rb2 = findMatching(tokens, openIndex: cur, open: .lBrace, close: .rBrace)
                            let elseBody = Array(tokens[(cur + 1)..<rb2])
                            if !matched {
                                let flow = execStatements(elseBody, scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
                                if flow.didReturn { return flow }
                            }
                            cur = rb2 + 1
                        }
                    }
                    break
                }
                i = cur
                continue
            }

            // guard cond else { ... }
            if case .ident("guard") = tok.kind {
                var elseIdx = i + 1
                while elseIdx < tokens.count && tokens[elseIdx].kind != .ident("else") { elseIdx += 1 }
                guard elseIdx < tokens.count else { i += 1; continue }
                let condTokens = Array(tokens[(i + 1)..<elseIdx])
                var brace = elseIdx + 1
                while brace < tokens.count && tokens[brace].kind != .lBrace { brace += 1 }
                guard brace < tokens.count else { i = elseIdx + 1; continue }
                let rb = findMatching(tokens, openIndex: brace, open: .lBrace, close: .rBrace)
                let elseBody = Array(tokens[(brace + 1)..<rb])
                if !evalExpr(condTokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController).asBool {
                    let flow = execStatements(elseBody, scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
                    if flow.didReturn { return flow }
                    return ExecFlow(didReturn: true, returnValue: nil)
                }
                i = rb + 1
                continue
            }

            // for item in collection { ... }
            if case .ident("for") = tok.kind, i + 2 < tokens.count, case .ident(let varName) = tokens[i + 1].kind,
               tokens[i + 2].kind == .ident("in") {
                var brace = i + 3
                while brace < tokens.count && tokens[brace].kind != .lBrace { brace += 1 }
                guard brace < tokens.count else { i += 1; continue }
                let seqTokens = Array(tokens[(i + 3)..<brace])
                let rb = findMatching(tokens, openIndex: brace, open: .lBrace, close: .rBrace)
                let body = Array(tokens[(brace + 1)..<rb])
                let items: [SimValue]
                if let bounds = parseRangeBounds(seqTokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap) {
                    let lower = Int(bounds.0)
                    let closed = seqTokens.contains { $0.kind == .op("...") }
                    let upper = closed ? Int(bounds.1) : Int(bounds.1) - 1
                    items = upper >= lower ? (lower...min(upper, lower + 250)).map { .int($0) } : []
                } else if case .array(let arr) = evalExpr(seqTokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController) {
                    items = Array(arr.prefix(250))
                } else {
                    items = []
                }
                for item in items {
                    guard consumeStep() else { break }
                    locals[varName] = item
                    let flow = execStatements(body, scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
                    if flow.didReturn { return flow }
                }
                i = rb + 1
                continue
            }

            let stmtEnd = findStatementEnd(tokens, from: i)
            let stmt = trimNewlines(Array(tokens[i..<stmtEnd]))
            if !stmt.isEmpty {
                execSingleStatement(stmt, scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
            }
            i = max(i + 1, stmtEnd)
        }
        return ExecFlow()
    }

    private func execSingleStatement(
        _ stmt: [SwiftTok],
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: inout [String: SimValue],
        bindingMap: [String: String],
        uikitController: SimUIKitControllerDecl?
    ) {
        // Ignore super.viewDidLoad() / NSLayoutConstraint.activate(...) / withAnimation { ... }
        if case .ident("super") = stmt[0].kind { return }
        if case .ident("NSLayoutConstraint") = stmt[0].kind { return }
        if case .ident("withAnimation") = stmt[0].kind {
            if let lb = stmt.firstIndex(where: { $0.kind == .lBrace }) {
                let rb = findMatching(stmt, openIndex: lb, open: .lBrace, close: .rBrace)
                _ = execStatements(Array(stmt[(lb + 1)..<rb]), scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
            }
            return
        }

        // Local declaration: let / var x = expr (or UIKit widget creation)
        if case .ident(let kw) = stmt[0].kind, kw == "let" || kw == "var",
           stmt.count >= 2, case .ident(let varName) = stmt[1].kind {
            if let eq = findTopLevelOp(stmt, ops: ["="]) {
                let rhs = Array(stmt[(eq + 1)...])
                if let uikitController, let widget = detectUIKitWidgetInit(name: varName, tokens: rhs, controller: uikitController) {
                    uikitWidgets[varName] = widget
                } else {
                    locals[varName] = evalExpr(rhs, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
                }
            }
            return
        }

        // print(...)
        if case .ident("print") = stmt[0].kind, stmt.count >= 2, stmt[1].kind == .lParen {
            let rp = findMatching(stmt, openIndex: 1, open: .lParen, close: .rParen)
            let args = parseCallArgs(Array(stmt[2..<rp]))
            let line = args.map {
                evalExpr($0.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController).asString
            }.joined(separator: " ")
            appendConsole(line)
            return
        }

        // Assignment (=, +=, -=, *=, /=)
        if let opIdx = findTopLevelOp(stmt, ops: ["=", "+=", "-=", "*=", "/="]),
           case .op(let op) = stmt[opIdx].kind {
            let lhs = Array(stmt[..<opIdx])
            let rhs = Array(stmt[(opIdx + 1)...])
            let val = evalExpr(rhs, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
            applyAssignment(lhs: lhs, op: op, rhsTokens: rhs, value: val, scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
            return
        }

        // Method / mutating calls (e.g. flag.toggle(), items.append(...), button.setTitle(...), view.addSubview(...), helper())
        let clean = stripLeadingSelf(stmt)
        guard !clean.isEmpty else { return }

        // Direct helper method call: foo(a, b)
        if case .ident(let fnName) = clean[0].kind, clean.count >= 2, clean[1].kind == .lParen {
            let rp = findMatching(clean, openIndex: 1, open: .lParen, close: .rParen)
            let args = parseCallArgs(Array(clean[2..<rp]))
            _ = invokeHelperMethod(name: fnName, args: args, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
            return
        }

        // Target.method(args)
        if clean.count >= 4, case .ident(let target) = clean[0].kind, clean[1].kind == .op("."),
           case .ident(let method) = clean[2].kind, clean[3].kind == .lParen {
            let rp = findMatching(clean, openIndex: 3, open: .lParen, close: .rParen)
            let args = parseCallArgs(Array(clean[4..<rp]))

            // UIKit widget/view method calls
            if uikitController != nil {
                if handleUIKitCall(target: target, method: method, args: args, locals: locals, controller: uikitController!) {
                    return
                }
            }

            // State / array / bool mutating methods
            if method == "toggle" {
                let current = readVar(target, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController).asBool
                writeVar(target, value: .bool(!current), scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
                return
            }
            if method == "append", let first = args.first {
                let elem = evalExpr(first.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
                var arr = currentArray(target, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
                arr.append(elem)
                writeVar(target, value: .array(arr), scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
                return
            }
            if method == "removeAll" {
                writeVar(target, value: .array([]), scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
                return
            }
            if method == "removeLast" {
                var arr = currentArray(target, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
                if !arr.isEmpty { arr.removeLast() }
                writeVar(target, value: .array(arr), scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
                return
            }
            if method == "remove", let atArg = args.first(where: { $0.label == "at" }) ?? args.first {
                let idx = evalExpr(atArg.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController).asInt
                var arr = currentArray(target, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
                if idx >= 0 && idx < arr.count { arr.remove(at: idx) }
                writeVar(target, value: .array(arr), scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
                return
            }
        }
    }

    private func handleUIKitCall(
        target: String,
        method: String,
        args: [CallArg],
        locals: [String: SimValue],
        controller: SimUIKitControllerDecl
    ) -> Bool {
        if target == "view" && method == "addSubview", let first = args.first, case .ident(let childName) = first.tokens.first?.kind {
            if !uikitRootChildren.contains(childName) { uikitRootChildren.append(childName) }
            return true
        }
        guard var widget = uikitWidgets[target] else { return false }
        switch method {
        case "addArrangedSubview", "addSubview":
            if let first = args.first, case .ident(let childName) = first.tokens.first?.kind {
                if !widget.children.contains(childName) { widget.children.append(childName) }
            }
        case "setTitle":
            if let first = args.first {
                widget.title = evalExpr(first.tokens, scopePrefix: "uikit", view: nil, locals: locals, bindingMap: [:], uikitController: controller).asString
            }
        case "setTitleColor":
            if let first = args.first {
                widget.titleColor = evalColor(first.tokens, scopePrefix: "uikit", view: nil, locals: locals, bindingMap: [:])
            }
        case "addTarget":
            if let actionArg = args.first(where: { $0.label == "action" }),
               let selName = extractSelectorName(actionArg.tokens) {
                let eventName = dotName(args.first(where: { $0.label == "for" })?.tokens) ?? "touchUpInside"
                if widget.className == "UIButton" || eventName == "touchUpInside" {
                    widget.tapActionMethod = selName
                } else {
                    widget.valueChangedMethod = selName
                }
            }
        case "setProgress":
            if let first = args.first {
                widget.progress = evalExpr(first.tokens, scopePrefix: "uikit", view: nil, locals: locals, bindingMap: [:], uikitController: controller).asDouble
            }
        case "startAnimating":
            widget.animating = true
        case "stopAnimating":
            widget.animating = false
        case "setOn":
            if let first = args.first {
                widget.isOn = evalExpr(first.tokens, scopePrefix: "uikit", view: nil, locals: locals, bindingMap: [:], uikitController: controller).asBool
            }
        default:
            return false
        }
        uikitWidgets[target] = widget
        return true
    }

    private func extractSelectorName(_ tokens: [SwiftTok]) -> String? {
        for idx in tokens.indices {
            if case .ident("selector") = tokens[idx].kind, idx + 2 < tokens.count, tokens[idx + 1].kind == .lParen {
                let rp = findMatching(tokens, openIndex: idx + 1, open: .lParen, close: .rParen)
                let inner = tokens[(idx + 2)..<rp]
                let idents = inner.compactMap { tok -> String? in
                    if case .ident(let s) = tok.kind { return s }
                    return nil
                }
                return idents.last
            }
        }
        return nil
    }

    private func applyAssignment(
        lhs: [SwiftTok],
        op: String,
        rhsTokens: [SwiftTok],
        value: SimValue,
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: inout [String: SimValue],
        bindingMap: [String: String],
        uikitController: SimUIKitControllerDecl?
    ) {
        let cleanLHS = stripLeadingSelf(lhs)
        guard !cleanLHS.isEmpty else { return }

        // UIKit property assignments
        if let uikitController {
            let names = cleanLHS.compactMap { tok -> String? in
                if case .ident(let s) = tok.kind { return s }
                return nil
            }
            if names == ["title"] || names == ["navigationItem", "title"] {
                uikitNavTitle = value.asString
                return
            }
            if names == ["view", "backgroundColor"] {
                if let color = evalColor(rhsTokens, scopePrefix: "uikit", view: nil, locals: locals, bindingMap: [:]) {
                    uikitBackground = color
                }
                return
            }
            if names.count >= 2, var widget = uikitWidgets[names[0]] {
                let prop = names.dropFirst().joined(separator: ".")
                switch prop {
                case "text": widget.text = value.asString
                case "placeholder": widget.placeholder = value.asString
                case "textColor": widget.textColor = evalColor(rhsTokens, scopePrefix: "uikit", view: nil, locals: locals, bindingMap: [:])
                case "backgroundColor": widget.backgroundColor = evalColor(rhsTokens, scopePrefix: "uikit", view: nil, locals: locals, bindingMap: [:])
                case "tintColor": widget.tintColor = evalColor(rhsTokens, scopePrefix: "uikit", view: nil, locals: locals, bindingMap: [:])
                case "textAlignment": widget.alignment = dotName(rhsTokens) ?? "leading"
                case "numberOfLines": widget.lines = value.asInt
                case "font":
                    let parsed = parseUIKitFont(rhsTokens, locals: locals, controller: uikitController)
                    widget.fontSize = parsed.size
                    widget.bold = parsed.bold
                case "layer.cornerRadius": widget.cornerRadius = value.asDouble
                case "isOn": widget.isOn = value.asBool
                case "value": widget.value = value.asDouble
                case "minimumValue": widget.minValue = value.asDouble
                case "maximumValue": widget.maxValue = value.asDouble
                case "stepValue": widget.stepValue = value.asDouble
                case "progress": widget.progress = value.asDouble
                case "selectedSegmentIndex": widget.selectedIndex = value.asInt
                case "isHidden": widget.isHidden = value.asBool
                case "isEnabled": widget.isEnabled = value.asBool
                case "alpha": widget.alpha = value.asDouble
                case "axis": widget.stackVertical = (dotName(rhsTokens) ?? "vertical") == "vertical"
                case "spacing": widget.stackSpacing = value.asDouble
                case "alignment": widget.stackAlignment = dotName(rhsTokens) ?? "center"
                case "image":
                    if let sym = extractUIImageSystemName(rhsTokens) {
                        widget.systemImage = sym
                    } else if let named = extractUIImageNamed(rhsTokens), let path = program.resourceImages[named] {
                        widget.resourceImage = path
                    }
                case "translatesAutoresizingMaskIntoConstraints", "borderStyle", "clipsToBounds", "layer.masksToBounds", "distribution":
                    break
                default:
                    break
                }
                uikitWidgets[names[0]] = widget
                return
            }
        }

        // Plain variable assignment
        if cleanLHS.count == 1, case .ident(let target) = cleanLHS[0].kind {
            let finalValue: SimValue
            if op == "=" {
                finalValue = value
            } else {
                let current = readVar(target, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
                finalValue = applyCompoundOp(current, op: op, rhs: value)
            }
            writeVar(target, value: finalValue, scopePrefix: scopePrefix, view: view, locals: &locals, bindingMap: bindingMap, uikitController: uikitController)
        }
    }

    private func applyCompoundOp(_ lhs: SimValue, op: String, rhs: SimValue) -> SimValue {
        switch op {
        case "+=":
            if case .string(let a) = lhs { return .string(a + rhs.asString) }
            if case .int(let a) = lhs, case .int(let b) = rhs { return .int(a + b) }
            return .double(lhs.asDouble + rhs.asDouble)
        case "-=":
            if case .int(let a) = lhs, case .int(let b) = rhs { return .int(a - b) }
            return .double(lhs.asDouble - rhs.asDouble)
        case "*=":
            if case .int(let a) = lhs, case .int(let b) = rhs { return .int(a * b) }
            return .double(lhs.asDouble * rhs.asDouble)
        case "/=":
            let d = rhs.asDouble
            guard d != 0 else { return lhs }
            if case .int(let a) = lhs, case .int(let b) = rhs, b != 0 { return .int(a / b) }
            return .double(lhs.asDouble / d)
        default:
            return rhs
        }
    }

    private func invokeHelperMethod(
        name: String,
        args: [CallArg],
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String],
        uikitController: SimUIKitControllerDecl?
    ) -> SimValue {
        let method = view?.methods[name] ?? uikitController?.methods[name]
        guard let method else { return .null }
        var fnLocals = [String: SimValue]()
        for (idx, param) in method.params.enumerated() where idx < args.count {
            fnLocals[param] = evalExpr(args[idx].tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
        }
        let flow = execStatements(method.body, scopePrefix: scopePrefix, view: view, locals: &fnLocals, bindingMap: bindingMap, uikitController: uikitController)
        return flow.returnValue ?? .null
    }

    // MARK: - Expression Evaluator

    private func evalExpr(
        _ rawTokens: [SwiftTok],
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String],
        uikitController: SimUIKitControllerDecl?
    ) -> SimValue {
        let tokens = trimNewlines(rawTokens)
        guard !tokens.isEmpty, consumeStep() else { return .null }

        // Ternary: cond ? a : b
        if let qIdx = findTopLevelOp(tokens, ops: ["?"]) {
            if let cIdx = findTopLevelOp(Array(tokens[(qIdx + 1)...]), ops: [":"]) {
                let colon = qIdx + 1 + cIdx
                let cond = evalExpr(Array(tokens[..<qIdx]), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController).asBool
                let chosen = cond ? Array(tokens[(qIdx + 1)..<colon]) : Array(tokens[(colon + 1)...])
                return evalExpr(chosen, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
            }
        }

        // Binary operators by ascending precedence
        let levels: [[String]] = [
            ["??"],
            ["||"],
            ["&&"],
            ["==", "!="],
            ["<", "<=", ">", ">="],
            ["+", "-"],
            ["*", "/", "%"]
        ]
        for ops in levels {
            if let idx = findLastTopLevelBinaryOp(tokens, ops: ops), case .op(let op) = tokens[idx].kind {
                let l = evalExpr(Array(tokens[..<idx]), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
                let r = evalExpr(Array(tokens[(idx + 1)...]), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
                return evalBinary(op, l, r)
            }
        }

        // Unary ! and -
        if case .op("!") = tokens[0].kind {
            let v = evalExpr(Array(tokens.dropFirst()), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
            return .bool(!v.asBool)
        }
        if case .op("-") = tokens[0].kind {
            let v = evalExpr(Array(tokens.dropFirst()), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
            if case .int(let n) = v { return .int(-n) }
            return .double(-v.asDouble)
        }

        // Parenthesized expression
        if tokens[0].kind == .lParen && findMatching(tokens, openIndex: 0, open: .lParen, close: .rParen) == tokens.count - 1 {
            return evalExpr(Array(tokens[1..<(tokens.count - 1)]), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
        }

        // Array literal
        if tokens[0].kind == .lBracket && findMatching(tokens, openIndex: 0, open: .lBracket, close: .rBracket) == tokens.count - 1 {
            let inner = Array(tokens[1..<(tokens.count - 1)])
            let parts = splitTopLevel(inner, separator: .op(",")).map(trimNewlines).filter { !$0.isEmpty }
            return .array(parts.map { evalExpr($0, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController) })
        }

        // Literals
        if tokens.count == 1 {
            switch tokens[0].kind {
            case .int(let n): return .int(n)
            case .double(let d): return .double(d)
            case .string(let raw):
                return .string(evalStringInterpolation(raw, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController))
            case .ident("true"): return .bool(true)
            case .ident("false"): return .bool(false)
            case .ident("nil"): return .null
            case .ident(let name):
                return readVar(name, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
            default: break
            }
        }

        // Dot-shorthand enum value `.foo`
        if tokens.count == 2 && tokens[0].kind == .op("."), case .ident(let name) = tokens[1].kind {
            return .string(name)
        }

        // Built-in conversions / math / helper calls: `String(x)`, `Int(x)`, `Double(x)`, `abs(x)`, `min(a,b)`, `max(a,b)`, `helper(...)`
        if case .ident(let fn) = tokens[0].kind, tokens.count >= 2, tokens[1].kind == .lParen,
           findMatching(tokens, openIndex: 1, open: .lParen, close: .rParen) == tokens.count - 1 {
            let args = parseCallArgs(Array(tokens[2..<(tokens.count - 1)]))
            let vals = args.map { evalExpr($0.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController) }
            switch fn {
            case "String":
                if let fmt = args.first(where: { $0.label == "format" }), vals.count >= 2 {
                    let format = evalExpr(fmt.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController).asString
                    if format.contains("%.1f") { return .string(String(format: "%.1f", vals[1].asDouble)) }
                    if format.contains("%.2f") { return .string(String(format: "%.2f", vals[1].asDouble)) }
                    if format.contains("%.0f") { return .string(String(format: "%.0f", vals[1].asDouble)) }
                }
                return .string(vals.first?.asString ?? "")
            case "Int": return .int(vals.first?.asInt ?? 0)
            case "Double", "Float", "CGFloat": return .double(vals.first?.asDouble ?? 0)
            case "abs":
                guard let first = vals.first else { return .int(0) }
                if case .int(let n) = first { return .int(abs(n)) }
                return .double(abs(first.asDouble))
            case "min":
                guard vals.count >= 2 else { return vals.first ?? .null }
                return vals[0].asDouble <= vals[1].asDouble ? vals[0] : vals[1]
            case "max":
                guard vals.count >= 2 else { return vals.first ?? .null }
                return vals[0].asDouble >= vals[1].asDouble ? vals[0] : vals[1]
            case "round": return .double((vals.first?.asDouble ?? 0).rounded())
            case "floor": return .double(floor(vals.first?.asDouble ?? 0))
            case "ceil": return .double(ceil(vals.first?.asDouble ?? 0))
            default:
                return invokeHelperMethod(name: fn, args: args, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
            }
        }

        // Subscript: arr[index]
        if let lb = tokens.lastIndex(where: { $0.kind == .lBracket }),
           findMatching(tokens, openIndex: lb, open: .lBracket, close: .rBracket) == tokens.count - 1, lb > 0 {
            let base = evalExpr(Array(tokens[..<lb]), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
            let idx = evalExpr(Array(tokens[(lb + 1)..<(tokens.count - 1)]), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController).asInt
            if case .array(let arr) = base, idx >= 0, idx < arr.count {
                return arr[idx]
            }
            return .null
        }

        // Member chain: base.prop or base.method(...)
        if let dotIdx = findLastTopLevelDot(tokens) {
            let baseTokens = Array(tokens[..<dotIdx])
            let tail = Array(tokens[(dotIdx + 1)...])
            if baseTokens.count == 1, case .ident("self") = baseTokens[0].kind {
                return evalExpr(tail, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
            }
            // UIKit widget property read: textField.text, toggle.isOn, slider.value, segment.selectedSegmentIndex
            if baseTokens.count == 1, case .ident(let widgetName) = baseTokens[0].kind,
               let widget = uikitWidgets[widgetName], case .ident(let prop) = tail.first?.kind {
                switch prop {
                case "text": return .string(widget.text)
                case "isOn": return .bool(widget.isOn)
                case "value": return .double(widget.value)
                case "progress": return .double(widget.progress)
                case "selectedSegmentIndex": return .int(widget.selectedIndex)
                case "isHidden": return .bool(widget.isHidden)
                case "isEnabled": return .bool(widget.isEnabled)
                default: break
                }
            }
            let baseVal = evalExpr(baseTokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
            if case .ident(let member) = tail.first?.kind {
                switch member {
                case "count":
                    if case .array(let arr) = baseVal { return .int(arr.count) }
                    if case .string(let s) = baseVal { return .int(s.count) }
                    return .int(0)
                case "isEmpty":
                    if case .array(let arr) = baseVal { return .bool(arr.isEmpty) }
                    if case .string(let s) = baseVal { return .bool(s.isEmpty) }
                    return .bool(true)
                case "first":
                    if case .array(let arr) = baseVal { return arr.first ?? .null }
                    return .null
                case "last":
                    if case .array(let arr) = baseVal { return arr.last ?? .null }
                    return .null
                case "indices":
                    if case .array(let arr) = baseVal { return .array((0..<arr.count).map { .int($0) }) }
                    return .array([])
                case "uppercased":
                    return .string(baseVal.asString.uppercased())
                case "lowercased":
                    return .string(baseVal.asString.lowercased())
                case "trimmingCharacters":
                    return .string(baseVal.asString.trimmingCharacters(in: .whitespacesAndNewlines))
                default:
                    break
                }
            }
        }

        return .null
    }

    private func evalBinary(_ op: String, _ lhs: SimValue, _ rhs: SimValue) -> SimValue {
        switch op {
        case "??": return lhs == .null ? rhs : lhs
        case "||": return .bool(lhs.asBool || rhs.asBool)
        case "&&": return .bool(lhs.asBool && rhs.asBool)
        case "==": return .bool(lhs == rhs || lhs.asString == rhs.asString)
        case "!=": return .bool(!(lhs == rhs || lhs.asString == rhs.asString))
        case "<": return .bool(lhs.asDouble < rhs.asDouble)
        case "<=": return .bool(lhs.asDouble <= rhs.asDouble)
        case ">": return .bool(lhs.asDouble > rhs.asDouble)
        case ">=": return .bool(lhs.asDouble >= rhs.asDouble)
        case "+":
            if case .string(let a) = lhs { return .string(a + rhs.asString) }
            if case .string(let b) = rhs { return .string(lhs.asString + b) }
            if case .int(let a) = lhs, case .int(let b) = rhs { return .int(a + b) }
            return .double(lhs.asDouble + rhs.asDouble)
        case "-":
            if case .int(let a) = lhs, case .int(let b) = rhs { return .int(a - b) }
            return .double(lhs.asDouble - rhs.asDouble)
        case "*":
            if case .int(let a) = lhs, case .int(let b) = rhs { return .int(a * b) }
            return .double(lhs.asDouble * rhs.asDouble)
        case "/":
            let d = rhs.asDouble
            guard d != 0 else { return .double(0) }
            if case .int(let a) = lhs, case .int(let b) = rhs, b != 0 { return .int(a / b) }
            return .double(lhs.asDouble / d)
        case "%":
            let b = rhs.asInt
            guard b != 0 else { return .int(0) }
            return .int(lhs.asInt % b)
        default:
            return .null
        }
    }

    private func evalStringInterpolation(
        _ raw: String,
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String],
        uikitController: SimUIKitControllerDecl?
    ) -> String {
        guard raw.contains("\\(") else { return raw }
        var out = ""
        let chars = Array(raw)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count && chars[i + 1] == "(" {
                i += 2
                var depth = 1
                var expr = ""
                while i < chars.count && depth > 0 {
                    let c = chars[i]
                    if c == "(" { depth += 1; expr.append(c) }
                    else if c == ")" {
                        depth -= 1
                        if depth > 0 { expr.append(c) }
                    } else {
                        expr.append(c)
                    }
                    i += 1
                }
                var dummyDiag = [SimulatorDiagnostic]()
                let toks = SwiftLexer.tokenize(expr, file: "expr", diagnostics: &dummyDiag).filter { $0.kind != .eof }
                let val = evalExpr(toks, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController)
                out.append(val.asString)
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    // MARK: - Variable Storage Helpers

    private func resolveBindingKey(_ tokens: [SwiftTok], scopePrefix: String, bindingMap: [String: String]) -> String? {
        let clean = trimNewlines(tokens)
        if clean.count >= 2 && clean[0].kind == .op("$"), case .ident(let name) = clean[1].kind {
            if let mapped = bindingMap[name] { return mapped }
            return "\(scopePrefix).\(name)"
        }
        return nil
    }

    private func readVar(
        _ name: String,
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String],
        uikitController: SimUIKitControllerDecl?
    ) -> SimValue {
        if let local = locals[name] { return local }
        if let mapped = bindingMap[name], let val = stateStore[mapped] { return val }
        if let stateVal = stateStore["\(scopePrefix).\(name)"] { return stateVal }
        if let view, let computed = view.props.first(where: { $0.name == name && $0.computedBody != nil })?.computedBody {
            var fnLocals = locals
            let clean = trimNewlines(computed)
            if clean.contains(where: { $0.kind == .ident("return") || $0.kind == .ident("if") || $0.kind == .ident("let") }) {
                let flow = execStatements(clean, scopePrefix: scopePrefix, view: view, locals: &fnLocals, bindingMap: bindingMap, uikitController: nil)
                if let ret = flow.returnValue { return ret }
            }
            return evalExpr(clean, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil)
        }
        if let uikitVal = uikitPropValues[name] { return uikitVal }
        if let uikitController, let computed = uikitController.props.first(where: { $0.name == name && $0.computedBody != nil })?.computedBody {
            return evalExpr(computed, scopePrefix: "uikit", view: nil, locals: locals, bindingMap: [:], uikitController: uikitController)
        }
        return .null
    }

    private func writeVar(
        _ name: String,
        value: SimValue,
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: inout [String: SimValue],
        bindingMap: [String: String],
        uikitController: SimUIKitControllerDecl?
    ) {
        if let mapped = bindingMap[name] {
            stateStore[mapped] = value
            return
        }
        let stateKey = "\(scopePrefix).\(name)"
        if stateStore[stateKey] != nil || view?.props.contains(where: { $0.name == name && $0.isState }) == true {
            stateStore[stateKey] = value
            return
        }
        if uikitController != nil && (uikitPropValues[name] != nil || uikitController?.props.contains(where: { $0.name == name }) == true) {
            uikitPropValues[name] = value
            return
        }
        locals[name] = value
    }

    private func currentArray(
        _ name: String,
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String],
        uikitController: SimUIKitControllerDecl?
    ) -> [SimValue] {
        if case .array(let arr) = readVar(name, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: uikitController) {
            return arr
        }
        return []
    }

    // MARK: - Style & Parsing Utilities

    private func evalColor(
        _ tokens: [SwiftTok],
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String]
    ) -> SimColor? {
        let clean = trimNewlines(tokens)
        guard !clean.isEmpty else { return nil }

        // Check ternary expression producing color: `dark ? .black : .white`
        if let qIdx = findTopLevelOp(clean, ops: ["?"]),
           let cOff = findTopLevelOp(Array(clean[(qIdx + 1)...]), ops: [":"]) {
            let colon = qIdx + 1 + cOff
            let cond = evalExpr(Array(clean[..<qIdx]), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil).asBool
            let chosen = cond ? Array(clean[(qIdx + 1)..<colon]) : Array(clean[(colon + 1)...])
            return evalColor(chosen, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap)
        }

        // Check `.opacity(0.2)` suffix
        var base = clean
        var opacityOverride: Double?
        if let dotIdx = findLastTopLevelDot(clean), dotIdx + 2 < clean.count,
           case .ident("opacity") = clean[dotIdx + 1].kind, clean[dotIdx + 2].kind == .lParen {
            let rp = findMatching(clean, openIndex: dotIdx + 2, open: .lParen, close: .rParen)
            let val = evalExpr(Array(clean[(dotIdx + 3)..<rp]), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil).asDouble
            opacityOverride = val
            base = Array(clean[..<dotIdx])
        }

        var color: SimColor?
        if let name = dotName(base) {
            color = SimColor.named(name)
        } else if base.count >= 3, case .ident(let head) = base[0].kind,
                  (head == "Color" || head == "UIColor"), base[1].kind == .op("."),
                  case .ident(let name) = base[2].kind {
            color = SimColor.named(name)
        } else if base.count >= 3, case .ident(let head) = base[0].kind,
                  (head == "Color" || head == "UIColor"), base[1].kind == .lParen {
            let rp = findMatching(base, openIndex: 1, open: .lParen, close: .rParen)
            let args = parseCallArgs(Array(base[2..<rp]))
            func a(_ lbl: String) -> Double? {
                args.first(where: { $0.label == lbl }).map {
                    evalExpr($0.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil).asDouble
                }
            }
            if let r = a("red"), let g = a("green"), let b = a("blue") {
                color = SimColor(name: nil, red: r, green: g, blue: b, opacity: a("alpha") ?? a("opacity") ?? 1)
            } else if let w = a("white") {
                color = SimColor(name: nil, red: w, green: w, blue: w, opacity: a("alpha") ?? a("opacity") ?? 1)
            }
        }
        if let opacityOverride, let color {
            return color.withOpacity(opacityOverride)
        }
        return color
    }

    private func parseFont(
        _ tokens: [SwiftTok],
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String]
    ) -> SimFont? {
        let clean = trimNewlines(tokens)
        if let name = dotName(clean) {
            switch name {
            case "largeTitle": return .largeTitle
            case "title": return .title
            case "title2": return .title2
            case "title3": return .title3
            case "headline": return .headline
            case "subheadline": return .subheadline
            case "body": return .body
            case "callout": return .callout
            case "footnote": return .footnote
            case "caption": return .caption
            case "caption2": return .caption2
            default: break
            }
        }
        if let sysIdx = clean.firstIndex(where: { $0.kind == .ident("system") }),
           sysIdx + 1 < clean.count, clean[sysIdx + 1].kind == .lParen {
            let rp = findMatching(clean, openIndex: sysIdx + 1, open: .lParen, close: .rParen)
            let args = parseCallArgs(Array(clean[(sysIdx + 2)..<rp]))
            let size = args.first(where: { $0.label == "size" }).map {
                evalExpr($0.tokens, scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil).asDouble
            } ?? 16
            let weight = dotName(args.first(where: { $0.label == "weight" })?.tokens)
            let design = dotName(args.first(where: { $0.label == "design" })?.tokens)
            return .system(size: size, weight: weight, monospaced: design == "monospaced")
        }
        return nil
    }

    private func parseUIKitFont(_ tokens: [SwiftTok], locals: [String: SimValue], controller: SimUIKitControllerDecl) -> (size: Double, bold: Bool) {
        let bold = tokens.contains { $0.kind == .ident("boldSystemFont") || $0.kind == .ident("bold") || $0.kind == .ident("semibold") }
        if let lp = tokens.firstIndex(where: { $0.kind == .lParen }) {
            let rp = findMatching(tokens, openIndex: lp, open: .lParen, close: .rParen)
            let args = parseCallArgs(Array(tokens[(lp + 1)..<rp]))
            if let sizeArg = args.first(where: { $0.label == "ofSize" }) ?? args.first {
                let s = evalExpr(sizeArg.tokens, scopePrefix: "uikit", view: nil, locals: locals, bindingMap: [:], uikitController: controller).asDouble
                if s > 0 { return (s, bold) }
            }
        }
        return (17, bold)
    }

    private func extractUIImageSystemName(_ tokens: [SwiftTok]) -> String? {
        if let lp = tokens.firstIndex(where: { $0.kind == .lParen }) {
            let rp = findMatching(tokens, openIndex: lp, open: .lParen, close: .rParen)
            let args = parseCallArgs(Array(tokens[(lp + 1)..<rp]))
            if let arg = args.first(where: { $0.label == "systemName" }), case .string(let s) = arg.tokens.first?.kind {
                return s
            }
        }
        return nil
    }

    private func extractUIImageNamed(_ tokens: [SwiftTok]) -> String? {
        if let lp = tokens.firstIndex(where: { $0.kind == .lParen }) {
            let rp = findMatching(tokens, openIndex: lp, open: .lParen, close: .rParen)
            let args = parseCallArgs(Array(tokens[(lp + 1)..<rp]))
            if let arg = args.first(where: { $0.label == "named" }), case .string(let s) = arg.tokens.first?.kind {
                return s
            }
        }
        return nil
    }

    private func parseRangeBounds(
        _ tokens: [SwiftTok]?,
        scopePrefix: String,
        view: SimSwiftUIViewDecl?,
        locals: [String: SimValue],
        bindingMap: [String: String]
    ) -> (Double, Double)? {
        guard let tokens else { return nil }
        guard let opIdx = findTopLevelOp(tokens, ops: ["...", "..<"]) else { return nil }
        let l = evalExpr(Array(tokens[..<opIdx]), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil).asDouble
        let r = evalExpr(Array(tokens[(opIdx + 1)...]), scopePrefix: scopePrefix, view: view, locals: locals, bindingMap: bindingMap, uikitController: nil).asDouble
        return (l, r)
    }

    private func dotName(_ tokens: [SwiftTok]?) -> String? {
        guard let tokens else { return nil }
        let clean = trimNewlines(tokens)
        if clean.count == 2 && clean[0].kind == .op("."), case .ident(let s) = clean[1].kind {
            return s
        }
        if clean.count == 1, case .ident(let s) = clean[0].kind {
            return s
        }
        return nil
    }

    private func stripClosureBraces(_ tokens: [SwiftTok]) -> [SwiftTok] {
        let clean = trimNewlines(tokens)
        if clean.first?.kind == .lBrace && clean.last?.kind == .rBrace {
            return Array(clean.dropFirst().dropLast())
        }
        return clean
    }

    private func stripLeadingSelf(_ tokens: [SwiftTok]) -> [SwiftTok] {
        if tokens.count >= 2, case .ident("self") = tokens[0].kind, tokens[1].kind == .op(".") {
            return Array(tokens.dropFirst(2))
        }
        return tokens
    }

    private func firstTextIn(_ nodes: [SimViewNode]) -> String? {
        for node in nodes {
            if case .text(let s) = node.kind { return s }
            if case .label(let s, _) = node.kind { return s }
        }
        return nil
    }

    private func findNavigationTitle(in nodes: [SimViewNode]) -> String? {
        for node in nodes {
            if let t = node.style.navigationTitle { return t }
            switch node.kind {
            case .vStack(_, _, let c), .hStack(_, _, let c), .zStack(_, let c),
                 .scrollView(_, let c), .list(let c), .form(let c), .group(let c),
                 .section(_, _, let c):
                if let t = findNavigationTitle(in: c) { return t }
            default: break
            }
        }
        return nil
    }

    private func findStatementEnd(_ tokens: [SwiftTok], from start: Int) -> Int {
        var i = start
        var p = 0, b = 0, br = 0
        while i < tokens.count {
            let k = tokens[i].kind
            if k == .lParen { p += 1 }
            else if k == .rParen { p -= 1 }
            else if k == .lBracket { b += 1 }
            else if k == .rBracket { b -= 1 }
            else if k == .lBrace { br += 1 }
            else if k == .rBrace {
                if br == 0 { break }
                br -= 1
            } else if p == 0 && b == 0 && br == 0 && (k == .newline || k == .op(";") || k == .eof) {
                return i + 1
            }
            i += 1
        }
        return i
    }

    private func findTopLevelOp(_ tokens: [SwiftTok], ops: Set<String>) -> Int? {
        var p = 0, b = 0, br = 0
        for (idx, tok) in tokens.enumerated() {
            switch tok.kind {
            case .lParen: p += 1
            case .rParen: p -= 1
            case .lBracket: b += 1
            case .rBracket: b -= 1
            case .lBrace: br += 1
            case .rBrace: br -= 1
            case .op(let s) where p == 0 && b == 0 && br == 0 && ops.contains(s):
                return idx
            default: break
            }
        }
        return nil
    }

    private func findLastTopLevelBinaryOp(_ tokens: [SwiftTok], ops: [String]) -> Int? {
        let opSet = Set(ops)
        var p = 0, b = 0, br = 0
        var last: Int?
        for (idx, tok) in tokens.enumerated() {
            switch tok.kind {
            case .lParen: p += 1
            case .rParen: p -= 1
            case .lBracket: b += 1
            case .rBracket: b -= 1
            case .lBrace: br += 1
            case .rBrace: br -= 1
            case .op(let s) where p == 0 && b == 0 && br == 0 && opSet.contains(s):
                // Do not treat leading unary '-' as binary subtraction
                if idx > 0 {
                    let prev = tokens[idx - 1].kind
                    let prevIsOp: Bool
                    if case .op = prev { prevIsOp = true } else { prevIsOp = false }
                    if !prevIsOp && prev != .lParen && prev != .lBracket {
                        last = idx
                    }
                }
            default: break
            }
        }
        return last
    }

    private func findLastTopLevelDot(_ tokens: [SwiftTok]) -> Int? {
        var p = 0, b = 0, br = 0
        var last: Int?
        for (idx, tok) in tokens.enumerated() {
            switch tok.kind {
            case .lParen: p += 1
            case .rParen: p -= 1
            case .lBracket: b += 1
            case .rBracket: b -= 1
            case .lBrace: br += 1
            case .rBrace: br -= 1
            case .op(".") where p == 0 && b == 0 && br == 0 && idx > 0:
                last = idx
            default: break
            }
        }
        return last
    }

    private func trimNewlines(_ tokens: [SwiftTok]) -> [SwiftTok] {
        var s = 0
        var e = tokens.count
        while s < e && tokens[s].kind == .newline { s += 1 }
        while e > s && tokens[e - 1].kind == .newline { e -= 1 }
        return Array(tokens[s..<e])
    }

    private func addDiagnostic(_ severity: SimulatorDiagnostic.Severity, file: String, line: Int, message: String) {
        let diag = SimulatorDiagnostic(severity: severity, file: file, line: line, message: message)
        if !diagnostics.contains(diag) && diagnostics.count < 80 {
            diagnostics.append(diag)
        }
    }

    private func appendConsole(_ text: String) {
        if consoleLogs.count >= 200 { consoleLogs.removeFirst() }
        consoleLogs.append(String(text.prefix(1200)))
    }
}
