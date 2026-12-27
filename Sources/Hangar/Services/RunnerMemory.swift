import Foundation

/// What is remembered between polls about each runner and each failed job.
struct RunnerMemory {
    var history: [String: [Double]] = [:]
    var runnerCPUHistory: [String: [Double]] = [:]      // last 3 per-runner CPU samples
    var lastEnded: [String: Date] = [:]
    var lastSeen: [String: Date] = [:]
    var lastActive: [String: Date] = [:]
    var failureSeen: [Int: Date] = [:]                  // job id -> first seen failed
    var dismissedFailures: Set<Int> = []
    var quietFailures: Set<Int> = []                    // job ids that failed again: shown on the card, no notification

    static func load(from defaults: UserDefaults = .standard) -> RunnerMemory {
        RunnerMemory(lastActive: (defaults.dictionary(forKey: "lastActive") as? [String: Double] ?? [:]).mapValues(Date.init(timeIntervalSince1970:)))
    }

    /// Forgets what is no longer needed about runners and jobs that have gone, so these do not grow while Hangar stays open.
    mutating func prune(seen: [RunnerObservation], carried: [Runner], now: Date) {
        let ids = Set(seen.map(\.id)).union(carried.map(\.id))
        history = history.filter { ids.contains($0.key) }
        runnerCPUHistory = runnerCPUHistory.filter { ids.contains($0.key) }
        lastEnded = lastEnded.filter { ids.contains($0.key) }
        lastSeen = lastSeen.filter { ids.contains($0.key) }
        lastActive = lastActive.filter { now.timeIntervalSince($0.value) <= StaleRule.window }     // older reads the same as none
        let jobs = Set(seen.compactMap { $0.job?.id })
        failureSeen = failureSeen.filter { jobs.contains($0.key) || now.timeIntervalSince($0.value) < 24 * 3600 }
        dismissedFailures.formIntersection(jobs.union(failureSeen.keys))
        quietFailures.formIntersection(jobs.union(failureSeen.keys))
    }
}
