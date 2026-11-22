import Foundation
import SwiftData
import TimeTrackerCore
import os

/// The single SwiftData container, stored in the App Group so the widget extension reads the same data.
///
/// Opening is retried, not decided once per process: iOS can launch the app before the phone has
/// been unlocked after a restart (prewarming, Lock Screen intents, Siri, Live Activity buttons),
/// and a store created by an older build may still be `complete`-protected and unreadable whenever
/// the phone is locked. Only a successful open is cached. When the App Group exists, its store is
/// the only one ever used: no in-memory or sandbox fallback, and an existing store is never
/// deleted, replaced or recreated because it couldn't be opened.
@MainActor
enum SharedStore {
    struct Opened {
        let container: ModelContainer
        let location: StoreLocationKind
    }

    static var schema: Schema { Schema([TimeEntry.self, CaptureRecord.self, CategoryAssignment.self, AIInterpretation.self, SummaryCache.self]) }

    private static var opened: Opened?
    /// Why the last attempt failed, for Settings and logs. Nil once open.
    private(set) static var lastFailure: StoreUnavailableReason?

    private static let logger = Logger(subsystem: "TimeTracker", category: "Store")

    /// Where the open store lives, or nil if it isn't open (yet).
    static var location: StoreLocationKind? { opened?.location }

    /// The container if it's open or can be opened now; nil means "try again later" (usually after
    /// the phone is unlocked). Cheap to call repeatedly once open.
    static func containerIfAvailable() -> ModelContainer? {
        if let opened { return opened.container }

        let groupStore = AppConfig.appGroupID
            .flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }?
            .appending(path: "TimeTracker.store")
        if groupStore == nil {
            logger.fault("App Group container unavailable; check the App Groups capability and APP_GROUP_ID. Using the app sandbox store.")
        }

        let result = StoreOpening.resolve(
            appGroupStore: groupStore,
            sandboxStore: {
                ModelConfiguration("TimeTracker", schema: schema, groupContainer: .none, cloudKitDatabase: .none).url
            },
            fileState: fileState,
            open: { url, kind in
                let config = switch kind {
                case .appGroup:
                    ModelConfiguration("TimeTracker", schema: schema, url: url, cloudKitDatabase: .none)
                case .appSandboxFallback:
                    ModelConfiguration("TimeTracker", schema: schema, groupContainer: .none, cloudKitDatabase: .none)
                }
                return try ModelContainer(for: schema, configurations: [config])
            }
        )

        switch result {
        case .opened(let container, let kind):
            if let url = container.configurations.first?.url {
                // Opened, so the phone is unlocked: move the files to a class Lock Screen intents can read.
                DataProtection.allowAccessWhileLocked(store: url)
            }
            opened = Opened(container: container, location: kind)
            lastFailure = nil
            logger.info("Store opened (\(String(describing: kind), privacy: .public))")
            return container
        case .unavailable(let reason):
            lastFailure = reason
            logger.error("Store not available yet, will retry: \(String(describing: reason), privacy: .public)")
            return nil
        }
    }

    /// Checks a file without opening it as a database, so Core Data never sees an unreadable store.
    private static func fileState(_ url: URL) -> StoreFileState {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return .missing }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            try handle.close()
            return .readable
        } catch {
            return .unreadable
        }
    }
}

/// Lock Screen intents read and write the store while the phone is locked, so its files must use
/// `completeUntilFirstUserAuthentication` (readable once she has unlocked after a restart), never
/// `complete`. It's set explicitly here because the `com.apple.developer.default-data-protection`
/// entitlement can't be changed: free Personal Team provisioning profiles pin it to
/// `NSFileProtectionComplete` and fail the build for any other value. New files (the SQLite
/// -wal/-shm journals) inherit the directory's class.
enum DataProtection {
    private static let logger = Logger(subsystem: "TimeTracker", category: "DataProtection")
    static let lockedAccessClass = FileProtectionType.completeUntilFirstUserAuthentication

    static func allowAccessWhileLocked(store url: URL) {
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        let storePath = url.path(percentEncoded: false)
        let paths = [directory.path(percentEncoded: false), storePath, storePath + "-wal", storePath + "-shm"]
        for path in paths where manager.fileExists(atPath: path) {
            do {
                let current = try manager.attributesOfItem(atPath: path)[.protectionKey] as? FileProtectionType
                if current != lockedAccessClass {
                    try manager.setAttributes([.protectionKey: lockedAccessClass], ofItemAtPath: path)
                }
            } catch {
                // Fails only if the file is currently locked away (it'll be retried next launch)
                // or on the simulator, which has no data protection.
                logger.info("Couldn't set protection on \((path as NSString).lastPathComponent, privacy: .public):\(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

/// What's running, as a small JSON file in the App Group, for the widget's timeline provider.
///
/// The widget never opens the SwiftData store: WidgetKit runs the provider while the phone is
/// locked, and Personal Team provisioning profiles give both targets
/// `default-data-protection = NSFileProtectionComplete`, so files that don't have an explicit class
/// can be unreadable then. This file is always written with an explicit
/// `completeUntilFirstUserAuthentication` class, and any read failure just means "nothing running".
enum RunningSnapshotFile {
    private static let logger = Logger(subsystem: "TimeTracker", category: "RunningSnapshotFile")

    private static var url: URL? {
        guard let groupID = AppConfig.appGroupID,
              let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
        else { return nil }
        return groupURL.appending(path: "RunningSnapshot.json")
    }

    static func write(_ running: [RunningSnapshot]) {
        guard let url else { return }
        do {
            let data = try JSONEncoder().encode(running)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            logger.error("Couldn't write running snapshot: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func read() -> [RunningSnapshot] {
        guard let url, let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([RunningSnapshot].self, from: data)) ?? []
    }
}

/// Commands that arrived while the store couldn't be opened (see `SharedStore`), as JSON in the App
/// Group with an explicit `completeUntilFirstUserAuthentication` class so it's writable from the
/// Lock Screen. Right after a restart, before the first unlock, even this file is unavailable and
/// `append` throws. Every change is a whole-file read-modify-write with an atomic replace, on the
/// main actor, so a crash leaves either the old or the new queue.
@MainActor
enum PendingCommandFile {
    private static let logger = Logger(subsystem: "TimeTracker", category: "PendingCommands")

    private static var url: URL? {
        guard let groupID = AppConfig.appGroupID,
              let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
        else { return nil }
        return groupURL.appending(path: "PendingCommands.json")
    }

    /// Fails when the App Group is missing, the file can't be read yet, or it's damaged.
    static func read() throws -> [PendingCommand] {
        guard let url else { throw CocoaError(.fileNoSuchFile) }
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return [] }
        return try PendingCommandQueue.decode(Data(contentsOf: url))
    }

    static func append(_ command: PendingCommand) throws {
        try update { PendingCommandQueue.appending(command, to: $0) }
        logger.info("Queued a command until the store opens")
    }

    static func remove(id: UUID) throws {
        try update { PendingCommandQueue.removing(id: id, from: $0) }
    }

    /// Whether a command could be queued right now (false before the first unlock after a restart).
    static func isWritable() -> Bool {
        guard let url else { return false }
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            return (try? read()) != nil
        }
        do {
            try write([], to: url)
            return true
        } catch {
            return false
        }
    }

    private static func update(_ change: ([PendingCommand]) -> [PendingCommand]) throws {
        guard let url else { throw CocoaError(.fileNoSuchFile) }
        // `read` throws rather than returning [] for an unreadable or damaged file, so queued
        // commands are never overwritten by a shorter list.
        try write(change(read()), to: url)
    }

    private static func write(_ commands: [PendingCommand], to url: URL) throws {
        try PendingCommandQueue.encode(commands)
            .write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
