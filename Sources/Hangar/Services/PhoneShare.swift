import Foundation

extension MonitorStore {
    /// What the window shows now, worded for the phone.
    func phoneSnapshot(now: Date) -> PhoneSnapshot {
        var out = PhoneSnapshot(taken: now, warning: errorMessage)

        let current = orchestrator.flatMap { $0.isStale(now: now) ? nil : $0 }
        out.alerts = (current?.problems ?? []).map { "\($0.title): \($0.plain.body)" }
        if orchestrator != nil, current == nil { out.alerts.append("The orchestrator has stopped reporting.") }
        out.alerts += PauseRule.reported(orchestrator, now: now).keys.sorted().map { "\($0) is paused" }
        if let repo = current?.priority?.repo, !repo.isEmpty { out.alerts.append("\(repo) is first in the queue") }

        let names = Set(screens.map(\.name) + runners.map(\.host) + unreachable).subtracting([""]).sorted()
        out.macs = names.map { name in
            let notes = runners.filter { $0.host == name }.flatMap { $0.notes(now: now) }.map(\.text)
            return PhoneSnapshot.Mac(name: name, reachable: !unreachable.contains(name), notes: notes)
        }

        out.runners = runners.map {
            PhoneSnapshot.Runner(name: $0.id, mac: $0.host, state: $0.state.spoken, problem: $0.state.isProblem, job: $0.job?.title)
        } + onDemand.map {
            PhoneSnapshot.Runner(name: $0.set, mac: $0.host ?? "", state: $0.busy ? "Running" : "Idle", job: $0.job?.title)
        }

        out.queue = queue.map {
            PhoneSnapshot.Queued(title: "\($0.workflow) · \($0.repo) \($0.numberLabel)", job: $0.job, since: $0.queuedAt)
        }

        // The orchestrator's list when it reports one (as the throughput card shows it), else what Hangar saw itself.
        if let listed = orchestrator?.throughputSummary(failedSteps: failedSteps, now: now), listed.failureTotal != nil {
            out.failures = listed.failures.map { PhoneSnapshot.Failure(time: $0.time, repo: $0.repo, job: $0.job, detail: $0.detail) }
        } else {
            out.failures = failures.recent(6).map { PhoneSnapshot.Failure(time: $0.at, repo: $0.repo, job: $0.title, detail: $0.reason) }
        }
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
