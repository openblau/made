import Foundation

/// Pilot holds the executable decision. Companions see only bounded labels and reply with an option index.
@MainActor
final class CompanionPromptCoordinator {
    static let shared = CompanionPromptCoordinator()
    private struct Entry {
        let prompt: CompanionInteractivePrompt
        let reply: @MainActor (Int) -> Bool
    }

    private var entries: [UUID: Entry] = [:]
    private var expiry: Task<Void, Never>?
    var onChange: ((CompanionInteractivePrompt?, UUID?) -> Void)?
    var pending: [CompanionInteractivePrompt] {
        entries.values.map(\.prompt).filter { $0.expiresAt > Date().timeIntervalSince1970 }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    @discardableResult
    func present(_ prompt: CompanionInteractivePrompt, reply: @escaping @MainActor (Int) -> Bool) -> Bool {
        let now = Date().timeIntervalSince1970
        guard prompt.isWithinBounds, prompt.expiresAt > now, prompt.expiresAt <= now + 3600,
              entries.count < 32, entries[prompt.id] == nil else { return false }
        entries[prompt.id] = Entry(prompt: prompt, reply: reply)
        onChange?(prompt, nil)
        scheduleExpiry()
        return true
    }

    @discardableResult
    func respond(id: UUID, option: Int) -> Bool {
        guard let entry = entries[id] else { return false }
        guard entry.prompt.expiresAt > Date().timeIntervalSince1970 else { dismiss(id); return false }
        guard entry.prompt.options.indices.contains(option) else { return false }
        // Take the entry synchronously before invoking user code. A reentrant, duplicate or late reply cannot win.
        entries.removeValue(forKey: id)
        let accepted = entry.reply(option)
        onChange?(nil, id)
        scheduleExpiry()
        return accepted
    }

    func dismiss(_ id: UUID) {
        guard entries.removeValue(forKey: id) != nil else { return }
        onChange?(nil, id)
        scheduleExpiry()
    }

    private func scheduleExpiry() {
        expiry?.cancel()
        guard let deadline = entries.values.map(\.prompt.expiresAt).min() else { expiry = nil; return }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, deadline - Date().timeIntervalSince1970))) } catch { return }
            guard let self else { return }
            let now = Date().timeIntervalSince1970
            for id in entries.compactMap({ $0.value.prompt.expiresAt <= now ? $0.key : nil }) {
                entries.removeValue(forKey: id)
                onChange?(nil, id)
            }
            scheduleExpiry()
        }
    }
}
