import Charts
import SwiftUI

extension PhoneSnapshot {
    /// What needs a person. A reading from the first build has only plain lines.
    var attention: [Issue] { issues ?? alerts.map { Issue(title: $0, body: "") } }
    /// Runners with a job on them, or stopped on one: the stalled and failed first.
    var active: [Runner] {
        runners.filter { $0.busy ?? ($0.state == "Running") || $0.problem }.sorted { $0.problem && !$1.problem }
    }
    var busyCount: Int { runners.filter { $0.busy ?? ($0.state == "Running") }.count }
}

/// One sentence that answers "is anything wrong?", and how old the answer is.
struct StatusHeader: View {
    var snapshot: PhoneSnapshot
    var now: Date
    var error: String?

    private var stale: Bool { snapshot.isStale(now: now) }

    private var headline: (text: String, problem: Bool) {
        let issues = snapshot.attention, busy = snapshot.busyCount, waiting = snapshot.queue.count
        if stale { return ("No reading for \(Format.duration(now.timeIntervalSince(snapshot.taken)))", false) }
        if issues.count == 1 { return (issues[0].title, true) }
        if issues.count > 1 { return ("\(issues.count) things need attention", true) }
        if busy > 0 { return (busy == 1 ? "1 job running" : "\(busy) jobs running", false) }
        if waiting > 0 { return (waiting == 1 ? "1 job waiting" : "\(waiting) jobs waiting", false) }
        return ("All clear", false)
    }

    private var detail: String {
        let from = snapshot.source.map { " from \($0)" } ?? ""
        if stale { return "The last reading\(from) was \(snapshot.taken.ago(from: now)). Check that the Mac is awake and Hangar is open." }
        let waiting = snapshot.queue.count, busy = snapshot.busyCount
        let counts = [busy > 0 ? "\(busy) running" : "", waiting > 0 ? "\(waiting) waiting" : ""].filter { !$0.isEmpty }
        return (counts.isEmpty || snapshot.attention.isEmpty ? "" : counts.joined(separator: " · ") + " · ") + "Updated \(snapshot.taken.ago(from: now))\(from)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: headline.text).font(.largeTitle.weight(.bold))
                .foregroundStyle(headline.problem ? Theme.problem : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: detail).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            if let error {
                Label { Text(verbatim: "Cannot read from iCloud: \(error)") } icon: { Image(systemName: "exclamationmark.icloud") }
                    .font(.subheadline).foregroundStyle(Theme.problemText)
            }
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }
}

struct AttentionSection: View {
    var snapshot: PhoneSnapshot
    var now: Date

    var body: some View {
        let issues = snapshot.attention
        if !issues.isEmpty {
            SectionBox(title: "Needs attention", trailing: "\(issues.count)", problem: true) {
                Rows(items: issues) { issue in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: issue.critical ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                            .foregroundStyle(Theme.problem).accessibilityLabel(issue.critical ? "Critical" : "Warning")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: issue.title).font(.headline)
                            if !issue.body.isEmpty { Text(verbatim: issue.body).font(.subheadline) }
                            if let since = issue.since {
                                Text(verbatim: "For \(Format.duration(now.timeIntervalSince(since)))").font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

struct RunningSection: View {
    var snapshot: PhoneSnapshot
    var now: Date

    var body: some View {
        let jobs = snapshot.active
        SectionBox(title: "Running now", trailing: jobs.isEmpty ? "" : "\(jobs.count)") {
            if jobs.isEmpty { EmptyRow(text: "Nothing is running") }
            Rows(items: jobs) { r in OpensOnGitHub(url: r.url) { JobRow(runner: r, now: now) } }
        }
    }
}

/// One job: what it is, how far it has got, and where it is running.
struct JobRow: View {
    var runner: PhoneSnapshot.Runner
    var now: Date
    @Environment(\.dynamicTypeSize) private var typeSize

    private var figure: String {
        if runner.problem { return runner.state }
        return runner.progress.map { "\(Int(($0 * 100).rounded()))%" } ?? ""
    }

    private var detail: String {
        var parts = [runner.mac.isEmpty ? runner.name : runner.mac]
        if let failure = runner.failure { parts.append(failure) }
        else if let quiet = runner.quietSince { parts.append("No output for \(Format.duration(now.timeIntervalSince(quiet)))") }
        else {
            if let step = runner.step, let steps = runner.steps, steps > 0 { parts.append("Step \(step) of \(steps)") }
            if let started = runner.started { parts.append(Format.duration(now.timeIntervalSince(started))) }
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let color = runner.problem ? Theme.problem : Theme.running
        VStack(alignment: .leading, spacing: 8) {
            // The figure drops under the title at the largest text sizes, where the two do not fit side by side.
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    rowTitle(runner.job ?? "Running a job", link: runner.url).font(.headline).lineLimit(2)
                    if let name = runner.jobName { Text(verbatim: name).font(.subheadline).foregroundStyle(.secondary).lineLimit(2) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: figure).font(.title2.weight(.semibold)).monospacedDigit().foregroundStyle(color)
            }
            ProgressBar(value: runner.progress ?? 0, color: color)
            Text(verbatim: detail).font(.footnote).monospacedDigit()
                .foregroundStyle(runner.problem ? Theme.problemText : Color.secondary)
            ForEach(Array((runner.details ?? []).enumerated()), id: \.offset) { _, note in
                Text(verbatim: note.text).font(.footnote).foregroundStyle(note.urgent ? Theme.problemText : Color.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct UpNextSection: View {
    var snapshot: PhoneSnapshot
    var now: Date
    private static let shown = 6

    var body: some View {
        let queue = snapshot.queue
        SectionBox(title: "Up next", trailing: snapshot.priority.map { "\($0) first" } ?? (queue.isEmpty ? "" : "\(queue.count) waiting")) {
            if queue.isEmpty { EmptyRow(text: "Queue is empty") }
            Rows(items: Array(queue.prefix(Self.shown))) { q in
                OpensOnGitHub(url: q.url) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            rowTitle(q.title, link: q.url).font(.body.weight(.medium)).lineLimit(2)
                            let under = [q.job, q.branch ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
                            if !under.isEmpty { Text(verbatim: under).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                            if let note = q.note {
                                Text(verbatim: note).font(.footnote).foregroundStyle(q.stuck == true ? Theme.problemText : Color.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        VStack(alignment: .trailing, spacing: 4) {
                            Text(verbatim: Format.duration(now.timeIntervalSince(q.since))).font(.body).monospacedDigit()
                            if let tag = q.tag { Tag(text: tag, problem: q.stuck == true) }
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if queue.count > Self.shown { Divider().padding(.leading, 16); EmptyRow(text: "and \(queue.count - Self.shown) more") }
        }
    }
}

struct ActivitySection: View {
    var snapshot: PhoneSnapshot

    var body: some View {
        if let a = snapshot.activity {
            SectionBox(title: "Last six hours") {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top, spacing: 12) {
                        Figure(value: a.doneLastHour.map { $0.formatted() } ?? "—", label: "Done, last hour")
                        Figure(value: a.failed6h.map { $0.formatted() } ?? "—", label: "Failed, 6 hours", problem: (a.failed6h ?? 0) > 0)
                        Figure(value: a.typicalWait ?? "—", label: "Typical wait today")
                    }
                    ActivityChart(title: "Jobs completed, per 5 minutes", activity: a, value: \.completed, color: Theme.running, showsTimes: false)
                    ActivityChart(title: "Runs failed, per 5 minutes", activity: a, value: \.failed, color: Theme.problem, showsTimes: true)
                }
                .padding(16)
            }
        }
    }
}

/// One series over the six hours, with its own axis from zero, as on the Mac.
struct ActivityChart: View {
    var title: String
    var activity: PhoneSnapshot.Activity
    var value: KeyPath<PhoneSnapshot.Activity.Point, Int>
    var color: Color
    var showsTimes: Bool

    var body: some View {
        let peak = activity.points.map { $0[keyPath: value] }.max() ?? 0
        let top = max(1, peak)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.footnote)
                Spacer()
                Text(verbatim: activity.points.isEmpty ? "no data" : "peak \(peak.formatted())").font(.footnote).monospacedDigit().foregroundStyle(.secondary)
            }
            Chart(activity.points.filter { $0[keyPath: value] > 0 }, id: \.start) { p in
                RectangleMark(xStart: .value("From", p.start), xEnd: .value("To", p.start.addingTimeInterval(300)),
                              yStart: .value("Zero", 0), yEnd: .value("Count", p[keyPath: value]))
                    .foregroundStyle(color)
            }
            .chartXScale(domain: activity.from...max(activity.to, activity.from.addingTimeInterval(1)))
            .chartYScale(domain: 0...top)
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour)) { _ in
                    AxisGridLine().foregroundStyle(Theme.line)
                    if showsTimes { AxisValueLabel(format: .dateTime.hour()) }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: [0, top]) { _ in
                    AxisGridLine().foregroundStyle(Theme.line)
                    AxisValueLabel()
                }
            }
            .frame(height: showsTimes ? 64 : 48)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): peak \(peak)")
    }
}

struct MacsSection: View {
    var snapshot: PhoneSnapshot

    var body: some View {
        SectionBox(title: "Macs") {
            if snapshot.macs.isEmpty && (snapshot.pauses ?? []).isEmpty { EmptyRow(text: "No Macs in this reading") }
            Rows(items: snapshot.macs) { mac in
                let busy = snapshot.runners.filter { $0.mac == mac.name && ($0.busy ?? ($0.state == "Running")) }.count
                let idle = snapshot.runners.filter { $0.mac == mac.name && $0.busy == false && !$0.problem }.count
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: mac.reachable ? (busy > 0 ? "circle.fill" : "circle") : "xmark.circle.fill")
                        .font(.caption).foregroundStyle(mac.reachable ? (busy > 0 ? Theme.running : Color.secondary) : Theme.problem)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: mac.name).font(.body.weight(.medium))
                        ForEach(Array((mac.details ?? mac.notes.map { .init(text: $0, urgent: true) }).enumerated()), id: \.offset) { _, note in
                            Text(verbatim: note.text).font(.footnote).foregroundStyle(note.urgent ? Theme.problemText : Color.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: !mac.reachable ? "Unreachable" : busy > 0 ? "\(busy) running" : idle > 0 ? "\(idle) idle" : "Idle")
                        .font(.subheadline).monospacedDigit()
                        .foregroundStyle(mac.reachable ? Color.secondary : Theme.problemText)
                }
                .accessibilityElement(children: .combine)
            }
            // The orchestrator has its own names for the Macs, so a pause is its own line, not a mark on a row above.
            if let pauses = snapshot.pauses, !pauses.isEmpty {
                if !snapshot.macs.isEmpty { Divider().padding(.leading, 16) }
                Rows(items: pauses) { pause in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "pause.circle.fill").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                        Text(verbatim: "\(pause.host) is paused for CI").font(.body).frame(maxWidth: .infinity, alignment: .leading)
                        Text(verbatim: pause.until.map { "until \($0.formatted(date: .omitted, time: .shortened))" } ?? "until resumed")
                            .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

struct FailuresSection: View {
    var snapshot: PhoneSnapshot

    var body: some View {
        SectionBox(title: "Recent failures") {
            if snapshot.failures.isEmpty { EmptyRow(text: "None recently") }
            Rows(items: snapshot.failures) { f in
                OpensOnGitHub(url: f.url) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            rowTitle(f.repo, link: f.url).font(.body.weight(.medium)).lineLimit(1)
                            Spacer(minLength: 12)
                            Text(verbatim: f.time.map { Format.shortDateTime($0) } ?? "").font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                        }
                        if !f.job.isEmpty { Text(verbatim: f.job).font(.subheadline).lineLimit(2) }
                        if !f.detail.isEmpty { Text(verbatim: f.detail).font(.footnote).foregroundStyle(.secondary).lineLimit(2) }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}
