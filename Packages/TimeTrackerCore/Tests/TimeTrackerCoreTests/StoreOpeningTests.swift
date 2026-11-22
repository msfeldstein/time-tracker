import XCTest
import TimeTrackerCore

final class StoreOpeningTests: XCTestCase {
    private struct OpenError: Error {}

    private let group = URL(filePath: "/group/TimeTracker.store")
    private let sandbox = URL(filePath: "/sandbox/TimeTracker.store")

    func testOpensAppGroupStoreWhenReadable() {
        var opened: [(URL, StoreLocationKind)] = []
        let result = StoreOpening.resolve(
            appGroupStore: group, sandboxStore: { sandbox }, fileState: { _ in .readable },
            open: { url, kind in opened.append((url, kind)); return "container" }
        )
        guard case .opened(let container, .appGroup) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(container, "container")
        XCTAssertEqual(opened.map(\.0), [group])
    }

    func testNeverFallsBackWhenAppGroupStoreFailsToOpen() {
        var opened: [URL] = []
        let result: StoreOpenResult<String> = StoreOpening.resolve(
            appGroupStore: group, sandboxStore: { XCTFail("asked for sandbox"); return sandbox },
            fileState: { _ in .readable },
            open: { url, _ in opened.append(url); throw OpenError() }
        )
        guard case .unavailable(.openFailed) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(opened, [group], "must try the App Group store once and nothing else")
    }

    func testDoesNotOpenWhenAnyStoreFileIsUnreadable() {
        for locked in ["TimeTracker.store", "TimeTracker.store-wal", "TimeTracker.store-shm"] {
            var openCalls = 0
            let result: StoreOpenResult<String> = StoreOpening.resolve(
                appGroupStore: group, sandboxStore: { sandbox },
                fileState: { $0.lastPathComponent == locked ? .unreadable : .readable },
                open: { _, _ in openCalls += 1; return "container" }
            )
            XCTAssertEqual(openCalls, 0, locked)
            guard case .unavailable(.filesNotReadable) = result else { return XCTFail("\(locked): \(result)") }
        }
    }

    func testMissingFilesStillOpen() {
        // A first launch has no store yet; creating one is fine.
        let result = StoreOpening.resolve(
            appGroupStore: group, sandboxStore: { sandbox }, fileState: { _ in .missing },
            open: { _, _ in "new" }
        )
        guard case .opened("new", .appGroup) = result else { return XCTFail("\(result)") }
    }

    func testSandboxOnlyWhenAppGroupMissing() {
        var opened: [URL] = []
        let result = StoreOpening.resolve(
            appGroupStore: nil, sandboxStore: { sandbox }, fileState: { _ in .readable },
            open: { url, _ in opened.append(url); return "sandbox" }
        )
        guard case .opened("sandbox", .appSandboxFallback) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(opened, [sandbox])
    }

    func testSandboxFailureIsUnavailableNotInMemory() {
        let result: StoreOpenResult<String> = StoreOpening.resolve(
            appGroupStore: nil, sandboxStore: { sandbox }, fileState: { _ in .readable },
            open: { _, _ in throw OpenError() }
        )
        guard case .unavailable(.openFailed) = result else { return XCTFail("\(result)") }
    }

    func testStoreFilesIncludeJournals() {
        XCTAssertEqual(
            StoreOpening.storeFiles(for: group).map(\.lastPathComponent),
            ["TimeTracker.store", "TimeTracker.store-wal", "TimeTracker.store-shm"]
        )
    }
}
