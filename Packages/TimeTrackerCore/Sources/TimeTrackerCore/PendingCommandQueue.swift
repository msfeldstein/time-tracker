import Foundation

/// A voice capture or Siri/Live Activity command that arrived while the store couldn't be opened
/// (typically the phone is locked and the store's files are still `complete`-protected, or it was
/// just restarted). It's kept in a small JSON file and replayed, with its original time, as soon
/// as the store opens.
public struct PendingCommand: Codable, Sendable, Equatable, Identifiable {
    public enum Action: Codable, Sendable, Equatable {
        /// A raw transcript, interpreted on replay like any other capture.
        case capture(text: String)
        /// Siri "Start activity" with the spoken name.
        case start(activity: String)
        /// Siri "Stop activity"; nil stops the most recent one.
        case stop(activity: String?)
        case stopAll
        /// The Stop button on a Live Activity.
        case stopEntry(id: UUID)
    }

    public let id: UUID
    public let action: Action
    /// `EntrySource.rawValue` in the app.
    public let source: String
    public let createdAt: Date

    public init(id: UUID = UUID(), action: Action, source: String, createdAt: Date) {
        self.id = id
        self.action = action
        self.source = source
        self.createdAt = createdAt
    }
}

public enum PendingCommandQueueError: Error, Equatable {
    /// The file exists but isn't a queue we understand. It's never overwritten in that case.
    case unreadableContents
}

/// Pure queue logic; the app supplies the file I/O.
public enum PendingCommandQueue {
    /// No file (nil) or an empty file is an empty queue. Anything else that doesn't decode throws,
    /// so a damaged file is never replaced by a shorter queue.
    public static func decode(_ data: Data?) throws -> [PendingCommand] {
        guard let data, !data.isEmpty else { return [] }
        do {
            return try JSONDecoder().decode([PendingCommand].self, from: data)
        } catch {
            throw PendingCommandQueueError.unreadableContents
        }
    }

    public static func encode(_ commands: [PendingCommand]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(commands)
    }

    /// Adds a command unless one with the same id is already queued.
    public static func appending(_ command: PendingCommand, to commands: [PendingCommand]) -> [PendingCommand] {
        guard !commands.contains(where: { $0.id == command.id }) else { return commands }
        return commands + [command]
    }

    public static func removing(id: UUID, from commands: [PendingCommand]) -> [PendingCommand] {
        commands.filter { $0.id != id }
    }

    /// Oldest first; commands with the same time keep the order they were queued in.
    public static func drainOrder(_ commands: [PendingCommand]) -> [PendingCommand] {
        commands.enumerated()
            .sorted { ($0.element.createdAt, $0.offset) < ($1.element.createdAt, $1.offset) }
            .map(\.element)
    }

    /// Replays commands oldest first. Each one is removed from the queue only after `apply`
    /// reports it saved; the first failure stops the drain so later commands never run ahead of
    /// an earlier one. Returns the commands that were applied and removed.
    @discardableResult
    public static func drain(
        _ commands: [PendingCommand],
        apply: (PendingCommand) -> Bool,
        remove: (PendingCommand) -> Bool
    ) -> [PendingCommand] {
        var done: [PendingCommand] = []
        for command in drainOrder(commands) {
            guard apply(command), remove(command) else { break }
            done.append(command)
        }
        return done
    }
}
