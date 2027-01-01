/// The primary session owns one pending read. It retains neither a credential
/// nor a snapshot of the connection that was active when the device unlocked.
@MainActor
final class RelayRestoreQueue {
    private var pending: (@MainActor () -> Void)?
    private var scheduled = false

    func request(busy: Bool, restore: @escaping @MainActor () -> Void) {
        if busy {
            pending = restore
        } else {
            // An idle foreground/manual read also satisfies an outstanding request.
            pending = nil
            restore()
        }
    }

    /// task = nil can be followed by more cleanup and a queued turn in the
    /// same defer. Check the current panes again on the next main actor turn.
    @discardableResult
    func resumeIfIdle(_ idle: @escaping @MainActor () -> Bool) -> Task<Void, Never>? {
        guard pending != nil, !scheduled, idle() else { return nil }
        scheduled = true
        return Task { @MainActor [weak self] in
            guard let self else { return }
            self.scheduled = false
            guard let restore = self.pending, idle() else { return }
            // Consume before applying. A failed read waits for a new request,
            // and removing a split during restoration must not schedule a loop.
            self.pending = nil
            restore()
        }
    }
}
