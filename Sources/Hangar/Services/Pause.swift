import Foundation

/// One Mac's pause as the orchestrator's file holds it. No `until` lasts until the Mac is resumed. `now` asks for its running
/// jobs to be stopped and run again on another Mac, where a plain pause lets them finish.
struct PauseEntry: Equatable, Sendable {
    var until: Date?
    var now = false
}

/// What Hangar last asked for one Mac. A nil `entry` asks for it to be resumed.
struct PauseAsk: Equatable, Sendable {
    var host: String
    var entry: PauseEntry?
    var since: Date
}

/// How long a pause lasts, as offered each time.
enum PauseLength: CaseIterable, Sendable {
    case twoHours, untilMorning, untilResumed

    /// When the pause ends by itself; nil for one that waits for Resume. The morning is the next 07:00 by this Mac's clock.
    func end(from now: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .twoHours: now.addingTimeInterval(2 * 3600)
        case .untilMorning: calendar.nextDate(after: now, matching: DateComponents(hour: 7, minute: 0, second: 0), matchingPolicy: .nextTime)
        case .untilResumed: nil
        }
    }

    func label(from now: Date, calendar: Calendar = .current) -> String {
        switch self {
        case .twoHours: return "For 2 hours"
        case .untilMorning:
            let today = end(from: now, calendar: calendar).map { calendar.isDate($0, inSameDayAs: now) } ?? false
            return today ? "Until 07:00" : "Until 07:00 tomorrow"
        case .untilResumed: return "Until I resume it"
        }
    }
}

/// One line about one Mac, under the window's header.
enum PauseStatus: Equatable {
    case asking(host: String, pausing: Bool)
    case paused(host: String, until: Date?)
    /// `paused` says whether the orchestrator reports the Mac paused now, so the line can still offer Resume.
    case failed(host: String, message: String, paused: Bool)

    var host: String {
        switch self {
        case .asking(let host, _), .paused(let host, _), .failed(let host, _, _): host
        }
    }
}

/// Taking a Mac out of CI for a while. The orchestrator reads a small file; only its own report says which Macs are paused.
enum PauseRule {
    static let confirmWithin: TimeInterval = 60
    private static let forgetAfter: TimeInterval = 5 * 60

    static let writeScript = OrchestratorFile.writeScript("paused.json")

    /// The Macs that can be paused, as the orchestrator names them. None unless a current orchestrator says it supports pausing.
    static func hosts(state: OrchestratorState?, now: Date) -> [String] {
        guard let state, !state.isStale(now: now) else { return [] }
        return (state.hosts ?? []).filter(Config.isSafeName)
    }

    /// What a current report says is paused. A timed pause whose end has passed is not.
    static func reported(_ state: OrchestratorState?, now: Date) -> [String: PauseEntry] {
        guard let state, !state.isStale(now: now) else { return [:] }
        var out: [String: PauseEntry] = [:]
        for p in state.paused ?? [] {
            guard let host = p.host.nonEmpty, Config.isSafeName(host), p.until.map({ $0 > now }) ?? true else { continue }
            out[host] = PauseEntry(until: p.until, now: p.now ?? false)
        }
        return out
    }

    /// True when a current report shows what was asked. The file's times are whole seconds.
    static func confirms(_ state: OrchestratorState?, _ ask: PauseAsk, now: Date) -> Bool {
        guard let state, !state.isStale(now: now) else { return false }
        let said = reported(state, now: now)[ask.host]
        guard let want = ask.entry else { return said == nil }
        guard let said, said.now == want.now, (said.until == nil) == (want.until == nil) else { return false }
        return zip([said.until].compactMap { $0 }, [want.until].compactMap { $0 }).allSatisfy { abs($0.timeIntervalSince($1)) < 1.5 }
    }

    /// The whole set to write: what the orchestrator reports, with each recent ask that did not fail laid over it, so that
    /// two choices made seconds apart do not undo each other. A Mac's reported entry is kept as it is, which keeps a `now`
    /// pause from being started a second time.
    static func merged(state: OrchestratorState?, asks: [PauseAsk], failed: Set<String>, now: Date) -> [String: PauseEntry] {
        var out = reported(state, now: now)
        for ask in asks.sorted(by: { $0.since < $1.since }) where now.timeIntervalSince(ask.since) < forgetAfter && !failed.contains(ask.host) {
            out[ask.host] = ask.entry
        }
        return out
    }

    /// One line for each Mac that is paused or was just asked about, in the orchestrator's order.
    static func lines(state: OrchestratorState?, asks: [String: PauseAsk], writeErrors: [String: String], now: Date) -> [PauseStatus] {
        let said = reported(state, now: now)
        let known = hosts(state: state, now: now)
        let named = known + (Set(said.keys).union(asks.keys)).subtracting(known).sorted()
        return named.compactMap { host in
            let shown: PauseStatus? = said[host].map { .paused(host: host, until: $0.until) }
            guard let ask = asks[host], now.timeIntervalSince(ask.since) < forgetAfter else { return shown }
            let says = said[host] == nil ? "taking jobs" : "paused"
            if confirms(state, ask, now: now) { return shown }
            if let error = writeErrors[host] {
                return .failed(host: host, message: "Could not send the choice for \(host): \(error). The orchestrator reports it \(says).", paused: said[host] != nil)
            }
            if now.timeIntervalSince(ask.since) >= confirmWithin {
                return .failed(host: host, message: "The orchestrator has not confirmed the choice for \(host). It reports it \(says).", paused: said[host] != nil)
            }
            return .asking(host: host, pausing: ask.entry != nil)
        }
    }

    /// The file's content, with names that pass `Config.isSafeName`.
    static func file(_ pauses: [String: PauseEntry]) -> String {
        struct Entry: Encodable { var until: Date?; var now: Bool? }
        struct File: Encodable { var hosts: [String: Entry] }
        let hosts = pauses.filter { Config.isSafeName($0.key) }.mapValues { Entry(until: $0.until, now: $0.now ? true : nil) }
        return JSONFile.text(File(hosts: hosts))
    }
}

/// The orchestrator's choice files: one line, keys in order, dates as ISO 8601.
enum JSONFile {
    static func text(_ value: some Encodable) -> String {
        let e = JSONEncoder(); e.outputFormatting = .sortedKeys; e.dateEncodingStrategy = .iso8601
        return String(decoding: (try? e.encode(value)) ?? Data(), as: UTF8.self) + "\n"
    }
}
