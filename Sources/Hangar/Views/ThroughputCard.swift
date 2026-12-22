import Charts
import SwiftUI

/// How much the orchestrator's runners have got through in six hours, and the latest runs that failed. Text from the state
/// file and from GitHub is always shown verbatim: never as Markdown, never as a link.
struct ThroughputCard: View {
    typealias Summary = OrchestratorState.Throughput

    let summary: Summary
    /// The most on-demand runners that may run now, drawn across the running chart; nil draws nothing.
    var limit: Int? = nil

    /// These two are the most at once in the newest five minutes, so they are not called "now": the window's header and
    /// Up next show the queue at this moment, and can rightly read 0 while a job waited a minute ago.
    static let runningTitle = "Running, 5 min peak"
    static let waitingTitle = "Waiting, 5 min peak"

    var body: some View {
        CollapsibleSection(.throughput, title: "Throughput · last 6 hours",
                           summary: .throughput(doneLastHour: summary.doneLastHour, failed6h: summary.failed6h), spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                tile("Done, last hour", number(summary.doneLastHour), help: "Jobs completed, whether they passed or failed")
                tile("Failed, 6 hours", number(summary.failed6h), help: "Workflow runs with a failed job, each counted once")
                tile(Self.runningTitle, number(summary.runningNow), help: "The most jobs running at once in the newest five minutes")
                tile(Self.waitingTitle, number(summary.waitingNow), help: "The most jobs waiting at once in the newest five minutes")
                tile("Typical wait", summary.typicalWait ?? "—", help: "Today (UTC): each runner set's median wait, weighted by its runs")
            }
            Divider().overlay(Theme.line)
            chart("Jobs completed, per 5 minutes", \.completed, .bars, Theme.running)
            chart("Runs failed, per 5 minutes", \.failed, .bars, Theme.problem)
            chart("Jobs running, peak per 5 minutes", \.running, .step, Theme.running, level: limit)
            if limit != nil {
                Text("Limit: the most on-demand runners your Macs may run at once. Free memory can hold it lower.")
                    .font(.system(size: 10)).foregroundStyle(Theme.muted)
            }
            chart("Jobs waiting, peak per 5 minutes", \.waiting, .line, Theme.running, showsTimes: true)
            if summary.points.last.map({ OrchestratorState.isSettling($0.start, end: summary.domain.upperBound) }) == true {
                Text(OrchestratorState.settlingNote).font(.system(size: 10)).foregroundStyle(Theme.muted)
            }
            if let total = summary.failureTotal { failureList(of: total) }
        }
    }

    private func number(_ n: Int?) -> String { n.map { $0.formatted() } ?? "—" }

    private func tile(_ title: String, _ value: String, help: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 10)).foregroundStyle(Theme.muted).lineLimit(1)
            Text(value).font(.system(size: 18, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(value == "—" ? "no data" : value)")
    }

    private func chart(_ title: String, _ value: KeyPath<Summary.Point, Int> & Sendable, _ style: SeriesChart.Style, _ color: Color,
                       showsTimes: Bool = false, level: Int? = nil) -> some View {
        SeriesChart(title: title, points: summary.points, domain: summary.domain, value: value, style: style, color: color,
                    showsTimes: showsTimes, level: level)
    }

    private func failureList(of total: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider().overlay(Theme.line).padding(.bottom, 4)
            HStack {
                Text("Recent failures").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.muted)
                Spacer()
                if total > 0 {
                    Text("latest \(summary.failures.count) of \(total)").font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(Theme.muted)
                        .help("The orchestrator keeps only its last 20 failed jobs, so this count can be below “Failed, 6 hours”. "
                              + "A run that first failed earlier is listed here but not counted there.")
                }
            }
            if total == 0 { Text("None in the last 6 hours").font(.system(size: 11)).foregroundStyle(Theme.muted) }
            ForEach(Array(summary.failures.enumerated()), id: \.offset) { _, entry in row(entry) }
        }
    }

    private func row(_ entry: Summary.Entry) -> some View {
        let time = entry.time.map { Format.shortDateTime($0) } ?? "—"
        let more = entry.more > 0 ? "+\(entry.more) more in this run" : ""
        let said = [entry.repo, entry.job, entry.detail, more].filter { !$0.isEmpty }
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(time).font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.muted).lineLimit(1)
                .frame(width: 96, alignment: .leading)
            Text(verbatim: entry.repo).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                .frame(width: 120, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: entry.job).font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
                HStack(spacing: 6) {
                    Text(verbatim: entry.detail.isEmpty ? "—" : entry.detail).lineLimit(1).truncationMode(.tail)
                    // Never cut: a long step name gives way to it.
                    if !more.isEmpty { Text(more).foregroundStyle(Theme.muted).lineLimit(1).fixedSize() }
                }
                .font(.system(size: 11))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .help(Text(verbatim: said.joined(separator: " · ")))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: ([time] + said).joined(separator: ", ")))
    }
}

/// One series over the card's six hours, with its own axis from zero. Hovering names the bucket under the pointer.
private struct SeriesChart: View {
    enum Style { case bars, step, line }

    let title: String
    let points: [OrchestratorState.Throughput.Point]
    let domain: ClosedRange<Date>
    let value: KeyPath<OrchestratorState.Throughput.Point, Int> & Sendable
    let style: Style
    let color: Color
    let showsTimes: Bool
    /// A limit drawn as a dashed line across the plot, and written beside the peak so it reads without the line.
    var level: Int? = nil
    @State private var hovered: Date?

    private static let plotHeight: CGFloat = 34
    private static let timesHeight: CGFloat = 16

    var body: some View {
        let peak = points.map { $0[keyPath: value] }.max()
        // The newest bucket is still filling: its figure is "so far", and it is drawn faint and dashed (the Settling Window).
        let soFar = points.last.flatMap { settling($0) ? $0[keyPath: value] : nil }
        // Counts are whole, so the only ticks are zero and the peak; one when everything is zero.
        let top = max(1, peak ?? 0, level ?? 0)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.system(size: 11))
                Spacer()
                Text(verbatim: readOut(peak: peak, soFar: soFar))
                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.muted)
            }
            Chart {
                if let level {
                    RuleMark(y: .value("Limit", level)).foregroundStyle(Theme.muted).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
                ForEach(points, id: \.start) { p in marks(p) }
                if let hovered { RuleMark(x: .value("Time", hovered)).foregroundStyle(Theme.muted).lineStyle(StrokeStyle(lineWidth: 1)) }
            }
            .chartXScale(domain: domain)
            .chartYScale(domain: 0...top)
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour)) { _ in
                    AxisGridLine().foregroundStyle(Theme.line)
                    if showsTimes { AxisValueLabel(format: .dateTime.hour().minute()).foregroundStyle(Theme.muted) }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: [0, top]) { mark in
                    AxisGridLine().foregroundStyle(Theme.line)
                    AxisValueLabel {
                        // One width on every chart keeps the four time axes lined up.
                        Text((mark.as(Int.self) ?? 0).formatted(.number.notation(.compactName)))
                            .font(.system(size: 9)).monospacedDigit().foregroundStyle(Theme.muted)
                            .frame(width: 28, alignment: .leading)
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                        guard case .active(let at) = phase, let frame = proxy.plotFrame else { hovered = nil; return }
                        let plot = geometry[frame]
                        // Compared, not made into a Range, which traps on a negative or non-finite width.
                        let x = at.x - plot.minX
                        hovered = x >= 0 && x < plot.width ? proxy.value(atX: x, as: Date.self) : nil
                    }
                }
            }
            .frame(height: Self.plotHeight + (showsTimes ? Self.timesHeight : 0))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(OrchestratorState.spoken(title, points: points, value: value)
                            + (level.map { ", limit \($0)" } ?? "")
                            + (points.last.map(settling) == true ? ". The newest five minutes are still under way." : ""))
    }

    /// The line beside the title: the bucket under the pointer, else the peak, the figure so far and the limit.
    /// Built in steps: as one expression it was too much for the compiler on CI to type-check.
    private func readOut(peak: Int?, soFar: Int?) -> String {
        if let hovered { return OrchestratorState.hoverText(at: hovered, points: points, value: value) }
        guard let peak else { return "no data" }
        var text: String = "peak \(peak.formatted())"
        if let soFar { text += " · \(soFar.formatted()) so far" }
        if let level { text += " · limit \(level.formatted())" }
        return text
    }

    private func settling(_ p: OrchestratorState.Throughput.Point) -> Bool { OrchestratorState.isSettling(p.start, end: domain.upperBound) }

    @ChartContentBuilder private func marks(_ p: OrchestratorState.Throughput.Point) -> some ChartContent {
        let n = p[keyPath: value]
        let length = OrchestratorState.bucketLength
        let under = settling(p)
        let dash = StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round, dash: [3, 3])
        switch style {
        case .bars:
            // A minute's gap keeps neighbouring bars apart.
            RectangleMark(xStart: .value("From", p.start.addingTimeInterval(30)), xEnd: .value("To", p.start.addingTimeInterval(length - 30)),
                          yStart: .value("Zero", 0), yEnd: .value(title, n))
                .foregroundStyle(color.opacity(under ? 0.35 : 1))
            if under, n > 0 {
                RuleMark(xStart: .value("From", p.start.addingTimeInterval(30)), xEnd: .value("To", p.start.addingTimeInterval(length - 30)), y: .value(title, n))
                    .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 2]))
            }
        case .step:
            // Each bucket is drawn flat from its start to its end, so one on its own still shows.
            ForEach([p.start, p.start.addingTimeInterval(length)], id: \.self) { time in
                LineMark(x: .value("Time", time), y: .value(title, n), series: .value("Stretch", under ? -1 : p.segment))
                    .foregroundStyle(color.opacity(under ? 0.6 : 1))
                    .lineStyle(under ? dash : StrokeStyle(lineWidth: 1.5, lineJoin: .round))
            }
        case .line:
            let middle = p.start.addingTimeInterval(length / 2)
            if under {
                // Dashed from the last finished bucket, ending in a hollow dot.
                if let before = points.last(where: { $0.start < p.start && $0.segment == p.segment }) {
                    LineMark(x: .value("Time", before.start.addingTimeInterval(length / 2)), y: .value(title, before[keyPath: value]), series: .value("Stretch", -1))
                        .foregroundStyle(color.opacity(0.6)).lineStyle(dash)
                    LineMark(x: .value("Time", middle), y: .value(title, n), series: .value("Stretch", -1))
                        .foregroundStyle(color.opacity(0.6)).lineStyle(dash)
                }
                PointMark(x: .value("Time", middle), y: .value(title, n)).symbol(.circle.strokeBorder(lineWidth: 1.5)).foregroundStyle(color).symbolSize(16)
            } else {
                LineMark(x: .value("Time", middle), y: .value(title, n), series: .value("Stretch", p.segment))
                    .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                // A line needs two points: a finished bucket with no finished neighbour is a dot.
                if points.lazy.filter({ $0.segment == p.segment && !settling($0) }).prefix(2).count == 1 {
                    PointMark(x: .value("Time", middle), y: .value(title, n)).foregroundStyle(color).symbolSize(12)
                }
            }
        }
    }
}
