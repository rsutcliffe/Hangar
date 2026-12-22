import SwiftUI

@main
struct HangarMobileApp: App {
    var body: some Scene {
        WindowGroup { ReadingView(demo: CommandLine.arguments.contains("--demo")) }
    }
}

/// The Mac's latest reading, on one screen: one column on iPhone, two or more where there is room.
struct ReadingView: View {
    var demo = false
    @State private var snapshot: PhoneSnapshot?
    @State private var error: String?
    @State private var loaded = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        status(now: context.date)
                        if let s = snapshot { sections(s, now: context.date) }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .refreshable { await load() }
            }
            .navigationTitle("Hangar")
            .background(Color(.systemGroupedBackground))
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

    private func load() async {
        if demo { snapshot = .sample(now: Date()); loaded = true; return }
        do {
            snapshot = try await CloudSnapshot.fetch()
            error = nil
        } catch {
            self.error = error.localizedDescription       // the last reading stays on screen, with its time
        }
        loaded = true
    }

    @ViewBuilder private func status(now: Date) -> some View {
        if let error { banner(error, "exclamationmark.icloud") }
        if let s = snapshot {
            Text("As of \(Format.shortDateTime(s.taken))").font(.footnote).foregroundStyle(.secondary)
            if s.isStale(now: now) {
                banner("No new reading for \(Format.duration(now.timeIntervalSince(s.taken))). Check that the Mac is awake and Hangar is open.", "clock.badge.exclamationmark")
            }
            if let w = s.warning { banner(w, "exclamationmark.triangle") }
            ForEach(Array(s.alerts.enumerated()), id: \.offset) { _, a in banner(a, "exclamationmark.triangle") }
        } else if !loaded {
            ProgressView()
        } else if error == nil {
            ContentUnavailableView("No reading yet", systemImage: "macbook.and.iphone",
                                   description: Text("On your Mac, open Hangar ▸ Settings and turn on “Share with my iPhone and iPad”. Both must use the same Apple Account."))
        }
    }

    private func banner(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol).font(.subheadline).foregroundStyle(.red)
    }

    private func sections(_ s: PhoneSnapshot, now: Date) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
            card("Macs", empty: "No Macs", s.macs) { mac in
                row(mac.name, trailing: mac.reachable ? "Reachable" : "Unreachable", red: !mac.reachable, mac.notes)
            }
            card("Runners", empty: "No runners running", s.runners) { r in
                row(r.name, trailing: r.state, red: r.problem, [r.mac, r.job ?? ""])
            }
            card("Up next", empty: "Queue is empty", s.queue) { q in
                row(q.title, trailing: Format.duration(now.timeIntervalSince(q.since)), [q.job])
            }
            card("Recent failures", empty: "None recently", s.failures) { f in
                row(f.repo, trailing: f.time.map { Format.shortDateTime($0) } ?? "", [f.job, f.detail])
            }
        }
    }

    private func card<Item>(_ title: String, empty: String, _ items: [Item], @ViewBuilder row: @escaping (Item) -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            if items.isEmpty { Text(empty).font(.subheadline).foregroundStyle(.secondary) }
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in row(item) }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private func row(_ title: String, trailing: String, red: Bool = false, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: title).font(.subheadline.weight(.semibold))
                Spacer()
                Text(verbatim: trailing).font(.footnote).foregroundStyle(red ? Color.red : Color.secondary)
            }
            ForEach(Array(lines.filter { !$0.isEmpty }.enumerated()), id: \.offset) { _, line in
                Text(verbatim: line).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

extension PhoneSnapshot {
    /// Made-up data for `--demo` and screenshots.
    static func sample(now: Date) -> PhoneSnapshot {
        var s = PhoneSnapshot(taken: now)
        s.alerts = ["build-mac is paused"]
        s.macs = [Mac(name: "mac-mini", reachable: true), Mac(name: "build-mac", reachable: false, notes: ["Mac swap 80% full"])]
        s.runners = [Runner(name: "web-build", mac: "mac-mini", state: "Running", job: "CI · web #12"),
                     Runner(name: "api-test", mac: "build-mac", state: "Stalled", problem: true, job: "CI · api #4")]
        s.queue = [Queued(title: "CI · web #13", job: "test", since: now.addingTimeInterval(-240))]
        s.failures = [Failure(time: now.addingTimeInterval(-900), repo: "web", job: "Lint", detail: "Run npm run lint")]
        return s
    }
}
