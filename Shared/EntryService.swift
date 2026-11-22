import Foundation
import SwiftData
import TimeTrackerCore
import WidgetKit
import os

struct CaptureOutcome: Sendable {
    let message: String
}

/// All writes go through here so the widget and Live Activity are refreshed after every change.
///
/// The store may not be openable yet (see `SharedStore`). Entry points that can run before it is
/// (Lock Screen voice, Siri, Live Activity buttons) call `ensureReady()` and, if it's still closed,
/// queue the command in `PendingCommandFile` instead of writing anywhere else. The queue is
/// replayed with the original times the first time the store opens, before any new change.
@MainActor
final class EntryService {
    static let shared = EntryService()

    let logger = Logger(subsystem: "TimeTracker", category: "EntryService")

    /// Called after every change; the app uses it to wake the AI worker.
    var onChange: (@MainActor () -> Void)?

    /// True once the store is open and queued commands have been replayed. Stays true.
    private(set) var isReady = false

    /// What intents say when even the queue can't be written (restarted, not unlocked yet).
    static let unlockOnceMessage = "Unlock your iPhone once after restarting, then try again."
    /// What intents say when a command was queued.
    static let queuedMessage = "Saved. It\u{2019}ll appear in Time Tracker when you unlock your iPhone."

    private init() {}

    /// The open store's context. Only valid once `isReady`: the UI is shown only after
    /// `ensureReady()` succeeds, and everything else checks `isReady` or calls `ensureReady()`.
    var context: ModelContext {
        guard isReady, let container = SharedStore.containerIfAvailable() else {
            preconditionFailure("EntryService used before the store was opened")
        }
        return container.mainContext
    }

    /// Opens the store if it can be opened now and replays queued commands. Returns false if the
    /// store is still unavailable; call again later (e.g. after the phone is unlocked).
    @discardableResult
    func ensureReady() async -> Bool {
        guard SharedStore.containerIfAvailable() != nil else { return false }
        isReady = true
        if drainPendingCommands() > 0 {
            await refreshSurfaces()
        }
        return true
    }

    // MARK: - Reading

    func runningEntries() -> [TimeEntry] {
        guard isReady else { return [] }
        let activity = EntryKind.activity.rawValue
        let descriptor = FetchDescriptor<TimeEntry>(
            predicate: #Predicate<TimeEntry> { $0.endedAt == nil && $0.kindRaw == activity },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        return (try? context.fetch(descriptor)) ?? []
    }

    /// What's running, for the Live Activity. Falls back to the last snapshot while the store is closed.
    func runningSnapshots() -> [RunningSnapshot] {
        isReady ? runningEntries().map(RunningSnapshot.init) : RunningSnapshotFile.read()
    }

    func findEntry(id: UUID) -> TimeEntry? {
        guard isReady else { return nil }
        var descriptor = FetchDescriptor<TimeEntry>(predicate: #Predicate<TimeEntry> { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    // MARK: - Voice capture

    /// Saves the raw transcript first, then interprets it. Unparseable text becomes a note.
    @discardableResult
    func capture(text: String, source: EntrySource, at date: Date = Date()) async -> CaptureOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return CaptureOutcome(message: "I didn't catch anything.")
        }
        return await perform(.capture(text: trimmed), source: source, at: date)
    }

    /// Siri "Start activity": the spoken parameter is the activity name, but tolerate "starting dishes".
    func startFromIntent(_ spoken: String, source: EntrySource, at date: Date = Date()) async -> CaptureOutcome {
        let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return CaptureOutcome(message: "What are you starting?") }
        return await perform(.start(activity: trimmed), source: source, at: date)
    }

    /// Siri "Stop activity": with no name, stops the most recent one.
    func stopFromIntent(_ spoken: String?, source: EntrySource, at date: Date = Date()) async -> CaptureOutcome {
        let trimmed = spoken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return await perform(.stop(activity: trimmed.isEmpty ? nil : trimmed), source: source, at: date)
    }

    /// "Stop all activities" from Siri, Shortcuts or a Back Tap.
    func stopAllFromIntent(source: EntrySource, at date: Date = Date()) async -> CaptureOutcome {
        await perform(.stopAll, source: source, at: date)
    }

    private func perform(_ action: PendingCommand.Action, source: EntrySource, at date: Date) async -> CaptureOutcome {
        guard await ensureReady() else {
            return CaptureOutcome(message: enqueue(action, source: source, at: date) ? Self.queuedMessage : Self.unlockOnceMessage)
        }
        let message = apply(action, captureID: UUID(), source: source, at: date)
        await refreshSurfaces()
        return CaptureOutcome(message: message)
    }

    /// Text to save as the transcript and the commands it means.
    private func commands(for action: PendingCommand.Action) -> (text: String, commands: [ParsedCommand]) {
        switch action {
        case .capture(let text):
            return (text, CommandParser.parse(text))
        case .start(let spoken):
            var commands = CommandParser.parse(spoken).filter { if case .start = $0 { true } else { false } }
            if commands.isEmpty {
                let cleaned = CommandParser.cleanActivity(TextNormalizer.words(TextNormalizer.normalize(spoken)))
                commands = [.start(activity: cleaned.isEmpty ? spoken : cleaned)]
            }
            return (spoken, commands)
        case .stop(nil):
            return ("stop", [.stop(activity: nil)])
        case .stop(let spoken?):
            var commands = CommandParser.parse("stop \(spoken)").filter {
                switch $0 {
                case .stop, .stopAll: true
                default: false
                }
            }
            if commands.isEmpty { commands = [.stop(activity: spoken)] }
            return ("stop \(spoken)", commands)
        case .stopAll:
            return ("stop everything", [.stopAll])
        case .stopEntry:
            return ("", [])
        }
    }

    /// Saves the transcript first, then applies what it means. Returns the message to show or say.
    private func apply(_ action: PendingCommand.Action, captureID: UUID, source: EntrySource, at date: Date) -> String {
        let (text, commands) = commands(for: action)
        let record = CaptureRecord(text: text, capturedAt: date, source: source)
        record.id = captureID
        context.insert(record)
        save()
        let message = interpret(record, commands: commands)
        save()
        return message
    }

    // MARK: - Queue for when the store is closed

    /// Returns false if even the queue can't be written (before the first unlock after a restart).
    private func enqueue(_ action: PendingCommand.Action, source: EntrySource, at date: Date) -> Bool {
        do {
            try PendingCommandFile.append(PendingCommand(action: action, source: source.rawValue, createdAt: date))
            return true
        } catch {
            logger.error("Store closed and couldn't queue the command: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Replays queued commands oldest first; each leaves the queue only once it's saved in the store.
    private func drainPendingCommands() -> Int {
        let queued: [PendingCommand]
        do {
            queued = try PendingCommandFile.read()
        } catch {
            logger.error("Couldn't read queued commands: \(error.localizedDescription, privacy: .public)")
            return 0
        }
        guard !queued.isEmpty else { return 0 }
        let done = PendingCommandQueue.drain(
            queued,
            apply: replay,
            remove: { command in
                do {
                    try PendingCommandFile.remove(id: command.id)
                    return true
                } catch {
                    self.logger.error("Couldn't remove a replayed command: \(error.localizedDescription, privacy: .public)")
                    return false
                }
            }
        )
        logger.info("Replayed \(done.count) of \(queued.count) queued commands")
        return done.count
    }

    private func replay(_ command: PendingCommand) -> Bool {
        let source = EntrySource(rawValue: command.source) ?? .siri
        switch command.action {
        case .stopEntry(let id):
            if let entry = findEntry(id: id), entry.isRunning {
                entry.endedAt = max(command.createdAt, entry.startedAt)
            }
        default:
            // The capture keeps the command's id, so one saved just before a crash isn't added twice.
            let id = command.id
            var descriptor = FetchDescriptor<CaptureRecord>(predicate: #Predicate<CaptureRecord> { $0.id == id })
            descriptor.fetchLimit = 1
            if ((try? context.fetchCount(descriptor)) ?? 0) == 0 {
                _ = apply(command.action, captureID: id, source: source, at: command.createdAt)
            }
        }
        return saveReportingSuccess()
    }

    /// Finishes interpreting transcripts that were saved but not processed (e.g. the app was killed mid-way).
    func reprocessPendingCaptures() async {
        guard await ensureReady() else { return }
        let descriptor = FetchDescriptor<CaptureRecord>(
            predicate: #Predicate<CaptureRecord> { $0.interpretedAt == nil },
            sortBy: [SortDescriptor(\.capturedAt)]
        )
        guard let pending = try? context.fetch(descriptor), !pending.isEmpty else { return }
        for record in pending {
            _ = interpret(record, commands: CommandParser.parse(record.text))
        }
        save()
        await refreshSurfaces()
    }

    private func interpret(_ record: CaptureRecord, commands: [ParsedCommand]) -> String {
        let running = runningEntries()
        let resolution = CommandResolver.resolveWithConfidence(
            commands,
            running: running.map { RunningActivity(id: $0.id, name: $0.name, startedAt: $0.startedAt) },
            rawText: record.text
        )
        let plan = resolution.actions
        record.lowConfidenceStopIDs = resolution.lowConfidenceStops

        var messages: [String] = []
        for action in plan {
            switch action {
            case .start(let name):
                let entry = TimeEntry(
                    kind: .activity, name: name, startedAt: record.capturedAt,
                    rawTranscript: record.text, source: record.source
                )
                entry.captureID = record.id
                context.insert(entry)
                messages.append("Started \(name)")

            case .stop(let id):
                guard let entry = running.first(where: { $0.id == id }) else { continue }
                entry.endedAt = max(record.capturedAt, entry.startedAt)
                entry.stoppedByCaptureID = record.id
                messages.append("Stopped \(entry.name) · \(DurationFormatting.short(entry.duration()))")

            case .alreadyRunning(let id):
                let name = running.first(where: { $0.id == id })?.name ?? "That"
                messages.append("\(name) is already running")

            case .note(let text):
                insertNote(text: text, record: record)
                messages.append("Saved as a note")

            case .noMatch(let query, let text):
                insertNote(text: text, record: record)
                messages.append("Nothing called \u{201C}\(query)\u{201D} is running, so I saved it as a note")

            case .nothingRunning:
                messages.append("Nothing is running right now")
            }
        }

        // The local result is already applied; unclear parts get a second opinion from the LLM later.
        let unclear = plan.contains {
            switch $0 {
            case .note, .noMatch: true
            default: false
            }
        }
        if (unclear || !resolution.lowConfidenceStops.isEmpty) && AISettings.isActive {
            record.aiStatus = .pending
        }

        let outcome = messages.isEmpty ? "Saved" : messages.joined(separator: "\n")
        record.interpretedAt = Date()
        record.outcome = outcome
        return outcome
    }

    private func insertNote(text: String, record: CaptureRecord) {
        let note = TimeEntry(
            kind: .note, name: text, startedAt: record.capturedAt, endedAt: record.capturedAt,
            rawTranscript: record.text, source: record.source
        )
        note.captureID = record.id
        context.insert(note)
    }

    // MARK: - Direct edits (taps, Live Activity button, Today view)

    func stop(entryID: UUID, at date: Date = Date()) async {
        guard await ensureReady() else {
            _ = enqueue(.stopEntry(id: entryID), source: .liveActivity, at: date)
            return
        }
        guard let entry = findEntry(id: entryID), entry.isRunning else { return }
        entry.endedAt = max(date, entry.startedAt)
        save()
        await refreshSurfaces()
    }

    func addManualEntry(name: String, startedAt: Date, endedAt: Date?) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        context.insert(TimeEntry(
            kind: .activity, name: TextNormalizer.displayName(trimmed), startedAt: startedAt,
            endedAt: endedAt, rawTranscript: "", source: .manual
        ))
        save()
        await refreshSurfaces()
    }

    func delete(_ entry: TimeEntry) async {
        context.delete(entry)
        save()
        await refreshSurfaces()
    }

    /// Call after editing a `TimeEntry`'s properties directly.
    func commitEdits() async {
        save()
        await refreshSurfaces()
    }

    #if DEBUG
    /// Sample data for screenshots and trying the UI. Launch with `-TTDemoData`; only runs on an empty store.
    func seedDemoDataIfEmpty() async {
        guard ((try? context.fetchCount(FetchDescriptor<TimeEntry>())) ?? 0) == 0 else { return }
        let now = Date()
        func minutesAgo(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        func daysAgo(_ days: Double, hour: Double) -> Date {
            Calendar.current.startOfDay(for: now).addingTimeInterval(-days * 86400 + hour * 3600)
        }
        func done(_ name: String, _ category: String, from start: Date, minutes: Double) -> TimeEntry {
            let entry = TimeEntry(kind: .activity, name: name, startedAt: start, endedAt: start.addingTimeInterval(minutes * 60), rawTranscript: "starting \(name.lowercased())", source: .voice)
            entry.category = category
            entry.categorySourceRaw = CategorySource.cache.rawValue
            return entry
        }
        var samples: [TimeEntry] = [
            TimeEntry(kind: .activity, name: "Vacuuming", startedAt: minutesAgo(215), rawTranscript: "starting vacuuming", source: .voice),
            done("Cooking dinner", "Cooking", from: minutesAgo(150), minutes: 45),
            TimeEntry(kind: .note, name: "Remember to buy soap", startedAt: minutesAgo(90), endedAt: minutesAgo(90), rawTranscript: "Remember to buy soap", source: .voice),
            TimeEntry(kind: .activity, name: "Laundry", startedAt: minutesAgo(40), rawTranscript: "I'm doing laundry", source: .siri),
            TimeEntry(kind: .activity, name: "Dishes", startedAt: minutesAgo(12), rawTranscript: "starting the dishes", source: .voice),
            done("School run", "Kids", from: minutesAgo(400), minutes: 35),
            done("Yoga", "Self-care", from: minutesAgo(470), minutes: 30),
        ]
        for day in 1...3 {
            let d = Double(day)
            samples += [
                done("Vacuuming", "Chores", from: daysAgo(d, hour: 10), minutes: 25 + d * 3),
                done("Cooking dinner", "Cooking", from: daysAgo(d, hour: 18), minutes: 40 + d * 5),
                done("School run", "Kids", from: daysAgo(d, hour: 8), minutes: 30),
                done("Groceries", "Errands", from: daysAgo(d, hour: 14), minutes: 50),
            ]
        }
        for (key, category) in [("vacuum", "Chores"), ("cook dinner", "Cooking"), ("school run", "Kids"), ("grocery", "Errands"), ("yoga", "Self-care")] {
            context.insert(CategoryAssignment(key: key, category: category, source: .ai))
        }
        for sample in samples {
            context.insert(sample)
        }
        save()
        await refreshSurfaces()
    }
    #endif

    // MARK: - Side effects

    func refreshSurfaces() async {
        // Never publish "nothing running" just because the store isn't open.
        guard isReady else { return }
        let running = runningEntries().map(RunningSnapshot.init)
        RunningSnapshotFile.write(running)
        WidgetCenter.shared.reloadAllTimelines()
        await LiveActivityManager.sync(running: running)
        onChange?()
    }

    func save() {
        saveReportingSuccess()
    }

    @discardableResult
    private func saveReportingSuccess() -> Bool {
        guard context.hasChanges else { return true }
        do {
            try context.save()
            return true
        } catch {
            // Changes stay in the context and autosave retries; log so it shows in Console.
            logger.fault("Save failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
