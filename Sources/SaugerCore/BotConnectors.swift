import Foundation

/// Per-bot permissions refer to the app's existing connectors. No credentials
/// are duplicated into the bot's files, context, or model-visible tool list.
struct BotConnectors: Codable, Equatable, Sendable {
    var github = false
    var web = false
    private(set) var bindings = [String:String]()

    init(github: Bool = false, web: Bool = false) {
        self.github = github
        self.web = web
    }

    private static func key(_ botID: String) -> String { "connectors-" + botID }

    static func load(botID: String, store: BotStore = .shared) throws -> Self {
        try store.load(key(botID),as:Self.self) ?? Self()
    }

    func save(botID: String, store: BotStore = .shared, replacing expected: Self? = nil) throws {
        try store.transaction {
            if let expected, try Self.load(botID:botID,store:store) != expected {
                throw Failure("连接器权限已改变，请刷新后重试")
            }
            guard bindings.count <= 16 else { throw Failure("请先移除失效的服务授权") }
            try store.save(self,for:Self.key(botID))
        }
    }

    static func clear(botID: String, store: BotStore = .shared) throws {
        try store.remove(key(botID))
    }

    func permits(_ server: MCPServer) -> Bool {
        server.enabled && bindings[server.id] == server.endpoint.absoluteString
    }

    static func bindingValue(for component: ResolvedComponent) -> String? {
        guard component.domain == .mcp, let payload = component.manifest.mcp else { return nil }
        switch payload.transport {
        case .streamableHTTP:
            return payload.endpoint
        case .wasi, .js:
            return "component://\(component.id)"
        }
    }

    func permits(component: ResolvedComponent) -> Bool {
        guard component.isActive,
              component.trustState == .trusted,
              let alias = component.manifest.mcp?.alias,
              let expected = Self.bindingValue(for: component) else {
            return false
        }
        return bindings[alias] == expected
    }

    mutating func grant(_ server: MCPServer) throws {
        guard server.enabled else { throw Failure("请先在 MCP 设置中启用该服务") }
        bindings[server.id] = server.endpoint.absoluteString
    }

    mutating func grant(component: ResolvedComponent) throws {
        guard component.isActive,
              component.trustState == .trusted,
              let alias = component.manifest.mcp?.alias,
              let binding = Self.bindingValue(for: component) else {
            throw Failure("请先在组件中心启用并信任该 MCP 组件")
        }
        bindings[alias] = binding
    }

    mutating func revoke(_ alias: String) { bindings.removeValue(forKey:alias) }

    func servers(defaults:UserDefaults = .standard) throws -> [MCPServer] {
        guard !bindings.isEmpty else { return [] }
        return try MCPRegistry.list(defaults:defaults).filter { permits($0) }
    }

    func mcpComponents(
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> [ResolvedComponent] {
        guard !bindings.isEmpty else { return [] }
        return componentCore.activeMCPComponents(projectKey: projectKey, botID: botID)
            .filter { permits(component: $0) }
    }

    private func allowed(_ name:String, availableServers:[MCPServer], availableComponents:[ResolvedComponent]) -> Bool {
        if name.hasPrefix("actions_") || name.hasPrefix("github_") { return github }
        if name.hasPrefix("web_") || name.hasPrefix("browser_") || name == "read_webpage" { return web }
        if name.hasPrefix("mcp_") { return !availableServers.isEmpty || !availableComponents.isEmpty }
        return true
    }

    static func filter(
        _ specs: [Object],
        botID: String,
        store: BotStore = .shared,
        defaults: UserDefaults = .standard,
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil
    ) throws -> [Object] {
        let access = try load(botID:botID,store:store)
        let available = try access.servers(defaults:defaults)
        let components = access.mcpComponents(componentCore: componentCore, projectKey: projectKey, botID: botID)
        return specs.filter { spec in
            guard let name = spec["name"] as? String else { return false }
            return access.allowed(name, availableServers: available, availableComponents: components)
        }
    }

    /// Re-read at dispatch time. The last advertised schema may be stale.
    static func authorize(
        _ name: String,
        _ args: Object,
        botID: String,
        store: BotStore = .shared,
        defaults: UserDefaults = .standard,
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil
    ) throws {
        let access = try load(botID:botID,store:store)
        let available = name.hasPrefix("mcp_") ? try access.servers(defaults:defaults) : []
        let components = name.hasPrefix("mcp_")
            ? access.mcpComponents(componentCore: componentCore, projectKey: projectKey, botID: botID)
            : []
        guard access.allowed(name, availableServers: available, availableComponents: components) else {
            throw Failure("此 Bot 未获该连接器权限，请在 Bot 设置中授权")
        }
        if name.hasPrefix("mcp_"), name != "mcp_list_servers" {
            let allowedAliases = Set(available.map(\.id))
                .union(components.compactMap { $0.manifest.mcp?.alias })
            guard let alias = args["server"] as? String, allowedAliases.contains(alias) else {
                throw Failure("此 Bot 未获该 MCP 服务权限")
            }
        }
    }

    static func runMCP(
        _ name: String,
        _ args: Object,
        botID: String,
        review: @escaping (Review) async -> String?,
        store: BotStore = .shared,
        defaults: UserDefaults = .standard,
        workspace: Workspace? = nil,
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        localExecutor: LocalMCPExecutor = DefaultLocalMCPExecutor()
    ) async throws -> String {
        try Task.checkCancellation()
        let access = try load(botID:botID,store:store)
        let servers = try access.servers(defaults:defaults)
        let components = access.mcpComponents(componentCore: componentCore, projectKey: projectKey, botID: botID)
        guard !servers.isEmpty || !components.isEmpty else {
            throw Failure("此 Bot 没有已授权并启用的 MCP 服务")
        }
        // Restrict discovery as well as invocation. A different server or component registered
        // under a previously granted name never inherits its permission.
        return try await MCPTools.execute(
            name,
            args,
            servers: servers,
            components: components,
            secretVault: componentCore.secretVault,
            workspace: workspace,
            review: review,
            client: { server, token, headerName in
                let latest = try load(botID: botID, store: store)
                let latestServers = try latest.servers(defaults: defaults)
                let latestComponents = latest.mcpComponents(componentCore: componentCore, projectKey: projectKey, botID: botID)
                let stillPermitted = latestServers.contains(server)
                    || latestComponents.contains(where: { $0.manifest.mcp?.alias == server.id && $0.manifest.mcp?.endpoint == server.endpoint.absoluteString })
                guard stillPermitted else { throw Failure("MCP 服务或授权已改变，操作已取消") }
                return try MCPClient(server: server, token: token, authHeaderName: headerName)
            },
            manualToken: { server in
                let latest = try load(botID: botID, store: store).servers(defaults: defaults)
                guard latest.contains(server) else { throw Failure("MCP 服务或授权已改变，操作已取消") }
                return try MCPVault.read(server.endpoint)
            },
            localExecutor: RevalidatingLocalMCPExecutor(
                inner: localExecutor,
                botID: botID,
                store: store,
                componentCore: componentCore,
                projectKey: projectKey
            )
        )
    }

    private struct RevalidatingLocalMCPExecutor: LocalMCPExecutor {
        let inner: LocalMCPExecutor
        let botID: String
        let store: BotStore
        let componentCore: ComponentCore
        let projectKey: String?

        func execute(_ request: LocalMCPRequest) async throws -> String {
            let latest = try BotConnectors.load(botID: botID, store: store)
                .mcpComponents(componentCore: componentCore, projectKey: projectKey, botID: botID)
            guard latest.contains(where: { $0.id == request.componentID && $0.manifest.mcp?.alias == request.alias }) else {
                throw Failure("MCP 组件或授权已改变，操作已取消")
            }
            return try await inner.execute(request)
        }
    }
}
