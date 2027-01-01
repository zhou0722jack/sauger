import Foundation

/// One process-wide batch. Completion records a system decision (including a
/// refusal), never a reusable grant. Features still check live access at use.
@MainActor final class StartupPermissionSequence {
    enum Permission: String, CaseIterable {
        case microphone, speech, notifications, localNetwork

        var key: String { "sauger.startupPermission." + rawValue }
    }

    private let defaults: UserDefaults
    private let permissions: [Permission]
    private let interactive: @MainActor () async -> Bool
    private let needsPrompt: @MainActor (Permission) async -> Bool
    private let prompt: @MainActor (Permission) async -> Void
    private var attempted = Set<Permission>()
    private var batch: Task<Void,Never>?

    init(defaults: UserDefaults, pairing: Bool,
         interactive: @escaping @MainActor () async -> Bool,
         needsPrompt: @escaping @MainActor (Permission) async -> Bool,
         prompt: @escaping @MainActor (Permission) async -> Void) {
        self.defaults = defaults
        permissions = Permission.allCases.filter { pairing || $0 != .localNetwork }
        self.interactive = interactive
        self.needsPrompt = needsPrompt
        self.prompt = prompt
    }

    func prepare() async {
        if let batch { await batch.value; return }
        // The requesting view's task may be cancelled by the very first
        // system sheet. Keep the batch alive for other windows and callers.
        let task = Task {
            defer { batch = nil }
            await run()
        }
        batch = task
        await task.value
    }

    private func run() async {
        // Per-capability keys let an upgraded installation or a build newly
        // offering pairing request only the missing permissions.
        for item in permissions where !attempted.contains(item) && !defaults.bool(forKey:item.key) {
            guard await interactive() else { return }
            if await needsPrompt(item) {
                // Status lookup (especially notifications) can suspend.
                guard await interactive() else { return }
                attempted.insert(item)
                await prompt(item)
                // A system sheet dismissed by an interruption may leave an
                // unresolved status. Defer that item to the next launch,
                // never retry it on every activation or prevent other asks.
                if item != .localNetwork, await needsPrompt(item) { continue }
            }
            defaults.set(true,forKey:item.key)
        }
        // Short-press callers must not race the last system sheet.
        if !attempted.isEmpty { _ = await interactive() }
    }
}
