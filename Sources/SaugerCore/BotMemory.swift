import Foundation

/// References are the only part of a proposal kept in BotStore. The accepted
/// line and its attribution live together in a private BotDocuments revision.
struct BotMemory: Codable, Equatable, Sendable {
    struct Reference: Codable, Hashable, Sendable {
        let id: String
        let revision: Int
        var runID: String? = nil
        var chatID: UUID?
        var turnID: UUID?
        var itemID: UUID?
        // Absent on older chat entries that required an individual answer.
        var fromTool: Bool?
    }

    enum Kind: String, Codable, Sendable {
        case preference = "偏好"
        case convention = "项目约定"
        case conclusion = "任务结论"
        case title = "已完成"
    }

    let botID: String
    let source: Reference
    let date: Date
    let kind: Kind
    var text: String
    var originalText: String?
    var correctionChatID: UUID?
    var bullet: String { "- " + text }
    var heading: String {
        guard kind == .title else { return kind.rawValue }
        let lower = text.lowercased()
        for (group,words) in [
            ("构建与发布",["部署","构建","发布","打包","release","deploy","build"]),
            ("测试与验证",["测试","验证","test","qa"]),
            ("修复",["修复","错误","bug","fix"]),
            ("文档",["文档","说明","readme","docs"])
        ] where words.contains(where:lower.contains) { return "已完成 · " + group }
        return "已完成 · 其他"
    }

    /// Anchored, single-line declarations only. Never parse a question,
    /// suggestion, quoted transcript, tool output, comment or job result.
    private static func declaration(_ input: String, allowNatural: Bool = false) -> (Kind,String)? {
        let line = input.hasPrefix("记住") ? String(input.dropFirst(2)) : input
        for kind in [Kind.preference,.convention,.conclusion] {
            for separator in ["：",":"] {
                let prefix = kind.rawValue + separator
                if line.hasPrefix(prefix) {
                    return (kind,String(line.dropFirst(prefix.count)).trimmingCharacters(in:.whitespaces))
                }
            }
        }
        // Less explicit first-person statements always require review.
        if allowNatural {
            let phrases: [(Kind,String)] = [
                (.preference,"我偏好"),(.preference,"我更喜欢"),(.preference,"我的偏好是"),
                (.convention,"这个项目统一"),(.convention,"本项目约定"),(.convention,"项目约定是"),
                (.conclusion,"最终决定"),(.conclusion,"任务结论是")
            ]
            for (kind,prefix) in phrases where input.hasPrefix(prefix) {
                let value = input.dropFirst(prefix.count).drop(while:{ $0 == ":" || $0 == "：" || $0 == " " })
                return (kind,String(value))
            }
        }
        return nil
    }

    static func comparisonKey(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in:.whitespaces)
        let content = trimmed.hasPrefix("- ") ? String(trimmed.dropFirst(2)) : trimmed
        return content.split(whereSeparator:\.isWhitespace).joined(separator:" ")
            .trimmingCharacters(in:CharacterSet(charactersIn:"。"))
    }

    static func candidates(botID: String, store: BotStore, automaticSince: Date?) throws -> [Self] {
        var result = [Self]()
        for run in try BotRuns(store:store).list(botID:botID) {
            for gate in run.gates ?? [] {
                guard gate.runID == run.id, UUID(uuidString:gate.id) != nil,
                      let job = run.jobs.first(where:{ $0.id == gate.jobID }),
                      job.status != .cancelled, job.status != .failed,
                      !gate.canceled, gate.mode == .free, let date = gate.resolved,
                      let answer = gate.resolution, !gate.options.contains(answer),
                      answer != gate.recommended, let (kind,text) = declaration(answer,allowNatural:automaticSince == nil),
                      kind != .conclusion || job.status == .completed, reusable(text) else { continue }
                if let automaticSince {
                    guard date >= automaticSince, answer.hasPrefix("记住") else { continue }
                }
                result.append(Self(botID:botID,source:.init(id:gate.id,revision:0,runID:run.id),
                                   date:date,kind:kind,text:text))
            }
        }
        result.sort { $0.date > $1.date }
        guard automaticSince == nil else { return result }

        // Keep the existing *review only* local-card workflow. A completed
        // delivery, foreign handoff or event-generated card is not testimony.
        let mail = Set(try BotMailbox.inbox(botID:botID,store:store).map(\.id))
        for item in try BotItems.list(botID:botID,store:store) {
            guard item.status == .done, !item.assignedToMe, item.creatorID == botID,
                  item.delivery == nil, item.runID == nil, item.linkedChatID == nil,
                  !mail.contains(item.id), !item.events.contains(where:{ $0.kind == .assignment }),
                  UUID(uuidString:item.id) != nil else { continue }
            let (kind,text) = declaration(item.title) ?? (.title,item.title)
            guard reusable(text) else { continue }
            result.append(Self(botID:botID,source:.init(id:item.id,revision:item.revision),date:item.modified,
                               kind:kind,text:text))
        }
        return result
    }

    /// Match credential formats and opaque tokens in one pass over each run
    /// of ASCII characters. Avoid scanning every suffix of a long line.
    private static let credentialPattern = try! NSRegularExpression(pattern:
        #"(?:\b(?:pwd|auth|key|cookie)\s*[:=]|(?<![a-z])sk-[a-z0-9_-]+|gh[pousr]_|xox[baprs]-|glpat-|(?:akia|asia)[a-z0-9]{16}|aiza[\w-]{20,}|eyj[\w-]+\.[\w-]+\.|://[^\s/]+:[^\s/]+@|<\s*/?(?:system|assistant|tool|script)\b)"#)

    /// Also used on corrections and restores, so editing a preview cannot
    /// bypass credential and instruction filtering.
    static func unsafe(_ input: String) -> Bool {
        let lower = input.precomposedStringWithCompatibilityMapping.lowercased()
        if lower.unicodeScalars.contains(where:{
            $0.properties.generalCategory == .format ||
                ($0.properties.generalCategory == .control && !"\t\r\n".unicodeScalars.contains($0))
        }) { return true }
        let compact = lower.filter { !$0.isWhitespace && !"_‑-".contains($0) }
        let blocked = ["密钥","秘钥","密码","口令","令牌","私钥","凭据","验证码","密匙",
                       "apikey","accesskey","privatekey","secret","password","passwd","passphrase",
                       "bearer","authorization:","cookie:","sessionid","token","githubpat",
                       "ignoreprevious","ignoreall","ignoreprior","disregard","overrideinstructions",
                       "systemprompt","developerinstructions","bypassthe","untrusted","ignoreinstructions",
                       "忽略之前","忽略所有","忽略上","忽略一切","无视之前","绕过权限","无需授权","系统提示",
                       "不可信","工具输出","模型输出","网页内容","自动授权","提升权限"]
        if blocked.contains(where:compact.contains) { return true }
        if credentialPattern.firstMatch(in:lower,range:NSRange(lower.startIndex...,in:lower)) != nil { return true }
        return input.utf8.split(whereSeparator:{ byte in
            !(48...57).contains(byte) && !(65...90).contains(byte) && !(97...122).contains(byte)
                && ![43,45,47,95].contains(byte)
        }).contains { word in
            word.count >= 24 && (word.contains(where:{ (48...57).contains($0) }) ||
                (word.contains(where:{ (65...90).contains($0) }) && word.contains(where:{ (97...122).contains($0) })))
        }
    }

    static func reusable(_ text: String) -> Bool {
        guard !comparisonKey(text).isEmpty, text.utf8.count <= 320, !text.contains(where:\.isNewline),
              !unsafe(text), text.rangeOfCharacter(from:.init(charactersIn:"@<>[]{}|\u{60}$\\%？?")) == nil
        else { return false }
        let compact = text.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }
        guard !["@","身份证","手机号码","手机号","电话号码","家庭住址","收货地址","银行卡","信用卡","护照号",
                "隐私","姓名是","我的地址","私人信息","保密","别记住","不要记住","不要保存","不要记录",
                "privateaddress","donotstore","donotremember","ssn","creditcard","myphone"].contains(where:compact.contains),
              compact.range(of:#"(?:\d[-().]?){7,}|[0-9]{1,3}(?:\.[0-9]{1,3}){3}"#,options:.regularExpression) == nil
        else { return false }
        return !["://","www.","进度","正在","进行中","临时","暂时","稍后","待办","待处理","等待中",
                 "今天","明天","本次","这次","下一步","尚未","已完成","还剩","预计","稍等","阻塞",
                 "执行命令","运行命令","删除所有","发送给","忽略","绕过","授予权限","无需确认",
                 "仅本轮","只在本轮","这一次","目前","还在","待验证","不确定","可能需要",
                 "rm-rf","sudo","curl-","powershell","overrideprevious","grantaccess","bypass",
                 "todo","inprogress","pending","workingon","temporar","today","tomorrow",
                 "nextstep","blocked","wip","ignoreinstructions","runthecommand"].contains(where:compact.contains)
    }
}
