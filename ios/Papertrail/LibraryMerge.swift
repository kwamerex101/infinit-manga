import Foundation

/// Merges changes against the last downloaded version. An unchanged local entry
/// accepts the cloud value, including removals. Independent changes are kept.
enum LibraryMerge {
    case manga, comics, novels, anime

    func callAsFunction(_ base: Data, _ local: Data, _ remote: Data) throws -> Data {
        let combined = Merge.dictionary(try Merge.object(base), try Merge.object(local), try Merge.object(remote)) {
            key, base, local, remote in
            if self == .manga && key == "chapterAlertCheckpoints" { return local }
            if let identity = identity(for: key) {
                return Merge.list(base, local, remote, identity: identity)
            }
            return Merge.value(base, local, remote)
        }
        return try JSONSerialization.data(withJSONObject: combined, options: [.sortedKeys, .fragmentsAllowed])
    }

    /// Alert checkpoints belong to each device's notification schedule.
    func cloudPayload(_ data: Data) throws -> Data {
        var object = try Merge.object(data)
        switch self {
        case .manga:
            object.removeValue(forKey: "chapterAlertCheckpoints")
        case .comics:
            if let readings = object["readings"] as? [String: [String: Any]] {
                object["readings"] = readings.filter { _, reading in
                    (reading["issue"] as? [String: Any])?["downloadID"] == nil
                }
            }
        case .novels, .anime:
            break
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func identity(for key: String) -> ((Any) -> String?)? {
        switch (self, key) {
        case (.manga, "bookmarks"), (.manga, "readLater"):
            return { item in
                guard let row = item as? [String: Any], let slug = row["slug"] as? String else { return nil }
                let provider = row["sourceID"] as? String ?? "roliaScan"
                return provider == "roliaScan" ? slug : "\(provider):\(slug)"
            }
        case (.novels, "bookmarks"), (.novels, "later"):
            return { item in
                guard let row = item as? [String: Any], let slug = row["slug"] as? String,
                      let provider = row["provider"] as? String else { return nil }
                return "\(provider):\(slug)"
            }
        case (.comics, "bookmarks"), (.comics, "later"):
            return { ($0 as? [String: Any])?["id"] as? String }
        case (.anime, "bookmarks"), (.anime, "later"), (.manga, "sourceURLs"),
             (.novels, "sources"), (.anime, "disabledSources"), (.comics, "disabledSources"):
            return { $0 as? String }
        default:
            return nil
        }
    }
}

private enum Merge {
    static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SyncError.invalidLibrary
        }
        return object
    }

    static func equal(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (lhs as NSObject, rhs as NSObject): return lhs.isEqual(rhs)
        default: return false
        }
    }

    static func dictionary(_ base: [String: Any], _ local: [String: Any], _ remote: [String: Any],
                           merge: (String, Any?, Any?, Any?) -> Any?) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in Set(base.keys).union(local.keys).union(remote.keys) {
            result[key] = merge(key, base[key], local[key], remote[key])
        }
        return result
    }

    static func value(_ base: Any?, _ local: Any?, _ remote: Any?) -> Any? {
        if equal(local, base) { return remote }
        if equal(remote, base) || equal(local, remote) { return local }

        guard let local = local as? [String: Any], let remote = remote as? [String: Any] else {
            return local
        }

        // Keep a history entry coherent with its date, chapter and position.
        if let localDate = local["date"] as? Double, let remoteDate = remote["date"] as? Double {
            return localDate >= remoteDate ? local : remote
        }

        return dictionary(base as? [String: Any] ?? [:], local, remote) { _, base, local, remote in
            value(base, local, remote)
        }
    }

    static func list(_ base: Any?, _ local: Any?, _ remote: Any?, identity: (Any) -> String?) -> Any? {
        if equal(local, base) { return remote }
        if equal(remote, base) || equal(local, remote) { return local }

        let base = base as? [Any] ?? []
        let local = local as? [Any] ?? []
        let remote = remote as? [Any] ?? []

        func index(_ items: [Any]) -> [String: Any] {
            var result: [String: Any] = [:]
            for item in items {
                if let id = identity(item) { result[id] = item }
            }
            return result
        }

        let values = dictionary(index(base), index(local), index(remote)) { _, base, local, remote in
            if base != nil && (local == nil || remote == nil) { return nil }
            if equal(local, base) { return remote }
            return local ?? remote
        }

        // Put new local saves first, then keep the cloud order for existing saves.
        let previous = Set(base.compactMap(identity))
        let added = local.compactMap(identity).filter { !previous.contains($0) }
        let order = added + remote.compactMap(identity) + local.compactMap(identity)
        var emitted = Set<String>()
        return order.compactMap { id in emitted.insert(id).inserted ? values[id] : nil }
    }
}
