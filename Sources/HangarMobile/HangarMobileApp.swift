import SwiftUI

@main
struct HangarMobileApp: App {
    var body: some Scene {
        WindowGroup { ReadingView(demo: PhoneSnapshot.Sample(arguments: CommandLine.arguments)) }
    }
}

/// The Mac's latest reading on one screen, most urgent first: one column on iPhone, two where there is room.
struct ReadingView: View {
    /// Made-up data instead of iCloud, for screenshots and checking each state.
    var demo: PhoneSnapshot.Sample?
    @State private var snapshot: PhoneSnapshot?
    @State private var error: String?
    @State private var loaded = false
    @State private var reading: Task<Void, Never>?
    @Environment(\.scenePhase) private var phase
    @Environment(\.horizontalSizeClass) private var width

    var body: some View {
        // Two sections: what is happening now, and the slower questions.
        TabView {
            Tab("Now", systemImage: "bolt.horizontal") { page { content(now: $0) } }
            Tab("Insights", systemImage: "chart.bar.xaxis") { page { InsightsView(snapshot: snapshot, now: $0) } }
        }
        // Reads on opening and every 30 seconds while the app is in front.
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private func page(@ViewBuilder _ content: @escaping (Date) -> some View) -> some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 5)) { context in
                ScrollView {
                    content(context.date)
                        .padding(.horizontal, 16).padding(.bottom, 32)
                        .frame(maxWidth: 1100).frame(maxWidth: .infinity)
                }
                .refreshable { await load() }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Hangar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { if demo == nil, CloudSnapshot.containerID != nil { AlertsButton() } }
        }
    }

    /// One read at a time: a pull to refresh during a read waits for that one.
    private func load() async {
        if let reading { return await reading.value }
        let task = Task { await read() }
        reading = task
        await task.value
        reading = nil
    }

    private func read() async {
        if let demo { snapshot = demo.snapshot(now: Date()); loaded = true; return }
        do {
            snapshot = try await CloudSnapshot.fetch()
            error = nil
        } catch {
            // A read cut short because the app went to the background or a newer read began is not a failure to report.
            if Task.isCancelled || CloudSnapshot.wasCancelled(error) { return }
            self.error = error.localizedDescription       // the last reading stays on screen, with its age
        }
        loaded = true
    }

    @ViewBuilder private func content(now: Date) -> some View {
        if let s = snapshot {
            let stale = s.isStale(now: now)
            VStack(alignment: .leading, spacing: 28) {
                StatusHeader(snapshot: s, now: now, error: error)
                Group {
                    if width == .regular {
                        HStack(alignment: .top, spacing: 20) {
                            VStack(spacing: 28) { FlowSection(snapshot: s, now: now); AttentionSection(snapshot: s, now: now); RunningSection(snapshot: s, now: now); UpNextSection(snapshot: s, now: now) }
                            VStack(spacing: 28) { ActivitySection(snapshot: s); MacsSection(snapshot: s); FailuresSection(snapshot: s) }
                        }
                    } else {
                        VStack(spacing: 28) {
                            FlowSection(snapshot: s, now: now); AttentionSection(snapshot: s, now: now); RunningSection(snapshot: s, now: now); UpNextSection(snapshot: s, now: now)
                            ActivitySection(snapshot: s); MacsSection(snapshot: s); FailuresSection(snapshot: s)
                        }
                    }
                }
                // An old reading is not the present: it stays readable, and plainly not current.
                .opacity(stale ? 0.45 : 1)
            }
            .padding(.top, 8)
        } else if !loaded {
            ProgressView().padding(.top, 120)
        } else if let error {
            ContentUnavailableView("Cannot read from iCloud", systemImage: "exclamationmark.icloud", description: Text(verbatim: error))
                .padding(.top, 60)
        } else {
            ContentUnavailableView {
                Label("No reading yet", systemImage: "macbook.and.iphone")
            } description: {
                Text("On your Mac, open Hangar, then Settings, and turn on “Share with my iPhone and iPad”.\n\nThe Mac and this device must use the same Apple Account, with iCloud on.")
            }
            .padding(.top, 60)
        }
    }
}
