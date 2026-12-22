import Foundation

/// What a Mac running Hangar tells the iPhone and iPad app: one reading, already worded. No tokens and no network addresses.
struct PhoneSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let staleAfter: TimeInterval = 180

    struct Mac: Codable, Equatable, Sendable {
        var name: String
        var reachable: Bool
        var notes: [String] = []
    }

    struct Runner: Codable, Equatable, Sendable {
        var name: String
        var mac: String
        var state: String
        /// Stalled or failed: shown in red.
        var problem = false
        var job: String? = nil
    }

    struct Queued: Codable, Equatable, Sendable {
        var title: String
        var job: String
        var since: Date
    }

    struct Failure: Codable, Equatable, Sendable {
        var time: Date?
        var repo: String
        var job: String
        var detail: String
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

    func encoded() throws -> Data { try JSONEncoder().encode(self) }

    static func decode(_ data: Data) throws -> PhoneSnapshot {
        struct Versioned: Decodable { var version: Int }
        guard try JSONDecoder().decode(Versioned.self, from: data).version <= currentVersion else { throw ReadError.newer }
        return try JSONDecoder().decode(PhoneSnapshot.self, from: data)
    }
}
