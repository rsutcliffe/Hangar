import Charts
import SwiftUI

/// The insight charts, drawn the same on the Mac and on the phone. Each says its finding in words under the chart, so it
/// reads without the picture, and none relies on colour alone.
enum InsightText {
    static func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

extension Insights {
    /// Today as the orchestrator names its days.
    static func utcDay(_ date: Date) -> String { date.formatted(.iso8601.year().month().day()) }

    /// In how many periods jobs were waiting, and in how many of those every runner slot was in use.
    var waitingPeriods: (all: Int, waited: Int, full: Int) {
        let waited = load.filter { $0.waiting > 0 }
        let full = waited.filter { cell in limit.map { cell.running >= $0 } ?? false }
        return (load.map(\.count).reduce(0, +), waited.map(\.count).reduce(0, +), full.map(\.count).reduce(0, +))
    }
}

/// Jobs running against jobs waiting: whether a queue forms because the fleet is full, or with slots free.
struct LoadMapChart: View {
    let insights: Insights

    var body: some View {
        let cells = insights.load
        let maxRunning = max(insights.limit ?? 0, cells.map(\.running).max() ?? 0, 1)
        let maxWaiting = max(cells.map(\.waiting).max() ?? 0, 1)
        let top = Double(max(cells.map(\.count).max() ?? 1, 1))
        let p = insights.waitingPeriods
        VStack(alignment: .leading, spacing: 8) {
            Chart {
                ForEach(cells, id: \.key) { cell in
                    RectangleMark(xStart: .value("Running", Double(cell.running) - 0.46), xEnd: .value("Running", Double(cell.running) + 0.46),
                                  yStart: .value("Waiting", Double(cell.waiting) - 0.44), yEnd: .value("Waiting", Double(cell.waiting) + 0.44))
                        .foregroundStyle(Theme.running.opacity(0.18 + 0.55 * (Double(cell.count) / top).squareRoot()))
                        .annotation(position: .overlay) { Text(verbatim: "\(cell.count)").font(.caption2).monospacedDigit() }
                }
                if let limit = insights.limit {
                    RuleMark(x: .value("Limit", Double(limit) + 0.5))
                        .foregroundStyle(Color.secondary).lineStyle(StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                        .annotation(position: .topLeading) { Text(verbatim: "limit \(limit)").font(.caption2).foregroundStyle(.secondary) }
                }
            }
            .chartXScale(domain: -0.5...(Double(maxRunning) + 0.7))
            .chartYScale(domain: -0.5...(Double(maxWaiting) + 0.5))
            .chartXAxis { AxisMarks(values: Array(stride(from: 0, through: maxRunning, by: maxRunning > 8 ? 2 : 1))) { AxisValueLabel() } }
            .chartYAxis { AxisMarks(position: .leading, values: Array(stride(from: 0, through: maxWaiting, by: maxWaiting > 6 ? 2 : 1))) { AxisValueLabel() } }
            .chartXAxisLabel("Jobs running", alignment: .center)
            .chartYAxisLabel("Jobs waiting")
            .frame(height: 210)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Load map. \(sentence(p))")
            InsightText.note(sentence(p) + " Each figure is how many five-minute periods had that many running and waiting at their peaks, which may not have been at the same moment.")
        }
    }

    private func sentence(_ p: (all: Int, waited: Int, full: Int)) -> String {
        guard p.waited > 0 else { return "No job waited in the last six hours." }
        let when = "Jobs were waiting in \(p.waited) of \(p.all) periods."
        guard insights.limit != nil else { return when }
        return p.full == 0 ? "\(when) In none of them was every runner slot in use, so something other than the number of slots held them."
                           : "\(when) In \(p.full) of those every runner slot was in use."
    }
}

private extension Insights.Cell {
    var key: String { "\(running),\(waiting)" }
}

/// One dot per job by how long it waited, so a few very long waits are not hidden behind the typical one.
struct WaitStripChart: View {
    let insights: Insights
    private static let shown = 6

    private struct Dot: Identifiable { let id: Int; let set: String; let seconds: Int; let offset: CGFloat; let slow: Bool }

    /// Dots that would land on each other are spread up and down, a few points apart, as far as the row allows.
    private func dots(_ sets: [Insights.SetWaits]) -> [Dot] {
        var out: [Dot] = [], id = 0
        for set in sets {
            var stacked: [Int: Int] = [:]
            for seconds in set.samples {
                let bin = Int((log(Double(max(1, seconds))) * 9).rounded())
                let n = stacked[bin, default: 0]; stacked[bin] = n + 1
                let step = CGFloat((n + 1) / 2) * 5
                out.append(Dot(id: id, set: set.name, seconds: max(1, seconds), offset: min(18, step) * (n % 2 == 0 ? -1 : 1) * (n == 0 ? 0 : 1),
                               slow: set.slow.map { seconds > $0 } ?? false))
                id += 1
            }
        }
        return out
    }

    var body: some View {
        let sets = Array(insights.waits.prefix(Self.shown))
        let longest = Double(max(sets.flatMap(\.samples).max() ?? 60, 60))
        VStack(alignment: .leading, spacing: 8) {
            Chart {
                ForEach(dots(sets)) { dot in
                    PointMark(x: .value("Wait", dot.seconds), y: .value("Set", dot.set))
                        .symbol(dot.slow ? AnyChartSymbolShape(BasicChartSymbolShape.circle.strokeBorder(lineWidth: 1.2)) : AnyChartSymbolShape(BasicChartSymbolShape.circle))
                        .symbolSize(22).foregroundStyle(Theme.running.opacity(dot.slow ? 1 : 0.75)).offset(y: dot.offset)
                }
                ForEach(sets) { set in
                    if let median = set.median {
                        RectangleMark(x: .value("Typical", median), y: .value("Set", set.name), width: .fixed(2), height: .fixed(30))
                            .foregroundStyle(Color.primary)
                    }
                }
            }
            .chartXScale(domain: 1...(longest * 1.15), type: .log)
            .chartXAxis {
                AxisMarks(values: [2, 5, 10, 30, 60, 300, 1200, 3600].filter { Double($0) <= longest * 1.15 }) { value in
                    AxisGridLine().foregroundStyle(Theme.line)
                    AxisValueLabel { Text(verbatim: Insights.span(value.as(Int.self) ?? 0)) }
                }
            }
            .chartYAxis { AxisMarks(position: .leading) { AxisValueLabel() } }
            .frame(height: CGFloat(sets.count) * 50 + 28)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Every wait today. " + sets.map(Self.words).joined(separator: ". "))
            ForEach(sets) { set in InsightText.note(Self.words(set)) }
            InsightText.note("One dot a job, on a scale that gives short waits room. The line is the typical wait; hollow dots are the slowest one in ten."
                             + (insights.waits.count > Self.shown ? " The \(Self.shown) busiest of \(insights.waits.count) runner sets." : ""))
        }
    }

    private static func words(_ set: Insights.SetWaits) -> String {
        let jobs = set.samples.count == 1 ? "1 job" : "\(set.samples.count) jobs"
        var text = "\(set.name): \(jobs), typically \(Insights.span(set.median ?? 0))"
        if let slow = set.slow { text += ", one in ten over \(Insights.span(slow))" }
        if let worst = set.samples.max(), worst >= 300 { text += ", longest \(Insights.span(worst))" }
        return text
    }
}

/// Periods sorted busiest first against each Mac's budget: would fewer Macs have coped?
struct FleetCurveChart: View {
    let insights: Insights

    private var steps: [(share: Double, running: Int)] {
        let n = insights.busiest.count
        return insights.busiest.enumerated().map { (Double($0.offset) / Double(n) * 100, $0.element) } + [(100, insights.busiest.last ?? 0)]
    }

    /// The budgets added up: one Mac, two Macs, and so on.
    private var levels: [(macs: Int, room: Int)] {
        var sum = 0
        return insights.budgets.enumerated().map { sum += $0.element; return ($0.offset + 1, sum) }
    }

    var body: some View {
        let top = max(insights.busiest.first ?? 0, levels.last?.room ?? 0, 1)
        VStack(alignment: .leading, spacing: 8) {
            Chart {
                ForEach(levels, id: \.macs) { level in
                    RuleMark(y: .value("Room", level.room))
                        .foregroundStyle(Color.secondary).lineStyle(StrokeStyle(lineWidth: 1, dash: [6, 4]))
                        .annotation(position: .top, alignment: .trailing) {
                            Text(verbatim: "\(level.macs == 1 ? "1 Mac" : "\(level.macs) Macs") · \(level.room)").font(.caption2).foregroundStyle(.secondary)
                        }
                }
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                    LineMark(x: .value("Share of time", step.share), y: .value("Running", step.running))
                        .interpolationMethod(.stepEnd).foregroundStyle(Theme.running).lineStyle(StrokeStyle(lineWidth: 2))
                }
            }
            .chartXScale(domain: 0...100)
            .chartYScale(domain: 0...(Double(top) + 1))
            .chartXAxis { AxisMarks(values: [0, 25, 50, 75, 100]) { value in AxisValueLabel { Text(verbatim: "\(value.as(Int.self) ?? 0)%") } } }
            .chartYAxis { AxisMarks(position: .leading, values: [0, top]) { AxisValueLabel() } }
            .frame(height: 150)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Fleet size. " + findings.joined(separator: " "))
            ForEach(findings, id: \.self) { InsightText.note($0) }
            InsightText.note("The last six hours only, by peak jobs running in each five minutes, busiest on the left. A budget is a ceiling: memory and the one-stack rule can hold jobs below it.")
        }
    }

    private var findings: [String] {
        guard let peak = insights.busiest.first else { return [] }
        var out = ["The most running at once was \(peak)."]
        for level in levels.dropLast() {
            guard let over = insights.overflow(macs: level.macs) else { continue }
            let name = level.macs == 1 ? "One Mac's budget (\(level.room))" : "\(level.macs) Macs' budgets (\(level.room))"
            out.append(over == 0 ? "\(name) would have held every period." : "\(name) would have been too small \(over)% of the time.")
        }
        return out
    }
}

/// Queue time a day as a calendar: which days are worth a look.
struct WaitingCalendar: View {
    let insights: Insights
    var now = Date()

    var body: some View {
        let days = insights.days
        let top = Double(max(days.map(\.waitingSec).max() ?? 1, 1))
        let lead = days.first.flatMap { Insights.weekday($0.date) } ?? 0
        VStack(alignment: .leading, spacing: 8) {
            Grid(horizontalSpacing: 3, verticalSpacing: 3) {
                GridRow {
                    ForEach(["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"], id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
                }
                ForEach(Array(stride(from: -lead, to: days.count, by: 7)), id: \.self) { start in
                    GridRow {
                        ForEach(start..<(start + 7), id: \.self) { index in
                            if days.indices.contains(index) { cell(days[index], top: top) } else { Color.clear.frame(height: 1) }
                        }
                    }
                }
            }
            .frame(maxWidth: 460)
            InsightText.note("Time with a job waiting, each day (UTC). Darker is longer. Dashed: today, still under way."
                             + (days.contains { $0.memoryKills > 0 } ? " A chip marks a day when a job was stopped for memory." : ""))
        }
    }

    private func cell(_ day: Insights.Day, top: Double) -> some View {
        let today = day.date == Insights.utcDay(now)
        let number = day.date.split(separator: "-").last.flatMap { Int($0) }.map(String.init) ?? ""
        return VStack(spacing: 0) {
            HStack(spacing: 2) {
                Text(verbatim: number).font(.caption2).foregroundStyle(.secondary)
                if day.memoryKills > 0 { Image(systemName: "memorychip").font(.caption2).foregroundStyle(Theme.warnText) }
            }
            Text(verbatim: Insights.span(day.waitingSec)).font(.caption).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 3)
        .background(Theme.running.opacity(0.08 + 0.55 * Double(day.waitingSec) / top), in: RoundedRectangle(cornerRadius: 4))
        .overlay { if today { RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.running, style: StrokeStyle(lineWidth: 1, dash: [3, 2])) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Insights.shortDay(day.date)): \(Insights.span(day.waitingSec)) waiting"
                            + (day.memoryKills > 0 ? ", \(day.memoryKills) stopped for memory" : "") + (today ? ", today so far" : ""))
    }
}

/// Failures by job and day: a full row is a broken job, a full column is a bad day.
struct FailureGrid: View {
    let insights: Insights

    var body: some View {
        let top = Double(max(insights.failureRows.flatMap(\.counts).max() ?? 1, 1))
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                grid(days: 14, top: top)
                grid(days: 7, top: top)
                grid(days: 4, top: top)
            }
            InsightText.note("Failures Hangar recorded, by job and day"
                             + (insights.failureDays.first.map { ", back to \(Insights.shortDay($0))" } ?? "")
                             + ". It keeps its last 200. These are counts, not rates: a job that runs more often has more chances to fail.")
        }
    }

    private func grid(days count: Int, top: Double) -> some View {
        let first = max(0, insights.failureDays.count - count)
        let days = Array(insights.failureDays[first...])
        return Grid(alignment: .leading, horizontalSpacing: 3, verticalSpacing: 3) {
            GridRow {
                Color.clear.frame(width: 150, height: 1)
                ForEach(days, id: \.self) { Text(verbatim: Insights.shortDay($0)).font(.caption2).foregroundStyle(.secondary).frame(width: 44) }
            }
            ForEach(insights.failureRows) { row in
                GridRow {
                    Text(verbatim: row.job).font(.caption).lineLimit(2).frame(width: 150, alignment: .leading)
                    ForEach(Array(row.counts[first...].enumerated()), id: \.offset) { index, n in
                        Text(verbatim: n > 0 ? "\(n)" : "").font(.caption).monospacedDigit()
                            .frame(width: 44, height: 22)
                            .background(n > 0 ? AnyShapeStyle(Theme.problem.opacity(0.12 + 0.5 * Double(n) / top)) : AnyShapeStyle(Theme.line),
                                        in: RoundedRectangle(cornerRadius: 4))
                            .accessibilityLabel("\(row.job), \(Insights.shortDay(days[index])): \(n == 0 ? "none recorded" : "\(n) failed")")
                    }
                }
            }
        }
    }
}

/// Why each Mac turned jobs away today, longest first.
struct WaitReasons: View {
    let insights: Insights

    var body: some View {
        let total = max(insights.waitingTodaySec, 1)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(insights.reasons) { mac in
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: mac.mac).font(.subheadline.weight(.semibold))
                    ForEach(Array(mac.reasons.prefix(5).enumerated()), id: \.offset) { _, reason in
                        let share = min(1, Double(reason.seconds) / Double(total))
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(verbatim: reason.label).font(.caption)
                                Spacer(minLength: 8)
                                Text(verbatim: "\(Int((share * 100).rounded()))% · \(Insights.span(reason.seconds))").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            }
                            ProgressBar(value: share, color: Theme.running)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(mac.mac): \(reason.label), \(Int((share * 100).rounded())) percent of today's queue time")
                    }
                }
            }
            InsightText.note("Share of today's \(Insights.span(insights.waitingTodaySec)) of queue time in which each Mac turned a job away, by the first reason it gave. Reasons overlap, so they do not add up to 100.")
        }
    }
}
