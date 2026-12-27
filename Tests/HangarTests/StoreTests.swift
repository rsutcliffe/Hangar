import XCTest
import Security
@testable import Hangar

final class StaleHostTests: XCTestCase {
    func r(_ id: String, host: String, _ s: RunnerState = .idle) -> Runner {
        var x = Runner(id: id, arch: .arm64, cpus: 2, memoryGB: 4, state: s); x.host = host; return x
    }
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testRunnersOfAnUnreachableHostAreCarriedOverGreyed() {
        let prev = [r("a", host: "this Mac"), r("b", host: "mac-mini", .running), r("c", host: "mac-mini")]
        let cur = [r("a", host: "this Mac")]
        let out = HostRetention.carryOver(previous: prev, current: cur, unreachable: ["mac-mini"], lastSeen: ["b": t0, "c": t0])
        XCTAssertEqual(out.map(\.id), ["b", "c"])
        XCTAssertTrue(out.allSatisfy { $0.state == .unreachable && $0.job == nil && $0.lastSeenAt == t0 })
    }
    func testAReachableHostsMissingRunnerIsNotCarriedOver() {
        let out = HostRetention.carryOver(previous: [r("b", host: "mac-mini")], current: [], unreachable: [], lastSeen: ["b": t0])
        XCTAssertTrue(out.isEmpty)
    }
    func testLastSeenKeepsTheFirstTimeWhileStillUnreachable() {
        var already = r("b", host: "mac-mini", .unreachable); already.lastSeenAt = t0
        let out = HostRetention.carryOver(previous: [already], current: [], unreachable: ["mac-mini"], lastSeen: ["b": t0 + 600])
        XCTAssertEqual(out.first?.lastSeenAt, t0)
    }
    func testRecoveredRunnerIsNotDuplicated() {
        let out = HostRetention.carryOver(previous: [r("b", host: "mac-mini", .unreachable)], current: [r("b", host: "mac-mini")],
                                          unreachable: [], lastSeen: [:])
        XCTAssertTrue(out.isEmpty)
    }
    func testUnreachableIsNotAProblemForTheBadge() {
        XCTAssertFalse(RunnerState.unreachable.isProblem)
        XCTAssertEqual(r("b", host: "x", .unreachable).accessibilitySummary(now: t0), "b, Unreachable")
    }
}

final class OutageTests: XCTestCase {
    func testAlertsOnceWhenOfflineForTwoPollsInARow() {
        var t = OutageTracker()
        XCTAssertFalse(t.observe(id: "a", state: .idle))
        XCTAssertFalse(t.observe(id: "a", state: .offline))        // 1st offline poll: wait
        XCTAssertTrue(t.observe(id: "a", state: .offline))         // 2nd: confirmed
        XCTAssertFalse(t.observe(id: "a", state: .offline))        // still down: no repeat
        XCTAssertEqual(t.outages, ["a"])
    }
    func testABlipThatRecoversNeverAlerts() {
        var t = OutageTracker()
        _ = t.observe(id: "a", state: .running)
        XCTAssertFalse(t.observe(id: "a", state: .offline))
        XCTAssertFalse(t.observe(id: "a", state: .running))
        XCTAssertFalse(t.observe(id: "a", state: .offline))        // counter restarted
        XCTAssertTrue(t.outages.isEmpty)
    }
    func testAnotherAlertOnlyAfterRecoveryAndAFreshOutage() {
        var t = OutageTracker()
        _ = t.observe(id: "a", state: .idle)
        _ = t.observe(id: "a", state: .offline); XCTAssertTrue(t.observe(id: "a", state: .offline))
        _ = t.observe(id: "a", state: .idle); XCTAssertTrue(t.outages.isEmpty)
        _ = t.observe(id: "a", state: .offline); XCTAssertTrue(t.observe(id: "a", state: .offline))
    }
    func testDrainPauseRestartAndUnreachableNeverAlert() {
        var t = OutageTracker()
        for s: RunnerState in [.paused, .restarting, .unreachable] {
            _ = t.observe(id: "a", state: .idle)
            _ = t.observe(id: "a", state: s)
            XCTAssertFalse(t.observe(id: "a", state: .offline), "after \(s)")      // forgot it was up
            XCTAssertFalse(t.observe(id: "a", state: .offline), "after \(s)")
        }
    }
    func testARunnerNeverSeenUpIsNotAnOutage() {
        var t = OutageTracker()
        XCTAssertFalse(t.observe(id: "stale", state: .offline)); XCTAssertFalse(t.observe(id: "stale", state: .offline))
    }
    func testOutagesCountTowardTheBadge() {
        func r(_ id: String, _ s: RunnerState) -> Runner { Runner(id: id, arch: .arm64, cpus: 1, memoryGB: 1, state: s) }
        let rs = [r("a", .offline), r("b", .offline), r("c", .stalled)]
        XCTAssertEqual(ProblemBadge.count(rs), 1)
        XCTAssertEqual(ProblemBadge.count(rs, outages: ["a"]), 2)
    }
    func testMessage() {
        XCTAssertEqual(NotificationText.offline(runner: "m4-x", host: "mac-mini").body, "m4-x on mac-mini stopped responding.")
        XCTAssertEqual(NotificationText.offline(runner: "m4-x", host: "").body, "m4-x stopped responding.")
        XCTAssertEqual(NotificationText.offline(runner: "m4-x", host: "").title, "Runner offline")
    }
}

final class RestartWatchTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 3_000_000)
    func obs(online: Bool) -> RunnerObservation {
        RunnerObservation(id: "a", arch: .arm64, cpus: 1, memoryGB: 1, vmRunning: true, ghOnline: online, busy: false,
                          job: nil, cpuPercent: 0, memUsedGB: 0, lastJobEndedAt: nil)
    }
    func state(online: Bool, since: TimeInterval) -> RunnerState {
        StateRules.derive(obs(online: online), intent: RunnerIntent(restartingSince: now - since), failureSeenAt: nil, now: now, stallThreshold: 600)
    }
    func testStaysRestartingUntilGitHubShowsItOnline() {
        XCTAssertEqual(state(online: false, since: 30), .restarting)
        XCTAssertEqual(state(online: false, since: 179), .restarting)
        XCTAssertEqual(state(online: true, since: 30), .idle)
    }
    func testGivesUpAfterThreeMinutesAndReadsOffline() {
        XCTAssertEqual(state(online: false, since: 180), .offline)
        XCTAssertEqual(state(online: false, since: 600), .offline)
    }
    func testComingBackLateIsStillFine() { XCTAssertEqual(state(online: true, since: 400), .idle) }
    func testTimeoutBoundary() {
        XCTAssertFalse(RestartWatch.timedOut(since: now - 179.9, now: now))
        XCTAssertTrue(RestartWatch.timedOut(since: now - 180, now: now))
    }
    func testFailedRestartCountsTowardTheBadge() {
        var r = Runner(id: "a", arch: .arm64, cpus: 1, memoryGB: 1, state: .offline)
        XCTAssertEqual(ProblemBadge.count([r]), 0)
        r.restartFailed = true
        XCTAssertEqual(ProblemBadge.count([r]), 1)
    }
}

@MainActor
final class HistoryFlushTests: XCTestCase {
    /// HangarApp does not start its store when this is set; without it a test run would poll real hosts and write real settings.
    func testTheTestHostIsRecognised() {
        XCTAssertNotNil(ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"])
    }

    func testFlushWritesTheLatestReadingsAndDemoDoesNot() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-flush-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("u.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        let live = MonitorStore(backend: DemoBackend(scenario: .stalled))
        live.recordHistory = true
        live.flushHistory(to: url, failuresTo: dir.appendingPathComponent("f.json"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let demo = MonitorStore(backend: DemoBackend(scenario: .stalled))
        demo.recordHistory = false
        let other = dir.appendingPathComponent("none.json")
        demo.flushHistory(to: other, failuresTo: dir.appendingPathComponent("f2.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
    }
}

final class FakeBackend: MonitorBackend, @unchecked Sendable {
    nonisolated(unsafe) var script: [Result<BackendSnapshot, Error>]
    nonisolated(unsafe) private(set) var polls = 0
    nonisolated(unsafe) var pollDelay = 0.0
    nonisolated(unsafe) private(set) var mostPollsAtOnce = 0
    nonisolated(unsafe) private var pollsAtOnce = 0
    private let pollLock = NSLock()
    init(_ script: [Result<BackendSnapshot, Error>]) { self.script = script }
    func poll(config: Config) async throws -> BackendSnapshot {
        let r = pollLock.withLock { () -> Result<BackendSnapshot, Error> in
            polls += 1; pollsAtOnce += 1; mostPollsAtOnce = max(mostPollsAtOnce, pollsAtOnce)
            return script.isEmpty ? .failure(URLError(.badServerResponse)) : script.removeFirst()
        }
        defer { pollLock.withLock { pollsAtOnce -= 1 } }
        if pollDelay > 0 { try await Task.sleep(for: .seconds(pollDelay)) }
        return try r.get()
    }
    func restart(_ id: String, config: Config) async throws {}
    func setRunnerService(_ id: String, running: Bool, config: Config) async throws {}
    func jobLog(_ ref: JobRef) async throws -> String { "" }
    func runnerLog(_ id: String) async throws -> String { "" }
    func diagnose(config: Config) async -> ConnectionReport { ConnectionReport() }
    nonisolated(unsafe) var written: [String?] = []
    nonisolated(unsafe) var writeError: Error?
    nonisolated(unsafe) var reads: [OrchestratorState] = []
    nonisolated(unsafe) var onRead: (@MainActor () -> Void)?
    nonisolated(unsafe) var writeDelays: [Double] = []
    nonisolated(unsafe) private(set) var writesAtOnce = 0
    nonisolated(unsafe) private(set) var mostWritesAtOnce = 0
    private let writeLock = NSLock()
    func setPriority(_ repo: String?, config: Config) async throws {
        let delay = writeLock.withLock { () -> Double in
            writesAtOnce += 1; mostWritesAtOnce = max(mostWritesAtOnce, writesAtOnce)
            return writeDelays.isEmpty ? 0 : writeDelays.removeFirst()
        }
        defer { writeLock.withLock { writesAtOnce -= 1 } }
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        if let writeError { throw writeError }
        writeLock.withLock { written.append(repo) }
    }
    nonisolated(unsafe) var pausesWritten: [[String: PauseEntry]] = []
    func setPauses(_ pauses: [String: PauseEntry], config: Config) async throws {
        if let writeError { throw writeError }
        writeLock.withLock { pausesWritten.append(pauses) }
    }
    func readOrchestrator(config: Config) async -> OrchestratorState? {
        await MainActor.run { onRead?() }
        return reads.isEmpty ? nil : reads.removeFirst()
    }
}

@MainActor
final class PollLoopTests: XCTestCase {
    func snapshot(_ ids: [String] = ["runner-a"]) -> BackendSnapshot {
        BackendSnapshot(runners: ids.map {
            RunnerObservation(id: $0, arch: .arm64, cpus: 2, memoryGB: 4, vmRunning: true, ghOnline: true, busy: false,
                              job: nil, cpuPercent: 3, memUsedGB: 1, lastJobEndedAt: nil)
        }, queue: [])
    }
    func store(_ b: FakeBackend) -> MonitorStore { let s = MonitorStore(backend: b); s.recordHistory = false; return s }

    func testSuccessThenFailuresGoStaleThenRecover() async {
        let b = FakeBackend([.success(snapshot()), .failure(GitHubError.http(500)), .failure(GitHubError.http(500)), .failure(GitHubError.http(500)),
                             .success(snapshot())])
        let s = store(b)
        await s.refresh()
        XCTAssertEqual(s.runners.map(\.id), ["runner-a"]); XCTAssertNotNil(s.lastSuccess); XCTAssertFalse(s.isStale())
        for _ in 0..<2 { await s.refresh() }
        XCTAssertEqual(s.consecutiveFailures, 2); XCTAssertFalse(s.isStale())
        XCTAssertEqual(s.runners.map(\.id), ["runner-a"], "old data stays visible while polls fail")
        await s.refresh()
        XCTAssertEqual(s.consecutiveFailures, 3); XCTAssertTrue(s.isStale())
        await s.refresh()
        XCTAssertEqual(s.consecutiveFailures, 0); XCTAssertFalse(s.isStale()); XCTAssertNil(s.errorMessage)
    }

    func testABriefNetworkErrorIsRetriedOnce() async {
        let b = FakeBackend([.failure(URLError(.timedOut)), .success(snapshot())])
        let s = store(b)
        await s.refresh()
        XCTAssertEqual(b.polls, 2); XCTAssertEqual(s.consecutiveFailures, 0); XCTAssertNotNil(s.lastSuccess)
    }

    func testANonTransientErrorIsNotRetriedAndIsShown() async {
        let b = FakeBackend([.failure(GitHubError.unauthorized)])
        let s = store(b)
        await s.refresh()
        XCTAssertEqual(b.polls, 1); XCTAssertEqual(s.consecutiveFailures, 1); XCTAssertEqual(s.errorMessage, "GitHub rejected the token")
    }

    func testRateLimitIsReportedWithTheTime() async {
        let b = FakeBackend([.failure(GitHubError.rateLimited(until: Date().addingTimeInterval(300)))])
        let s = store(b)
        await s.refresh()
        XCTAssertTrue(s.errorMessage?.hasPrefix("GitHub rate limit: next poll at") == true)
    }

    func testUnreachableHostKeepsItsRunnersGreyedThenRecovers() async {
        var first = snapshot(["a", "b"])
        first.runners[1].host = "far-host"
        var second = snapshot(["a"]); second.unreachable = ["far-host"]
        var third = snapshot(["a", "b"]); third.runners[1].host = "far-host"
        let s = store(FakeBackend([.success(first), .success(second), .success(third)]))
        await s.refresh(); await s.refresh()
        XCTAssertEqual(s.runners.first { $0.id == "b" }?.state, .unreachable)
        await s.refresh()
        XCTAssertEqual(s.runners.first { $0.id == "b" }?.state, .idle)
    }
}

@MainActor
final class ReviewFixTests: XCTestCase {
    private var snapshot: BackendSnapshot {
        BackendSnapshot(runners: [RunnerObservation(id: "runner-a", arch: .arm64, cpus: 2, memoryGB: 4, vmRunning: true, ghOnline: true,
                                                    busy: false, job: nil, cpuPercent: 3, memUsedGB: 1, lastJobEndedAt: nil)], queue: [])
    }

    private func store(delay: Double = 0) -> (MonitorStore, FakeBackend) {
        let b = FakeBackend(Array(repeating: .success(snapshot), count: 10))
        b.pollDelay = delay
        let s = MonitorStore(backend: b)
        s.recordHistory = false
        return (s, b)
    }

    func testOverlappingRefreshesRunOneAtATimeWithOneFollowUp() async {
        let (s, b) = store(delay: 0.2)
        async let first: Void = s.refresh()
        while b.polls == 0 { await Task.yield() }          // the other two arrive while the first is reading
        async let second: Void = s.refresh()
        async let third: Void = s.refresh()
        _ = await (first, second, third)
        XCTAssertEqual(b.polls, 2)
        XCTAssertEqual(b.mostPollsAtOnce, 1)
    }

    func testResumingARunnerPollsOnce() async throws {
        let (s, b) = store()
        await s.refresh()
        s.toggleDrain("runner-a")
        try await Task.sleep(for: .seconds(0.3))
        let paused = b.polls
        b.pollDelay = 0.1
        s.toggleDrain("runner-a")
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertEqual(b.polls, paused + 1)
    }

    func testDemoModeLeavesTheSavedActivityTimesAlone() async {
        let before = UserDefaults.standard.dictionary(forKey: "lastActive") as NSDictionary?
        let s = MonitorStore(backend: DemoBackend(scenario: .stalled))
        s.recordHistory = false
        await s.refresh()
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "lastActive") as NSDictionary?, before)
    }

    func testALockedKeychainIsAskedAgain() {
        XCTAssertFalse(Keychain.shouldCache(errSecInteractionNotAllowed))
        XCTAssertTrue(Keychain.shouldCache(errSecSuccess))
        XCTAssertTrue(Keychain.shouldCache(errSecItemNotFound))
        XCTAssertTrue(Keychain.shouldCache(errSecUserCanceled))
    }

    func testAChildThatIgnoresTheTimeoutIsKilled() async {
        let start = Date()
        do {
            _ = try await Shell.run("/bin/sh", ["-c", "trap '' TERM; sleep 30"], timeout: 1)
            XCTFail("expected a timeout")
        } catch { XCTAssertEqual(error as? ShellError, .timedOut) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func testCancellingTheTaskEndsTheChild() async throws {
        let start = Date()
        let task = Task { try await Shell.run("/bin/sleep", ["30"]) }
        try await Task.sleep(for: .seconds(0.3))
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }
}

final class ReviewRoundTwoTests: XCTestCase {
    func testAVanishedJobCountsOnlyOnceGitHubSaysItSucceeded() {
        let now = Date()
        func job(_ id: Int, run: Int) -> ActiveJob {
            ActiveJob(id: id, repo: "r", workflow: "w", runNumber: 1, branch: "main", totalSteps: 1, currentStep: 1,
                      startedAt: now - 60, lastOutputAt: now, runId: run)
        }
        var p = PendingSuccesses()
        for i in 1...4 { p.add(job(i, run: i * 10), runner: "a", now: now) }
        XCTAssertEqual(p.resolve(jobs: [:], runs: [:], now: now), [], "gone is not done")
        // 1 succeeded by its job record, 2 by its run, 3 was cancelled, 4 is unanswered.
        XCTAssertEqual(p.resolve(jobs: [1: true, 3: false], runs: [20: true, 30: true], now: now).map { $0.seconds.rounded() }, [60, 60])
        XCTAssertEqual(Set(p.items.keys), [4])
        XCTAssertEqual(p.resolve(jobs: [:], runs: [:], now: now + 25 * 3600), [])
        XCTAssertTrue(p.items.isEmpty)
    }

    func testStuckJobsSortAheadOfPriorityOnes() {
        func q(_ id: Int, _ repo: String, stuck: Bool) -> QueuedJob {
            QueuedJob(id: id, repo: repo, workflow: "w", branch: "main", runNumber: 1, arch: .arm64, queuedAt: Date(),
                      eligible: stuck ? [] : nil, onDemand: !stuck)
        }
        let queue = [q(1, "a", stuck: false), q(2, "b", stuck: false), q(3, "c", stuck: true)]
        XCTAssertEqual(UpNextCard.ordered(queue, priority: "b").map(\.id), [3, 2, 1])
    }

    func testRestartStartsAServiceThatWasAlreadyStopped() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-svc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let svc = dir.appendingPathComponent("svc.sh")
        try "#!/bin/sh\n[ \"$1\" = stop ] && exit 1\necho started\n".write(to: svc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: svc.path)
        let out = try await Shell.run("/bin/sh", ["-c", "cd '\(dir.path)' && \(HostService.restartScript(vm: false))"])
        XCTAssertEqual(out, "started\n")
    }

    private func timesOut(_ script: String, stdin: String? = nil) async {
        let start = Date()
        do { _ = try await Shell.run("/bin/sh", ["-c", script], stdin: stdin, timeout: 1); XCTFail("expected a timeout") }
        catch { XCTAssertEqual(error as? ShellError, .timedOut) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
    }

    func testTheTimeoutCoversAGrandchildHoldingThePipe() async { await timesOut("sleep 6 & echo hi") }

    func testTheTimeoutCoversAChildThatNeverReadsItsInput() async {
        await timesOut("exec sleep 6", stdin: String(repeating: "x", count: 1_000_000))
    }

    func testCancellingReturnsAtOnceWhenAGrandchildHoldsThePipe() async {
        let start = Date()
        let task = Task { try await Shell.run("/bin/sh", ["-c", "sleep 6 & echo hi"], timeout: 20) }
        try? await Task.sleep(for: .milliseconds(300))
        task.cancel()
        _ = await task.result
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testSavedReposAreTheRememberedAndTheListedOnes() {
        let d = UserDefaults(suiteName: "hangar-saved-\(UUID().uuidString)")!
        d.set(["o/a"], forKey: RepoMemory.key)
        d.set("o/b\n", forKey: Config.Key.repos)
        XCTAssertEqual(RepoMemory.saved(in: d), ["o/a", "o/b"])
    }

    func testForgettingARepoIgnoresCapitals() {
        let d = UserDefaults(suiteName: "hangar-forget-\(UUID().uuidString)")!
        d.set(["o/App", "o/b"], forKey: RepoMemory.key)
        RepoMemory.forget("O/app", in: d)
        XCTAssertEqual(d.stringArray(forKey: RepoMemory.key), ["o/b"])
    }
}

final class LeftoverTests: XCTestCase {
    func testAlertsAreTakenBackOnlyOnceTheProblemHasGone() {
        XCTAssertEqual(NotificationIDs.recovered(runner: "a", state: .idle, stalledJob: nil, job: nil), ["offline-a", "restart-a"])
        XCTAssertEqual(NotificationIDs.recovered(runner: "a", state: .offline, stalledJob: nil, job: nil), [])
        XCTAssertEqual(NotificationIDs.recovered(runner: "a", state: .stalled, stalledJob: 7, job: 7), [])
        XCTAssertEqual(NotificationIDs.recovered(runner: "a", state: .running, stalledJob: 7, job: 7), ["offline-a", "restart-a", "job-7-stalled"])
    }

    func testAWiderWindowFitsMoreCards() {
        XCTAssertEqual(RunnerGrid.columns(width: 644), 3)
        XCTAssertEqual(RunnerGrid.columns(width: 860), 4)
        XCTAssertEqual(RunnerGrid.columns(width: 1280), 6)
    }

    func testTheReadingIsCompressedAndAnOldPlainOneStillOpens() throws {
        let s = PhoneSnapshot(taken: Date(timeIntervalSince1970: 1_800_000_000), alerts: Array(repeating: "same line", count: 200))
        let plain = try JSONEncoder().encode(s), stored = try s.encoded()
        XCTAssertLessThan(stored.count, plain.count / 4)
        XCTAssertEqual(try PhoneSnapshot.decode(stored), s)
        XCTAssertEqual(try PhoneSnapshot.decode(plain), s)
    }
}
