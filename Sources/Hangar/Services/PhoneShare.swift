import Foundation

extension MonitorStore {
    /// What the window shows now, worded for the phone.
    func phoneSnapshot(now: Date) -> PhoneSnapshot {
        typealias P = PhoneSnapshot
        var out = P(taken: now, warning: errorMessage)
        out.source = Host.current().localizedName

        let current = orchestrator.flatMap { $0.isStale(now: now) ? nil : $0 }
        let pauses = PauseRule.reported(orchestrator, now: now)
        let priority = PriorityRule.isOn(state: orchestrator, now: now) ? current?.priority?.repo.nonEmpty : nil
        out.pauses = pauses.keys.sorted().map { P.Pause(host: $0, until: pauses[$0]?.until) }
        out.priority = priority

        // Disk and memory are the Mac's; the Mac's cards say them on one runner each, so they are gathered by Mac here.
        func hostNotes(_ r: Runner) -> [P.Note] {
            var n: [P.Note] = []
            if let d = DiskRule.warning(freeKB: r.diskFreeKB, usedPct: r.diskUsedPct, vm: r.diskIsVM) { n.append(.init(text: d, urgent: true)) }
            if let w = MemoryRule.warning(r.hostMemory) { n.append(.init(text: w.text, urgent: true)) }
            else if let w = MemoryRule.overcommit(r.hostMemory) { n.append(.init(text: w.text, urgent: false)) }
            return n
        }
        let names = Set(screens.map(\.name) + runners.map(\.host) + onDemand.compactMap(\.host) + unreachable).subtracting([""]).sorted()
        out.macs = names.map { name in
            var details: [P.Note] = []
            for n in runners.filter({ $0.host == name }).flatMap(hostNotes) where !details.contains(n) { details.append(n) }
            return P.Mac(name: name, reachable: !unreachable.contains(name), notes: details.map(\.text), details: details)
        }

        func fill(_ r: inout P.Runner, _ j: ActiveJob, stalled: Bool, failed: Bool) {
            r.job = j.title
            r.jobName = j.jobName.isEmpty || j.jobName == j.workflow ? nil : j.jobName
            r.busy = !failed
            r.progress = j.progress; r.step = j.currentStep; r.steps = j.totalSteps; r.started = j.startedAt
            if stalled { r.quietSince = j.lastOutputAt }
            if failed { r.failure = RunnerCard.failureText(j) }
            r.url = j.url?.absoluteString
            r.usual = usualSeconds(j)
        }
        out.runners = runners.map { r in
            var p = P.Runner(name: r.id, mac: r.host, state: r.state.spoken, problem: r.state.isProblem || r.restartFailed, busy: false)
            if let j = r.job { fill(&p, j, stalled: r.state == .stalled, failed: r.state == .failed) }
            p.lastEnded = r.lastJobEndedAt
            let own = hostNotes(r).map(\.text)
            var details = r.notes(now: now).filter { !own.contains($0.text) }.map { P.Note(text: $0.text, urgent: $0.urgent) }
            if r.restartFailed { details.insert(.init(text: "Did not come back after restart", urgent: true), at: 0) }
            if r.held { details.append(.init(text: "Held back: low memory", urgent: false)) }
            p.details = details
            return p
        } + onDemand.map { o in
            var p = P.Runner(name: o.set, mac: o.host ?? "", state: o.busy ? "Running" : "Idle", busy: o.busy)
            if let j = o.job { fill(&p, j, stalled: false, failed: false) }
            return p
        }

        out.queue = UpNextCard.ordered(queue, priority: priority).map { j in
            let note = UpNextCard.note(for: j)
            let tag = j.isStuck ? "No runner" : UpNextCard.isPriority(j, priority: priority) ? "Priority" : j.onDemand ? "On demand" : j.arch.label
            return P.Queued(title: "\(j.workflow) · \(j.repo) \(j.numberLabel)", job: j.job == j.workflow ? "" : j.job, since: j.queuedAt,
                            branch: j.branch, tag: tag, stuck: j.isStuck, note: note?.text, url: j.url?.absoluteString)
        }

        // The orchestrator's list when it reports one (as the throughput card shows it), else what Hangar saw itself.
        let listed = orchestrator?.throughputSummary(failedSteps: failedSteps, now: now)
        if let listed, listed.failureTotal != nil {
            out.failures = listed.failures.map { P.Failure(time: $0.time, repo: $0.repo, job: $0.job, detail: $0.detail) }
        } else {
            out.failures = failures.recent(6).map { P.Failure(time: $0.at, repo: $0.repo, job: $0.title, detail: $0.reason, url: $0.url) }
        }
        if let listed {
            out.activity = P.Activity(from: listed.domain.lowerBound, to: listed.domain.upperBound, doneLastHour: listed.doneLastHour,
                                      failed6h: listed.failed6h, typicalWait: listed.typicalWait, limit: runnerLimit(now: now),
                                      points: listed.points.map { .init(start: $0.start, completed: $0.completed, failed: $0.failed, running: $0.running, waiting: $0.waiting) })
        }

        let insights = insights(now: now)
        if !insights.isEmpty { out.insights = insights }

        // Everything that needs a person, worst first.
        var issues = (current?.problems ?? []).map { P.Issue(title: $0.title, body: $0.plain.body, since: $0.since, critical: $0.plain.critical, warning: !$0.plain.critical) }
            .sorted { $0.critical && !$1.critical }
        if orchestrator != nil, current == nil {
            issues.append(.init(title: "The orchestrator has stopped reporting", body: "On-demand jobs may not be starting.",
                                since: orchestrator?.heartbeat, critical: true))
        }
        issues += unreachable.map { .init(title: "\($0) cannot be reached", body: "Hangar on \(out.source ?? "the Mac") gets no answer from it.") }
        for r in out.runners where r.problem {
            issues.append(.init(title: "\(r.name): \(r.state.lowercased())", body: [r.job, r.failure].compactMap { $0 }.joined(separator: " · "),
                                since: r.quietSince))
        }
        issues += out.queue.filter { $0.stuck == true }.map { .init(title: "No runner for \($0.title)", body: $0.note ?? "", since: $0.since) }
        issues += out.macs.flatMap { m in (m.details ?? []).filter(\.urgent).map { P.Issue(title: m.name, body: $0.text) } }
        if let w = errorMessage, unreachable.isEmpty { issues.append(.init(title: "Hangar on \(out.source ?? "the Mac")", body: w, warning: true)) }
        out.issues = issues
        out.alerts = issues.map { $0.body.isEmpty ? $0.title : "\($0.title): \($0.body)" }
        return out
    }
}

/// Decides when a reading is worth writing to iCloud, and writes it.
struct PhoneShare {
    static let changedAfter: TimeInterval = 30
    static let unchangedAfter: TimeInterval = 60

    private(set) var last: PhoneSnapshot?

    /// A change is written at most every 30 seconds; the same content once a minute, so the phone knows the Mac is there.
    static func due(_ next: PhoneSnapshot, after last: PhoneSnapshot?) -> Bool {
        guard let last else { return true }
        let age = next.taken.timeIntervalSince(last.taken)
        return age >= unchangedAfter || (age >= changedAfter && !next.sameContent(as: last))
    }

    mutating func wrote(_ snapshot: PhoneSnapshot?) { last = snapshot }
}
