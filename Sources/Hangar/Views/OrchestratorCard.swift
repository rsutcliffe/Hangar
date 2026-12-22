import SwiftUI

/// What the runner orchestrator reports about itself, from its state file. Text from the file is always shown verbatim:
/// never as Markdown, never as a link.
struct OrchestratorCard: View {
    struct Row: Equatable {
        var host: String
        var text: String
        var age: String
        /// The writer's own text, shown small under the plain line when it says more than that line does.
        var detail = ""
        /// False for a warning: nothing is stopped, so it is not shown in red.
        var critical = true
    }

    enum Part: Equatable {
        /// Nothing read yet, and too soon after launch to say the orchestrator is silent.
        case reading
        case notReporting(String)
        /// The Mac's name and the same detail line.
        case cannotReach(String, String)
        case needsUpdate
        case noProblems
        case problems([Row])
        /// Each Mac the orchestrator places jobs on, and whether it is paused.
        case macs([Mac])
        case recommendations([String])
        case events(inLast24h: Int?, [Row])
        case typicalWait(String)
    }

    struct Mac: Equatable {
        var host: String
        var paused = false
    }

    let parts: [Part]
    var now = Date()
    /// Pauses a Mac as the entry says, and resumes one. Without them the Macs are listed with no buttons.
    var pause: ((String, PauseEntry) -> Void)?
    var resume: ((String) -> Void)?
    /// The "Pause now" choice waiting for its confirmation.
    @State private var moving: (host: String, length: PauseLength)?

    /// The card's contents from top to bottom; empty when there is no card (no state, and none ever seen).
    nonisolated static func sections(state: OrchestratorState?, seen: Bool, otherVersion: Bool, lost: OrchestratorState.Lost? = nil,
                                     now: Date, startedAt: Date? = nil) -> [Part] {
        func age(_ date: Date?) -> String { date.map { Format.duration(now.timeIntervalSince($0)) } ?? "" }
        guard let state, !state.isStale(now: now) else {
            if otherVersion { return [.needsUpdate] }
            guard state != nil || seen else { return [] }
            // One failed read at launch is not silence: a held state is allowed this long before it counts as stale.
            if state == nil, lost == nil, let startedAt, now.timeIntervalSince(startedAt) < OrchestratorState.staleAfter { return [.reading] }
            let detail = state.map { "Last heartbeat \(age($0.heartbeat)) ago" } ?? "No heartbeat read since Hangar started"
            let unlock = " It refused Hangar's SSH key: if it has just restarted, unlock it over SSH, then log in at its desktop."
            return [lost.map { .cannotReach($0.mac, $0.locked ? detail + "." + unlock : detail) } ?? .notReporting(detail)]
        }
        let problems = (state.problems ?? []).map {
            Row(host: $0.host ?? "", text: $0.cardLine, age: age($0.since), detail: $0.cardLine.contains($0.summary) ? "" : $0.summary,
                critical: $0.plain.critical)
        }
        var parts: [Part] = [problems.isEmpty ? .noProblems : .problems(problems)]
        let pausable = PauseRule.hosts(state: state, now: now), paused = PauseRule.reported(state, now: now)
        if !pausable.isEmpty { parts.append(.macs(pausable.map { Mac(host: $0, paused: paused[$0] != nil) })) }
        let advice = (state.recommendations ?? []).compactMap(\.text.nonEmpty)
        if !advice.isEmpty { parts.append(.recommendations(advice)) }
        // The file lists events newest last; the card shows the newest first.
        let events = (state.events ?? []).suffix(5).reversed().map { Row(host: $0.host ?? "", text: eventText($0), age: age($0.time)) }
        if !events.isEmpty || state.eventsTotal24h != nil { parts.append(.events(inLast24h: state.eventsTotal24h, events)) }
        if let line = waitLine(days: state.days, now: now) { parts.append(.typicalWait(line)) }
        return parts
    }

    /// What happened, then the writer's text: on its own that can be a bare runner name, and it is the same when a problem
    /// opens and closes.
    private nonisolated static func eventText(_ event: OrchestratorState.Event) -> String {
        let labels = ["idle_removed": "Idle runner removed", "hung_release": "Hung runner released", "failed_start": "Runner failed to start",
                      "runner_error": "Runner error", "count_mismatch": "Waiting count mismatch", "problem_opened": "Problem opened",
                      "problem_closed": "Problem closed", "memory_kill": "Memory kill",
                      "priority_on": "Priority on", "priority_off": "Priority off", "vm_recovered": "Frozen VM restarted",
                      "host_paused": "Paused for CI", "host_resumed": "Taking CI jobs again", "pause_cancelled": "Runs cancelled to move them",
                      "pause_rerun": "Runs started again on another Mac", "pause_rerun_failed": "Not run again",
                      "stuck_run_rerun": "Stuck runs started again", "stuck_run_rerun_failed": "Stuck run not started again"]
        let label = event.kind.nonEmpty.map { labels[$0] ?? $0.replacingOccurrences(of: "_", with: " ") } ?? "Event"
        return event.text.nonEmpty.map { "\(label): \($0)" } ?? label
    }

    /// "Typical wait" is the runs-weighted mean of each set's `waitP50Sec`, so it is not a median of all jobs. Days are UTC
    /// dates. nil with nothing for today; no comparison with nothing in the 7 days before.
    nonisolated static func waitLine(days: [OrchestratorState.Day]?, now: Date) -> String? {
        let today = utcDay(now), weekAgo = utcDay(now.addingTimeInterval(-7 * 86_400))
        guard let now = typicalWait(days: days, include: { $0 == today }) else { return nil }
        let before = typicalWait(days: days) { $0 >= weekAgo && $0 < today }
        return "Typical wait today \(now)" + (before.map { ", previous 7 days \($0)" } ?? "")
    }

    /// A date as the file names its days.
    nonisolated static func utcDay(_ date: Date) -> String { date.formatted(.iso8601.year().month().day()) }

    /// The runs-weighted mean wait over the days `include` accepts, as text; nil when none of them has a recorded wait.
    nonisolated static func typicalWait(days: [OrchestratorState.Day]?, include: (String) -> Bool) -> String? {
        var runs = 0.0, total = 0.0                 // Double: numbers from a file must not be able to overflow
        for d in days ?? [] where d.date.map(include) == true {
            for set in (d.sets ?? [:]).values {
                guard let n = set.runs, n > 0, let wait = set.waitP50Sec else { continue }
                // The file writes zeros when it recorded no wait. Samples (today only) or a figure above zero show it did.
                // shortcut: a closed day whose recorded p90 was under a second is left out too; the file keeps no sample count.
                guard set.waitSamplesSec?.isEmpty == false || wait > 0 || (set.waitP90Sec ?? 0) > 0 else { continue }
                runs += Double(n); total += Double(n) * Double(wait)
            }
        }
        guard runs > 0 else { return nil }
        let seconds = Int(min(1e9, max(0, (total / runs).rounded())))
        if seconds < 60 { return "\(seconds)s" }
        if seconds >= 3600 { return Format.duration(TimeInterval(seconds)) }
        return seconds % 60 == 0 ? "\(seconds / 60)m" : "\(seconds / 60)m \(seconds % 60)s"
    }

    private var macs: [Mac] {
        for case .macs(let macs) in parts { return macs }
        return []
    }

    var body: some View {
        CollapsibleSection(.orchestrator, title: "Orchestrator", summary: .orchestrator(parts)) {
            EmptyView()
        } accessory: {
            // In the header, like Prioritise, so it is there whether or not the section is collapsed.
            if !macs.isEmpty, let pause, let resume {
                Menu("Pause a Mac") {
                    ForEach(macs, id: \.host) { mac in
                        if mac.paused {
                            Button { resume(mac.host) } label: { Text(verbatim: "Resume \(mac.host)") }
                        } else {
                            Menu { lengths { pause(mac.host, PauseEntry(until: $0.end(from: Date()))) } } label: {
                                Text(verbatim: "Pause \(mac.host): its jobs finish")
                            }
                            Menu { lengths { moving = (mac.host, $0) } } label: {
                                Text(verbatim: "Pause \(mac.host) now: its jobs move")
                            }
                        }
                    }
                }
                .menuStyle(.borderlessButton).font(.system(size: 11)).fixedSize()
                .help("Take a Mac out of CI for a while, to use it for other work")
            }
        } content: {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                Divider().overlay(Theme.line)
                section(part).padding(.vertical, 8)
            }
        }
        .confirmationDialog(Text(verbatim: "Stop the jobs running on \(moving?.host ?? "") and run them again on another Mac?"),
                            isPresented: Binding(get: { moving != nil }, set: { if !$0 { moving = nil } }), titleVisibility: .visible) {
            Button("Pause now", role: .destructive) {
                if let m = moving { pause?(m.host, PauseEntry(until: m.length.end(from: Date()), now: true)) }
                moving = nil
            }
        } message: {
            Text("Each run with a job there is cancelled, then its cancelled jobs start again. A cancelled run also restarts its jobs on other Macs.")
        }
    }

    /// The three lengths a pause can have, as menu items.
    private func lengths(_ choose: @escaping (PauseLength) -> Void) -> some View {
        ForEach(PauseLength.allCases, id: \.self) { length in
            Button(length.label(from: now)) { choose(length) }
        }
    }

    @ViewBuilder private func section(_ part: Part) -> some View {
        switch part {
        case .reading:
            Text("Reading the orchestrator's state…").font(.system(size: 12)).foregroundStyle(Theme.muted)
        case .notReporting(let detail):
            silent("Orchestrator not reporting", detail)
        case .cannotReach(let mac, let detail):
            silent("Cannot reach \(mac)", detail)
        case .needsUpdate:
            Text("Hangar needs updating to read the orchestrator's state").font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.problemText)
        case .noProblems:
            Text("No problems").font(.system(size: 12)).foregroundStyle(Theme.muted)
        case .problems(let rows):
            list(rows, color: Theme.problemText)
        case .macs(let macs):
            VStack(alignment: .leading, spacing: 4) {
                heading("Macs")
                ForEach(macs, id: \.host) { mac in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(verbatim: mac.host).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                            .frame(width: 130, alignment: .leading)
                        Text(mac.paused ? "Paused for CI" : "Taking CI jobs").font(.system(size: 12))
                            .foregroundStyle(mac.paused ? Theme.problemText : Theme.muted).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        case .recommendations(let advice):
            VStack(alignment: .leading, spacing: 4) {
                heading("Recommendations")
                ForEach(Array(advice.enumerated()), id: \.offset) { _, text in wrapped(text) }
            }
        case .events(let total, let rows):
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    heading("Recent events")
                    Spacer()
                    if let total { Text("\(total) in the last 24 hours").font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.muted) }
                }
                list(rows, color: Theme.text)
            }
        case .typicalWait(let line):
            Text(line).font(.system(size: 12)).monospacedDigit()
        }
    }

    /// Why there is nothing current to show, and since when. A Mac's name is shown verbatim, like other text from outside.
    private func silent(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.problemText)
            Text(detail).font(.system(size: 11)).foregroundStyle(Theme.muted)
        }
    }

    /// Rows of host, text and age. A row with no host gives the text the whole width.
    private func list(_ rows: [Row], color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    if !row.host.isEmpty {
                        Text(verbatim: row.host).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                            .frame(width: 130, alignment: .leading)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        wrapped(row.text).foregroundStyle(row.critical ? color : Theme.warnText)
                        if !row.detail.isEmpty {
                            Text(verbatim: row.detail).font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.muted)
                                .lineLimit(4).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    Text(row.age).font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.muted)
                        .frame(width: 52, alignment: .trailing)
                }
            }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.muted)
    }

    /// File text wraps inside the card's width. Eight lines hold the 300 characters the writer cuts it to, and stop a longer
    /// one from taking over the window.
    private func wrapped(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 12)).lineLimit(8).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).help(Text(verbatim: text))
    }
}
