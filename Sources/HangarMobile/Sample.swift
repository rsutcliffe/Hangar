import Foundation

extension PhoneSnapshot {
    /// Made-up readings, one per state worth looking at: `--demo`, `--demo-clear`, `--demo-stale`, `--demo-empty`.
    enum Sample {
        case busy, clear, stale, empty, warning

        init?(arguments: [String]) {
            if arguments.contains("--demo-clear") { self = .clear }
            else if arguments.contains("--demo-warning") { self = .warning }
            else if arguments.contains("--demo-stale") { self = .stale }
            else if arguments.contains("--demo-empty") { self = .empty }
            else if arguments.contains("--demo") { self = .busy }
            else { return nil }
        }

        func snapshot(now: Date) -> PhoneSnapshot? {
            if self == .empty { return nil }
            func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
            var s = PhoneSnapshot(taken: self == .stale ? ago(14) : now.addingTimeInterval(-20))
            s.source = "Studio MacBook"
            s.macs = [Mac(name: "mac-mini", reachable: true, details: []), Mac(name: "build-mac", reachable: true, details: []),
                      Mac(name: "old-imac", reachable: true, details: [])]
            let end = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 300).rounded(.down) * 300 + 300)
            let points = (0..<72).map { i -> Activity.Point in
                let wave = Int((sin(Double(i) / 5) + 1) * 3) + (i % 7 == 0 ? 3 : 0)
                return .init(start: end.addingTimeInterval(Double(i - 72) * 300), completed: wave, failed: i % 17 == 3 ? 1 : 0, running: min(4, wave / 2 + 1), waiting: i % 9 == 0 ? 2 : 0)
            }
            s.activity = Activity(from: end.addingTimeInterval(-6 * 3600), to: end, doneLastHour: 26, failed6h: self == .clear ? 0 : 4,
                                  typicalWait: "11s", limit: 6, points: self == .clear ? points.map { .init(start: $0.start, completed: $0.completed, failed: 0, running: $0.running, waiting: 0) } : points)
            s.issues = []
            guard self != .clear else { return s }
            if self == .warning {
                s.issues = [Issue(title: "Warning: imac cannot start", body: "Its VM does not fit beside the VMs already running.", since: ago(7), warning: true)]
                s.queue = [Queued(title: "CI · web PR 1370", job: "Test", since: ago(7), branch: "fix/login", tag: "On demand", stuck: false, note: "Waiting for an on-demand runner")]
                return s
            }

            s.macs[1] = Mac(name: "build-mac", reachable: true, details: [Note(text: "Mac memory pressure: high", urgent: true)])
            s.macs[2] = Mac(name: "old-imac", reachable: false, details: [])
            s.pauses = [Pause(host: "imac", until: now.addingTimeInterval(5400))]
            s.priority = "web"
            let link = "https://github.com/example/web/actions/runs/1"
            s.runners = [
                Runner(name: "api-test", mac: "build-mac", state: "Stalled", problem: true, job: "CI · api PR 204", jobName: "Integration tests",
                       busy: true, progress: 0.55, step: 6, steps: 11, started: ago(31), quietSince: ago(14), url: link),
                Runner(name: "web-build", mac: "mac-mini", state: "Running", job: "CI · web PR 1367", jobName: "Lint, Type-check, Build",
                       busy: true, progress: 0.72, step: 8, steps: 11, started: ago(6), url: link),
                Runner(name: "web-stack", mac: "mac-mini", state: "Running", job: "CI · web PR 1367", jobName: "Playwright (2)",
                       busy: true, progress: 0.3, step: 4, steps: 13, started: ago(2), url: link),
                Runner(name: "docs", mac: "build-mac", state: "Idle", busy: false),
            ]
            s.queue = [
                Queued(title: "CI · web PR 1370", job: "Test", since: ago(4), branch: "fix/login", tag: "Priority", stuck: false,
                       note: "Waiting for an on-demand runner", url: link),
                Queued(title: "Nightly · reports #88", job: "Render", since: ago(9), branch: "main", tag: "No runner", stuck: true,
                       note: "No online runner has: gpu", url: link),
            ]
            s.failures = [
                Failure(time: ago(42), repo: "web", job: "Playwright (1)", detail: "Run the browser suite", url: link),
                Failure(time: ago(95), repo: "api", job: "Backend static checks", detail: "Job's own failure, not the runner"),
            ]
            s.issues = [
                Issue(title: "Critical: imac cannot run jobs", body: "Its VM will not start.", since: ago(52), critical: true, warning: false),
                Issue(title: "old-imac cannot be reached", body: "Hangar on Studio MacBook gets no answer from it."),
                Issue(title: "api-test: stalled", body: "CI · api PR 204", since: ago(14)),
                Issue(title: "No runner for Nightly · reports #88", body: "No online runner has: gpu", since: ago(9)),
            ]
            return s
        }
    }
}
