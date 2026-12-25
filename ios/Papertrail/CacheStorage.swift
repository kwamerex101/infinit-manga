import Foundation

enum CacheStorage {
    struct Locations {
        let covers: URL
        let readerPages: URL
        let catalogs: URL
        let savedChapters: URL
    }

    private static let legacyCovers = URL.cachesDirectory.appending(path: "CoverArt", directoryHint: .isDirectory)
    private static let legacySavedChapters = URL.cachesDirectory.appending(path: "Papertrail/saved-chapters.json")

    static let locations: Locations = {
        let files = FileManager.default
        var directory = URL.applicationSupportDirectory.appending(path: "PapertrailCache", directoryHint: .isDirectory)
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
        } catch {
            return Locations(
                covers: legacyCovers,
                readerPages: .cachesDirectory.appending(path: "ReaderPages", directoryHint: .isDirectory),
                catalogs: .cachesDirectory.appending(path: "PapertrailCatalogs", directoryHint: .isDirectory),
                savedChapters: legacySavedChapters
            )
        }

        return Locations(
            covers: migrate(legacyCovers, to: directory.appending(path: "CoverArt", directoryHint: .isDirectory)),
            readerPages: directory.appending(path: "ReaderPages", directoryHint: .isDirectory),
            catalogs: directory.appending(path: "Catalogs", directoryHint: .isDirectory),
            savedChapters: migrate(legacySavedChapters, to: directory.appending(path: "saved-chapters.json"))
        )
    }()

    static func clearLegacyCovers() {
        if locations.covers != legacyCovers { try? FileManager.default.removeItem(at: legacyCovers) }
    }

    static func clearSavedChapters() {
        try? FileManager.default.removeItem(at: locations.savedChapters)
        if locations.savedChapters != legacySavedChapters {
            try? FileManager.default.removeItem(at: legacySavedChapters)
        }
    }

    private static func migrate(_ old: URL, to current: URL) -> URL {
        let files = FileManager.default
        guard !files.fileExists(atPath: current.path), files.fileExists(atPath: old.path) else { return current }
        do {
            // Move the whole URLCache directory together with its database and blob files.
            try files.moveItem(at: old, to: current)
            return current
        } catch {
            // Continue using the existing cache and retry migration on a later launch.
            return files.fileExists(atPath: current.path) ? current : old
        }
    }
}

@MainActor
enum CatalogSnapshots {
    private struct Snapshot: Codable {
        let catalog: Catalog
        let savedAt: Date
    }

    private static let directory = CacheStorage.locations.catalogs

    static func load(for source: ReadingSource) -> Catalog? {
        guard let data = try? Data(contentsOf: file(for: source)),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              Date.now.timeIntervalSince(snapshot.savedAt) < 7 * 24 * 60 * 60 else { return nil }
        return snapshot.catalog
    }

    static func store(_ catalog: Catalog, for source: ReadingSource) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Snapshot(catalog: catalog, savedAt: .now))
            try data.write(to: file(for: source), options: .atomic)
        } catch {
            // The live catalog can still be displayed for this session.
        }
    }

    static func clear() {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func file(for source: ReadingSource) -> URL {
        directory.appending(path: source.rawValue + ".json")
    }
}
