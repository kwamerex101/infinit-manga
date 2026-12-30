import BackgroundTasks
import Foundation
import Observation
import OSLog

@MainActor
@Observable
final class SavedChapterUpdates {
    enum TitleState {
        case unread, caughtUp, unknown

        var sortOrder: Int {
            switch self {
            case .unread: 0
            case .caughtUp: 1
            case .unknown: 2
            }
        }
    }

    struct Snapshot: Codable, Sendable {
        let latestRelease: Date?
        let checkedAt: Date
        var rows: [String: [String]]? = nil
        var fullScanAt: Date? = nil
        // Keep reading the saved index written by earlier app versions.
        var chapterKeys: [String]? = nil
        var alternateKeys: [String: [String]]? = nil

        func status(isRead: (String) -> Bool) -> TitleState {
            if let rows {
                if rows.values.contains(where: { !$0.contains(where: isRead) }) { return .unread }
                if fullScanAt != nil { return .caughtUp }
                if let chapterKeys, chapterKeys.contains(where: { key in
                    !isRead(key) && alternateKeys?[key]?.contains(where: isRead) != true
                }) { return .unread }
                return .unknown
            }
            guard let chapterKeys else { return .unknown }
            return chapterKeys.allSatisfy { key in
                isRead(key) || alternateKeys?[key]?.contains(where: isRead) == true
            } ? .caughtUp : .unread
        }
    }

    struct Scan: Sendable {
        let firstPage: ChapterList
        let snapshot: Snapshot
    }

    // Preserve the registered identifier for devices that already have a pending task.
    private static let appIdentifier = Bundle.main.bundleIdentifier ?? "dev.infinitmanga.reader"
    static let refreshID = "\(appIdentifier).bookmarked-chapters"
    private static let interval: TimeInterval = 10 * 60
    private nonisolated static let fullScanInterval: TimeInterval = 24 * 60 * 60

    private let cacheFile = CacheStorage.locations.savedChapters
    private let logger = Logger(subsystem: SavedChapterUpdates.appIdentifier, category: "SavedChapterUpdates")
    private(set) var entries: [String: Snapshot] = [:]
    @ObservationIgnored private var restored = false
    @ObservationIgnored private var scheduling = false
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var retryAfter: [String: Date] = [:]

    func scheduleBackgroundRefresh(_ library: ReadingStore) async {
        #if !targetEnvironment(macCatalyst)
        guard !scheduling, !Task.isCancelled else { return }
        let scheduler = BGTaskScheduler.shared
        guard !eligibleBookmarks(library).isEmpty else {
            scheduler.cancel(taskRequestWithIdentifier: Self.refreshID)
            return
        }

        scheduling = true
        defer { scheduling = false }
        let pending = await scheduler.pendingTaskRequests()
        guard !Task.isCancelled else { return }
        guard !eligibleBookmarks(library).isEmpty else {
            scheduler.cancel(taskRequestWithIdentifier: Self.refreshID)
            return
        }
        guard !pending.contains(where: { $0.identifier == Self.refreshID }) else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        request.earliestBeginDate = .now.addingTimeInterval(30 * 60)
        do {
            try scheduler.submit(request)
        } catch {
            logger.debug("Library refresh could not be scheduled: \(error.localizedDescription)")
        }
        #endif
    }

    func refresh(_ library: ReadingStore, alerts: ChapterAlerts, force: Bool = false, background: Bool = false) async {
        guard !Task.isCancelled else { return }
        restore()
        let currentRevision = revision
        let canNotify = await alerts.canNotify()
        guard !Task.isCancelled, currentRevision == revision else { return }
        let bookmarkedIDs = Set(library.bookmarks.map(\.id))
        let cachedCount = entries.count
        if entries.keys.contains(where: { !bookmarkedIDs.contains($0) }) {
            entries = entries.filter { bookmarkedIDs.contains($0.key) }
        }
        retryAfter = retryAfter.filter { bookmarkedIDs.contains($0.key) }
        var changed = cachedCount != entries.count
        defer { if changed && currentRevision == revision { save() } }

        let now = Date.now
        let due = eligibleBookmarks(library).filter { manga in
            guard !inFlight.contains(manga.id) else { return false }
            if force { return true }
            guard (retryAfter[manga.id] ?? .distantPast) <= now else { return false }
            let snapshot = entries[manga.id]
            return (snapshot?.checkedAt ?? .distantPast).addingTimeInterval(Self.interval) <= now
                || (!background && snapshot?.fullScanAt == nil)
                || (canNotify && alerts.needsCheckpoint(for: manga, in: library, at: now))
        }.sorted {
            (entries[$0.id]?.checkedAt ?? .distantPast) < (entries[$1.id]?.checkedAt ?? .distantPast)
        }
        let batch = background ? Array(due.prefix(12)) : due
        let batchIDs = batch.map(\.id)
        inFlight.formUnion(batchIDs)
        defer { inFlight.subtract(batchIDs) }

        await withTaskGroup(of: (Manga, Result<Scan, Error>).self) { group in
            var waiting = batch.makeIterator()
            @MainActor func startNext() {
                guard !Task.isCancelled, currentRevision == revision else { return }
                while let manga = waiting.next() {
                    guard library.bookmarked(manga), library.enabledSources.contains(manga.provider) else { continue }
                    let previous = entries[manga.id]
                    group.addTask { await Self.fetch(manga, previous: previous, force: force, background: background) }
                    return
                }
            }
            for _ in 0..<min(3, batch.count) { startNext() }
            while let (manga, result) = await group.next() {
                startNext()
                guard !Task.isCancelled, currentRevision == revision, library.bookmarked(manga),
                      library.enabledSources.contains(manga.provider) else { continue }
                switch result {
                case .success(let scan):
                    entries[manga.id] = scan.snapshot
                    retryAfter[manga.id] = nil
                    changed = true
                    if canNotify { await alerts.record(scan.firstPage, for: manga, in: library) }
                case .failure(let error):
                    let rateLimited: Bool
                    switch (error as? SourceFailure, error as? RoliaScan.Failure) {
                    case (.rateLimited?, _), (_, .rateLimited?): rateLimited = true
                    default: rateLimited = false
                    }
                    retryAfter[manga.id] = .now.addingTimeInterval(rateLimited ? Self.interval : 3 * 60)
                }
            }
        }
    }

    func clear() {
        revision += 1
        restored = true
        entries.removeAll()
        retryAfter.removeAll()
        CacheStorage.clearSavedChapters()
    }

    private nonisolated static func fetch(
        _ manga: Manga, previous: Snapshot?, force: Bool, background: Bool
    ) async -> (Manga, Result<Scan, Error>) {
        do {
            let series = try await manga.provider.seriesForChapterRefresh(manga, force: force)
            let result = try await scan(
                manga, previous: previous, force: force, background: background, listedChapters: series.listedChapters
            ) { offset in
                try await manga.provider.chapters(series, offset: offset, ascending: false, refresh: true)
            }
            return (manga, .success(result))
        } catch {
            return (manga, .failure(error))
        }
    }

    nonisolated static func scan(
        _ manga: Manga, previous: Snapshot?, force: Bool, background: Bool, listedChapters: [Chapter]? = nil,
        load: (Int) async throws -> ChapterList
    ) async throws -> Scan {
        let now = Date.now
        let oldRows = previous?.rows ?? [:]
        let rebuild = previous?.fullScanAt == nil || (!background && (
            force || now.timeIntervalSince(previous?.fullScanAt ?? .distantPast) >= fullScanInterval
        ))
        var rows: [String: Set<String>] = [:]
        var latest: Date?
        var offset = 0
        var pageCount = 0
        var firstPage: ChapterList?

        while true {
            let page = try await load(offset)
            try Task.checkCancellation()
            let matching = page.items.filter { $0.slug == manga.slug }
            guard page.items.isEmpty || !matching.isEmpty,
                  page.nextOffset.map({ $0 > offset && !matching.isEmpty }) ?? true,
                  offset != 0 || !matching.isEmpty || (oldRows.isEmpty && previous?.chapterKeys?.isEmpty != false)
            else { throw SourceFailure.unavailable }
            let list = ChapterList(items: matching, nextOffset: page.nextOffset)
            if firstPage == nil { firstPage = list }
            let scanned = listedChapters?.filter { $0.slug == manga.slug } ?? matching
            for chapter in scanned {
                let releases = chapter.releases
                rows[chapter.rowKey, default: []].formUnion(releases.map(\.localKey))
                if let releasedAt = releases.compactMap(\.releasedAt).max(), releasedAt > (latest ?? .distantPast) {
                    latest = releasedAt
                }
            }

            let next = listedChapters == nil ? page.nextOffset : nil
            guard let next else {
                return Scan(firstPage: firstPage ?? list, snapshot: Snapshot(
                    latestRelease: latest, checkedAt: now, rows: rows.mapValues { $0.sorted() }, fullScanAt: now
                ))
            }
            pageCount += 1
            let overlaps = !rebuild && (matching.last.map { oldRows[$0.rowKey] != nil } ?? false)
            if overlaps || (background && pageCount >= 3) {
                let updated = oldRows.merging(rows.mapValues { $0.sorted() }) { previous, current in
                    Set(previous).union(current).sorted()
                }
                let latestKnown = [latest, previous?.latestRelease].compactMap { $0 }.max()
                return Scan(firstPage: firstPage ?? list, snapshot: Snapshot(
                    latestRelease: latestKnown, checkedAt: now, rows: updated,
                    fullScanAt: overlaps ? previous?.fullScanAt : nil,
                    chapterKeys: previous?.chapterKeys, alternateKeys: previous?.alternateKeys
                ))
            }
            offset = next
        }
    }

    private func eligibleBookmarks(_ library: ReadingStore) -> [Manga] {
        let sources = Set(library.enabledSources)
        return library.bookmarks.filter { sources.contains($0.provider) }
    }

    private func restore() {
        guard !restored else { return }
        restored = true
        if let data = try? Data(contentsOf: cacheFile),
           let cached = try? JSONDecoder().decode([String: Snapshot].self, from: data) {
            entries = cached
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: cacheFile, options: .atomic)
        } catch {
            logger.debug("Library chapter index could not be saved: \(error.localizedDescription)")
        }
    }
}

enum ChapterReleaseDate {
    private static let formats: [DateFormatter] = [
        "MMM-dd-yyyy", "MMM d, yyyy", "MMMM d, yyyy", "yyyy-MM-dd",
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter
    }

    static func parse(_ value: String?, relativeTo now: Date = .now) -> Date? {
        guard let value else { return nil }
        let label = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let date = try? Date(label, strategy: .iso8601) { return date }
        if let date = try? Date(label, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date }

        let words = label.lowercased().split(separator: " ")
        if words.count == 3, words[2] == "ago", let count = Int(words[0]), count >= 0 {
            let component: Calendar.Component?
            switch words[1] {
            case "second", "seconds": component = .second
            case "minute", "minutes": component = .minute
            case "hour", "hours": component = .hour
            case "day", "days": component = .day
            case "week", "weeks": component = .weekOfYear
            case "month", "months": component = .month
            case "year", "years": component = .year
            default: component = nil
            }
            if let component {
                return Calendar(identifier: .gregorian).date(byAdding: component, value: -count, to: now)
            }
        }
        if label.caseInsensitiveCompare("just now") == .orderedSame { return now }
        return formats.lazy.compactMap { $0.date(from: label) }.first
    }
}
