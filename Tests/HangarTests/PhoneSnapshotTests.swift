import XCTest
@testable import Hangar

final class PhoneSnapshotTests: XCTestCase {
    private let t = Date(timeIntervalSince1970: 1_700_000_000)

    func testRoundTrip() throws {
        var s = PhoneSnapshot(taken: t, warning: "x")
        s.macs = [.init(name: "mac-mini", reachable: false, notes: ["Mac swap 80% full"])]
        s.queue = [.init(title: "CI · web #1", job: "test", since: t)]
        XCTAssertEqual(try PhoneSnapshot.decode(s.encoded()), s)
    }

    func testAReadingFromTheFirstBuildStillDecodes() throws {
        let old = #"{"version":1,"taken":0,"alerts":[],"macs":[{"name":"mac-mini","reachable":true,"notes":[]}],"runners":[{"name":"r","mac":"mac-mini","state":"Idle","problem":false}],"queue":[],"failures":[]}"#
        let s = try PhoneSnapshot.decode(Data(old.utf8))
        XCTAssertEqual(s.runners.first?.name, "r")
        XCTAssertNil(s.issues)
        XCTAssertNil(s.activity)
    }

    func testQueueToneFollowsTheLongestWaitAndStuckJobs() {
        XCTAssertEqual(WorkFlow(waiting: 0, running: 2).tone, .clear)
        XCTAssertEqual(WorkFlow(waiting: 0, running: 2).waitingDetail, "")
        XCTAssertEqual(WorkFlow(waiting: 0, running: 2).spoken, "0 waiting, clear. 2 running.")
        XCTAssertTrue(CloudSnapshot.wasCancelled(CancellationError()))
        XCTAssertFalse(CloudSnapshot.wasCancelled(URLError(.timedOut)))
        XCTAssertEqual(WorkFlow(waiting: 1, longestWait: 20, running: 0).tone, .moving)
        XCTAssertEqual(WorkFlow(waiting: 1, longestWait: WorkFlow.slowAfter, running: 0).tone, .slowing)
        XCTAssertEqual(WorkFlow(waiting: 1, longestWait: WorkFlow.stuckAfter, running: 0).tone, .stuck)
        XCTAssertEqual(WorkFlow(waiting: 2, longestWait: 5, noRunner: 1, running: 0).tone, .stuck)
        XCTAssertEqual(WorkFlow(waiting: 2, longestWait: 5, noRunner: 1, running: 0).waitingDetail, "1 has no runner")
    }

    func testOnlyTheBucketUnderWayIsSettling() {
        let end = Date(timeIntervalSince1970: 3000)
        XCTAssertTrue(OrchestratorState.isSettling(end.addingTimeInterval(-300), end: end))
        XCTAssertFalse(OrchestratorState.isSettling(end.addingTimeInterval(-600), end: end))
    }

    func testRunnerLimitIsTheBudgetOfTheMacsNotPaused() {
        let config = #"{"repoURL":"https://example.org/o/r","hosts":[{"name":"mac-mini","budget":4,"stackMax":1},{"name":"build-mac","budget":2},{"name":"none"},{"name":"zero","budget":0}]}"#
        let budgets = RunnerLimit.budgets(config)
        XCTAssertEqual(budgets, ["mac-mini": 4, "build-mac": 2])
        XCTAssertEqual(RunnerLimit.now(budgets: budgets, paused: []), 6)
        XCTAssertEqual(RunnerLimit.now(budgets: budgets, paused: ["build-mac"]), 4)
        XCTAssertNil(RunnerLimit.now(budgets: budgets, paused: ["build-mac", "mac-mini"]))
        XCTAssertNil(RunnerLimit.now(budgets: nil, paused: []))
        XCTAssertNil(RunnerLimit.budgets("not json"))
        XCTAssertNil(RunnerLimit.budgets(#"{"budget":2}"#))        // the older single-Mac config has no hosts list
    }

    func testAJobLinkCutsBackToItsRun() {
        let job = URL(string: "https://github.com/o/r/actions/runs/12/job/34?pr=5#step:2:1")!
        XCTAssertEqual(SafeLink.runPage(job)?.absoluteString, "https://github.com/o/r/actions/runs/12")
        XCTAssertNil(SafeLink.runPage(URL(string: "https://github.com/o/r/actions/runs/12")!))
        XCTAssertNil(SafeLink.runPage(URL(string: "https://github.com/o/r/pull/5")!))
    }

    func testInsightsAreWorkedOutFromTheStateAndTheFailureList() throws {
        let now = Date(timeIntervalSince1970: 1_797_930_000)       // 22 Dec 2026, 09:00 UTC
        let today = OrchestratorCard.utcDay(now)
        func bucket(_ minutesAgo: Double, _ running: Int, _ waiting: Int) -> String {
            let start = Date(timeIntervalSince1970: ((now.timeIntervalSince1970 - minutesAgo * 60) / 300).rounded(.down) * 300)
            return #"{"start":"\#(start.formatted(.iso8601))","completed":1,"failed":0,"running":\#(running),"waiting":\#(waiting)}"#
        }
        let json = #"{"version":1,"heartbeat":"\#(now.formatted(.iso8601))","throughput":[\#(bucket(20, 6, 3)),\#(bucket(15, 2, 0)),\#(bucket(10, 2, 0)),\#(bucket(5, 0, 0))],"days":[{"date":"2026-12-21","waitingSec":600},{"date":"\#(today)","waitingSec":3000,"sets":{"web-plain":{"runs":12,"failed":2,"memoryKills":1,"waitSamplesSec":[9,10,11,12,13,14,15,16,17,300,0,8]}},"hosts":{"mini":{"noRoomSec":{"stack_limit":1400,"memory":700},"refusedSec":{"backpressure":60}},"quiet":{"noRoomSec":{}}}}]}"#
        let state = try XCTUnwrap(OrchestratorState.parse(json))
        var log = FailureLog()
        for (i, daysAgo) in [0.0, 0, 1, 3].enumerated() {
            log.record(FailureRecord(jobID: i, runner: "web-plain", repo: "web", workflow: "CI", job: i == 3 ? "Lint" : "Test", stepName: nil,
                                     stepNumber: 1, at: now.addingTimeInterval(-daysAgo * 86_400), url: nil), now: now)
        }
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        let i = Insights.build(state: state, failures: log, budgets: ["mini": 4, "imac": 4, "m6": 2], paused: ["m6"], now: now, calendar: utc)

        XCTAssertEqual(i.load.first { $0.running == 2 }, .init(running: 2, waiting: 0, count: 2))
        XCTAssertEqual(i.busiest, [6, 2, 2, 0])
        XCTAssertEqual(i.budgets, [4, 4])                       // the paused Mac's budget is left out
        XCTAssertEqual(i.limit, 8)
        XCTAssertEqual(i.overflow(macs: 1), 25)                 // 6 running was more than one Mac's 4, in 1 period of 4
        XCTAssertEqual(i.overflow(macs: 2), 0)
        XCTAssertNil(i.overflow(macs: 3))
        XCTAssertEqual(i.waits.first?.median, 13)
        XCTAssertEqual(i.waits.first?.slow, 17)
        XCTAssertEqual(i.waits.first?.samples.min(), 1)         // a zero wait still has a place on a logarithmic axis
        XCTAssertEqual(i.days.map(\.waitingSec), [600, 3000])
        XCTAssertEqual(i.days.last?.memoryKills, 1)
        XCTAssertEqual(i.waitingTodaySec, 3000)
        XCTAssertEqual(i.reasons.map(\.mac), ["mini"])           // a Mac that turned nothing away is left out
        XCTAssertEqual(i.reasons.first?.reasons.map(\.label), ["One database stack per Mac", "Not enough memory", "Refused: the Mac was overloaded"])
        XCTAssertEqual(i.failureDays, ["2026-12-19", "2026-12-21", "2026-12-22"])
        XCTAssertEqual(i.failureRows.map(\.job), ["web · Test", "web · Lint"])
        XCTAssertEqual(i.failureRows.first?.counts, [0, 1, 2])
        XCTAssertEqual(Insights.shortDay("2026-12-22"), "22 Dec")
        XCTAssertEqual(Insights.weekday("2026-12-22"), 1)       // a Tuesday
        XCTAssertEqual(Insights.reasonLabel("something_new"), "something new")
        // Every key the orchestrator writes has its own words.
        for key in ["stack_limit", "memory", "waiting_empty", "solo_present", "budget", "set_max", "reserved", "idle_stop", "too_small",
                    "paused", "backpressure", "reach", "unreachable", "pressure", "vm", "drive", "unknown"] {
            XCTAssertNotEqual(Insights.reasonLabel(key), key.replacingOccurrences(of: "_", with: " "), key)
        }
        XCTAssertEqual(try PhoneSnapshot.decode(PhoneSnapshot(taken: now, insights: i).encoded()).insights, i)
    }

    @MainActor
    func testAnOnDemandJobThatFinishesTeachesItsUsualDurationAndAFailedOneDoesNot() async {
        func job(_ id: Int, _ name: String) -> ActiveJob {
            ActiveJob(id: id, repo: "web", workflow: "CI", runNumber: id, branch: "main", totalSteps: 4, currentStep: 2,
                      startedAt: Date().addingTimeInterval(-120), lastOutputAt: Date(), failedStep: nil, exitCode: nil, jobName: name)
        }
        func runner(_ j: ActiveJob) -> OnDemandRunner { OnDemandRunner(name: "web-plain-179501547061297300\(j.id)", repo: "web", set: "web-plain", busy: true, job: j) }
        let passed = job(1, "Test"), failed = job(2, "Lint")
        var running = BackendSnapshot(runners: [], queue: []); running.onDemand = [runner(passed), runner(failed)]
        var after = BackendSnapshot(runners: [], queue: [])
        after.onDemandFailures = [OnDemandFailure(set: "web-plain", job: failed, failedAt: Date())]
        var answered = after; answered.jobOutcomes = [passed.id: true]
        let store = MonitorStore(backend: FakeBackend([.success(running), .success(after), .success(answered)]))
        store.recordHistory = false
        let before = store.jobHistory.durations[passed.historyKey]?.count ?? 0, failedBefore = store.jobHistory.durations[failed.historyKey]?.count ?? 0
        await store.refresh()
        await store.refresh()
        XCTAssertEqual(store.jobHistory.durations[passed.historyKey]?.count ?? 0, before, "gone is not yet succeeded")
        await store.refresh()
        XCTAssertEqual(store.jobHistory.durations[passed.historyKey]?.count ?? 0, before + 1)
        XCTAssertEqual(store.jobHistory.durations[passed.historyKey]?.last ?? 0, 120, accuracy: 5)
        XCTAssertEqual(store.jobHistory.durations[failed.historyKey]?.count ?? 0, failedBefore)
    }

    func testOnlyGitHubLinksAreOpened() {
        XCTAssertNotNil(SafeLink.github("https://github.com/o/r/actions/runs/1"))
        XCTAssertNil(SafeLink.github("http://github.com/o/r"))
        XCTAssertNil(SafeLink.github("https://github.com.example.org/o/r"))
        XCTAssertNil(SafeLink.github(nil))
    }

    @MainActor
    func testReadingCarriesProgressProblemsAndThroughput() async {
        let store = MonitorStore(backend: DemoBackend(scenario: .stalled))
        store.recordHistory = false
        store.loadDemoHistory()
        await store.refresh()
        await store.refresh()
        let s = store.phoneSnapshot(now: Date())
        let running = s.runners.first { $0.busy == true && $0.progress != nil }
        XCTAssertNotNil(running?.step)
        XCTAssertNotNil(running?.started)
        let stalled = s.runners.first { $0.state == "Stalled" }
        XCTAssertNotNil(stalled?.quietSince)
        XCTAssertTrue(s.issues?.contains { $0.title.hasSuffix("stalled") } ?? false)
        XCTAssertEqual(s.activity?.points.isEmpty, false)
        XCTAssertNotNil(s.activity?.points.last?.running)
        XCTAssertEqual(s.activity?.limit, 5)
        // An orchestrator problem is amber only when it stops nothing; a stalled runner is never amber.
        for issue in s.issues ?? [] where issue.title.hasPrefix("Critical") || issue.title.hasPrefix("Warning") {
            XCTAssertEqual(issue.warning, issue.title.hasPrefix("Warning"), issue.title)
        }
        XCTAssertTrue(s.issues?.contains { $0.title.hasSuffix("stalled") && $0.warning != true } ?? false)
        XCTAssertEqual(s.queue.count, store.queue.count)
        XCTAssertEqual(try PhoneSnapshot.decode(s.encoded()), s)
    }

    func testRefusesANewerFormat() throws {
        var s = PhoneSnapshot(taken: t)
        s.version = PhoneSnapshot.currentVersion + 1
        XCTAssertThrowsError(try PhoneSnapshot.decode(s.encoded())) { XCTAssertTrue($0 is PhoneSnapshot.ReadError) }
    }

    func testStaleAfterThreeMinutes() {
        let s = PhoneSnapshot(taken: t)
        XCTAssertFalse(s.isStale(now: t.addingTimeInterval(180)))
        XCTAssertTrue(s.isStale(now: t.addingTimeInterval(181)))
    }

    func testWritesAChangeAfterThirtySecondsAndTheSameAfterAMinute() {
        let first = PhoneSnapshot(taken: t)
        func next(_ after: TimeInterval, warning: String? = nil) -> PhoneSnapshot { PhoneSnapshot(taken: t.addingTimeInterval(after), warning: warning) }
        XCTAssertTrue(PhoneShare.due(first, after: nil))
        XCTAssertFalse(PhoneShare.due(next(29, warning: "new"), after: first))
        XCTAssertTrue(PhoneShare.due(next(30, warning: "new"), after: first))
        XCTAssertFalse(PhoneShare.due(next(59), after: first))
        XCTAssertTrue(PhoneShare.due(next(60), after: first))
    }

    @MainActor
    func testReadingCarriesWhatTheWindowShows() async {
        let store = MonitorStore(backend: DemoBackend(scenario: .unreachable))
        store.recordHistory = false
        await store.refresh()
        await store.refresh()
        let s = store.phoneSnapshot(now: Date())
        XCTAssertEqual(s.runners.count, store.runners.count + store.onDemand.count)
        XCTAssertEqual(s.queue.count, store.queue.count)
        XCTAssertFalse(s.macs.isEmpty)
        XCTAssertEqual(s.macs.contains { !$0.reachable }, !store.unreachable.isEmpty)
    }
}
