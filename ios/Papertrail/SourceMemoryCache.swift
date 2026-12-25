import Foundation

@MainActor
final class SourceMemoryCache<Key: Hashable & Sendable, Value: Sendable> {
    private struct Entry {
        let value: Value
        let expires: ContinuousClock.Instant
        var accessed: ContinuousClock.Instant
    }

    private struct Request {
        let token: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Value, Error>]
    }

    private let limit: Int
    private let lifetime: Duration
    private let clock = ContinuousClock()
    private var entries: [Key: Entry] = [:]
    private var requests: [Key: Request] = [:]

    init(limit: Int, lifetime: Duration) {
        self.limit = limit
        self.lifetime = lifetime
    }

    func value(for key: Key, refresh: Bool = false, load: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let now = clock.now
        if !refresh, var entry = entries[key], entry.expires > now {
            entry.accessed = now
            entries[key] = entry
            return entry.value
        }

        let waiter = UUID()
        let value: Value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if requests[key] != nil {
                    requests[key]?.waiters[waiter] = continuation
                    return
                }
                let token = UUID()
                let task = Task {
                    do {
                        let value = try await load()
                        complete(key, token: token, result: .success(value))
                    } catch {
                        complete(key, token: token, result: .failure(error))
                    }
                }
                requests[key] = Request(token: token, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { @MainActor in self.cancel(waiter, for: key) }
        }
        try Task.checkCancellation()
        return value
    }

    private func complete(_ key: Key, token: UUID, result: Result<Value, Error>) {
        guard requests[key]?.token == token, let request = requests.removeValue(forKey: key) else { return }
        if case .success(let value) = result {
            let received = clock.now
            entries = entries.filter { $0.value.expires > received }
            entries[key] = Entry(value: value, expires: received + lifetime, accessed: received)
            if entries.count > limit, let oldest = entries.min(by: { $0.value.accessed < $1.value.accessed }) {
                entries.removeValue(forKey: oldest.key)
            }
        }
        for waiter in request.waiters.values { waiter.resume(with: result) }
    }

    private func cancel(_ waiter: UUID, for key: Key) {
        guard let continuation = requests[key]?.waiters.removeValue(forKey: waiter) else { return }
        if requests[key]?.waiters.isEmpty == true { requests.removeValue(forKey: key)?.task.cancel() }
        continuation.resume(throwing: CancellationError())
    }

    func removeAll(cancelRequests: Bool) {
        entries.removeAll()
        guard cancelRequests else { return }
        let active = requests
        requests.removeAll()
        for request in active.values {
            request.task.cancel()
            for waiter in request.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
    }
}

@MainActor
enum SourceMemory {
    struct Item: Hashable, Sendable {
        let source: ReadingSource
        let id: String
    }

    struct ChapterPage: Hashable, Sendable {
        let series: Item
        let offset: Int
        let ascending: Bool
    }

    static let catalogs = SourceMemoryCache<Item, Catalog>(limit: 24, lifetime: .seconds(45))
    static let searches = SourceMemoryCache<Item, [Manga]>(limit: 24, lifetime: .seconds(60))
    static let series = SourceMemoryCache<Item, Series>(limit: 48, lifetime: .seconds(150))
    static let seriesIDs = SourceMemoryCache<Item, String>(limit: 128, lifetime: .seconds(1800))
    static let chapterLists = SourceMemoryCache<ChapterPage, ChapterList>(limit: 64, lifetime: .seconds(150))
    static let chapters = SourceMemoryCache<Item, ChapterContent>(limit: 18, lifetime: .seconds(45))

    static func removeAll(cancelRequests: Bool = true) {
        catalogs.removeAll(cancelRequests: cancelRequests)
        searches.removeAll(cancelRequests: cancelRequests)
        series.removeAll(cancelRequests: cancelRequests)
        seriesIDs.removeAll(cancelRequests: cancelRequests)
        chapterLists.removeAll(cancelRequests: cancelRequests)
        chapters.removeAll(cancelRequests: cancelRequests)
    }
}
