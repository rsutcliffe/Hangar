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
