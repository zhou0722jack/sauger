import Foundation
import XCTest
@testable import SaugerCore

final class SettingsPresentationTests: XCTestCase {
    func testUnsavedModelDetectionRespectsNormalizationAndOptions() {
        let baseOptions = ModelOptions(effort: .high, limit: 128_000, autoCompact: true, threshold: 80)

        // Equivalent bare host vs normalized /v1/responses URL should NOT be flagged dirty.
        XCTAssertFalse(SettingsPresentation.hasUnsavedModelChanges(
            api: .responses,
            url: "https://relay.example",
            key: "",
            model: "gpt-5",
            customPatch: false,
            options: baseOptions,
            limitText: "128000",
            savedEndpoint: "https://relay.example/v1/responses",
            savedModel: "gpt-5",
            savedCustomPatch: false,
            savedOptions: baseOptions
        ))

        // Entering a new key marks dirty.
        XCTAssertTrue(SettingsPresentation.hasUnsavedModelChanges(
            api: .responses,
            url: "https://relay.example",
            key: "sk-new",
            model: "gpt-5",
            customPatch: false,
            options: baseOptions,
            limitText: "128000",
            savedEndpoint: "https://relay.example/v1/responses",
            savedModel: "gpt-5",
            savedCustomPatch: false,
            savedOptions: baseOptions
        ))

        // Changing context limit text or invalid limit text marks dirty.
        XCTAssertTrue(SettingsPresentation.hasUnsavedModelChanges(
            api: .responses,
            url: "https://relay.example",
            key: "",
            model: "gpt-5",
            customPatch: false,
            options: baseOptions,
            limitText: "200000",
            savedEndpoint: "https://relay.example/v1/responses",
            savedModel: "gpt-5",
            savedCustomPatch: false,
            savedOptions: baseOptions
        ))
        XCTAssertTrue(SettingsPresentation.hasUnsavedModelChanges(
            api: .responses,
            url: "https://relay.example",
            key: "",
            model: "gpt-5",
            customPatch: false,
            options: baseOptions,
            limitText: "bad",
            savedEndpoint: "https://relay.example/v1/responses",
            savedModel: "gpt-5",
            savedCustomPatch: false,
            savedOptions: baseOptions
        ))

        // Anthropic ignores effort and customPatch differences.
        let anthropicDraft = ModelOptions(effort: .high, limit: 200_000, autoCompact: true, threshold: 80)
        let anthropicSaved = ModelOptions(effort: .automatic, limit: 200_000, autoCompact: true, threshold: 80)
        XCTAssertFalse(SettingsPresentation.hasUnsavedModelChanges(
            api: .anthropic,
            url: "https://claude.example/v1/messages",
            key: "",
            model: "claude-sonnet",
            customPatch: true,
            options: anthropicDraft,
            limitText: "200000",
            savedEndpoint: "https://claude.example/v1/messages",
            savedModel: "claude-sonnet",
            savedCustomPatch: false,
            savedOptions: anthropicSaved
        ))
    }

    func testConnectionOverviewStatesAndFormatting() {
        let empty = SettingsPresentation.connectionOverview(
            api: .responses,
            url: "",
            key: "",
            model: "",
            customPatch: false,
            options: ModelOptions(),
            limitText: "128000",
            savedEndpoint: "",
            savedModel: "",
            savedCustomPatch: false,
            savedOptions: ModelOptions()
        )
        XCTAssertEqual(empty.state, .unconfigured)
        XCTAssertEqual(empty.state.badgeTitle, "未配置")
        XCTAssertEqual(empty.modelTitle, "未配置模型")
        XCTAssertEqual(empty.hostSummary, "尚未设置中转站")
        XCTAssertEqual(empty.contextSummary, "128K · 80% 自动压缩")

        let configuredOptions = ModelOptions(effort: .xhigh, limit: 1_000_000, autoCompact: false, threshold: 80)
        let configured = SettingsPresentation.connectionOverview(
            api: .responses,
            url: "https://relay.example/v1/responses",
            key: "",
            model: "gemini-4",
            customPatch: false,
            options: configuredOptions,
            limitText: "1000000",
            savedEndpoint: "https://relay.example/v1/responses",
            savedModel: "gemini-4",
            savedCustomPatch: false,
            savedOptions: configuredOptions
        )
        XCTAssertEqual(configured.state, .configured)
        XCTAssertEqual(configured.modelTitle, "gemini-4")
        XCTAssertEqual(configured.protocolShortTitle, "Responses")
        XCTAssertEqual(configured.hostSummary, "relay.example")
        XCTAssertEqual(configured.contextSummary, "思考 极高 · 1M · 手动压缩")

        let unsaved = SettingsPresentation.connectionOverview(
            api: .chat,
            url: "https://relay.example/v1/chat/completions",
            key: "",
            model: "gpt-4o",
            customPatch: false,
            options: ModelOptions(),
            limitText: "128000",
            savedEndpoint: "https://relay.example/v1/responses",
            savedModel: "gemini-4",
            savedCustomPatch: false,
            savedOptions: configuredOptions
        )
        XCTAssertEqual(unsaved.state, .unsaved)
        XCTAssertEqual(unsaved.state.badgeTitle, "未保存")
        XCTAssertEqual(unsaved.protocolShortTitle, "Chat")
    }

    func testSubSectionSummariesAndContextHelpers() {
        XCTAssertEqual(SettingsPresentation.compactTriggerTokens(limitText: "128000", threshold: 80), 102_400)
        XCTAssertNil(SettingsPresentation.compactTriggerTokens(limitText: "500", threshold: 80))
        XCTAssertNil(SettingsPresentation.compactTriggerTokens(limitText: "128000", threshold: 40))

        XCTAssertEqual(SettingsPresentation.gitIdentitySummary(name: "", email: ""), "未配置")
        XCTAssertEqual(SettingsPresentation.gitIdentitySummary(name: "Alex", email: "alex@example.com"), "Alex · alex@example.com")
        XCTAssertTrue(SettingsPresentation.hasUnsavedGitIdentity(draftName: "Alex", draftEmail: "a@b.c", savedName: "", savedEmail: ""))
        XCTAssertFalse(SettingsPresentation.hasUnsavedGitIdentity(draftName: " Alex ", draftEmail: "a@b.c", savedName: "Alex", savedEmail: "a@b.c"))

        XCTAssertEqual(SettingsPresentation.advancedConnectionSummary(api: .responses, customPatch: true, hasSavedKey: true), "自由格式补丁 · 已存密钥")
        XCTAssertEqual(SettingsPresentation.advancedConnectionSummary(api: .anthropic, customPatch: true, hasSavedKey: false), "补丁格式与密钥管理")

        XCTAssertEqual(
            SettingsPresentation.agentToolsSummary(projectName: "Demo", webProvider: .wiki, mcpEnabledCount: 2, mcpTotalCount: 3),
            "项目 Demo · 维基百科 · MCP 2/3"
        )
        XCTAssertEqual(
            SettingsPresentation.agentToolsSummary(projectName: nil, webProvider: .brave, mcpEnabledCount: 0, mcpTotalCount: 0),
            "未选项目 · Brave Search · MCP 未添加"
        )

        XCTAssertEqual(SettingsPresentation.githubStatusSummary(login: nil), "未登录")
        XCTAssertEqual(SettingsPresentation.githubStatusSummary(login: "octocat"), "@octocat")
        XCTAssertEqual(SettingsPresentation.relayProfilesSummary(count: 0), "添加或切换")
        XCTAssertEqual(SettingsPresentation.relayProfilesSummary(count: 4), "4 个配置")
    }

    func testResponsiveHorizontalMarginsForNarrowAndIPadWidths() {
        XCTAssertNil(SettingsPresentation.horizontalContentMargin(forWidth: 320))
        XCTAssertNil(SettingsPresentation.horizontalContentMargin(forWidth: 390))
        XCTAssertNil(SettingsPresentation.horizontalContentMargin(forWidth: 430))
        XCTAssertNil(SettingsPresentation.horizontalContentMargin(forWidth: 740))

        XCTAssertEqual(SettingsPresentation.horizontalContentMargin(forWidth: 744), 22)
        XCTAssertEqual(SettingsPresentation.horizontalContentMargin(forWidth: 820), 60)
        XCTAssertEqual(SettingsPresentation.horizontalContentMargin(forWidth: 1024), 162)
        XCTAssertEqual(SettingsPresentation.horizontalContentMargin(forWidth: 1366), 333)
    }
}
