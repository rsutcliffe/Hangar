import Foundation

/// Hourly totals kept for 90 days, for the longer trend in Capacity. Counts only, no names.
struct LongHistory: Codable, Equatable, Sendable {
    static let retentionDays = 90

    struct Hour: Codable, Equatable, Sendable {
        var polls = 0
        var running = 0              // jobs seen running, summed over the polls
        var peakQueue = 0
        var longestWaitSeconds = 0
    }

    struct Day: Equatable, Identifiable {
        var date: Date
        var averageRunning: Double
        var peakQueue: Int
        var longestWaitSeconds: Int
        var id: Date { date }
    }

    private(set) var hours: [Int: Hour] = [:]     // key: hours since 1970-01-01 UTC, as in UtilisationLog

    mutating func record(at date: Date, running: Int, queueLength: Int, longestWait: TimeInterval) {
        let k = UtilisationLog.key(date)
        var h = hours[k] ?? Hour()
        h.polls += 1; h.running += running
        h.peakQueue = max(h.peakQueue, queueLength)
        h.longestWaitSeconds = max(h.longestWaitSeconds, Int(longestWait))
        if hours[k] == nil { prune(now: date) }       // once an hour is enough
        hours[k] = h
    }

    mutating func prune(now: Date) {
        let oldest = UtilisationLog.key(now) - Self.retentionDays * 24
        hours = hours.filter { $0.key >= oldest }
    }

    /// The last `count` calendar days that have readings, oldest first.
    func days(_ count: Int, now: Date, calendar: Calendar = .current) -> [Day] {
        guard let first = calendar.date(byAdding: .day, value: 1 - count, to: calendar.startOfDay(for: now)) else { return [] }
        let byDay = Dictionary(grouping: hours) { calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval($0.key) * 3600)) }
        return byDay.filter { $0.key >= first }.map { date, rows in
            let polls = rows.reduce(0) { $0 + $1.value.polls }
            return Day(date: date, averageRunning: polls == 0 ? 0 : Double(rows.reduce(0) { $0 + $1.value.running }) / Double(polls),
                       peakQueue: rows.map(\.value.peakQueue).max() ?? 0, longestWaitSeconds: rows.map(\.value.longestWaitSeconds).max() ?? 0)
        }.sorted { $0.date < $1.date }
    }

    static func defaultURL() -> URL? { beside(UtilisationLog.defaultURL()) }

    /// Kept in the same folder as the day's history, so a test that moves one moves both.
    static func beside(_ utilisation: URL?) -> URL? { utilisation?.deletingLastPathComponent().appendingPathComponent("long-history.json") }

    static func load(from url: URL? = defaultURL(), now: Date = Date()) -> LongHistory {
        guard let url, let data = try? Data(contentsOf: url), var log = try? JSONDecoder().decode(LongHistory.self, from: data) else { return LongHistory() }
        log.prune(now: now)
        return log
    }

    func save(to url: URL?) {
        guard let url else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: url, options: .atomic) }
    }

    /// Demo only.
    static func demo(now: Date) -> LongHistory {
        var log = LongHistory()
        for h in stride(from: retentionDays * 24 - 1, through: 0, by: -1) {
            let day = h / 24
            log.record(at: now.addingTimeInterval(-Double(h) * 3600), running: (h % 24 > 8 && h % 24 < 18) ? 2 + day % 3 : day % 2,
                       queueLength: (h + day) % 6, longestWait: Double(60 * ((h + day * 3) % 14)))
        }
        return log
    }
}
