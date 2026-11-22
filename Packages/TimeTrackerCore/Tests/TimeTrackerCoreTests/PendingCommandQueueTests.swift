import XCTest
import TimeTrackerCore

final class PendingCommandQueueTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000.25)

    private func command(_ action: PendingCommand.Action, at offset: TimeInterval, source: String = "siri") -> PendingCommand {
        PendingCommand(action: action, source: source, createdAt: t0.addingTimeInterval(offset))
    }

    func testRoundTripsEveryActionWithExactTimestamps() throws {
        let id = UUID()
        let commands = [
            command(.capture(text: "starting dishes"), at: 0, source: "voice"),
            command(.start(activity: "Laundry"), at: 1),
            command(.stop(activity: nil), at: 2),
            command(.stop(activity: "laundry"), at: 3),
            command(.stopAll, at: 4),
            command(.stopEntry(id: id), at: 5.125, source: "liveActivity"),
        ]
        let decoded = try PendingCommandQueue.decode(PendingCommandQueue.encode(commands))
        XCTAssertEqual(decoded, commands)
        XCTAssertEqual(decoded.last?.createdAt, t0.addingTimeInterval(5.125))
    }

    func testMissingOrEmptyFileIsEmptyQueue() throws {
        XCTAssertEqual(try PendingCommandQueue.decode(nil), [])
        XCTAssertEqual(try PendingCommandQueue.decode(Data()), [])
    }

    func testDamagedFileThrowsInsteadOfBeingTreatedAsEmpty() {
        XCTAssertThrowsError(try PendingCommandQueue.decode(Data("{not json".utf8))) {
            XCTAssertEqual($0 as? PendingCommandQueueError, .unreadableContents)
        }
    }

    func testAppendKeepsExistingAndIgnoresDuplicates() {
        let a = command(.capture(text: "a"), at: 0)
        let b = command(.capture(text: "b"), at: 1)
        var queue = PendingCommandQueue.appending(a, to: [])
        queue = PendingCommandQueue.appending(b, to: queue)
        queue = PendingCommandQueue.appending(a, to: queue)
        XCTAssertEqual(queue, [a, b])
        XCTAssertEqual(PendingCommandQueue.removing(id: a.id, from: queue), [b])
    }

    func testDrainOrderIsByTimestampThenQueueOrder() {
        let late = command(.stopAll, at: 30)
        let early = command(.start(activity: "Dishes"), at: 10)
        let tieFirst = command(.capture(text: "first"), at: 20)
        let tieSecond = command(.capture(text: "second"), at: 20)
        XCTAssertEqual(
            PendingCommandQueue.drainOrder([late, tieFirst, early, tieSecond]),
            [early, tieFirst, tieSecond, late]
        )
    }

    func testDrainRemovesOnlyAfterApplyAndStopsAtFirstFailure() {
        let a = command(.capture(text: "a"), at: 0)
        let b = command(.capture(text: "b"), at: 1)
        let c = command(.capture(text: "c"), at: 2)
        var queue = [c, a, b]
        var applied: [UUID] = []

        let done = PendingCommandQueue.drain(
            queue,
            apply: { command in
                applied.append(command.id)
                return command.id != b.id
            },
            remove: { command in
                XCTAssertTrue(applied.contains(command.id), "removed before it was applied")
                queue = PendingCommandQueue.removing(id: command.id, from: queue)
                return true
            }
        )
        XCTAssertEqual(done, [a])
        XCTAssertEqual(applied, [a.id, b.id], "c must not run ahead of the failed b")
        XCTAssertEqual(queue, [c, b])
    }

    func testDrainStopsWhenRemovalFails() {
        let a = command(.capture(text: "a"), at: 0)
        let b = command(.capture(text: "b"), at: 1)
        var applied: [UUID] = []
        let done = PendingCommandQueue.drain([a, b], apply: { applied.append($0.id); return true }, remove: { _ in false })
        XCTAssertEqual(done, [])
        XCTAssertEqual(applied, [a.id])
    }
}
