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

    mutating func grant(_ server: MCPServer) throws {
        guard server.enabled else { throw Failure("请先在 MCP 设置中启用该服务") }
        bindings[server.id] = server.endpoint.absoluteString
    }

    mutating func revoke(_ alias: String) { bindings.removeValue(forKey:alias) }

    func servers(defaults:UserDefaults = .standard) throws -> [MCPServer] {
        guard !bindings.isEmpty else { return [] }
        return try MCPRegistry.list(defaults:defaults).filter { permits($0) }
    }

    private func allowed(_ name:String, available:[MCPServer]) -> Bool {
        if name.hasPrefix("actions_") || name.hasPrefix("github_") { return github }
        if name.hasPrefix("web_") || name.hasPrefix("browser_") || name == "read_webpage" { return web }
        if name.hasPrefix("mcp_") { return !available.isEmpty }
        return true
    }

    static func filter(_ specs:[Object], botID:String, store:BotStore = .shared,
                       defaults:UserDefaults = .standard) throws -> [Object] {
        let access = try load(botID:botID,store:store)
        let available = try access.servers(defaults:defaults)
        return specs.filter { spec in
            guard let name = spec["name"] as? String else { return false }
            return access.allowed(name,available:available)
        }
    }

    /// Re-read at dispatch time. The last advertised schema may be stale.
    static func authorize(_ name:String, _ args:Object, botID:String, store:BotStore = .shared,
                          defaults:UserDefaults = .standard) throws {
        let access = try load(botID:botID,store:store)
        let available = name.hasPrefix("mcp_") ? try access.servers(defaults:defaults) : []
        guard access.allowed(name,available:available) else {
            throw Failure("此 Bot 未获该连接器权限，请在 Bot 设置中授权")
        }
        if name.hasPrefix("mcp_"), name != "mcp_list_servers" {
            guard let alias = args["server"] as? String, available.contains(where:{ $0.id == alias })
            else { throw Failure("此 Bot 未获该 MCP 服务权限") }
        }
    }

    static func runMCP(_ name:String, _ args:Object, botID:String,
                       review:@escaping (Review) async -> String?, store:BotStore = .shared,
                       defaults:UserDefaults = .standard) async throws -> String {
        try Task.checkCancellation()
        let servers = try load(botID:botID,store:store).servers(defaults:defaults)
        guard !servers.isEmpty else { throw Failure("此 Bot 没有已授权并启用的 MCP 服务") }
        // Restrict discovery as well as invocation. A different server registered
        // under a previously granted name never inherits its permission.
        return try await MCPTools.execute(name,args,servers:servers,review:review) { server in
            let current = try load(botID:botID,store:store).servers(defaults:defaults)
            guard current.contains(server) else { throw Failure("MCP 服务或授权已改变，操作已取消") }
            return try MCPClient(server:server,token:MCPVault.read(server.endpoint))
        }
    }
}
