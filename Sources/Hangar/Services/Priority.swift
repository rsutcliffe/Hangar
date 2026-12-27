import Foundation

/// What Hangar last asked the orchestrator for. A nil `repo` asks it to stop.
struct PriorityAsk: Equatable, Sendable {
    var repo: String?
    var since: Date
}

enum PriorityStatus: Equatable {
    case off
    case asking(repo: String?, since: Date)
    case on(repo: String, until: Date)
    case failed(String)
}

/// The small files beside the orchestrator's config that Hangar writes and the orchestrator reads.
enum OrchestratorFile {
    /// Replaces the file called `name` in one step. `name` is one of Hangar's own constants and the content arrives on standard
    /// input, so nothing a file or a person supplied reaches a shell. The temporary name carries the shell's process number,
    /// so two writes never share one.
    static func writeScript(_ name: String) -> String {
        #"f="$HOME/.config/runner-orchestrator/\#(name)"; t="$f.tmp.$$"; cat > "$t" && mv "$t" "$f""#
    }
}

/// Putting one project first. The orchestrator reads a small file; only its own report says whether priority is on.
enum PriorityRule {
    static let confirmWithin: TimeInterval = 60
    static let duration: TimeInterval = 2 * 3600
    private static let forgetAfter: TimeInterval = 5 * 60

    static let writeScript = OrchestratorFile.writeScript("priority.json")

    /// The projects that can be chosen. None unless a current orchestrator says it supports priority.
    static func choices(state: OrchestratorState?, now: Date) -> [String] {
        guard let state, !state.isStale(now: now) else { return [] }
        return (state.priorityRepos ?? []).filter(Config.isSafeName)
    }

    /// A current report shows a priority.
    static func isOn(state: OrchestratorState?, now: Date) -> Bool { reported(state, now: now) != nil }

    /// True when a current report shows what was asked.
    static func confirms(_ state: OrchestratorState?, _ repo: String?, now: Date) -> Bool {
        guard let state, !state.isStale(now: now) else { return false }
        guard let repo else { return reported(state, now: now) == nil }
        return reported(state, now: now)?.repo.caseInsensitiveCompare(repo) == .orderedSame
    }

    private static func reported(_ state: OrchestratorState?, now: Date) -> (repo: String, until: Date)? {
        guard let state, !state.isStale(now: now), let repo = state.priority?.repo.nonEmpty, let until = state.priority?.until,
              until > now else { return nil }
        return (repo, until)
    }

    static func status(state: OrchestratorState?, asked: PriorityAsk?, writeError: String?, now: Date) -> PriorityStatus {
        let shown: PriorityStatus = reported(state, now: now).map { .on(repo: $0.repo, until: $0.until) } ?? .off
        guard let asked, now.timeIntervalSince(asked.since) < forgetAfter else { return shown }
        let says = reported(state, now: now).map { "\($0.repo) first" } ?? "no priority"
        // A failed send matters only while the report differs from the ask, the end time included: a failed renewal is still said.
        let applied = confirms(state, asked.repo, now: now) && (asked.repo == nil
            || reported(state, now: now).map { abs($0.until.timeIntervalSince(asked.since.addingTimeInterval(duration))) < 1.5 } == true)
        if let writeError, !applied { return .failed("Could not send the choice: \(writeError). The orchestrator reports \(says).") }
        if confirms(state, asked.repo, now: now) { return shown }
        if now.timeIntervalSince(asked.since) >= confirmWithin { return .failed("The orchestrator has not confirmed it. It reports \(says).") }
        return .asking(repo: asked.repo, since: asked.since)
    }

    /// The file's content: the project and when its turn ends, or an empty name to stop. `repo` has passed `choices`.
    static func file(repo: String?, now: Date) -> String {
        struct File: Encodable { var repo: String; var until: Date? }
        return JSONFile.text(File(repo: repo ?? "", until: repo.map { _ in now.addingTimeInterval(duration) }))
    }
}
