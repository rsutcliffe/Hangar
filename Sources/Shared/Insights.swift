import Foundation

/// The slower questions, worked out on the Mac from the orchestrator's figures and Hangar's own history: is the fleet the
/// right size, why did jobs wait, which days and jobs went wrong. Drawn the same way on the Mac and on the phone.
struct Insights: Codable, Equatable, Sendable {
    /// How many five-minute periods had this many jobs running and waiting at their peaks.
    struct Cell: Codable, Equatable, Sendable { var running: Int; var waiting: Int; var count: Int }

    /// One runner set's waits today, a figure per job.
    struct SetWaits: Codable, Equatable, Sendable, Identifiable {
        var name: String
        var runs: Int
        var samples: [Int]
        var id: String { name }

        var sorted: [Int] { samples.sorted() }
        /// The typical wait; nil with no samples.
        var median: Int? { sorted.isEmpty ? nil : sorted[sorted.count / 2] }
        /// The wait nine jobs in ten were under; nil with too few jobs for that to mean anything.
        var slow: Int? { sorted.count >= 10 ? sorted[Int(Double(sorted.count) * 0.9)] : nil }
    }

    struct Day: Codable, Equatable, Sendable, Identifiable {
        /// A UTC date, "2026-12-22": the orchestrator's days are UTC.
        var date: String
        var waitingSec: Int
        var failed = 0
        var memoryKills = 0
        var id: String { date }
    }

    struct Reason: Codable, Equatable, Sendable { var label: String; var seconds: Int }

    /// Why one Mac turned jobs away today, longest first. Reasons overlap, so they do not add up to the queue time.
    struct MacReasons: Codable, Equatable, Sendable, Identifiable {
        var mac: String
        var reasons: [Reason]
        var id: String { mac }
    }

    struct FailureRow: Codable, Equatable, Sendable, Identifiable {
        var job: String
        /// One count per day of `failureDays`.
        var counts: [Int]
        var id: String { job }
    }

    var load: [Cell] = []
    /// Jobs running in each five-minute period of the last six hours, busiest first.
    var busiest: [Int] = []
    /// Each Mac's runner budget that is not paused, largest first.
    var budgets: [Int] = []
    var waits: [SetWaits] = []
    var days: [Day] = []
    /// Seconds today with a job waiting.
    var waitingTodaySec = 0
    var reasons: [MacReasons] = []
    /// Local dates, "2026-12-22", oldest first.
    var failureDays: [String] = []
    var failureRows: [FailureRow] = []

    var limit: Int? { budgets.isEmpty ? nil : budgets.reduce(0, +) }

    var isEmpty: Bool { load.isEmpty && waits.isEmpty && days.isEmpty && reasons.isEmpty && failureRows.isEmpty }

    /// The share of periods, 0...100, in which more jobs ran than `macs` of the largest Macs could hold.
    func overflow(macs: Int) -> Int? {
        guard !busiest.isEmpty, macs >= 1, macs <= budgets.count else { return nil }
        let room = budgets.prefix(macs).reduce(0, +)
        return Int((Double(busiest.filter { $0 > room }.count) / Double(busiest.count) * 100).rounded())
    }

    /// "One database stack per Mac" for the orchestrator's `stack_limit`, and so on; an unknown reason is shown as written.
    static func reasonLabel(_ key: String) -> String {
        let known = ["stack_limit": "One database stack per Mac", "memory": "Not enough memory",
                     "waiting_empty": "Emptying for a job that runs alone", "solo_present": "A job that runs alone is on it",
                     "budget": "All its runner slots in use", "set_max": "The project's own limit",
                     "reserved": "Held for the priority project", "idle_stop": "Its VM was stopping",
                     "too_small": "Job too big for this Mac", "paused": "Paused", "backpressure": "Refused: the Mac was overloaded",
                     "reach": "Refused: could not reach GitHub", "unreachable": "Refused: could not be reached",
                     "pressure": "Refused: memory under pressure", "vm": "Refused: its VM was not ready",
                     "drive": "Refused: its drive was not connected", "unknown": "Refused: for another reason"]
        return known[key] ?? key.replacingOccurrences(of: "_", with: " ")
    }

    /// "22 Dec" from "2026-12-22"; the text itself when it is not a date.
    static func shortDay(_ date: String) -> String {
        let parts = date.split(separator: "-").compactMap { Int($0) }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard parts.count == 3, (1...12).contains(parts[1]) else { return date }
        return "\(parts[2]) \(months[parts[1] - 1])"
    }

    /// Monday 0 ... Sunday 6 for "2026-12-22"; nil when it is not a date.
    static func weekday(_ date: String) -> Int? {
        let parts = date.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        guard let d = utc.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return nil }
        return (utc.component(.weekday, from: d) + 5) % 7
    }

    /// "12s", "4m", "1h 5m".
    static func span(_ seconds: Int) -> String {
        seconds < 60 ? "\(seconds)s" : Format.duration(TimeInterval(seconds))
    }
}
