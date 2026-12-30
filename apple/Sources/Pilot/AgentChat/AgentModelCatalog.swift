import Foundation

/// The models each agent last advertised, and the user's favorite models
/// across agents, in `UserDefaults`.
///
/// A snapshot is written when a session or background discovery advertises
/// its configuration, so the
/// model picker can list another provider's models without launching it. It
/// is a cache of what the agent itself advertised, never a hard-coded list:
/// selecting a cached model still goes through the agent, which may refuse.
/// Stored data is untrusted on read: oversized or corrupt values are ignored
/// and every field is re-bounded.
struct AgentModelCatalog {
    struct Entry: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var detail: String?
        var group: String?
    }

    struct Snapshot: Codable, Equatable, Sendable {
        var models: [Entry]
        var currentModelID: String?
        /// The thought-level option's name, for display normalization.
        var thoughtLevelName: String?
        var thoughtLevels: [Entry]
        var currentThoughtLevelID: String?
    }

    struct Favorite: Equatable, Hashable, Sendable {
        var agent: ChatAgent
        var modelID: String
    }

    /// A favorite with the name and description its agent last advertised;
    /// `name` falls back to the sanitized model ID when the agent's snapshot lacks it.
    struct FavoriteEntry: Equatable, Sendable {
        var favorite: Favorite
        var name: String
        var detail: String?
    }

    static let maximumModels = 200
    static let maximumThoughtLevels = 32
    static let maximumEncodedBytes = 64 * 1_024
    static let maximumFavorites = 50
    static let favoritesKey = "agentChat.favoriteModels"

    private struct SnapshotCacheKey: Hashable {
        let defaultsID: ObjectIdentifier
        let agent: ChatAgent
    }

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var snapshotCache: [SnapshotCacheKey: (data: Data, snapshot: Snapshot?)] = [:]
    private nonisolated(unsafe) static var favoritesCache: [ObjectIdentifier: (raw: [[String: String]], favorites: [Favorite])] = [:]

    static func snapshotKey(for agent: ChatAgent) -> String { "agentChat.modelCatalog.\(agent.rawValue)" }

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - Snapshots

    func snapshot(for agent: ChatAgent) -> Snapshot? {
        let key = Self.snapshotKey(for: agent)
        guard let data = defaults.data(forKey: key), data.count <= Self.maximumEncodedBytes else { return nil }
        let cacheKey = SnapshotCacheKey(defaultsID: ObjectIdentifier(defaults), agent: agent)
        Self.cacheLock.lock()
        if let cached = Self.snapshotCache[cacheKey], cached.data == data {
            Self.cacheLock.unlock()
            return cached.snapshot
        }
        Self.cacheLock.unlock()

        let result: Snapshot?
        if let decoded = try? JSONDecoder().decode(Snapshot.self, from: data) {
            let bounded = decoded.bounded()
            result = bounded.models.isEmpty ? nil : bounded
        } else {
            result = nil
        }
        Self.cacheLock.lock()
        if Self.snapshotCache.count >= 64 { Self.snapshotCache.removeAll(keepingCapacity: true) }
        Self.snapshotCache[cacheKey] = (data, result)
        Self.cacheLock.unlock()
        return result
    }

    /// Saves the model and thought-level options `config` advertises. A
    /// configuration without model choices (such as a bare current model ID)
    /// keeps the previous snapshot. Returns whether anything was written.
    @discardableResult
    func record(_ config: ACPSessionConfig, for agent: ChatAgent) -> Bool {
        guard let snapshot = Self.snapshot(of: config),
              let encoded = Self.encodeWithSnapshot(snapshot) else { return false }
        let key = Self.snapshotKey(for: agent)
        guard defaults.data(forKey: key) != encoded.data else { return false }
        defaults.set(encoded.data, forKey: key)
        let cacheKey = SnapshotCacheKey(defaultsID: ObjectIdentifier(defaults), agent: agent)
        Self.cacheLock.lock()
        Self.snapshotCache[cacheKey] = (encoded.data, encoded.snapshot.models.isEmpty ? nil : encoded.snapshot)
        Self.cacheLock.unlock()
        return true
    }

    func removeSnapshot(for agent: ChatAgent) {
        defaults.removeObject(forKey: Self.snapshotKey(for: agent))
        let cacheKey = SnapshotCacheKey(defaultsID: ObjectIdentifier(defaults), agent: agent)
        Self.cacheLock.lock()
        Self.snapshotCache[cacheKey] = nil
        Self.cacheLock.unlock()
    }

    static func snapshot(of config: ACPSessionConfig) -> Snapshot? {
        guard let model = config.model, !model.choices.isEmpty else { return nil }
        let level = config.thoughtLevel
        return Snapshot(
            models: model.choices.prefix(maximumModels).map(Entry.init),
            currentModelID: model.currentID,
            thoughtLevelName: level?.name,
            thoughtLevels: (level?.choices ?? []).prefix(maximumThoughtLevels).map(Entry.init),
            currentThoughtLevelID: level?.currentID
        )
    }

    /// Sorted-key JSON within 64 KiB: descriptions are dropped first, then
    /// models from the end, until it fits.
    static func encode(_ snapshot: Snapshot) -> Data? {
        encodeWithSnapshot(snapshot)?.data
    }

    private static func encodeWithSnapshot(_ snapshot: Snapshot) -> (data: Data, snapshot: Snapshot)? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var candidate = snapshot.bounded()
        guard let full = try? encoder.encode(candidate) else { return nil }
        if full.count <= maximumEncodedBytes { return (full, candidate) }
        candidate.models = candidate.models.map { Entry(id: $0.id, name: $0.name, group: $0.group) }
        candidate.thoughtLevels = candidate.thoughtLevels.map { Entry(id: $0.id, name: $0.name) }
        while let data = try? encoder.encode(candidate) {
            if data.count <= maximumEncodedBytes { return (data, candidate) }
            guard candidate.models.count > 1 else { return nil }
            candidate.models.removeLast(max(candidate.models.count / 4, 1))
        }
        return nil
    }

    // MARK: - Favorites

    /// Favorites in the user's order, at most 50. A new favorite goes last.
    func favorites() -> [Favorite] {
        guard let raw = defaults.array(forKey: Self.favoritesKey) else { return [] }
        let defaultsID = ObjectIdentifier(defaults)
        if let typed = raw as? [[String: String]] {
            Self.cacheLock.lock()
            if let cached = Self.favoritesCache[defaultsID], cached.raw == typed {
                Self.cacheLock.unlock()
                return cached.favorites
            }
            Self.cacheLock.unlock()
            let parsed = Self.parseFavorites(typed)
            Self.cacheLock.lock()
            if Self.favoritesCache.count >= 32 { Self.favoritesCache.removeAll(keepingCapacity: true) }
            Self.favoritesCache[defaultsID] = (typed, parsed)
            Self.cacheLock.unlock()
            return parsed
        }
        return Self.parseFavorites(raw)
    }

    private static func parseFavorites(_ raw: [Any]) -> [Favorite] {
        var favorites: [Favorite] = []
        var seen = Set<Favorite>()
        for item in raw.prefix(Self.maximumFavorites * 4) {
            guard favorites.count < Self.maximumFavorites, let fields = item as? [String: String],
                  let agent = fields["agent"].flatMap(ChatAgent.init(rawValue:)),
                  let modelID = ACPConfigText.id(fields["model"].map(JSONValue.string)) else { continue }
            let favorite = Favorite(agent: agent, modelID: modelID)
            if seen.insert(favorite).inserted { favorites.append(favorite) }
        }
        return favorites
    }

    func isFavorite(_ favorite: Favorite) -> Bool { favorites().contains(favorite) }

    /// Appends `favorite`. False when it is already a favorite, its ID is
    /// malformed, or 50 favorites are saved.
    @discardableResult
    func addFavorite(_ favorite: Favorite) -> Bool {
        var current = favorites()
        guard !current.contains(favorite), current.count < Self.maximumFavorites,
              ACPConfigText.id(.string(favorite.modelID)) != nil else { return false }
        current.append(favorite)
        save(current)
        return true
    }

    func removeFavorite(_ favorite: Favorite) {
        let current = favorites()
        guard current.contains(favorite) else { return }
        save(current.filter { $0 != favorite })
    }

    /// Moves `favorite` to `index` in the list, clamped to its ends.
    func moveFavorite(_ favorite: Favorite, to index: Int) {
        var current = favorites()
        guard let source = current.firstIndex(of: favorite) else { return }
        let destination = min(max(index, 0), current.count - 1)
        guard destination != source else { return }
        current.insert(current.remove(at: source), at: destination)
        save(current)
    }

    /// Adds or removes `favorite`; returns whether it is a favorite afterwards.
    @discardableResult
    func toggleFavorite(_ favorite: Favorite) -> Bool {
        if isFavorite(favorite) {
            removeFavorite(favorite)
            return false
        }
        return addFavorite(favorite)
    }

    /// Favorites with the names their agents last advertised.
    func favoriteEntries() -> [FavoriteEntry] {
        var snapshots: [ChatAgent: Snapshot?] = [:]
        return favorites().map { favorite in
            if snapshots[favorite.agent] == nil { snapshots[favorite.agent] = .some(snapshot(for: favorite.agent)) }
            let entry = snapshots[favorite.agent]??.models.first { $0.id == favorite.modelID }
            return FavoriteEntry(favorite: favorite, name: entry?.name ?? ACPConfigText.label(forID: favorite.modelID),
                                 detail: entry?.detail)
        }
    }

    private func save(_ favorites: [Favorite]) {
        let encoded = favorites.map { ["agent": $0.agent.rawValue, "model": $0.modelID] }
        defaults.set(encoded, forKey: Self.favoritesKey)
        let defaultsID = ObjectIdentifier(defaults)
        Self.cacheLock.lock()
        Self.favoritesCache[defaultsID] = (encoded, favorites)
        Self.cacheLock.unlock()
    }
}

private extension AgentModelCatalog.Entry {
    init(_ choice: ACPConfigOption.Choice) {
        self.init(id: choice.id, name: choice.name, detail: choice.detail, group: choice.group)
    }

    /// Nil when the ID is malformed; text is re-sanitized and re-bounded.
    func bounded() -> Self? {
        guard let id = ACPConfigText.id(.string(id)) else { return nil }
        return Self(
            id: id,
            name: ACPConfigText.name(.string(name)) ?? ACPConfigText.label(forID: id),
            detail: detail.flatMap { ACPConfigText.detail(.string($0)) },
            group: group.flatMap { ACPConfigText.name(.string($0)) }
        )
    }
}

private extension AgentModelCatalog.Snapshot {
    func bounded() -> Self {
        Self(
            models: Self.unique(models.prefix(AgentModelCatalog.maximumModels).compactMap { $0.bounded() }),
            currentModelID: currentModelID.flatMap { ACPConfigText.id(.string($0)) },
            thoughtLevelName: thoughtLevelName.flatMap { ACPConfigText.name(.string($0)) },
            thoughtLevels: Self.unique(thoughtLevels.prefix(AgentModelCatalog.maximumThoughtLevels).compactMap { $0.bounded() }),
            currentThoughtLevelID: currentThoughtLevelID.flatMap { ACPConfigText.id(.string($0)) }
        )
    }

    static func unique(_ entries: [AgentModelCatalog.Entry]) -> [AgentModelCatalog.Entry] {
        var seen = Set<String>()
        return entries.filter { seen.insert($0.id).inserted }
    }
}
