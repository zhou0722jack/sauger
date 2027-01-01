import Foundation
import XCTest
@testable import SaugerCore

final class SettingsPresentationTests: XCTestCase {
    private func withCatalog(_ body: (UserDefaults, URL) throws -> Void) throws {
        let suite = "sauger.settings." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let address = try Connection.resolve("https://relay.invalid/a/v1")
        try ModelOptions(effort: .high, limit: 96_000).save(address, "shared", defaults: defaults)
        try body(defaults, address)
    }

    private func state(_ draft: SettingsModelDraft, baseline: ModelOptions, savedKey: Bool = true,
                       locked: Bool = false, enteredKey: String = "") -> SettingsConnectionState {
        SettingsPresentation.connectionOverview(
            api: .responses, url: "https://relay.invalid/a/v1", key: enteredKey, model: "shared",
            customPatch: false, options: draft.options, limitText: draft.limitText,
            savedEndpoint: "https://relay.invalid/a/v1/responses", savedModel: "shared",
            savedCustomPatch: false, savedOptions: baseline, hasSavedKey: savedKey, keyReadFailed: locked
        ).state
    }

    func testFirstOpenWithCachedCapabilitiesAndCredentialTransitions() throws {
        try withCatalog { db, address in
            func baseline() -> ModelOptions {
                SettingsModelDraft.resolved(address, model: "shared", defaults: db)
            }
            for (size, effort) in [(96_000, ReasoningEffort.high), (4096, .low)] {
                try ModelCatalog.save([ModelInfo(id: "shared", context: size, efforts: [effort])],
                                      for: address, defaults: db)
                var draft = SettingsModelDraft()
                draft.refresh(baseline())
                XCTAssertEqual(draft.limitText, String(size))
                XCTAssertEqual(draft.options.reportedLimit, size)
                XCTAssertEqual(draft.options.effort, size == 4096 ? .automatic : .high)
                XCTAssertEqual(state(draft, baseline: baseline()), .configured)
                XCTAssertEqual(state(draft, baseline: baseline(), savedKey: false, locked: true), .keyUnavailable)
                XCTAssertEqual(state(draft, baseline: baseline()), .configured)
                ModelCatalog.clear(address, defaults: db)
                draft.refresh(baseline())
                XCTAssertEqual(state(draft, baseline: baseline(), savedKey: false), .missingKey)
                XCTAssertEqual(draft.limitText, "96000")
                XCTAssertEqual(draft.options.effort, .high)
                XCTAssertNil(draft.options.reportedLimit)
                XCTAssertEqual(state(draft, baseline: baseline(), enteredKey: "test-replacement"), .unsaved)
                XCTAssertEqual(state(draft, baseline: baseline()), .configured)
            }
        }
    }

    func testCapabilitiesAreScopedByExactAddressModelAndLookupCredential() throws {
        try withCatalog { db, a in
            let b = try Connection.resolve("https://relay.invalid/b/v1")
            let other = try Connection.resolve("https://relay.invalid/a/v1/messages")
            let lookup = [ModelInfo(id: "shared", context: 8192, efforts: [.low])]
            try ModelCatalog.save([ModelInfo(id: "shared", context: 4096, efforts: [.low]),
                                   ModelInfo(id: "second", context: 16_384, efforts: nil)], for: a, defaults: db)
            try ModelCatalog.save([ModelInfo(id: "shared", context: 32_768, efforts: [.high])], for: b, defaults: db)
            func value(_ url: URL, _ model: String = "shared", saved: Bool = true) -> ModelOptions {
                SettingsModelDraft.resolved(url, model: model, usingSavedKey: saved, fetchedAt: a,
                                            fetched: lookup, defaults: db)
            }
            XCTAssertEqual(value(a, " shared ").limit, 4096)
            XCTAssertEqual(value(a, "second").limit, 16_384)
            XCTAssertEqual(value(b).limit, 32_768)
            XCTAssertNil(value(other).reportedLimit)
            XCTAssertEqual(value(a, saved: false).limit, 8192)
            XCTAssertNil(value(b, saved: false).reportedLimit)
            XCTAssertNil(value(a, "second", saved: false).reportedLimit)
            XCTAssertEqual(value(a).limit, 4096)
        }
    }

    func testRefreshingOrRevokingRetainsEditsUntilCancelled() throws {
        try withCatalog { db, address in
            let stored = SettingsModelDraft.resolved(address, model: "shared", defaults: db)
            var draft = SettingsModelDraft(stored)
            draft.options.autoCompact = false
            draft.options.threshold = 65
            draft.options.effort = .medium
            draft.limitText = "23456"
            try ModelCatalog.save([ModelInfo(id: "shared", context: 4096, efforts: [.low])],
                                  for: address, defaults: db)
            let restricted = SettingsModelDraft.resolved(address, model: "shared", defaults: db)
            draft.refresh(restricted)
            XCTAssertEqual(draft.limitText, "23456")
            XCTAssertEqual(draft.options.reportedLimit, 4096)
            XCTAssertEqual(draft.options.effort, .medium)
            XCTAssertFalse(draft.options.autoCompact)
            XCTAssertEqual(draft.options.threshold, 65)
            XCTAssertEqual(state(draft, baseline: restricted, locked: true), .unsaved)
            draft.limitText = ""
            ModelCatalog.clear(address, defaults: db)
            draft.refresh(stored)
            XCTAssertEqual(draft.limitText, "")
            XCTAssertEqual(state(draft, baseline: stored, savedKey: false), .unsaved)
            draft = SettingsModelDraft(stored)
            XCTAssertEqual(state(draft, baseline: stored, savedKey: false), .missingKey)
            draft.options.threshold = 70
            draft.refresh(restricted)
            XCTAssertEqual(draft.limitText, "4096")
            XCTAssertEqual(draft.options.threshold, 70)
            draft.options.threshold = restricted.threshold
            XCTAssertEqual(state(draft, baseline: restricted), .configured)
        }
    }

    func testCapabilityMetadataAloneIsNeverAnEdit() {
        let stored = ModelOptions(effort: .high, limit: 96_000)
        var draft = SettingsModelDraft(stored)
        draft.options.reportedLimit = 96_000
        draft.options.supported = [.high, .low]
        XCTAssertEqual(state(draft, baseline: stored), .configured)
        XCTAssertEqual(state(draft, baseline: stored, savedKey: false), .missingKey)
        draft.options.effort = .low
        XCTAssertEqual(state(draft, baseline: stored), .unsaved)
    }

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
            savedOptions: ModelOptions(), hasSavedKey: false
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
            savedOptions: configuredOptions, hasSavedKey: true
        )
        XCTAssertEqual(configured.state, .configured)
        XCTAssertEqual(configured.state.badgeTitle, "已保存")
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
            savedOptions: configuredOptions, hasSavedKey: false
        )
        XCTAssertEqual(unsaved.state, .unsaved)
        XCTAssertEqual(unsaved.state.badgeTitle, "未保存")
        XCTAssertEqual(unsaved.protocolShortTitle, "Chat")
    }

    func testCredentialStateDoesNotClaimNetworkConnectivity() {
        let endpoint = "https://example.invalid/a/v1/responses"
        func state(_ available: Bool, failed: Bool = false, key: String = "") -> SettingsConnectionState {
            SettingsPresentation.connectionOverview(
                api: .responses, url: endpoint, key: key, model: "shared", customPatch: false,
                options: ModelOptions(), limitText: "128000", savedEndpoint: endpoint,
                savedModel: "shared", savedCustomPatch: false, savedOptions: ModelOptions(),
                hasSavedKey: available, keyReadFailed: failed
            ).state
        }
        XCTAssertEqual(state(false), .missingKey)
        XCTAssertEqual(state(false).badgeTitle, "缺少密钥")
        XCTAssertEqual(state(false, failed: true), .keyUnavailable)
        XCTAssertEqual(state(true, failed: true).badgeTitle, "密钥不可读")
        XCTAssertEqual(state(false, key: "fixture-replacement"), .unsaved)
        XCTAssertEqual(state(true).badgeTitle, "已保存")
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
