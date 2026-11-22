import Foundation

/// Where the SwiftData store lives.
public enum StoreLocationKind: Sendable, Equatable {
    /// The App Group container, shared with the widget extension. The only store used when the
    /// App Group exists.
    case appGroup
    /// The app's own sandbox. Used ONLY when the App Group container is missing (signing
    /// misconfigured); flagged as a warning in Settings.
    case appSandboxFallback
}

/// What a store file on disk looks like right now, without opening it as a database.
public enum StoreFileState: Sendable, Equatable {
    case missing
    case readable
    /// Exists but can't be read: almost always data protection (phone locked, or restarted and
    /// not unlocked yet). Core Data must not touch it.
    case unreadable
}

public enum StoreUnavailableReason: Sendable, Equatable {
    /// A store file exists but is locked away by data protection. Retry after unlock.
    case filesNotReadable
    /// The files looked readable but opening failed. Retry later; never replace the store.
    case openFailed(String)
}

public enum StoreOpenResult<Container> {
    case opened(Container, StoreLocationKind)
    case unavailable(StoreUnavailableReason)
}

/// Decides which store to open, and refuses to fall back to a different store just because the
/// real one can't be opened right now. Opening the App Group store can fail for an ordinary reason
/// (the phone was restarted and the app was launched before the first unlock); falling back to a
/// blank store then makes every entry look deleted and silently loses anything logged meanwhile.
public enum StoreOpening {
    /// - Parameters:
    ///   - appGroupStore: the store URL in the App Group, or nil if the App Group container is missing.
    ///   - sandboxStore: the store URL in the app sandbox (only used when `appGroupStore` is nil).
    ///   - fileState: reports whether a file exists and can be read.
    ///   - open: opens the database. Called at most once per call to `resolve`.
    public static func resolve<Container>(
        appGroupStore: URL?,
        sandboxStore: () -> URL,
        fileState: (URL) -> StoreFileState,
        open: (URL, StoreLocationKind) throws -> Container
    ) -> StoreOpenResult<Container> {
        let url: URL
        let kind: StoreLocationKind
        if let appGroupStore {
            url = appGroupStore
            kind = .appGroup
        } else {
            url = sandboxStore()
            kind = .appSandboxFallback
        }

        if storeFiles(for: url).contains(where: { fileState($0) == .unreadable }) {
            return .unavailable(.filesNotReadable)
        }
        do {
            return .opened(try open(url, kind), kind)
        } catch {
            return .unavailable(.openFailed(String(describing: error)))
        }
    }

    /// The SQLite store and its journals.
    public static func storeFiles(for url: URL) -> [URL] {
        let path = url.path(percentEncoded: false)
        return [url, URL(filePath: path + "-wal"), URL(filePath: path + "-shm")]
    }
}
