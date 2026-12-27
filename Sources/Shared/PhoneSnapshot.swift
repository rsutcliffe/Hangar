import Foundation

/// What a Mac running Hangar tells the iPhone and iPad app: one reading, already worded. No tokens and no network addresses.
struct PhoneSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let staleAfter: TimeInterval = 180

    /// One extra line about a Mac or a runner; `urgent` is shown in red.
    struct Note: Codable, Equatable, Sendable {
        var text: String
        var urgent: Bool
    }

    struct Mac: Codable, Equatable, Sendable {
        var name: String
        var reachable: Bool
        var notes: [String] = []
        /// Disk and memory lines for the Mac itself.
        var details: [Note]? = nil
    }

    struct Runner: Codable, Equatable, Sendable {
        var name: String
        var mac: String
        var state: String
        /// Stalled or failed: shown in red.
        var problem = false
        /// "CI · web PR 12": workflow, project and run.
        var job: String? = nil
        var jobName: String? = nil
        /// A job is on it now.
        var busy: Bool? = nil
        /// 0...1, by steps.
        var progress: Double? = nil
        var step: Int? = nil
        var steps: Int? = nil
        var started: Date? = nil
        /// Stalled: when the job last wrote output.
        var quietSince: Date? = nil
        /// Failed: "Failed: Checkout".
        var failure: String? = nil
        /// The job on GitHub.
        var url: String? = nil
        var lastEnded: Date? = nil
        /// Seconds this job usually takes, once learned.
        var usual: Double? = nil
        var details: [Note]? = nil
    }

    struct Queued: Codable, Equatable, Sendable {
        var title: String
        var job: String
        var since: Date
        var branch: String? = nil
        /// "No runner", "Priority", "On demand" or the architecture.
        var tag: String? = nil
        /// No online runner can take it.
        var stuck: Bool? = nil
        var note: String? = nil
        var url: String? = nil
    }

    struct Failure: Codable, Equatable, Sendable {
        var time: Date?
        var repo: String
        var job: String
        var detail: String
        var url: String? = nil
    }

    /// Something that needs a person.
    struct Issue: Codable, Equatable, Sendable {
        var title: String
        var body: String
        var since: Date? = nil
        /// Jobs cannot run until it is dealt with.
        var critical = false
        /// Needs a look, but nothing is stopped: shown in amber, not red.
        var warning: Bool? = nil
    }

    /// A Mac the orchestrator is keeping out of CI, by the orchestrator's name for it.
    struct Pause: Codable, Equatable, Sendable {
        var host: String
        /// nil lasts until it is resumed.
        var until: Date? = nil
    }

    /// The orchestrator's last six hours.
    struct Activity: Codable, Equatable, Sendable {
        struct Point: Codable, Equatable, Sendable {
            var start: Date
            /// Jobs, passed or failed.
            var completed: Int
            /// Workflow runs with a failed job.
            var failed: Int
            /// The most jobs running, and waiting, at once in the five minutes.
            var running: Int? = nil
            var waiting: Int? = nil
        }
        var from: Date
        var to: Date
        var doneLastHour: Int? = nil
        var failed6h: Int? = nil
        var typicalWait: String? = nil
        /// The most on-demand runners that may run now.
        var limit: Int? = nil
        var points: [Point] = []
    }

    var version = currentVersion
    var taken: Date
    /// Why the Mac's last reading was incomplete or failed.
    var warning: String? = nil
    /// Orchestrator problems, pauses and priority, one line each.
    var alerts: [String] = []
    var macs: [Mac] = []
    var runners: [Runner] = []
    var queue: [Queued] = []
    var failures: [Failure] = []
    // Added after the first build; a reading without them still decodes.
    /// The Mac that took the reading.
    var source: String? = nil
    var issues: [Issue]? = nil
    var pauses: [Pause]? = nil
    /// The project whose jobs go first.
    var priority: String? = nil
    var activity: Activity? = nil
    var insights: Insights? = nil

    func isStale(now: Date) -> Bool { now.timeIntervalSince(taken) > Self.staleAfter }

    /// The same reading taken at another time.
    func sameContent(as other: PhoneSnapshot) -> Bool {
        var a = other
        a.taken = taken
        return a == self
    }

    enum ReadError: Error, LocalizedError {
        case newer
        var errorDescription: String? { "The Mac runs a newer Hangar. Update this app." }
    }

    /// Compressed: a busy day's charts would otherwise near CloudKit's record limit.
    func encoded() throws -> Data { try (JSONEncoder().encode(self) as NSData).compressed(using: .lzfse) as Data }

    static func decode(_ stored: Data) throws -> PhoneSnapshot {
        // A Mac before 0.4.0 wrote plain JSON.
        let data = stored.first == UInt8(ascii: "{") ? stored : try (stored as NSData).decompressed(using: .lzfse) as Data
        struct Versioned: Decodable { var version: Int }
        guard try JSONDecoder().decode(Versioned.self, from: data).version <= currentVersion else { throw ReadError.newer }
        return try JSONDecoder().decode(PhoneSnapshot.self, from: data)
    }
}
