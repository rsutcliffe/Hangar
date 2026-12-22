import Foundation

extension Insights {
    static let maxSamples = 300
    static let failureDaysShown = 14
    static let failureRowsShown = 8

    /// Everything the insight charts draw. `budgets` are by the orchestrator's names, as are `paused`.
    static func build(state: OrchestratorState?, failures: FailureLog, budgets: [String: Int]?, paused: Set<String>,
                      now: Date, calendar: Calendar = .current) -> Insights {
        var out = Insights()
        out.budgets = (budgets ?? [:]).filter { !paused.contains($0.key) }.values.sorted(by: >)

        if let state, let summary = state.throughputSummary(failedSteps: [:], now: now) {
            var cells: [[Int]: Int] = [:]
            for p in summary.points { cells[[p.running, p.waiting], default: 0] += 1 }
            out.load = cells.map { Cell(running: $0.key[0], waiting: $0.key[1], count: $0.value) }
                .sorted { ($0.running, $0.waiting) < ($1.running, $1.waiting) }
            out.busiest = summary.points.map(\.running).sorted(by: >)
        }

        let days = state?.days ?? []
        out.days = days.compactMap { d in
            guard let date = d.date, !date.isEmpty else { return nil }
            let sets = (d.sets ?? [:]).values
            return Day(date: date, waitingSec: max(0, d.waitingSec ?? 0), failed: sets.compactMap(\.failed).reduce(0, +),
                       memoryKills: sets.compactMap(\.memoryKills).reduce(0, +))
        }
        if let today = days.last(where: { $0.date == OrchestratorCard.utcDay(now) }) {
            out.waitingTodaySec = max(0, today.waitingSec ?? 0)
            out.waits = (today.sets ?? [:]).compactMap { name, set in
                guard let samples = set.waitSamplesSec, !samples.isEmpty else { return nil }
                return SetWaits(name: name, runs: set.runs ?? samples.count, samples: Array(samples.suffix(maxSamples)).map { max(1, $0) })
            }.sorted { ($1.runs, $0.name) < ($0.runs, $1.name) }
            out.reasons = (today.hosts ?? [:]).compactMap { mac, numbers in
                var seconds: [String: Int] = [:]
                for (key, n) in (numbers.noRoomSec ?? [:]).merging(numbers.refusedSec ?? [:], uniquingKeysWith: +) where n > 0 {
                    seconds[reasonLabel(key), default: 0] += n
                }
                let reasons = seconds.map { Reason(label: $0.key, seconds: $0.value) }.sorted { ($1.seconds, $0.label) < ($0.seconds, $1.label) }
                return reasons.isEmpty ? nil : MacReasons(mac: mac, reasons: reasons)
            }.sorted { $0.mac < $1.mac }
        }

        // Failures by job and local day, the jobs with the most first. Only the days Hangar's list still reaches.
        let style = Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day()
        var counts: [String: [String: Int]] = [:]
        for f in failures.entries {
            counts["\(f.repo) · \(f.job.isEmpty ? f.workflow : f.job)", default: [:]][f.at.formatted(style), default: 0] += 1
        }
        out.failureDays = Array(Set(counts.values.flatMap(\.keys)).sorted().suffix(failureDaysShown))
        out.failureRows = counts.map { job, byDay in FailureRow(job: job, counts: out.failureDays.map { byDay[$0] ?? 0 }) }
            .filter { $0.counts.contains { $0 > 0 } }
            .sorted { ($1.counts.reduce(0, +), $0.job) < ($0.counts.reduce(0, +), $1.job) }
            .prefix(failureRowsShown).map { $0 }
        return out
    }
}

extension MonitorStore {
    func insights(now: Date) -> Insights {
        Insights.build(state: orchestrator, failures: failures, budgets: runnerBudgets,
                       paused: Set(PauseRule.reported(orchestrator, now: now).keys), now: now)
    }

    /// How long this job usually takes, once it has finished five times.
    func usualSeconds(_ job: ActiveJob) -> Double? { jobHistory.median(jobKey: job.historyKey) }
}
