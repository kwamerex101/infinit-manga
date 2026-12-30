import CloudKit
import Foundation
import OSLog
#if targetEnvironment(macCatalyst)
import Security
#endif

struct CloudLibrary {
    let name: String
    let merge: @MainActor (Data?, String) throws -> Data?
    let acknowledge: @MainActor (Data, String) throws -> Void
}

@MainActor
final class CloudLibrarySync {
    static let didSave = Notification.Name("PapertrailLibraryDidSave")

    private static let containerID = "iCloud.com.homekare.infinitmanga"
    private let logger = Logger(subsystem: "com.homekare.infinitmanga", category: "CloudLibrarySync")
    private var worker: Task<Void, Never>?
    private var pending: [String: CloudLibrary] = [:]
    private var retryAfter: Date = .distantPast

    #if targetEnvironment(macCatalyst)
    private static let hasCloudEntitlement: Bool = {
        // CloudKit traps when launched from an unsigned or ad hoc Mac build.
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let containers = SecTaskCopyValueForEntitlement(task,
            "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String]
        return containers?.contains(containerID) == true
    }()
    #endif

    func request(_ libraries: [CloudLibrary]) {
        #if targetEnvironment(macCatalyst)
        guard Self.hasCloudEntitlement else { return }
        #endif
        for library in libraries { pending[library.name] = library }
        guard worker == nil else { return }
        worker = Task {
            while !pending.isEmpty {
                let batch = pending.values.sorted { $0.name < $1.name }
                pending.removeAll()
                await synchronize(batch)
                // Group rapid page turns and playback checkpoints.
                try? await Task.sleep(for: .seconds(5))
            }
            worker = nil
        }
    }

    private func synchronize(_ libraries: [CloudLibrary]) async {
        guard Date.now >= retryAfter else { return }
        let container = CKContainer(identifier: Self.containerID)
        do {
            guard try await container.accountStatus() == .available else { return }
            let account = try await container.userRecordID().recordName
            for library in libraries {
                try Task.checkCancellation()
                do {
                    try await synchronize(library, container: container, account: account)
                } catch let error as CKError where error.retryAfterSeconds != nil {
                    retryAfter = Date.now.addingTimeInterval(error.retryAfterSeconds ?? 0)
                    throw error
                } catch is CancellationError {
                    return
                } catch {
                    logger.debug("Sync for \(library.name, privacy: .public) will retry: \(error.localizedDescription, privacy: .private)")
                }
            }
        } catch is CancellationError {
            return
        } catch {
            if let delay = (error as? CKError)?.retryAfterSeconds {
                retryAfter = Date.now.addingTimeInterval(delay)
            }
            logger.debug("iCloud sync will retry: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func synchronize(_ library: CloudLibrary, container: CKContainer, account: String) async throws {
        let database = container.privateCloudDatabase
        let id = CKRecord.ID(recordName: "library-v1-\(library.name)")
        let existing = try await fetch(id, from: database)
        let record = existing ?? CKRecord(recordType: "ReaderLibrary", recordID: id)
        let remote: Data?
        if let existing {
            guard let asset = existing["library"] as? CKAsset, let url = asset.fileURL else {
                throw SyncError.invalidLibrary
            }
            remote = try Data(contentsOf: url)
        } else {
            remote = nil
        }

        try Task.checkCancellation()
        guard let payload = try library.merge(remote, account) else { return }
        let assetURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: assetURL) }
        try payload.write(to: assetURL, options: .atomic)
        record["library"] = CKAsset(fileURL: assetURL)

        guard try await container.userRecordID().recordName == account else { throw SyncError.accountChanged }
        try Task.checkCancellation()
        let changes = try await database.modifyRecords(saving: [record], deleting: [],
                                                       savePolicy: .ifServerRecordUnchanged)
        guard let result = changes.saveResults[id] else { throw SyncError.incompleteSave }
        _ = try result.get()
        try library.acknowledge(payload, account)
    }

    private func fetch(_ id: CKRecord.ID, from database: CKDatabase) async throws -> CKRecord? {
        do {
            return try await database.record(for: id)
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }
}
