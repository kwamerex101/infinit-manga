import Foundation

/// Keeps the last known cloud version in the same atomic write as the local library.
@MainActor
final class LibraryFile<State: Codable> {
    struct CloudVersion: Codable, Equatable {
        let account: String
        let payload: Data?
    }

    private struct Metadata: Codable {
        var cloudVersion: CloudVersion?
    }

    private struct Document: Encodable {
        let state: State
        let cloudVersion: CloudVersion?

        func encode(to encoder: Encoder) throws {
            try state.encode(to: encoder)
            try Metadata(cloudVersion: cloudVersion).encode(to: encoder)
        }
    }

    let url: URL
    private var cloudVersion: CloudVersion?
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    init(_ url: URL) {
        self.url = url
    }

    var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    func load() throws -> State {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        let state = try decoder.decode(State.self, from: data)
        cloudVersion = try decoder.decode(Metadata.self, from: data).cloudVersion
        return state
    }

    func save(_ state: State) throws {
        try write(state, version: cloudVersion)
        NotificationCenter.default.post(name: CloudLibrarySync.didSave, object: url.deletingPathExtension().lastPathComponent)
    }

    func merge(_ state: State, with remote: Data?, account: String, empty defaultState: State,
               using merge: LibraryMerge) throws -> (state: State?, upload: Data?) {
        guard cloudVersion == nil || cloudVersion?.account == account else {
            throw SyncError.accountChanged
        }

        let local = try encoder.encode(state)
        let empty = try encoder.encode(defaultState)
        let base = remote == nil ? empty : cloudVersion?.payload ?? empty
        let combined = try merge(base, local, remote ?? base)
        let result = try JSONDecoder().decode(State.self, from: combined)
        let canonical = try encoder.encode(result)
        let version = CloudVersion(account: account, payload: remote)

        if canonical != local || (version != cloudVersion && (remote != nil || exists)) {
            try write(result, version: version)
        }

        let candidate = try merge.cloudPayload(canonical)
        let downloaded = try merge.cloudPayload(remote ?? empty)
        return (canonical == local ? nil : result, candidate == downloaded ? nil : candidate)
    }

    func acknowledge(_ state: State, payload: Data, account: String) throws {
        let version = CloudVersion(account: account, payload: payload)
        if cloudVersion != version { try write(state, version: version) }
    }

    private func write(_ state: State, version: CloudVersion?) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(Document(state: state, cloudVersion: version)).write(to: url, options: .atomic)
        cloudVersion = version
    }
}

enum SyncError: Error {
    case accountChanged
    case invalidLibrary
    case incompleteSave
}
