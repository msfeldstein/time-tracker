import SwiftData
import SwiftUI
import TimeTrackerCore
import UIKit

@main
struct TimeTrackerApp: App {
    @State private var voice = VoiceCaptureController()

    init() {
        StoreRetry.start()
    }

    var body: some Scene {
        WindowGroup {
            StoreGate()
                .environment(voice)
        }
    }
}

/// iOS can launch the app in the background (prewarming, Lock Screen intents, Siri) before the
/// store can be opened. When the phone is unlocked, open it and replay anything queued meanwhile,
/// even if no window is on screen.
@MainActor
enum StoreRetry {
    private static var observer: NSObjectProtocol?

    static func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                await EntryService.shared.ensureReady()
            }
        }
    }
}

/// Shows the app once the store is open, and a plain waiting screen until then. Never shows an
/// empty stand-in store. Once open, it stays open for the life of the process.
struct StoreGate: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var container: ModelContainer?
    @State private var failure: StoreUnavailableReason?

    var body: some View {
        if let container {
            RootView()
                .modelContainer(container)
        } else {
            WaitingForStoreView(failure: failure)
                .onOpenURL { url in
                    // Kept in shared defaults; RootView picks it up once it appears.
                    if url.scheme == AppConfig.urlScheme, url.host() == "listen" {
                        ListenRequest.post()
                    }
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active { attemptOpen() }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                    attemptOpen()
                }
        }
    }

    private func attemptOpen() {
        Task {
            if await EntryService.shared.ensureReady() {
                container = SharedStore.containerIfAvailable()
            } else {
                failure = SharedStore.lastFailure
            }
        }
    }
}

private struct WaitingForStoreView: View {
    let failure: StoreUnavailableReason?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.fill")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Unlock your iPhone to see your entries")
                .font(.headline)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(32)
    }

    private var detail: String {
        if case .openFailed = failure {
            return "Your entries are still saved on this iPhone, but they couldn\u{2019}t be opened just now. Close Time Tracker and open it again."
        }
        return "Your entries are saved on this iPhone. They\u{2019}ll appear as soon as it\u{2019}s unlocked."
    }
}

enum RootTab: Hashable {
    case track
    case summary
}

/// Routes the "open and listen" entry points (widget URL, control, Siri, Back Tap) into the mic.
struct RootView: View {
    @Environment(VoiceCaptureController.self) private var voice
    @Environment(\.scenePhase) private var scenePhase
    @State private var listenWhenActive = false
    @State private var didLaunch = false
    @State private var tab: RootTab = RootView.initialTab()

    var body: some View {
        TabView(selection: $tab) {
            Tab("Track", systemImage: "mic.fill", value: RootTab.track) {
                HomeView()
            }
            Tab("Summary", systemImage: "chart.bar.fill", value: RootTab.summary) {
                SummaryView()
            }
        }
            .onOpenURL { url in
                guard url.scheme == AppConfig.urlScheme else { return }
                if url.host() == "listen" {
                    requestListen()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: ListenRequest.notification)) { _ in
                if ListenRequest.consume() {
                    requestListen()
                }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                guard phase == .active else { return }
                if ListenRequest.consume() {
                    listenWhenActive = true
                }
                if listenWhenActive {
                    listenWhenActive = false
                    voice.start()
                }
                Task {
                    if !didLaunch {
                        didLaunch = true
                        // The app is on screen, so the phone is unlocked: a good moment to make
                        // sure Lock Screen intents can read the Keychain and the store later.
                        KeychainStore.migrateAccessibility()
                        await EntryService.shared.reprocessPendingCaptures()
                        #if DEBUG
                        if ProcessInfo.processInfo.arguments.contains("-TTDemoData") {
                            await EntryService.shared.seedDemoDataIfEmpty()
                        }
                        #endif
                        AIWorker.shared.start()
                    }
                    await EntryService.shared.refreshSurfaces()
                }
            }
    }

    /// Debug launch arguments used by CI screenshots: `-TTOpenSummary`, `-TTOpenToday` (Summary scrolled to today's entries).
    nonisolated static func initialTab() -> RootTab {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-TTOpenSummary") || arguments.contains("-TTOpenToday") { return .summary }
        #endif
        return .track
    }

    private func requestListen() {
        tab = .track
        if scenePhase == .active {
            voice.start()
        } else {
            listenWhenActive = true
        }
    }
}
