import SwiftUI

/// What the menu bar says about the runners and the queue.
enum MenuBarSummary {
    static func title(problems: Int) -> String { problems == 0 ? "No problems" : problems == 1 ? "1 problem" : "\(problems) problems" }

    static func lines(runners: [Runner], outages: Set<String>, queued: Int, stuck: Int, onDemandBusy: Int) -> [String] {
        let wrong = runners.filter { $0.state.isProblem || $0.restartFailed || ($0.state == .offline && outages.contains($0.id)) }
        let running = runners.filter { $0.state == .running }.count + onDemandBusy
        return wrong.map { "\($0.id): \($0.restartFailed ? "did not come back" : $0.state.rawValue)" }
            + ["\(running) running · \(queued) queued" + (stuck > 0 ? " · \(stuck) stuck" : "")]
    }
}

/// The menu under Hangar's menu bar item.
struct MenuBarMenu: View {
    var store: MonitorStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(MenuBarSummary.title(problems: ProblemBadge.count(store.runners, outages: store.outageTracker.outages)))
        ForEach(MenuBarSummary.lines(runners: store.runners, outages: store.outageTracker.outages, queued: store.queue.count,
                                     stuck: store.queue.stuckCount, onDemandBusy: store.onDemand.filter(\.busy).count), id: \.self) { Text(verbatim: $0) }
        Text(Freshness.ageText(lastSuccess: store.lastSuccess, now: Date()))
        Divider()
        Button("Open Hangar") { openMain() }
        Button("Refresh Now") { Task { await store.refresh() } }
        SettingsLink { Text("Settings…") }
        Divider()
        Button("Quit Hangar") { NSApplication.shared.terminate(nil) }
    }

    /// The window that is already there, else a new one: a window group would otherwise open a second.
    private func openMain() {
        NSApplication.shared.activate()
        if let w = NSApplication.shared.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) { w.makeKeyAndOrderFront(nil) }
        else { openWindow(id: "main") }
    }
}

/// The item itself: a rack, or a warning triangle with the number of problems.
struct MenuBarLabel: View {
    var store: MonitorStore

    var body: some View {
        let problems = ProblemBadge.count(store.runners, outages: store.outageTracker.outages)
        HStack(spacing: 3) {
            Image(systemName: problems > 0 ? "exclamationmark.triangle.fill" : "server.rack")
            if problems > 0 { Text("\(problems)") }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Hangar: \(MenuBarSummary.title(problems: problems))")
    }
}
