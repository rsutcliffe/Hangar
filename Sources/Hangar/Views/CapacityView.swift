import SwiftUI

/// Last 24 hours of how busy each runner was and how long the queue got. Opened from Window > Capacity.
struct CapacityView: View {
    @State private var shownLog: ShownLog?
    var store: MonitorStore

    var body: some View {
        ScrollView(.vertical) { TimelineView(.periodic(from: .now, by: 30)) { content(now: $0.date) } }
            .frame(width: 560)
            .frame(minHeight: 420, idealHeight: 720, maxHeight: 820)
            .foregroundStyle(Theme.text)
    }

    private func content(now: Date) -> some View {
        let hours = store.utilisation.recent(count: 24, now: now)
        let rows = Self.split(store.utilisation.runnerIDs.filter { Self.lastSeen($0, hours: hours) != nil }, hours: hours)
        let macs = Self.recentMacs(store.utilisation.onDemandMacs, hours: hours)
        return VStack(alignment: .leading, spacing: 14) {
            Text("Capacity and insights").font(.system(size: 13, weight: .semibold))
            insightSections(now: now)
            if hours.allSatisfy({ $0.bucket == nil }) {
                Text("No runner hours recorded yet. Hangar records one reading per poll and keeps 24 hours.")
                    .font(.system(size: 12)).foregroundStyle(Theme.muted)
            } else {
                onDemandSection(macs, hours: hours)
                if !rows.current.isEmpty {
                    sectionTitle("Runners on your Macs", note: "Each cell is one hour: the percent of it spent busy, darker for more. Outlined: not seen. Dashed: the hour under way.")
                    ForEach(rows.current, id: \.self) { runnerRow($0, hours: hours, lastSeen: nil) }
                }
                if !rows.past.isEmpty {
                    sectionTitle("Past runners", note: "Not seen in the latest recorded hours. Each figure covers only the hours shown beside it.")
                    ForEach(rows.past, id: \.self) { runnerRow($0, hours: hours, lastSeen: Self.lastSeen($0, hours: hours)) }
                }
                Divider().overlay(Theme.line)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Queue").font(.system(size: 12, weight: .semibold))
                    Text("Each cell: the most jobs queued at once in that hour.").font(.system(size: 10)).foregroundStyle(Theme.muted)
                    Text(Self.queueSummary(hours, format: { Format.shortDateTime($0) }))
                        .font(.system(size: 11)).foregroundStyle(Theme.muted).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                    let peak = max(1, hours.compactMap { $0.bucket?.peakQueue }.max() ?? 1)
                    HourCells(values: hours.map { $0.bucket.map { Double($0.peakQueue) / Double(peak) } },
                              figures: hours.map { $0.bucket.map { "\($0.peakQueue)" } ?? "" }, color: Theme.problem, onColor: Theme.onProblem)
                }
                HStack {
                    Text("24 h ago").font(.system(size: 10)).foregroundStyle(Theme.muted)
                    Spacer()
                    Text("now").font(.system(size: 10)).foregroundStyle(Theme.muted)
                }
            }
            LongHistorySection(history: store.longHistory, now: now)
            failuresSection
        }
        .padding(20)
        .accessibilityElement(children: .contain)
    }

    /// The slower questions, from the orchestrator's figures and Hangar's failure list. Each is left out when it has no data.
    @ViewBuilder private func insightSections(now: Date) -> some View {
        let insights = store.insights(now: now)
        if !insights.reasons.isEmpty {
            sectionTitle("Why jobs waited today", note: "What each Mac said when it turned a job away.")
            WaitReasons(insights: insights)
        }
        if !insights.load.isEmpty {
            sectionTitle("Load map · last 6 hours", note: "Does a queue form because every slot is in use, or with slots free?")
            LoadMapChart(insights: insights)
        }
        if !insights.busiest.isEmpty, !insights.budgets.isEmpty {
            sectionTitle("Would fewer Macs have coped?", note: "Each five minutes of the last 6 hours, busiest first, against your Macs' budgets.")
            FleetCurveChart(insights: insights)
        }
        if !insights.waits.isEmpty {
            sectionTitle("Every wait today", note: "How long each job waited for a runner, by runner set.")
            WaitStripChart(insights: insights)
        }
        if !insights.days.isEmpty {
            sectionTitle("Waiting calendar", note: "Queue time, day by day.")
            WaitingCalendar(insights: insights)
        }
        if !insights.failureRows.isEmpty {
            sectionTitle("Failure grid", note: "A full row is a job that keeps failing; a full column is a bad day.")
            FailureGrid(insights: insights)
        }
    }

    private func sectionTitle(_ title: String, note: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Divider().overlay(Theme.line).padding(.bottom, 6)
            Text(title).font(.system(size: 12, weight: .semibold))
            Text(note).font(.system(size: 10)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func onDemandSection(_ macs: [String], hours: [(hour: Date, bucket: HourBucket?)]) -> some View {
        // One scale for every Mac, so bar heights can be compared between them.
        let top = max(1, macs.flatMap { m in hours.compactMap { UtilisationLog.onDemandAverage($0.bucket, mac: m) } }.max() ?? 1)
        sectionTitle("On-demand runners",
                     note: macs.isEmpty ? "No on-demand jobs in the last 6 hours. Hangar counts them while it is open."
                                        : "Each cell is one hour: the average jobs running, darker for more, on one scale for every Mac. Outlined: no reading. Dashed: the hour under way.")
        ForEach(macs, id: \.self) { mac in
            VStack(alignment: .leading, spacing: 4) {
                Text(mac).font(.system(size: 12, weight: .semibold))
                Text(Self.macSummary(hours.map(\.bucket), mac: mac)).font(.system(size: 11)).foregroundStyle(Theme.muted).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                HourCells(values: hours.map { UtilisationLog.onDemandAverage($0.bucket, mac: mac).map { $0 / top } },
                          figures: hours.map { UtilisationLog.onDemandAverage($0.bucket, mac: mac).map { String(format: "%.1f", $0) } ?? "" }, color: Theme.running)
            }
        }
    }

    private func runnerRow(_ id: String, hours: [(hour: Date, bucket: HourBucket?)], lastSeen: Date?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(id).font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(Self.summary(hours: hours.map(\.bucket), runner: id) + (lastSeen.map { " · last in the hour from " + Format.shortDateTime($0) } ?? ""))
                    .font(.system(size: 11)).foregroundStyle(Theme.muted).monospacedDigit()
            }
            HourCells(values: hours.map { UtilisationLog.busyFraction($0.bucket, runner: id) },
                      figures: hours.map { UtilisationLog.busyFraction($0.bucket, runner: id).map { "\(Int(($0 * 100).rounded()))" } ?? "" }, color: Theme.running)
        }
    }

    private struct ShownLog: Identifiable { var ref: JobRef; var title: String; var id: Int { ref.job } }

    /// The latest recorded failures with the step that failed; each row opens the job on GitHub.
    private var failuresSection: some View {
        let recent = store.failures.recent(8)
        return VStack(alignment: .leading, spacing: 6) {
            Divider().overlay(Theme.line)
            Text("Recent failures").font(.system(size: 12, weight: .semibold))
            if recent.isEmpty {
                Text("None recorded yet.").font(.system(size: 11)).foregroundStyle(Theme.muted)
            } else {
                ForEach(recent) { f in
                    HStack(spacing: 8) {
                    JobLink(url: f.url.flatMap(GitHubLink.safe)) {
                        HStack(spacing: 8) {
                            Text(Format.shortDateTime(f.at)).frame(width: 110, alignment: .leading).foregroundStyle(Theme.muted)
                                .help(Format.duration(Date().timeIntervalSince(f.at)) + " ago")
                            Text(f.runner).fontWeight(.semibold).frame(width: 110, alignment: .leading).lineLimit(1).truncationMode(.middle).help(f.runner)
                            Text("\(f.title) · \(f.reason)").foregroundStyle(Theme.problemText).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 11)).monospacedDigit()
                    }
                    if let ref = JobRef(f.url.flatMap(GitHubLink.safe)) {
                        Button("Log") { shownLog = ShownLog(ref: ref, title: "\(f.runner) · \(f.title)") }
                            .controlSize(.small).accessibilityLabel("View log for \(f.title)")
                    }
                    }
                }
            }
        }
        .sheet(item: $shownLog) { shown in LogSheet(title: shown.title) { try await store.jobLog(shown.ref) } }
    }

    /// Runners seen in the latest recorded hour or the one before it, and the rest. Judged from the history, not from the clock,
    /// so a Mac that had Hangar closed overnight does not move every runner to the past.
    static func split(_ ids: [String], hours: [(hour: Date, bucket: HourBucket?)]) -> (current: [String], past: [String]) {
        let latest = hours.lastIndex { $0.bucket != nil } ?? 0
        let recent = hours[max(0, latest - 1)...latest]
        let current = ids.filter { id in recent.contains { $0.bucket?.total[id] != nil } }
        return (current, ids.filter { !current.contains($0) })
    }

    /// The Macs with a job in the last 6 hours. A listed Mac's bars still cover all the hours.
    static func recentMacs(_ macs: [String], hours: [(hour: Date, bucket: HourBucket?)]) -> [String] {
        macs.filter { m in hours.suffix(6).contains { $0.bucket?.onDemand?.keys.contains { UtilisationLog.mac($0) == m } == true } }
    }

    static func lastSeen(_ id: String, hours: [(hour: Date, bucket: HourBucket?)]) -> Date? {
        hours.last { $0.bucket?.total[id] != nil }?.hour
    }

    /// The Mac's average over the hours counted, and its three busiest queues with their share of its jobs.
    static func macSummary(_ hours: [HourBucket?], mac: String) -> String {
        let counted = hours.compactMap { $0 }.filter { ($0.onDemandPolls ?? 0) > 0 }
        let polls = counted.compactMap(\.onDemandPolls).reduce(0, +)
        guard polls > 0 else { return "not recorded" }
        var queues: [String: Int] = [:]
        for (key, group) in counted.flatMap({ $0.onDemand ?? [:] }) where UtilisationLog.mac(key) == mac {
            queues[key.components(separatedBy: " · ").dropFirst().joined(separator: " · "), default: 0] += group.sum
        }
        let sum = queues.values.reduce(0, +)
        let shares = queues.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(3)
            .map { "\($0.key) \(Int((Double($0.value) / Double(max(sum, 1)) * 100).rounded()))%" }
        return (["average \(String(format: "%.1f", Double(sum) / Double(polls))) running"] + shares).joined(separator: " · ")
    }

    /// "62% busy" over the hours the runner was observed, and how many hours those were.
    static func summary(hours: [HourBucket?], runner: String) -> String {
        let seen = hours.compactMap { $0 }.compactMap { b -> (Int, Int)? in b.total[runner].map { (b.busy[runner] ?? 0, $0) } }
        let total = seen.map(\.1).reduce(0, +)
        guard total > 0 else { return "not seen" }
        return "\(Int((Double(seen.map(\.0).reduce(0, +)) / Double(total) * 100).rounded()))% busy · seen in \(seen.count) of \(hours.count) hours"
    }

    /// The peak and the longest wait, saying when the wait was and, where recorded, which job it was.
    static func queueSummary(_ hours: [(hour: Date, bucket: HourBucket?)], format: (Date) -> String) -> String {
        let peak = hours.compactMap { $0.bucket?.peakQueue }.max() ?? 0
        let worst = hours.compactMap { h in h.bucket.map { (hour: h.hour, bucket: $0) } }.max { $0.bucket.longestWaitSeconds < $1.bucket.longestWaitSeconds }
        let wait = worst?.bucket.longestWaitSeconds ?? 0
        var text = "peak \(peak) queued · longest wait \(Format.duration(TimeInterval(wait)))"
        if let worst, wait > 0 {
            if let at = worst.bucket.longestWaitAt {
                text += " (\(worst.bucket.longestWaitJob.map { $0 + ", " } ?? "")\(format(at)))"
            } else {
                text += " (in the hour from \(format(worst.hour)))"
            }
        }
        return text
    }
}

/// One row of a heatmap: a cell an hour, darker for more, with the figure inside. Rows share a width and a scale, so one
/// Mac or runner can be read against the next. An outlined cell had no reading; the last cell is the hour under way.
private struct HourCells: View {
    /// 0...1 for the shade; nil for no reading.
    let values: [Double?]
    /// What to write in each cell; empty writes nothing.
    let figures: [String]
    let color: Color
    /// The text colour on a dark cell.
    var onColor: Color = .white

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(values.enumerated()), id: \.offset) { index, v in
                let last = index == values.count - 1
                ZStack {
                    if let v {
                        let strength = min(1, max(0, v))
                        RoundedRectangle(cornerRadius: 3).fill(strength > 0 ? AnyShapeStyle(color.opacity(0.15 + 0.85 * strength)) : AnyShapeStyle(Theme.line))
                        if strength > 0 {
                            Text(verbatim: figures.indices.contains(index) ? figures[index] : "").font(.system(size: 8, weight: .medium)).monospacedDigit()
                                .foregroundStyle(strength > 0.5 ? onColor : Theme.text).lineLimit(1).minimumScaleFactor(0.7)
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 3).strokeBorder(Theme.line, lineWidth: 1)
                    }
                    // The Settling Window: the hour under way is not a finished figure.
                    if last, v != nil { RoundedRectangle(cornerRadius: 3).strokeBorder(color, style: StrokeStyle(lineWidth: 1, dash: [2, 2])) }
                }
                .frame(maxWidth: .infinity).frame(height: 20)
            }
        }
        .accessibilityHidden(true)
    }
}
