import XCTest
import Security
@testable import Hangar

final class OnDemandTests: XCTestCase {
    private func job(_ id: Int, _ labels: [String], status: String = "queued", runner: String? = nil, repo: String = "app") -> GHJob {
        GHJob(id: id, runId: 1, repo: repo, workflow: "CI", runNumber: 7, branch: "main", status: status, conclusion: nil,
              labels: labels, runnerName: runner, createdAt: Date(), startedAt: status == "in_progress" ? Date() : nil, completedAt: nil,
              steps: [.init(number: 1, status: "in_progress", conclusion: nil)], name: "j\(id)")
    }

    func testIsOnDemandMeansASelfHostedSetNameNotAHostedLabel() {
        XCTAssertTrue(QueueAnalysis.isOnDemand(labels: ["bidproof-stack"]))
        XCTAssertFalse(QueueAnalysis.isOnDemand(labels: ["ubuntu-latest"]))
        XCTAssertFalse(QueueAnalysis.isOnDemand(labels: ["macos-14", "ubuntu-24.04"]))
        XCTAssertFalse(QueueAnalysis.isOnDemand(labels: ["self-hosted", "linux", "x"]), "an ordinary self-hosted job is not on demand")
        XCTAssertFalse(QueueAnalysis.isOnDemand(labels: []))
    }

    func testAScaleSetJobIsQueuedOnDemandAndNeverStuck() {
        let others = [GHRunner(name: "m4-a", online: true, busy: false, labels: ["self-hosted", "linux"], repo: "app")]
        let q = LiveBackend.queue(from: [job(1, ["bidproof-stack"]), job(2, ["ubuntu-latest"]), job(3, ["self-hosted", "gpu"])], runners: others)
        XCTAssertEqual(q.map(\.id), [1, 3], "the hosted-label job stays out, the scale-set job comes in")
        XCTAssertTrue(q[0].onDemand)
        XCTAssertNil(q[0].eligible, "no runner exists yet, so it is not 'no runner'")
        XCTAssertFalse(q[0].isStuck)
        XCTAssertFalse(q[1].onDemand)
        XCTAssertTrue(q[1].isStuck, "an ordinary self-hosted job with no matching runner is still stuck")
        XCTAssertEqual([q[0]].stuckCount, 0)
    }

    func testUpNextNoteForAnOnDemandJob() {
        var j = QueuedJob(id: 1, repo: "app", workflow: "CI", branch: "main", runNumber: 1, arch: .arm64, queuedAt: Date(), labels: ["bidproof-stack"])
        j.onDemand = true
        XCTAssertEqual(UpNextCard.note(for: j)?.text, "Waiting for an on-demand runner")
        XCTAssertEqual(UpNextCard.note(for: j)?.stuck, false)
    }

    func testSetNameNeedsTheOrchestratorsNumericSuffix() {
        XCTAssertEqual(OnDemandRunner.setName(of: "bidproof-stack-1795015470612973000"), "bidproof-stack")
        XCTAssertEqual(OnDemandRunner.setName(of: "certsvault-plain-1795013067968452000"), "certsvault-plain")
        XCTAssertNil(OnDemandRunner.setName(of: "m4-bidproof-ci"))
        XCTAssertNil(OnDemandRunner.setName(of: "mac-mini"))
        XCTAssertNil(OnDemandRunner.setName(of: "x-123"), "too short a number to be nanoseconds")
        XCTAssertNil(OnDemandRunner.setName(of: "-1795015470612973000"), "no set name")
    }

    func testAssembleListsUnmatchedOnlineOnDemandRunnersWithTheirJob() {
        let now = Date()
        let persistent = LiveBackend.Machine(label: "mini", info: VMInfo(running: true, arch: .arm64, cpus: 4, memoryGB: 4),
            snap: VMSnapshot(cpuPercent: 0, memUsedGB: 1, runners: [
                RunnerFacts(dir: "/h/a", name: "m4-bidproof-ci", owner: "o", repo: "app", listenerRunning: true, lastOutputAt: nil)]),
            native: false, host: HostSpec("192.0.2.10"), profile: "default")
        let gh = [
            GHRunner(name: "m4-bidproof-ci", online: true, busy: false, labels: [], repo: "app"),                       // persistent, matched
            GHRunner(name: "bidproof-stack-1795015470612973000", online: true, busy: true, labels: [], repo: "app"),    // on demand, running
            GHRunner(name: "bidproof-plain-1795015491425386000", online: true, busy: false, labels: [], repo: "app"),   // on demand, idle
            GHRunner(name: "bidproof-plain-1795014019499339000", online: false, busy: false, labels: [], repo: "app"),  // dead, still listed
            GHRunner(name: "imac-tenantsafe-ci", online: true, busy: false, labels: [], repo: "app"),                   // not an on-demand name
        ]
        let running = job(9, ["bidproof-stack"], status: "in_progress", runner: "bidproof-stack-1795015470612973000")
        let snap = LiveBackend.assemble(machines: [persistent], runners: gh, jobs: [running], now: now)
        XCTAssertEqual(snap.runners.map(\.id), ["m4-bidproof-ci"], "the persistent card is unchanged")
        XCTAssertEqual(snap.onDemand.map(\.name), ["bidproof-plain-1795015491425386000", "bidproof-stack-1795015470612973000"])
        XCTAssertEqual(snap.onDemand.map(\.set), ["bidproof-plain", "bidproof-stack"])
        XCTAssertNil(snap.onDemand[0].job, "an online runner with no job is shown as waiting")
        XCTAssertEqual(snap.onDemand[1].job?.id, 9)
        XCTAssertTrue(snap.onDemand[1].busy)
    }

    func testOnDemandRunnerTakesItsHostFromTheContainerMap() {
        let gh = [GHRunner(name: "bidproof-stack-1795015470612973000", online: true, busy: true, labels: [], repo: "app"),
                  GHRunner(name: "bidproof-plain-1795015491425386000", online: true, busy: false, labels: [], repo: "app")]
        let out = LiveBackend.onDemandRunners(runners: gh, jobs: [], known: [], hostOf: ["bidproof-stack-1795015470612973000": "iMac"])
        XCTAssertEqual(out.map(\.host), [nil, "iMac"], "a runner no host reported has no host, and is still listed")
        XCTAssertEqual(LiveBackend.onDemandRunners(runners: gh, jobs: [], known: []).map(\.host), [nil, nil], "hostOf is optional")
    }

    func testDockerPsNamesKeepOnlyOrchestratorRunners() {
        let out = "orch-runner-bidproof-stack-1795461842080849000 \nsupabase_db_bidproof\n\norch-runner-x-123\norch-runner-bidproof-plain-1795462134668047000\n"
        XCTAssertEqual(SnapshotParser.onDemandNames(fromDockerPs: out),
                       ["bidproof-stack-1795461842080849000", "bidproof-plain-1795462134668047000"],
                       "other containers, blank lines and a name without the numeric suffix are dropped")
        XCTAssertEqual(SnapshotParser.onDemandNames(fromDockerPs: ""), [])
    }

    func testNativeRunnerProcessesNameTheOnDemandRunnersOnAMac() {
        let out = """
        /Users/a/orch-mac/work/hazardsafe-mac-1798472225668713000/bin/Runner.Listener run
        /Users/a/orch-mac/work/hazardsafe-mac-1798472225668713000/bin/Runner.Worker spawnclient 150 153
        /Users/a b/work/web-mac-1798472225668713001/bin/Runner.Listener run
        /Users/a/actions-runner/bin/Runner.Listener run --startuptype service
        grep Runner.Listener
        """
        XCTAssertEqual(SnapshotParser.nativeRunnerNames(fromPs: out),
                       ["hazardsafe-mac-1798472225668713000", "web-mac-1798472225668713001"],
                       "one per listener; a permanent runner's folder has no numeric suffix")
    }

    func testEveryRunningOrchestratorVmIsReadForOnDemandRunners() {
        func vm(_ running: Bool) -> VMInfo { VMInfo(running: running, arch: .arm64, cpus: 4, memoryGB: 5) }
        let vms = ["default": vm(true), "orchestrator": vm(true), "orchestrator2": vm(true), "orchestrator3": vm(false),
                   "orchestrator-test": vm(true), "voiceover": vm(true)]
        XCTAssertEqual(SnapshotParser.orchestratorProfiles(in: vms), ["orchestrator", "orchestrator2"],
                       "a second Docker daemon counts; a stopped VM, another suffix and other profiles do not")
        XCTAssertEqual(SnapshotParser.orchestratorProfiles(in: [:]), [])
    }
}

final class OnDemandCardTests: XCTestCase {
    func testStatusLineNamesTheJobOrSaysItIsWaiting() {
        let job = ActiveJob(id: 1, repo: "app", workflow: "CI", runNumber: 7, branch: "main", totalSteps: 3, currentStep: 2,
                            startedAt: Date(), lastOutputAt: Date())
        XCTAssertEqual(OnDemandCard.status(for: OnDemandRunner(name: "s-1795015470612973000", repo: "app", set: "s", busy: true, job: job)), "CI · app #7 · main")
        XCTAssertEqual(OnDemandCard.status(for: OnDemandRunner(name: "s-1795015470612973000", repo: "app", set: "s", busy: false, job: nil)), "Waiting for a job")
        XCTAssertEqual(OnDemandCard.status(for: OnDemandRunner(name: "s-1795015470612973000", repo: "app", set: "s", busy: true, job: nil)), "Running a job")
        var shard = job
        shard.jobName = "Playwright (2)"                                    // one run's shards differ only by this
        XCTAssertEqual(OnDemandCard.status(for: OnDemandRunner(name: "s-1795015470612973000", repo: "app", set: "s", busy: true, job: shard)),
                       "CI / Playwright (2) · app #7 · main")
    }
}

final class OnDemandFailureTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func job(_ id: Int, runner: String?, conclusion: String? = "failure", ago: TimeInterval = 60, labels: [String] = ["a-plain"]) -> GHJob {
        GHJob(id: id, runId: 1, repo: "web", workflow: "CI", runNumber: 7, branch: "main", status: "completed", conclusion: conclusion,
              labels: labels, runnerName: runner, createdAt: now - 900, startedAt: now - 600, completedAt: now - ago,
              steps: [GHJob.Step(number: 1, status: "completed", conclusion: "success", name: "Checkout"),
                      GHJob.Step(number: 2, status: "completed", conclusion: "failure", name: "Run tests")],
              name: "unit", htmlURL: "https://github.com/o/web/actions/runs/1/job/\(id)")
    }

    // Failed on-demand jobs reached neither Recent failures nor a notification.
    func testAFailedJobOnAnOnDemandRunnerIsAFailure() {
        let found = LiveBackend.onDemandFailures(jobs: [job(1, runner: "a-plain-1795691053763142000")], now: now)
        XCTAssertEqual(found.map(\.set), ["a-plain"])
        XCTAssertEqual(found.first?.job.failedStepName, "Run tests")
        XCTAssertEqual(found.first?.failedAt, now - 60)
    }

    func testOtherJobsAreNotOnDemandFailures() {
        let jobs = [job(1, runner: "a-plain-1795691053763142000", conclusion: "success"),
                    job(2, runner: "a-plain-1795691053763142000", conclusion: "cancelled"),
                    job(3, runner: "arm-01", labels: ["self-hosted"]),
                    job(4, runner: "a-plain-1795691053763142000", labels: ["ubuntu-latest"]),
                    job(5, runner: nil),
                    job(6, runner: "a-plain-1795691053763142000", ago: 601)]
        XCTAssertEqual(LiveBackend.onDemandFailures(jobs: jobs, now: now).count, 0)
    }

    func testAJobListedTwiceIsOneFailure() {
        let j = job(1, runner: "a-plain-1795691053763142000")
        XCTAssertEqual(LiveBackend.onDemandFailures(jobs: [j, j], now: now).count, 1)
    }

    @MainActor
    func testNewFailuresAreRecordedOnceAndRepeatsDoNotNotifyAgain() {
        var log = FailureLog()
        let first = LiveBackend.onDemandFailures(jobs: [job(1, runner: "a-plain-1795691053763142000", ago: 120)], now: now)
        XCTAssertEqual(MonitorStore.record(first, into: &log, now: now).map(\.job.id), [1], "new: notify")
        XCTAssertEqual(MonitorStore.record(first, into: &log, now: now).count, 0, "seen again: nothing")
        let again = LiveBackend.onDemandFailures(jobs: [job(2, runner: "a-plain-1795691053763142001")], now: now)
        XCTAssertEqual(MonitorStore.record(again, into: &log, now: now).count, 0, "same job failing again: recorded, quiet")
        XCTAssertEqual(log.entries.count, 2)
        XCTAssertEqual(log.entries.first?.runner, "a-plain")
    }
}

final class OrchestratorStateTests: XCTestCase {
    func testALockedMacIsSaidOnTheCard() {
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let lost = OrchestratorState.Lost(mac: "m4", othersRespond: true, locked: true)
        guard case .cannotReach("m4", let detail)? = OrchestratorCard.sections(state: nil, seen: true, otherVersion: false, lost: lost, now: now).first
        else { return XCTFail("no cannot-reach line") }
        XCTAssertTrue(detail.contains("unlock it over SSH"), detail)
    }

    func testOneFailedReadJustAfterLaunchIsNotCalledSilence() {
        let start = Date(timeIntervalSince1970: 1_795_000_000)
        func card(_ after: TimeInterval) -> [OrchestratorCard.Part] {
            OrchestratorCard.sections(state: nil, seen: true, otherVersion: false, now: start.addingTimeInterval(after), startedAt: start)
        }
        XCTAssertEqual(card(10), [.reading])
        XCTAssertEqual(card(OrchestratorState.staleAfter), [.notReporting("No heartbeat read since Hangar started")])
    }

    /// state.json version 1 with every field the writer produces; all names are made up.
    static func fixture(heartbeat: String = "2026-11-26T09:15:00Z") -> String {
        """
        {"version":1,"heartbeat":"\(heartbeat)",
         "problems":[{"id":"host:box-a:reach","host":"box-a","class":"reach","text":"No answer over ssh","since":"2026-11-26T09:00:00Z"},
           {"id":"nothing_running","host":"","class":"nothing_running","text":"Jobs wait and nothing runs","since":"2026-11-26T09:01:00Z"}],
         "events":[{"time":"2026-11-26T09:10:00Z","kind":"memory_kill","host":"box-a","set":"widgets-stack","job":"e2e","text":"Killed for memory","attributed":true}],
         "eventsTotal24h":12,
         "recommendations":[{"id":"repeat_kill:widgets-stack","rule":"repeat_kill","text":"Give widgets-stack more memory"}],
         "throughput":[{"start":"2026-11-26T09:05:00Z","completed":4,"failed":1,"running":2,"waiting":3},
           {"start":"2026-11-26T09:10:00Z","completed":0,"failed":0,"running":1,"waiting":0}],
         "failures":[{"time":"2026-11-26T09:10:00Z","set":"widgets-stack","repo":"widgets","job":"e2e","jobId":"a1b2c3","runner":"widgets-stack-1795015470612973000","runId":17000000001,"fault":"memory_kill"},
           {"time":"2026-11-26T09:12:00Z","set":"widgets-plain","repo":"widgets","job":"lint","jobId":"d4e5f6","runner":"widgets-plain-1795015491425386000","runId":0,"fault":""}],
         "days":[{"date":"2026-11-25","waitingSec":600,
             "sets":{"widgets-stack":{"runs":9,"waitP50Sec":20,"waitP90Sec":95,"failed":1,"memoryKills":1}},
             "hosts":{"box-a":{"refusedSec":{"pressure":120,"backpressure":30,"unknown":5},"noRoomSec":{"slots":300},"hungReleased":1,"failedStarts":2}}},
           {"date":"2026-11-26","waitingSec":0,
             "sets":{"widgets-stack":{"runs":2,"waitP50Sec":10,"waitP90Sec":12,"failed":0,"memoryKills":0,"waitSamplesSec":[10,12]}},
             "hosts":{"box-a":{"refusedSec":{},"noRoomSec":{},"hungReleased":0,"failedStarts":0}}}]}
        """
    }
    func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    func testParsesVersion1() throws {
        let s = try XCTUnwrap(OrchestratorState.parse(Self.fixture()))
        XCTAssertEqual(s.version, 1)
        XCTAssertEqual(s.heartbeat, date("2026-11-26T09:15:00Z"))
        XCTAssertEqual(s.problems?.map(\.class), ["reach", "nothing_running"])
        XCTAssertEqual(s.problems?.last?.host, "")
        XCTAssertEqual(s.problems?.first?.since, date("2026-11-26T09:00:00Z"))
        XCTAssertEqual(s.events, [.init(time: date("2026-11-26T09:10:00Z"), kind: "memory_kill", host: "box-a", set: "widgets-stack", job: "e2e", text: "Killed for memory", attributed: true)])
        XCTAssertEqual(s.eventsTotal24h, 12)
        XCTAssertEqual(s.recommendations, [.init(id: "repeat_kill:widgets-stack", rule: "repeat_kill", text: "Give widgets-stack more memory")])
        XCTAssertEqual(s.throughput?.first, .init(start: date("2026-11-26T09:05:00Z"), completed: 4, failed: 1, running: 2, waiting: 3))
        XCTAssertEqual(s.failures?.first, .init(time: date("2026-11-26T09:10:00Z"), set: "widgets-stack", repo: "widgets", job: "e2e", jobId: "a1b2c3",
                                                runner: "widgets-stack-1795015470612973000", runId: 17_000_000_001, fault: "memory_kill"))
        XCTAssertEqual(s.failures?.last?.fault, "")
        XCTAssertEqual(s.days?.map(\.date), ["2026-11-25", "2026-11-26"])
        XCTAssertEqual(s.days?.first?.waitingSec, 600)
        XCTAssertEqual(s.days?.first?.sets?["widgets-stack"], .init(runs: 9, waitP50Sec: 20, waitP90Sec: 95, failed: 1, memoryKills: 1))
        XCTAssertEqual(s.days?.last?.sets?["widgets-stack"]?.waitSamplesSec, [10, 12])
        XCTAssertEqual(s.days?.first?.hosts?["box-a"], .init(refusedSec: ["pressure": 120, "backpressure": 30, "unknown": 5], noRoomSec: ["slots": 300], hungReleased: 1, failedStarts: 2))
    }

    func testIgnoresUnknownFields() throws {
        let text = #"{"version":1,"heartbeat":"2026-11-26T09:15:00Z","extra":{"a":[1]},"problems":[{"id":"p","host":"box-a","class":"brand_new_class","text":"t","since":"2026-11-26T09:00:00Z","severity":9}],"events":[{"kind":"brand_new_kind","colour":"red"}]}"#
        let s = try XCTUnwrap(OrchestratorState.parse(text))
        XCTAssertEqual(s.problems?.first?.class, "brand_new_class")
        XCTAssertEqual(s.events?.first?.kind, "brand_new_kind")
    }

    func testTruncatedJSONIsNil() {
        XCTAssertNil(OrchestratorState.parse(String(Self.fixture().dropLast(40))))
        XCTAssertNil(OrchestratorState.parse(""))
        XCTAssertNil(OrchestratorState.parse(#"{"heartbeat":"2026-11-26T09:15:00Z"}"#), "no version")
        XCTAssertNil(OrchestratorState.parse(#"{"version":1}"#), "no heartbeat")
        XCTAssertNil(OrchestratorState.parse(#"{"version":2,"heartbeat":"2026-11-26T09:15:00Z"}"#), "another version is not read as version 1")
    }

    func testMissingOptionalArraysParse() throws {
        let s = try XCTUnwrap(OrchestratorState.parse(#"{"version":1,"heartbeat":"2026-11-26T09:15:00Z"}"#))
        XCTAssertNil(s.problems); XCTAssertNil(s.events); XCTAssertNil(s.eventsTotal24h); XCTAssertNil(s.recommendations)
        XCTAssertNil(s.throughput); XCTAssertNil(s.failures); XCTAssertNil(s.days)
    }

    func testStaleAfterFiveMinutes() throws {
        let s = try XCTUnwrap(OrchestratorState.parse(Self.fixture()))
        XCTAssertFalse(s.isStale(now: s.heartbeat.addingTimeInterval(300)))
        XCTAssertTrue(s.isStale(now: s.heartbeat.addingTimeInterval(301)))
    }

    typealias Held = OrchestratorState.Held
    let hosts = ["me@box-a", "me@box-b"]
    /// One host's read; the label is the target without its user.
    func read(_ name: String, _ text: String?) -> OrchestratorState.Read { .init(target: "me@\(name)", host: name, text: text) }
    func file(_ heartbeat: String) -> String { Self.fixture(heartbeat: heartbeat) }

    func testBadReadKeepsLastGoodState() {
        let now = date("2026-11-26T09:16:00Z")
        let good = Held().updated(with: [read("box-a", Self.fixture()), read("box-b", nil)], hosts: hosts, now: now)
        XCTAssertEqual(good.host, "box-a")
        XCTAssertNotNil(good.state)
        for bad in [nil, String(Self.fixture().dropLast(40)), ""] as [String?] {
            XCTAssertEqual(good.updated(with: [read("box-a", bad)], hosts: hosts, now: now), good)
        }
        let old = file("2026-11-20T09:00:00Z"), new = file("2026-11-26T09:20:00Z")
        XCTAssertEqual(good.updated(with: [read("box-b", old)], hosts: hosts, now: now), good, "an old file left on another Mac does not replace it")
        for reads in [[read("box-b", old), read("box-a", new)], [read("box-a", new), read("box-b", old)]] {
            let r = good.updated(with: reads, hosts: hosts, now: now)
            XCTAssertEqual(r.host, "box-a"); XCTAssertEqual(r.state?.heartbeat, date("2026-11-26T09:20:00Z"))
        }
    }

    func testSameHostReadAlwaysReplacesTheHeldState() {
        let now = date("2026-11-26T09:16:00Z")
        let held = Held().updated(with: [read("box-a", file("2026-11-26T09:18:00Z"))], hosts: hosts, now: now)
        // The writer's clock has been put right: its next file has an older heartbeat.
        let fixed = held.updated(with: [read("box-a", file("2026-11-26T09:15:00Z"))], hosts: hosts, now: now)
        XCTAssertEqual(fixed.state?.heartbeat, date("2026-11-26T09:15:00Z"))
        XCTAssertEqual(fixed.host, "box-a")
    }

    func testHeartbeatFarAheadIsIgnored() {
        let now = date("2026-11-26T09:16:00Z")
        let current = file("2026-11-26T09:15:00Z"), ahead = file("2026-11-26T09:21:01Z"), slightly = file("2026-11-26T09:21:00Z")
        for reads in [[read("box-a", current), read("box-b", ahead)], [read("box-b", ahead), read("box-a", current)]] {
            XCTAssertEqual(Held().updated(with: reads, hosts: hosts, now: now).host, "box-a")
        }
        // The only file anywhere: not held, but the orchestrator counts as seen, so the card does not vanish or look healthy.
        let only = Held().updated(with: [read("box-b", ahead)], hosts: hosts, now: now)
        XCTAssertNil(only.state)
        XCTAssertEqual(only.host, "box-b")
        XCTAssertEqual(OrchestratorCard.sections(state: only.state, seen: only.host != nil, otherVersion: only.otherVersion, now: now),
                       [.notReporting("No heartbeat read since Hangar started")])
        // It does not replace a held state, even from the supplying host.
        let good = Held().updated(with: [read("box-a", current)], hosts: hosts, now: now)
        XCTAssertEqual(good.updated(with: [read("box-a", ahead)], hosts: hosts, now: now), good)
        XCTAssertEqual(good.updated(with: [read("box-b", ahead)], hosts: hosts, now: now), good)
        // A held state that is now far ahead, because this Mac's clock was set back, is dropped too.
        let setBack = good.updated(with: [read("box-a", nil)], hosts: hosts, now: date("2026-11-26T08:00:00Z"))
        XCTAssertNil(setBack.state); XCTAssertEqual(setBack.host, "box-a")
        XCTAssertNotNil(Held().updated(with: [read("box-a", slightly)], hosts: hosts, now: now).state, "300 s ahead is within the allowance")
    }

    func testSeenOnUsesTheUnreachableHostLabel() {
        XCTAssertEqual(LiveBackend.reportedLabel(reached: true, label: "box-a", target: "me@box-a.invalid", cached: "old"), "box-a")
        XCTAssertEqual(LiveBackend.reportedLabel(reached: false, label: "short", target: "me@box-a.invalid", cached: "box-a"), "box-a")
        XCTAssertEqual(LiveBackend.reportedLabel(reached: false, label: "short", target: "me@box-a.invalid", cached: nil), "me@box-a.invalid")
        XCTAssertEqual(LiveBackend.reportedLabel(reached: false, label: "this Mac", target: nil, cached: nil), "this Mac")
    }

    func testSeenOnIsClearedWhenNoConfiguredHostMatches() throws {
        let suite = "hangar-orch-\(UUID().uuidString)"
        let d = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { d.removePersistentDomain(forName: suite) }
        let now = date("2026-11-26T09:16:00Z")
        Held().updated(with: [read("box-a", Self.fixture())], hosts: hosts, now: now).remember(in: d)
        XCTAssertEqual(d.string(forKey: OrchestratorState.seenOnKey), "box-a")
        // A new launch with the host down: still remembered.
        let relaunched = Held.remembered(in: d).updated(with: [read("box-a", nil)], hosts: hosts, now: now)
        XCTAssertEqual(relaunched.host, "box-a"); XCTAssertNil(relaunched.state)
        let held = Held().updated(with: [read("box-a", Self.fixture())], hosts: hosts, now: now)
        let removed = held.updated(with: [read("box-b", nil)], hosts: ["me@box-b"], now: now)
        XCTAssertNil(removed.host); XCTAssertNil(removed.state, "a removed host's state is not kept either")
        removed.remember(in: d)
        XCTAssertNil(d.string(forKey: OrchestratorState.seenOnKey))
        XCTAssertNil(Held.remembered(in: d).host)
    }

    func testOtherVersionSaysHangarNeedsUpdating() {
        let now = date("2026-11-26T09:16:00Z")
        let v2 = #"{"version":2,"heartbeat":{"at":"later"}}"#
        let held = Held().updated(with: [read("box-a", v2)], hosts: hosts, now: now)
        XCTAssertTrue(held.otherVersion)
        XCTAssertEqual(OrchestratorCard.sections(state: held.state, seen: false, otherVersion: held.otherVersion, now: now), [.needsUpdate])
        for unreadable in [nil, "", "{", #"{"heartbeat":"x"}"#, Self.fixture()] as [String?] {
            XCTAssertFalse(Held().updated(with: [read("box-a", unreadable)], hosts: hosts, now: now).otherVersion)
        }
        // A current version 1 state wins over a leftover file; a stale one gives way to the update message.
        let state = OrchestratorState.parse(Self.fixture())!
        XCTAssertNotEqual(OrchestratorCard.sections(state: state, seen: true, otherVersion: true, now: now).first, .needsUpdate)
        XCTAssertEqual(OrchestratorCard.sections(state: state, seen: true, otherVersion: true, now: now.addingTimeInterval(600)), [.needsUpdate])
        var polls = Polls(state: state, otherVersion: true, startedAt: now)
        for t in stride(from: 600.0, through: 1800, by: 60) { XCTAssertEqual(polls.at(t), [], "it is reporting, so no 'not reporting' notice") }
    }

    /// Successful polls of one store: `at` seconds after it started, with the Mac awake all along unless `awake` says otherwise.
    struct Polls {
        var announcer = OrchestratorAnnouncer()
        var state: OrchestratorState?
        var seen = true
        var otherVersion = false
        var startedAt: Date
        var quiet = false
        var lost: OrchestratorState.Lost? = nil
        mutating func at(_ t: TimeInterval, awake: TimeInterval? = nil) -> [OrchestratorState.Notice] {
            announcer.due(state: state, seen: seen, otherVersion: otherVersion, lost: lost, startedAt: startedAt,
                          now: startedAt.addingTimeInterval(t), awake: 5000 + (awake ?? t), maxGap: 180, quiet: quiet)
        }
        /// A poll a minute from `first` to `last`; the keys said, by time.
        mutating func keys(_ first: TimeInterval, through last: TimeInterval) -> [TimeInterval: [String]] {
            var said: [TimeInterval: [String]] = [:]
            for t in stride(from: first, through: last, by: 60) {
                let due = at(t)
                if !due.isEmpty { said[t] = due.map(\.key) }
            }
            return said
        }
    }

    /// What is held after one poll that follows a good read of box-a's file: each host with whether it was reached.
    func held(_ polled: [(String, Bool)], local: Bool? = nil) -> Held {
        let now = date("2026-11-26T09:16:00Z")
        let all = hosts + ["local"]
        let first = Held().updated(with: [read("box-a", Self.fixture())], hosts: all, now: now)
        var reads = polled.map { OrchestratorState.Read(target: "me@\($0.0)", host: $0.0, text: nil, reached: $0.1) }
        if let local { reads.append(.init(target: "local", host: "this Mac", text: nil, reached: local)) }
        return first.updated(with: reads, hosts: all, now: now)
    }

    let away = OrchestratorState.Lost(mac: "box-a", othersRespond: false)
    let cut = OrchestratorState.Lost(mac: "box-a", othersRespond: true)

    func testOtherRemoteRespondsSaysCannotReach() {
        let h = held([("box-a", false), ("box-b", true)], local: true)
        XCTAssertEqual(h.lost, cut)
        let start = date("2026-11-26T09:16:00Z")
        let stale = quietState(heartbeat: start, age: 600)
        XCTAssertEqual(OrchestratorCard.sections(state: stale, seen: true, otherVersion: false, lost: cut, now: start),
                       [.cannotReach("box-a", "Last heartbeat 10m ago")])
        XCTAssertEqual(OrchestratorCard.sections(state: nil, seen: true, otherVersion: false, lost: cut, now: start),
                       [.cannotReach("box-a", "No heartbeat read since Hangar started")])
        XCTAssertEqual(OrchestratorCard.sections(state: nil, seen: true, otherVersion: true, lost: cut, now: start), [.needsUpdate])
        XCTAssertEqual(OrchestratorCard.sections(state: quietState(heartbeat: start), seen: true, otherVersion: false, lost: cut, now: start),
                       [.noProblems], "a current state is shown, reached or not")
        var polls = Polls(state: stale, startedAt: start, lost: cut)
        XCTAssertEqual(polls.keys(0, through: 240), [:])
        XCTAssertEqual(polls.at(300), [.init(key: "orch|unreachable", title: "Cannot reach box-a", body: "Last heartbeat 15m ago.")])
        XCTAssertEqual(polls.keys(360, through: 1800), [:])
        var unread = Polls(state: nil, startedAt: start, lost: cut)
        XCTAssertEqual(unread.keys(0, through: 1800), [300: ["orch|unreachable"]])
    }

    func testNoRemoteRespondsIsSilentButTheCardSaysCannotReach() {
        let h = held([("box-a", false), ("box-b", false)], local: true)
        XCTAssertEqual(h.lost, away, "this Mac does not count")
        let start = date("2026-11-26T09:16:00Z")
        XCTAssertEqual(OrchestratorCard.sections(state: nil, seen: true, otherVersion: false, lost: away, now: start),
                       [.cannotReach("box-a", "No heartbeat read since Hangar started")])
        var polls = Polls(state: quietState(heartbeat: start, age: 600), startedAt: start, lost: away)
        XCTAssertEqual(polls.keys(0, through: 3600), [:])
    }

    func testOnlyRemoteIsTheOrchestratorsMac() {
        let all = ["local", "me@box-a"]
        let now = date("2026-11-26T09:16:00Z")
        let good = Held().updated(with: [read("box-a", Self.fixture())], hosts: all, now: now)
        let h = good.updated(with: [.init(target: "me@box-a", host: "box-a", text: nil, reached: false),
                                    .init(target: "local", host: "this Mac", text: nil, reached: true)], hosts: all, now: now)
        XCTAssertEqual(h.lost, away)
    }

    func testReachedButStaleIsNotReporting() {
        // The probe worked and the state read did not.
        let h = held([("box-a", true), ("box-b", true)])
        XCTAssertNil(h.lost)
        // The probe failed and the state read worked: the file shows the Mac was reached.
        let now = date("2026-11-26T09:30:00Z")
        let readOnly = h.updated(with: [.init(target: "me@box-a", host: "box-a", text: Self.fixture(), reached: false),
                                        .init(target: "me@box-b", host: "box-b", text: nil, reached: true)], hosts: hosts, now: now)
        XCTAssertNotNil(readOnly.state)
        XCTAssertNil(readOnly.lost)
        XCTAssertEqual(OrchestratorCard.sections(state: readOnly.state, seen: true, otherVersion: false, lost: readOnly.lost, now: now),
                       [.notReporting("Last heartbeat 15m ago")])
        var polls = Polls(state: readOnly.state, startedAt: now, lost: readOnly.lost)
        XCTAssertEqual(polls.keys(0, through: 1800), [300: ["orch|stale"]])
        // Text that cannot be parsed was still read from the Mac.
        let garbled = h.updated(with: [.init(target: "me@box-a", host: "box-a", text: "{", reached: false)], hosts: hosts, now: now)
        XCTAssertNil(garbled.lost)
        // For another Mac, "responded" still means its probe worked: a file read from it does not count.
        let otherReadOnly = h.updated(with: [.init(target: "me@box-a", host: "box-a", text: nil, reached: false),
                                             .init(target: "me@box-b", host: "box-b", text: "{", reached: false)], hosts: hosts, now: now)
        XCTAssertEqual(otherReadOnly.lost, away)
    }

    /// A poll a minute, "cannot reach" on even minutes and `odd` on odd ones; the keys said, by time.
    func alternate(_ polls: inout Polls, _ first: TimeInterval, through last: TimeInterval,
                   odd: OrchestratorState.Lost? = nil) -> [TimeInterval: [String]] {
        var said: [TimeInterval: [String]] = [:]
        for t in stride(from: first, through: last, by: 60) {
            polls.lost = Int(t / 60) % 2 == 0 ? cut : odd
            let due = polls.at(t)
            if !due.isEmpty { said[t] = due.map(\.key) }
        }
        return said
    }

    func testAlternatingSilenceIsStillAnnouncedOnce() {
        let start = date("2026-11-26T09:16:00Z")
        let stale = quietState(heartbeat: start, age: 600)
        var polls = Polls(state: stale, startedAt: start)
        XCTAssertEqual(alternate(&polls, 0, through: 3600), [900: ["orch|stale"]])
        // With no remote Mac responding every other minute, neither measure gets anywhere.
        var out = Polls(state: stale, startedAt: start)
        XCTAssertEqual(alternate(&out, 0, through: 3600, odd: away), [:])
        // Quiet hours hold it; it is said once when they end.
        var quiet = Polls(state: stale, startedAt: start, quiet: true)
        XCTAssertEqual(alternate(&quiet, 0, through: 1200), [:])
        quiet.quiet = false
        XCTAssertEqual(alternate(&quiet, 1260, through: 3600), [1260: ["orch|stale"]])
    }

    func testLongCountIsBrokenLikeTheShortOne() {
        let start = date("2026-11-26T09:16:00Z")
        let stale = quietState(heartbeat: start, age: 600)
        // A gap longer than allowed starts it again.
        var slept = Polls(state: stale, startedAt: start)
        XCTAssertEqual(alternate(&slept, 0, through: 600), [:])
        XCTAssertEqual(alternate(&slept, 1200, through: 3000), [2100: ["orch|stale"]])
        // A failed poll leaves out only the time it falls in.
        var failing = Polls(state: stale, startedAt: start)
        XCTAssertEqual(alternate(&failing, 0, through: 600), [:])
        failing.announcer.pollFailed()
        XCTAssertEqual(alternate(&failing, 660, through: 1800), [960: ["orch|unreachable"]])
        // One poll with no remote Mac responding starts it again.
        var left = Polls(state: stale, startedAt: start)
        XCTAssertEqual(alternate(&left, 0, through: 540), [:])
        left.lost = away
        XCTAssertEqual(left.at(600), [])
        XCTAssertEqual(alternate(&left, 660, through: 2400), [1560: ["orch|unreachable"]])
        // So does a current state.
        var back = Polls(state: stale, startedAt: start)
        XCTAssertEqual(alternate(&back, 0, through: 540), [:])
        back.state = quietState(heartbeat: start.addingTimeInterval(600))
        XCTAssertEqual(back.at(600), [])
        back.state = stale
        XCTAssertEqual(alternate(&back, 660, through: 2400), [1560: ["orch|unreachable"]])
    }

    func testLocalOrchestratorIsNeverCannotReach() {
        let all = ["local", "me@box-b"]
        let now = date("2026-11-26T09:16:00Z")
        let good = Held().updated(with: [.init(target: "local", host: "this Mac", text: Self.fixture())], hosts: all, now: now)
        for remote in [true, false] {
            let h = good.updated(with: [.init(target: "local", host: "this Mac", text: nil, reached: false),
                                        .init(target: "me@box-b", host: "box-b", text: nil, reached: remote)], hosts: all, now: now)
            XCTAssertEqual(h.target, "local")
            XCTAssertNil(h.lost)
        }
    }

    /// A file left on another Mac must not take the orchestrator's place while its own Mac cannot be reached.
    func testLeftoverFileDoesNotReplaceAnUnreachedOrchestratorsMac() {
        let now = date("2026-11-26T09:16:00Z")
        let remembered = Held(target: "me@box-a", host: "box-a")
        let lostA = OrchestratorState.Read(target: "me@box-a", host: "box-a", text: nil, reached: false)
        let old = remembered.updated(with: [lostA, read("box-b", file("2026-11-20T09:00:00Z"))], hosts: hosts, now: now)
        XCTAssertEqual(old.target, "me@box-a"); XCTAssertNil(old.state); XCTAssertEqual(old.lost, cut)
        let moved = remembered.updated(with: [lostA, read("box-b", file("2026-11-26T09:15:00Z"))], hosts: hosts, now: now)
        XCTAssertEqual(moved.target, "me@box-b", "a current file means the orchestrator is there now"); XCTAssertNil(moved.lost)
    }

    func testAwayThenHomeDoesNotNotifyAtOnce() {
        let start = date("2026-11-26T09:16:00Z")
        let stale = quietState(heartbeat: start, age: 600)
        for (home, key) in [(cut, "orch|unreachable"), (nil, "orch|stale")] {
            var polls = Polls(state: stale, startedAt: start, lost: away)
            XCTAssertEqual(polls.keys(0, through: 3600), [:])
            polls.lost = home
            XCTAssertEqual(polls.keys(3660, through: 5400), [3960: [key]])
        }
        // 240 s counted before leaving does not carry over.
        var polls = Polls(state: stale, startedAt: start, lost: cut)
        XCTAssertEqual(polls.keys(0, through: 240), [:])
        polls.lost = away
        XCTAssertEqual(polls.keys(300, through: 600), [:])
        polls.lost = cut
        XCTAssertEqual(polls.keys(660, through: 1200), [960: ["orch|unreachable"]])
    }

    func testChangingConditionStartsItsOwnFiveMinutes() {
        let start = date("2026-11-26T09:16:00Z")
        var polls = Polls(state: quietState(heartbeat: start, age: 600), startedAt: start, lost: cut)
        XCTAssertEqual(polls.keys(0, through: 240), [:])
        polls.lost = nil
        XCTAssertEqual(polls.keys(300, through: 660), [600: ["orch|stale"]])
        polls.lost = cut
        XCTAssertEqual(polls.keys(720, through: 1500), [1020: ["orch|unreachable"]])
    }

    func testFlappingReachabilityDoesNotRepeat() {
        let start = date("2026-11-26T09:16:00Z")
        var polls = Polls(state: quietState(heartbeat: start, age: 600), startedAt: start, lost: cut)
        var said: [String] = []
        // Six minutes in each condition, over and over, then a change every poll.
        for i in 0..<120 {
            let long = [cut, nil, cut, away][(i / 6) % 4]
            polls.lost = i < 96 ? long : [cut, nil, away][i % 3]
            said += polls.at(Double(i * 60)).map(\.key)
        }
        XCTAssertEqual(said, ["orch|unreachable", "orch|stale"])
    }

    func testFreshStateResetsBothNotices() {
        let start = date("2026-11-26T09:16:00Z")
        var polls = Polls(state: quietState(heartbeat: start, age: 600), startedAt: start, lost: cut)
        XCTAssertEqual(polls.keys(0, through: 300), [300: ["orch|unreachable"]])
        polls.lost = nil
        XCTAssertEqual(polls.keys(360, through: 720), [660: ["orch|stale"]])
        polls.state = quietState(heartbeat: start.addingTimeInterval(780))
        XCTAssertEqual(polls.at(780), [])
        // The same state goes stale 300 s after its heartbeat; each notice is offered again, 300 s after it is first seen.
        polls.lost = cut
        XCTAssertEqual(polls.keys(840, through: 1440), [1440: ["orch|unreachable"]])
        polls.lost = nil
        XCTAssertEqual(polls.keys(1500, through: 1860), [1800: ["orch|stale"]])
    }

    /// A state whose heartbeat is `age` seconds before `now`, with nothing else to announce.
    func quietState(heartbeat now: Date, age: TimeInterval = 0) -> OrchestratorState {
        .init(version: 1, heartbeat: now.addingTimeInterval(-age))
    }

    func testStoppedOrchestratorStillNotifiesOnce() {
        let start = date("2026-11-26T09:16:00Z")
        var polls = Polls(state: quietState(heartbeat: start, age: 60), startedAt: start)
        var said: [TimeInterval: [OrchestratorState.Notice]] = [:]
        for t in stride(from: 0.0, through: 1800, by: 60) {
            let due = polls.at(t)
            if !due.isEmpty { said[t] = due }
        }
        // First seen stale at 300 s (heartbeat 360 s old); said after 300 s more of seeing it so.
        XCTAssertEqual(said, [600: [.init(key: "orch|stale", title: "Orchestrator not reporting", body: "Last heartbeat 11m ago.")]])
    }

    func testWakeWithStaleHeldStateAndOneFailedReadDoesNotNotify() {
        let start = date("2026-11-26T09:16:00Z")
        var polls = Polls(state: quietState(heartbeat: start), startedAt: start)
        XCTAssertEqual(polls.at(0), [])
        XCTAssertEqual(polls.at(60), [])
        // Four hours asleep, 5 s awake. The state read fails, so the held state is hours old.
        XCTAssertEqual(polls.at(14_460, awake: 65), [])
        // The next read works.
        polls.state = quietState(heartbeat: start.addingTimeInterval(14_520))
        XCTAssertEqual(polls.at(14_520, awake: 125), [])
        // A later stale spell is timed from its own start.
        for t in stride(from: 14_580.0, through: 15_060, by: 60) { XCTAssertEqual(polls.at(t, awake: t - 14_395), [], "at \(t)") }
    }

    func testTimeAsleepOrUnderFailedPollsDoesNotCount() {
        let start = date("2026-11-26T09:16:00Z")
        let stale = quietState(heartbeat: start, age: 600)
        // 240 s seen stale, then a sleep longer than the allowed gap: counting starts again.
        var slept = Polls(state: stale, startedAt: start)
        for t in stride(from: 0.0, through: 240, by: 60) { XCTAssertEqual(slept.at(t), []) }
        XCTAssertEqual(slept.at(3840, awake: 300), [])
        for t in stride(from: 3900.0, to: 4140, by: 60) { XCTAssertEqual(slept.at(t, awake: t - 3540), [], "at \(t)") }
        XCTAssertEqual(slept.at(4140, awake: 600).map(\.key), ["orch|stale"])
        // A nap shorter than the allowed gap: only the 5 s awake count.
        var napped = Polls(state: stale, startedAt: start)
        for t in stride(from: 0.0, through: 240, by: 60) { XCTAssertEqual(napped.at(t), []) }
        XCTAssertEqual(napped.at(390, awake: 245), [])
        XCTAssertEqual(napped.at(440, awake: 295), [])
        XCTAssertEqual(napped.at(445, awake: 300).map(\.key), ["orch|stale"])
        // A failed poll: the interval it falls in is not counted, what was seen before it still is.
        var failing = Polls(state: stale, startedAt: start)
        for t in stride(from: 0.0, through: 240, by: 60) { XCTAssertEqual(failing.at(t), []) }
        failing.announcer.pollFailed()
        XCTAssertEqual(failing.at(360), [])
        XCTAssertEqual(failing.at(420).map(\.key), ["orch|stale"])
        // An outage of Hangar's own polls longer than the allowed gap: counting starts again.
        var offline = Polls(state: stale, startedAt: start)
        for t in stride(from: 0.0, through: 240, by: 60) { XCTAssertEqual(offline.at(t), []) }
        offline.announcer.pollFailed()
        XCTAssertEqual(offline.at(1200), [])
        XCTAssertEqual(offline.at(1260), [])
    }

    func testKillsFromBeforeThisRunDoNotNotify() {
        let start = date("2026-11-26T09:16:00Z")
        var s = quietState(heartbeat: start)
        func kill(_ host: String, _ offset: TimeInterval?) -> OrchestratorState.Event {
            .init(time: offset.map(start.addingTimeInterval), kind: "memory_kill", host: host, text: "Killed for memory", attributed: true)
        }
        s.events = [kill("days-old", -172_800), kill("just-before", -301), kill("no-time", nil), kill("at-the-edge", -300), kill("during", 30)]
        var polls = Polls(state: s, startedAt: start)
        XCTAssertEqual(polls.at(60).map(\.key), ["orch|kill|2026-11-26T09:16:30Z|during", "orch|kill|2026-11-26T09:11:00Z|at-the-edge"])
        guard case .events(_, let rows)? = OrchestratorCard.sections(state: s, seen: true, otherVersion: false, now: start).last else { return XCTFail("no events") }
        XCTAssertEqual(rows.map(\.host), ["during", "at-the-edge", "no-time", "just-before", "days-old"], "all still on the card")
    }

    func testCardOrdersProblemsFirst() throws {
        let now = date("2026-11-26T09:16:00Z")
        var s = try XCTUnwrap(OrchestratorState.parse(Self.fixture()))
        s.events = (1...7).map { .init(time: date("2026-11-26T09:10:00Z"), kind: "idle_removed", host: "box-a", text: "event \($0)") }
        XCTAssertEqual(OrchestratorCard.sections(state: s, seen: true, otherVersion: false, now: now), [
            .problems([.init(host: "box-a", text: "Cannot run jobs. Its VM cannot reach GitHub. No answer over ssh", age: "16m"),
                       .init(host: "", text: "Jobs wait and nothing runs", age: "15m")]),
            .recommendations(["Give widgets-stack more memory"]),
            .events(inLast24h: 12, (3...7).reversed().map { .init(host: "box-a", text: "Idle runner removed: event \($0)", age: "6m") }),
            .typicalWait("Typical wait today 10s, previous 7 days 20s"),
        ])
        s.problems = nil
        XCTAssertEqual(OrchestratorCard.sections(state: s, seen: true, otherVersion: false, now: now).first, .noProblems)
        XCTAssertEqual(OrchestratorCard.sections(state: s, seen: true, otherVersion: false, now: date("2026-11-26T09:27:00Z")), [.notReporting("Last heartbeat 12m ago")])
        XCTAssertEqual(OrchestratorCard.sections(state: nil, seen: true, otherVersion: false, now: now), [.notReporting("No heartbeat read since Hangar started")])
        XCTAssertEqual(OrchestratorCard.sections(state: nil, seen: false, otherVersion: false, now: now), [], "never seen: no card")
    }

    /// The writer's text can be a bare runner name, and is the same when a problem opens and closes.
    func testEventRowsSayWhatHappened() {
        let now = date("2026-11-26T09:16:00Z")
        func row(_ kind: String?, _ text: String?) -> String? {
            var s = quietState(heartbeat: now)
            s.events = [.init(time: now, kind: kind, host: "box-a", text: text)]
            guard case .events(_, let rows)? = OrchestratorCard.sections(state: s, seen: true, otherVersion: false, now: now).last else { return nil }
            return rows.first?.text
        }
        let labels = ["idle_removed": "Idle runner removed", "hung_release": "Hung runner released", "failed_start": "Runner failed to start",
                      "runner_error": "Runner error", "count_mismatch": "Waiting count mismatch", "problem_opened": "Problem opened",
                      "problem_closed": "Problem closed", "memory_kill": "Memory kill", "priority_on": "Priority on",
                      "priority_off": "Priority off", "brand_new_kind": "brand new kind"]
        for (kind, label) in labels {
            XCTAssertEqual(row(kind, "widgets-1"), "\(label): widgets-1")
            XCTAssertEqual(row(kind, ""), label)
            XCTAssertEqual(row(kind, nil), label)
        }
        XCTAssertEqual(row("", "widgets-1"), "Event: widgets-1")
        XCTAssertEqual(row(nil, ""), "Event")
    }

    func testEmptyStringsCountAsMissing() {
        let now = date("2026-11-26T09:16:00Z")
        var s = quietState(heartbeat: now)
        s.problems = [.init(id: "a", host: "", class: "reach", text: ""), .init(id: "b", host: "box-a", class: "", text: "")]
        s.recommendations = [.init(text: "")]
        XCTAssertEqual(OrchestratorCard.sections(state: s, seen: true, otherVersion: false, now: now),
                       [.problems([.init(host: "", text: "Cannot run jobs. Its VM cannot reach GitHub.", age: ""),
                                   .init(host: "box-a", text: "Unnamed problem", age: "", critical: false)])])
        s.events = [.init(time: now, kind: "memory_kill", host: "box-a", job: "e2e", text: "", attributed: true),
                    .init(time: now, kind: "memory_kill", host: "box-b", job: "", text: "", attributed: true)]
        XCTAssertEqual(OrchestratorState.notices(state: s, silenceConfirmed: false, startedAt: now, now: now).map(\.body),
                       ["Its VM cannot reach GitHub.", "Unnamed problem", "box-b: A job was killed for memory", "box-a: e2e"])
    }

    /// The texts the orchestrator wrote on the night of 1 Dec 2026, when the Mini could run no jobs for 10 hours. Each was
    /// shown under the title "Orchestrator problem".
    func testProblemsAreSaidInPlainWordsWithTheirSeverity() {
        typealias P = OrchestratorState.Problem
        let cut = #"vm not started: colima start: exit status 1: time="2026-12-02T02:50:57Z" level=info msg="starting colima [profile=orchestrator]"\#ntime="2026-12-02T02:50:57Z" level=info msg="runtime: docker"\#ntime="#
        let whole = cut + #""2026-12-02T02:50:57Z" level=fatal msg="errors inspecting instance: [failed to get Info from \"/x/ha.sock\": connection refused]"\#ntime="2026-12-02T02:50:57Z" level=fatal msg="error starting vm: error at 'starting': exit status 1""#
        let headroom = "vm not started: headroom: memory: VMs would hold 15 GiB of 16 GiB, and 6 GiB must stay free for macOS; cpu: VMs would hold 12 of 10 cores, and 2 must stay free for macOS"
        let ssh = "host cannot be reached over ssh: exit status 255: ssh: connect to host 192.168.1.5 port 22: Host is down"
        func said(_ p: P) -> [String] { [p.title, p.plain.body] }

        XCTAssertEqual(said(P(host: "mini", class: "vm", text: cut)),
                       ["Critical: mini cannot run jobs", "Its VM will not start. vm not started: colima start: exit status 1"])
        XCTAssertEqual(said(P(host: "mini", class: "vm", text: whole)),
                       ["Critical: mini cannot run jobs",
                        "Its VM will not start. vm not started: colima start: exit status 1: error starting vm: error at 'starting': exit status 1"])
        XCTAssertEqual(said(P(host: "mini2", class: "vm", text: headroom)),
                       ["Warning: mini2 cannot start", "Its VM does not fit beside the VMs already running. memory: VMs would hold 15 GiB of 16 GiB, and 6 GiB must stay free for macOS; cpu: VMs would hold 12 of 10 cores, and 2 must stay free for macOS"])
        XCTAssertEqual(said(P(host: "imac", class: "unreachable", text: ssh)),
                       ["Critical: imac cannot be reached", "No job can run there until it answers. \(ssh)"])
        XCTAssertEqual(said(P(host: "mini", class: "vm_frozen", text: "VM is frozen. Restarting it.")),
                       ["Critical: mini cannot run jobs", "VM is frozen. Restarting it."])
        XCTAssertEqual(said(P(host: "", class: "brand_new_class", text: "Something else")), ["Warning: Orchestrator", "Something else"])
        XCTAssertFalse(P(host: "mini2", class: "vm", text: headroom).plain.critical)

        // The card: plain line first, the writer's own text beneath it only when it says more.
        let now = date("2026-11-26T09:16:00Z")
        var s = quietState(heartbeat: now)
        s.problems = [P(id: "a", host: "mini", class: "vm", text: cut), P(id: "b", host: "mini", class: "vm_frozen", text: "VM is frozen. Restarting it.")]
        XCTAssertEqual(OrchestratorCard.sections(state: s, seen: true, otherVersion: false, now: now), [.problems([
            .init(host: "mini", text: "Cannot run jobs. Its VM will not start. vm not started: colima start: exit status 1", age: "", detail: cut),
            .init(host: "mini", text: "Cannot run jobs. VM is frozen. Restarting it.", age: ""),
        ])])
    }

    /// A host that can run no jobs is said again every 30 minutes while it lasts; a warning is said once. A frozen VM the
    /// orchestrator restarted by itself is said once, from its event.
    func testACriticalProblemIsRepeatedAndARestartIsAnnounced() {
        let now = date("2026-11-26T09:16:00Z")
        var s = quietState(heartbeat: now)
        s.problems = [.init(id: "host:mini:vm_frozen", host: "mini", class: "vm_frozen", text: "VM is frozen and the forced restart failed: x"),
                      .init(id: "host:mini2:vm", host: "mini2", class: "vm", text: "vm not started: headroom: memory: full")]
        var polls = Polls(state: s, startedAt: now)
        XCTAssertEqual(polls.at(0).map(\.title), ["Critical: mini cannot run jobs", "Warning: mini2 cannot start"])
        var later: [String] = []
        for t in stride(from: 60.0, through: 3600, by: 60) {
            polls.state?.heartbeat = now.addingTimeInterval(t)
            later += polls.at(t).map { "\(Int(t / 60)) \($0.key)" }
        }
        XCTAssertEqual(later, ["30 orch|host:mini:vm_frozen", "60 orch|host:mini:vm_frozen"])

        s.problems = nil
        s.events = [.init(time: now, kind: "vm_recovered", host: "mini", text: "VM was frozen and was force-restarted")]
        var after = Polls(state: s, startedAt: now)
        XCTAssertEqual(after.at(0), [.init(key: "orch|restart|2026-11-26T09:16:00Z|mini", title: "Warning: mini's VM froze and was restarted",
                                           body: "The orchestrator force-restarted it. Any job that was running there will have failed.")])
        XCTAssertEqual(after.at(60), [])
    }

    func testTypicalWaitWeightsByRuns() {
        let now = date("2026-11-26T23:59:00Z")
        func day(_ d: String, _ sets: [(Int, Int)]) -> OrchestratorState.Day {
            .init(date: d, sets: Dictionary(uniqueKeysWithValues: sets.enumerated().map { ("set-\($0.offset)", .init(runs: $0.element.0, waitP50Sec: $0.element.1)) }))
        }
        let days = [day("2026-11-18", [(100, 999)]),                    // eight days back: not counted
                    day("2026-11-19", [(1, 100)]), day("2026-11-25", [(3, 200), (0, 5000)]),
                    day("2026-11-26", [(9, 10), (1, 110)])]
        XCTAssertEqual(OrchestratorCard.waitLine(days: days, now: now), "Typical wait today 20s, previous 7 days 2m 55s")
    }

    /// A set with runs but no wait recorded is written with zero figures; that is "no figure", not a wait of 0s.
    func testRunsWithNoRecordedWaitGiveNoFigure() {
        let now = date("2026-11-26T09:16:00Z")
        let unmeasured = OrchestratorState.SetNumbers(runs: 35, waitP50Sec: 0, waitP90Sec: 0)
        XCTAssertNil(OrchestratorCard.waitLine(days: [.init(date: "2026-11-26", sets: ["a": unmeasured])], now: now))
        let days = [OrchestratorState.Day(date: "2026-11-25", sets: ["a": unmeasured]),
                    .init(date: "2026-11-26", sets: ["a": unmeasured, "b": .init(runs: 2, waitP50Sec: 60, waitP90Sec: 70, waitSamplesSec: [50, 70])])]
        XCTAssertEqual(OrchestratorCard.waitLine(days: days, now: now), "Typical wait today 1m")
    }

    /// A measured wait under a second is a real 0s: today's samples show it was recorded.
    func testRecordedZeroWaitIsShown() {
        let set = OrchestratorState.SetNumbers(runs: 3, waitP50Sec: 0, waitP90Sec: 0, waitSamplesSec: [0, 0])
        XCTAssertEqual(OrchestratorCard.waitLine(days: [.init(date: "2026-11-26", sets: ["a": set])], now: date("2026-11-26T09:16:00Z")),
                       "Typical wait today 0s")
    }

    /// A closed day keeps no samples, so a p90 above zero is what shows its zero median was measured.
    func testClosedDayWithZeroMedianStillCompares() {
        let days = [OrchestratorState.Day(date: "2026-11-25", sets: ["a": .init(runs: 3, waitP50Sec: 0, waitP90Sec: 40)]),
                    .init(date: "2026-11-26", sets: ["a": .init(runs: 2, waitP50Sec: 60, waitP90Sec: 70, waitSamplesSec: [50, 70])])]
        XCTAssertEqual(OrchestratorCard.waitLine(days: days, now: date("2026-11-26T09:16:00Z")), "Typical wait today 1m, previous 7 days 0s")
    }

    func testNoWaitHistoryShowsNoComparison() {
        let now = date("2026-11-26T09:16:00Z")
        let today = OrchestratorState.Day(date: "2026-11-26", sets: ["a": .init(runs: 2, waitP50Sec: 60)])
        XCTAssertEqual(OrchestratorCard.waitLine(days: [today], now: now), "Typical wait today 1m")
        XCTAssertEqual(OrchestratorCard.waitLine(days: [.init(date: "2026-11-25", sets: ["a": .init(runs: 0, waitP50Sec: 0)]), today], now: now), "Typical wait today 1m")
        XCTAssertNil(OrchestratorCard.waitLine(days: [.init(date: "2026-11-25", sets: ["a": .init(runs: 4, waitP50Sec: 9)])], now: now), "nothing for today, nothing to say")
        XCTAssertNil(OrchestratorCard.waitLine(days: nil, now: now))
    }

    func testOneNoticePerProblem() throws {
        let now = date("2026-11-26T09:16:00Z")
        var s = try XCTUnwrap(OrchestratorState.parse(Self.fixture()))
        s.events = nil
        var polls = Polls(state: s, startedAt: now, quiet: true)
        XCTAssertEqual(polls.at(0), [], "held in quiet hours")
        polls.quiet = false
        XCTAssertEqual(polls.at(0), [
            .init(key: "orch|host:box-a:reach", title: "Critical: box-a cannot run jobs", body: "Its VM cannot reach GitHub. No answer over ssh", critical: true),
            .init(key: "orch|nothing_running", title: "Critical: jobs are waiting and nothing is running", body: "Jobs wait and nothing runs", critical: true),
        ], "and sent when they end")
        XCTAssertEqual(polls.at(0), [])
        // The same file goes stale: only that is said, once.
        XCTAssertEqual(stride(from: 60.0, through: 900, by: 60).flatMap { polls.at($0).map(\.key) }, ["orch|stale"])
        polls.state?.heartbeat = now.addingTimeInterval(960)
        XCTAssertEqual(polls.at(960), [], "the same open problems are not announced again after a stale spell")
        polls.state?.problems = [s.problems![1]]
        XCTAssertEqual(polls.at(970), [])
        polls.state?.problems = s.problems
        XCTAssertEqual(polls.at(980).map(\.key), ["orch|host:box-a:reach"], "reopened: offered again, subject to the cooldown")
        // Seen before, nothing read since launch.
        var unread = Polls(state: nil, startedAt: now)
        for t in stride(from: 0.0, to: 300, by: 60) { XCTAssertEqual(unread.at(t), []) }
        XCTAssertEqual(unread.at(300), [.init(key: "orch|stale", title: "Orchestrator not reporting", body: "No heartbeat read since Hangar started.")])
        var never = Polls(state: nil, seen: false, startedAt: now)
        for t in stride(from: 0.0, through: 900, by: 60) { XCTAssertEqual(never.at(t), []) }
    }

    func testUnattributedKillDoesNotNotify() throws {
        let now = date("2026-11-26T09:16:00Z")
        var s = try XCTUnwrap(OrchestratorState.parse(Self.fixture()))
        s.problems = nil
        let at = date("2026-11-26T09:10:00Z")
        s.events = [.init(time: at, kind: "memory_kill", host: "box-a", text: "not tied to a job", attributed: false),
                    .init(time: at, kind: "memory_kill", host: "box-b", text: "no flag"),
                    .init(time: at, kind: "failed_start", host: "box-a", text: "another kind", attributed: true),
                    .init(time: at, kind: "memory_kill", host: "box-c", text: "Killed for memory", attributed: true)]
        var polls = Polls(state: s, startedAt: at)
        XCTAssertEqual(polls.at(now.timeIntervalSince(at)),
                       [.init(key: "orch|kill|2026-11-26T09:10:00Z|box-c", title: "Job killed for memory", body: "box-c: Killed for memory")])
    }
}

final class PriorityRuleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_795_000_000)

    private func state(repos: [String]? = ["web", "api-server"], on: String? = nil, heartbeatAgo: Double = 10) -> OrchestratorState {
        var s = OrchestratorState(version: 1, heartbeat: now.addingTimeInterval(-heartbeatAgo))
        s.priorityRepos = repos
        if let on { s.priority = .init(repo: on, until: now.addingTimeInterval(3600)) }
        return s
    }

    func testDecodesWithAndWithoutThePriorityFields() throws {
        let old = try XCTUnwrap(OrchestratorState.parse(#"{"version":1,"heartbeat":"2026-11-28T10:00:00Z"}"#))
        XCTAssertNil(old.priorityRepos)
        XCTAssertNil(old.priority)
        let new = try XCTUnwrap(OrchestratorState.parse(
            #"{"version":1,"heartbeat":"2026-11-28T10:00:00Z","priorityRepos":["web"],"priority":{"repo":"web","until":"2026-11-28T12:00:00Z"}}"#))
        XCTAssertEqual(new.priorityRepos, ["web"])
        XCTAssertEqual(new.priority?.repo, "web")
        XCTAssertEqual(new.priority?.until, ISO8601DateFormatter().date(from: "2026-11-28T12:00:00Z"))
    }

    func testNoChoicesWithoutACurrentOrchestratorThatSupportsPriority() {
        XCTAssertEqual(PriorityRule.choices(state: state(), now: now), ["web", "api-server"])
        XCTAssertEqual(PriorityRule.choices(state: nil, now: now), [])
        XCTAssertEqual(PriorityRule.choices(state: state(repos: nil), now: now), [], "an older orchestrator")
        XCTAssertEqual(PriorityRule.choices(state: state(heartbeatAgo: 3600), now: now), [])
        XCTAssertEqual(PriorityRule.choices(state: state(repos: ["web", "a b", "x\"y", "$(id)"]), now: now), ["web"])
    }

    func testStatusFollowsWhatTheOrchestratorReports() {
        func status(_ s: OrchestratorState?, _ asked: String??, ago: Double = 0, error: String? = nil) -> PriorityStatus {
            PriorityRule.status(state: s, asked: asked.map { PriorityAsk(repo: $0, since: now.addingTimeInterval(-ago)) }, writeError: error, now: now)
        }
        let on = PriorityStatus.on(repo: "web", until: now.addingTimeInterval(3600))
        XCTAssertEqual(status(state(), nil), .off)
        XCTAssertEqual(status(state(on: "web"), nil), on)
        XCTAssertEqual(status(state(on: "web", heartbeatAgo: 3600), nil), .off, "a stale report is not shown as on")
        XCTAssertEqual(status(state(), .some("web"), ago: 59), .asking(repo: "web", since: now.addingTimeInterval(-59)))
        XCTAssertEqual(status(state(), .some("web"), ago: 60), .failed("The orchestrator has not confirmed it. It reports no priority."))
        XCTAssertEqual(status(state(on: "api-server"), .some("web"), ago: 60),
                       .failed("The orchestrator has not confirmed it. It reports api-server first."))
        XCTAssertEqual(status(state(on: "web"), .some("WEB"), ago: 5), on)
        XCTAssertEqual(status(state(), .some(nil), ago: 5), .off, "a stop is confirmed by there being no priority")
        XCTAssertEqual(status(state(on: "web"), .some(nil), ago: 5), .asking(repo: nil, since: now.addingTimeInterval(-5)))
        XCTAssertEqual(status(state(), .some("web"), error: "Permission denied"),
                       .failed("Could not send the choice: Permission denied. The orchestrator reports no priority."))
        XCTAssertEqual(status(state(), .some("web"), ago: 301), .off, "an old failure is dropped")
    }

    /// The write is reported as failed but the orchestrator already shows exactly what was asked, so there is nothing to say.
    func testASendErrorClearsOnceTheReportMatchesTheAsk() {
        let asked = now.addingTimeInterval(-30)
        var s = state()
        s.priority = .init(repo: "web", until: asked.addingTimeInterval(PriorityRule.duration))
        XCTAssertEqual(PriorityRule.status(state: s, asked: PriorityAsk(repo: "web", since: asked), writeError: "timed out", now: now),
                       .on(repo: "web", until: asked.addingTimeInterval(PriorityRule.duration)))
        XCTAssertEqual(PriorityRule.status(state: state(), asked: PriorityAsk(repo: nil, since: asked), writeError: "timed out", now: now), .off)
    }

    func testTheFileSaysWhoAndForTwoHours() {
        XCTAssertEqual(PriorityRule.file(repo: "web", now: Date(timeIntervalSince1970: 1_795_000_000)),
                       "{\"repo\":\"web\",\"until\":\"2026-11-18T13:06:40Z\"}\n")
        XCTAssertEqual(PriorityRule.file(repo: nil, now: now), "{\"repo\":\"\"}\n")
    }

    /// The name reaches the Mac on standard input, so no shell ever reads it.
    func testTheWriteScriptCarriesNoContent() {
        XCTAssertEqual(PriorityRule.writeScript,
                       #"f="$HOME/.config/runner-orchestrator/priority.json"; t="$f.tmp.$$"; cat > "$t" && mv "$t" "$f""#)
    }

    func testTheScriptReplacesTheFileWithItsInput() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("priority-\(UUID().uuidString)")
        let dir = home.appendingPathComponent(".config/runner-orchestrator")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let content = PriorityRule.file(repo: "web", now: now)
        _ = try await Shell.run("/usr/bin/env", ["HOME=\(home.path)", "/bin/sh", "-c", PriorityRule.writeScript], stdin: content)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("priority.json"), encoding: .utf8), content)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["priority.json"])
    }
}

@MainActor
final class PriorityStoreTests: XCTestCase {
    private func state(on: String? = nil) -> OrchestratorState {
        var s = OrchestratorState(version: 1, heartbeat: Date())
        s.priorityRepos = ["web"]
        if let on { s.priority = .init(repo: on, until: Date().addingTimeInterval(3600)) }
        return s
    }

    private func store(_ backend: FakeBackend) async -> MonitorStore {
        var snap = BackendSnapshot(runners: [], queue: [])
        snap.orchestrator = state()
        snap.orchestratorSeenOn = "mac"
        backend.script = [.success(snap)]
        let store = MonitorStore(backend: backend)
        store.recordHistory = false
        store.priorityReadInterval = 0.01
        await store.refresh()
        return store
    }

    func testAChoiceIsShownAsOnOnlyOnceTheOrchestratorSaysSo() async {
        let backend = FakeBackend([])
        let store = await store(backend)
        backend.reads = [state(), state(on: "web")]
        var seen: [PriorityStatus] = []
        backend.onRead = { seen.append(store.priorityStatus(now: Date())) }
        await store.choosePriority("web")
        XCTAssertEqual(backend.written, ["web"])
        guard case .asking = seen.first else { return XCTFail("shown as \(String(describing: seen.first)) after only a write") }
        guard case .on("web", _) = store.priorityStatus(now: Date()) else { return XCTFail("\(store.priorityStatus(now: Date()))") }
    }

    /// Two writes at once could mix in one file, or land in the wrong order and leave on what was just stopped.
    func testChoicesAreWrittenOneAtATimeAndTheLastOneIsLast() async {
        let backend = FakeBackend([])
        let store = await store(backend)
        backend.writeDelays = [0.2]
        backend.reads = [state()]
        let first = Task { await store.choosePriority("web") }
        try? await Task.sleep(for: .seconds(0.05))
        await store.choosePriority(nil)
        await first.value
        XCTAssertEqual(backend.mostWritesAtOnce, 1)
        XCTAssertEqual(backend.written, ["web", nil])
    }

    /// A poll reads the file at its start and then waits on GitHub, so what it brings can be older than a read made since.
    func testAnOlderPollDoesNotUndoANewerRead() async {
        let backend = FakeBackend([])
        let store = await store(backend)
        backend.reads = [state(on: "web")]
        await store.choosePriority("web")
        var old = state()
        old.heartbeat = Date().addingTimeInterval(-20)
        var snap = BackendSnapshot(runners: [], queue: [])
        snap.orchestrator = old
        snap.orchestratorSeenOn = "mac"
        backend.script = [.success(snap)]
        await store.refresh()
        guard case .on("web", _) = store.priorityStatus(now: Date()) else { return XCTFail("\(store.priorityStatus(now: Date()))") }
    }

    /// Choosing what is already on, to extend it: the old report matches at once, and must not hide a failed write.
    func testAFailedRepeatChoiceIsStillSaidAfterAPollInTheMiddle() async {
        let backend = FakeBackend([])
        let store = await store(backend)
        var snap = BackendSnapshot(runners: [], queue: [])
        snap.orchestrator = state(on: "web")
        snap.orchestratorSeenOn = "mac"
        backend.script = [.success(snap), .success(snap)]
        await store.refresh()
        backend.writeDelays = [0.2]
        backend.writeError = ShellError.failed(1, "Permission denied")
        let choice = Task { await store.choosePriority("web") }
        try? await Task.sleep(for: .seconds(0.05))
        await store.refresh()
        await choice.value
        XCTAssertEqual(store.priorityStatus(now: Date()),
                       .failed("Could not send the choice: Permission denied. The orchestrator reports web first."))
    }

    func testAProjectThatWasNotOfferedIsNeverWritten() async {
        let backend = FakeBackend([])
        let store = await store(backend)
        await store.choosePriority("elsewhere")
        XCTAssertEqual(backend.written, [])
        XCTAssertEqual(store.priorityStatus(now: Date()), .off)
    }

    func testAFailedWriteIsSaidSo() async {
        let backend = FakeBackend([])
        let store = await store(backend)
        backend.writeError = ShellError.failed(1, "ssh: connect failed\nPermission denied")
        await store.choosePriority("web")
        XCTAssertEqual(store.priorityStatus(now: Date()),
                       .failed("Could not send the choice: Permission denied. The orchestrator reports no priority."))
    }
}

final class PriorityControlTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_795_000_000)

    private func job(_ id: Int, _ repo: String, onDemand: Bool = true) -> QueuedJob {
        var j = QueuedJob(id: id, repo: repo, workflow: "CI", branch: "b", runNumber: id, arch: .arm64, queuedAt: now, labels: [])
        j.onDemand = onDemand
        return j
    }

    func testThePrioritisedProjectsOnDemandJobsComeFirstAndTheRestKeepTheirOrder() {
        let queue = [job(1, "api-server"), job(2, "web", onDemand: false), job(3, "web"), job(4, "api-server"), job(5, "Web")]
        XCTAssertEqual(UpNextCard.ordered(queue, priority: "web").map(\.id), [3, 5, 1, 2, 4])
        XCTAssertEqual(UpNextCard.ordered(queue, priority: nil).map(\.id), [1, 2, 3, 4, 5])
    }

    /// The orchestrator does not place a persistent runner's jobs, so priority does nothing for them.
    func testOnlyOnDemandJobsAreMarked() {
        XCTAssertTrue(UpNextCard.isPriority(job(1, "Web"), priority: "web"))
        XCTAssertFalse(UpNextCard.isPriority(job(2, "web", onDemand: false), priority: "web"))
        XCTAssertFalse(UpNextCard.isPriority(job(3, "api-server"), priority: "web"))
        XCTAssertFalse(UpNextCard.isPriority(job(4, "web"), priority: nil))
    }

    func testTheLineSaysWhereThingsStand() {
        let until = now.addingTimeInterval(3600)
        XCTAssertNil(PriorityLine.text(.off))
        XCTAssertEqual(PriorityLine.text(.asking(repo: "web", since: now)), "Asking the orchestrator…")
        XCTAssertEqual(PriorityLine.text(.on(repo: "web", until: until)),
                       "web first until \(until.formatted(date: .omitted, time: .shortened))")
        XCTAssertEqual(PriorityLine.text(.failed("No.")), "No.")
    }

    /// A choice that failed must not take away the way to end what is still on.
    func testStopIsOfferedWheneverTheOrchestratorReportsAPriority() {
        var state = OrchestratorState(version: 1, heartbeat: now)
        XCTAssertFalse(PriorityRule.isOn(state: state, now: now))
        state.priority = .init(repo: "web", until: now.addingTimeInterval(60))
        XCTAssertTrue(PriorityRule.isOn(state: state, now: now))
        XCTAssertFalse(PriorityRule.isOn(state: state, now: now.addingTimeInterval(3600)))
    }
}

final class PauseRuleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_102_000)        // 12 Dec 2026, 19:00 UTC

    private func state(hosts: [String]? = ["mini", "imac", "m6"], paused: [OrchestratorState.Paused] = [], heartbeatAgo: Double = 5) -> OrchestratorState {
        var s = OrchestratorState(version: 1, heartbeat: now.addingTimeInterval(-heartbeatAgo))
        s.hosts = hosts
        s.paused = paused.isEmpty ? nil : paused
        return s
    }

    func testDecodesWithAndWithoutThePauseFields() throws {
        let old = try XCTUnwrap(OrchestratorState.parse(#"{"version":1,"heartbeat":"2026-12-12T19:00:00Z"}"#))
        XCTAssertNil(old.hosts)
        XCTAssertNil(old.paused)
        let new = try XCTUnwrap(OrchestratorState.parse(
            #"{"version":1,"heartbeat":"2026-12-12T19:00:00Z","hosts":["mini","m6"],"paused":[{"host":"mini","until":"2026-12-13T07:00:00Z"},{"host":"m6","now":true}]}"#))
        XCTAssertEqual(new.hosts, ["mini", "m6"])
        XCTAssertEqual(new.paused, [.init(host: "mini", until: ISO8601DateFormatter().date(from: "2026-12-13T07:00:00Z")), .init(host: "m6", now: true)])
    }

    func testNoMacCanBePausedWithoutACurrentOrchestratorThatSupportsIt() {
        XCTAssertEqual(PauseRule.hosts(state: state(), now: now), ["mini", "imac", "m6"])
        XCTAssertEqual(PauseRule.hosts(state: nil, now: now), [])
        XCTAssertEqual(PauseRule.hosts(state: state(hosts: nil), now: now), [], "an older orchestrator")
        XCTAssertEqual(PauseRule.hosts(state: state(heartbeatAgo: 3600), now: now), [])
        XCTAssertEqual(PauseRule.hosts(state: state(hosts: ["mini", "a b", "x\"y", "$(id)"]), now: now), ["mini"])
    }

    func testATimedPauseThatHasEndedIsNotReported() {
        let s = state(paused: [.init(host: "mini", until: now.addingTimeInterval(-1)), .init(host: "m6"), .init(host: "imac", until: now.addingTimeInterval(60), now: true)])
        XCTAssertEqual(PauseRule.reported(s, now: now), ["m6": PauseEntry(), "imac": PauseEntry(until: now.addingTimeInterval(60), now: true)])
    }

    func testTheLengthsOffered() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        XCTAssertEqual(PauseLength.twoHours.end(from: now, calendar: utc), now.addingTimeInterval(7200))
        XCTAssertNil(PauseLength.untilResumed.end(from: now, calendar: utc))
        XCTAssertEqual(PauseLength.untilMorning.end(from: now, calendar: utc), ISO8601DateFormatter().date(from: "2026-12-13T07:00:00Z"))
        XCTAssertEqual(PauseLength.untilMorning.label(from: now, calendar: utc), "Until 07:00 tomorrow")
        let small = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-13T01:30:00Z"))      // after midnight: 07:00 is today
        XCTAssertEqual(PauseLength.untilMorning.end(from: small, calendar: utc), ISO8601DateFormatter().date(from: "2026-12-13T07:00:00Z"))
        XCTAssertEqual(PauseLength.untilMorning.label(from: small, calendar: utc), "Until 07:00")
    }

    func testTheFileHoldsEveryPausedMac() {
        let until = Date(timeIntervalSince1970: 1_797_145_200)
        XCTAssertEqual(PauseRule.file([:]), "{\"hosts\":{}}\n")
        XCTAssertEqual(PauseRule.file(["mini": PauseEntry(until: until, now: true), "imac": PauseEntry(), "bad name": PauseEntry()]),
                       "{\"hosts\":{\"imac\":{},\"mini\":{\"now\":true,\"until\":\"\(until.formatted(.iso8601))\"}}}\n")
        XCTAssertEqual(PauseRule.writeScript,
                       #"f="$HOME/.config/runner-orchestrator/paused.json"; t="$f.tmp.$$"; cat > "$t" && mv "$t" "$f""#)
    }

    /// Two choices made seconds apart: the second write must still hold the first, which the orchestrator has not reported yet.
    func testAWriteKeepsWhatIsReportedAndWhatWasJustAsked() {
        let reported = state(paused: [.init(host: "m6", now: true)])
        let asks = [PauseAsk(host: "mini", entry: PauseEntry(), since: now.addingTimeInterval(-2)),
                    PauseAsk(host: "imac", entry: PauseEntry(until: now.addingTimeInterval(7200)), since: now)]
        XCTAssertEqual(PauseRule.merged(state: reported, asks: asks, failed: [], now: now),
                       ["m6": PauseEntry(now: true), "mini": PauseEntry(), "imac": PauseEntry(until: now.addingTimeInterval(7200))])
        let resume = [PauseAsk(host: "m6", entry: nil, since: now)]
        XCTAssertEqual(PauseRule.merged(state: reported, asks: resume, failed: [], now: now), [:])
        let stale = [PauseAsk(host: "mini", entry: PauseEntry(), since: now),
                     PauseAsk(host: "imac", entry: PauseEntry(), since: now.addingTimeInterval(-600))]
        XCTAssertEqual(PauseRule.merged(state: reported, asks: stale, failed: ["mini"], now: now), ["m6": PauseEntry(now: true)],
                       "a failed or old ask is not written again")
    }

    func testEachLineSaysWhereItsMacStands() {
        let paused = state(paused: [.init(host: "mini", until: now.addingTimeInterval(3600))])
        func lines(_ s: OrchestratorState?, _ ask: PauseAsk? = nil, error: String? = nil) -> [PauseStatus] {
            PauseRule.lines(state: s, asks: ask.map { [$0.host: $0] } ?? [:], writeErrors: error.map { ["mini": $0] } ?? [:], now: now)
        }
        func ask(_ entry: PauseEntry?, ago: Double = 0) -> PauseAsk { PauseAsk(host: "mini", entry: entry, since: now.addingTimeInterval(-ago)) }
        XCTAssertEqual(lines(state()), [])
        XCTAssertEqual(lines(paused), [.paused(host: "mini", until: now.addingTimeInterval(3600))])
        XCTAssertEqual(lines(state(), ask(PauseEntry())), [.asking(host: "mini", pausing: true)])
        XCTAssertEqual(lines(paused, ask(nil)), [.asking(host: "mini", pausing: false)])
        XCTAssertEqual(lines(paused, ask(PauseEntry(until: now.addingTimeInterval(3600.4)))), [.paused(host: "mini", until: now.addingTimeInterval(3600))],
                       "the orchestrator's whole seconds confirm it")
        XCTAssertEqual(lines(state(), ask(PauseEntry(), ago: 60)),
                       [.failed(host: "mini", message: "The orchestrator has not confirmed the choice for mini. It reports it taking jobs.", paused: false)])
        XCTAssertEqual(lines(paused, ask(nil, ago: 5), error: "Permission denied"),
                       [.failed(host: "mini", message: "Could not send the choice for mini: Permission denied. The orchestrator reports it paused.", paused: true)])
        XCTAssertEqual(lines(state(), ask(nil, ago: 5), error: "timed out"), [], "it is resumed, so the failed send no longer matters")
        XCTAssertEqual(lines(paused, ask(nil, ago: 600)), [.paused(host: "mini", until: now.addingTimeInterval(3600))], "an old ask is forgotten")
        XCTAssertEqual(lines(state(heartbeatAgo: 3600)), [], "a stale report pauses nothing on screen")
    }

    func testTheLineTextAndWhenResumeIsOffered() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let today = now.addingTimeInterval(3600), tomorrow = now.addingTimeInterval(12 * 3600)
        XCTAssertEqual(PauseLine.text(.paused(host: "mini", until: nil), now: now, calendar: utc), "mini is paused for CI until you resume it")
        XCTAssertEqual(PauseLine.text(.paused(host: "mini", until: today), now: now, calendar: utc),
                       "mini is paused for CI until \(today.formatted(date: .omitted, time: .shortened))")
        XCTAssertEqual(PauseLine.text(.paused(host: "mini", until: tomorrow), now: now, calendar: utc),
                       "mini is paused for CI until \(tomorrow.formatted(date: .omitted, time: .shortened)) tomorrow")
        XCTAssertEqual(PauseLine.text(.asking(host: "m6", pausing: true), now: now), "Asking the orchestrator to pause m6…")
        XCTAssertEqual(PauseLine.text(.asking(host: "m6", pausing: false), now: now), "Asking the orchestrator to resume m6…")
        XCTAssertTrue(PauseLine.canResume(.paused(host: "mini", until: nil)))
        XCTAssertFalse(PauseLine.canResume(.asking(host: "mini", pausing: true)))
        XCTAssertTrue(PauseLine.canResume(.failed(host: "mini", message: "No.", paused: true)), "a failed resume must not take away Resume")
        XCTAssertFalse(PauseLine.canResume(.failed(host: "mini", message: "No.", paused: false)))
    }

    func testTheCardListsTheMacsAndWhichArePaused() {
        let s = state(paused: [.init(host: "imac")])
        XCTAssertEqual(OrchestratorCard.sections(state: s, seen: true, otherVersion: false, now: now),
                       [.noProblems, .macs([.init(host: "mini"), .init(host: "imac", paused: true), .init(host: "m6")])])
        XCTAssertEqual(OrchestratorCard.sections(state: state(hosts: nil), seen: true, otherVersion: false, now: now), [.noProblems],
                       "an older orchestrator: no Macs part")
    }
}

@MainActor
final class PauseStoreTests: XCTestCase {
    private func state(paused: [String: PauseEntry] = [:]) -> OrchestratorState {
        var s = OrchestratorState(version: 1, heartbeat: Date())
        s.hosts = ["mini", "imac"]
        s.paused = paused.isEmpty ? nil : paused.sorted { $0.key < $1.key }.map { .init(host: $0.key, until: $0.value.until, now: $0.value.now) }
        return s
    }

    private func store(_ backend: FakeBackend) async -> MonitorStore {
        var snap = BackendSnapshot(runners: [], queue: [])
        snap.orchestrator = state()
        snap.orchestratorSeenOn = "mac"
        backend.script = [.success(snap)]
        let store = MonitorStore(backend: backend)
        store.recordHistory = false
        store.priorityReadInterval = 0.01
        await store.refresh()
        return store
    }

    func testAPauseIsShownOnlyOnceTheOrchestratorSaysSo() async {
        let backend = FakeBackend([])
        let store = await store(backend)
        backend.reads = [state(), state(paused: ["mini": PauseEntry(now: true)])]
        var seen: [[PauseStatus]] = []
        backend.onRead = { seen.append(store.pauseLines(now: Date())) }
        await store.choosePause("mini", entry: PauseEntry(now: true))
        XCTAssertEqual(backend.pausesWritten, [["mini": PauseEntry(now: true)]])
        XCTAssertEqual(seen.first, [.asking(host: "mini", pausing: true)])
        XCTAssertEqual(store.pauseLines(now: Date()), [.paused(host: "mini", until: nil)])
    }

    func testResumeWritesTheSetWithoutTheMac() async {
        let backend = FakeBackend([])
        let store = await store(backend)
        backend.reads = [state(paused: ["mini": PauseEntry(), "imac": PauseEntry()])]
        await store.choosePause("imac", entry: PauseEntry())
        backend.reads = [state(paused: ["imac": PauseEntry()])]
        await store.choosePause("mini", entry: nil)
        XCTAssertEqual(backend.pausesWritten.last, ["imac": PauseEntry()])
        XCTAssertEqual(store.pauseLines(now: Date()), [.paused(host: "imac", until: nil)])
    }

    func testAMacTheOrchestratorDoesNotNameIsNotWritten() async {
        let backend = FakeBackend([])
        let store = await store(backend)
        await store.choosePause("laptop", entry: PauseEntry())
        XCTAssertEqual(backend.pausesWritten, [])
    }

    func testAFailedWriteIsSaid() async {
        let backend = FakeBackend([])
        let store = await store(backend)
        backend.writeError = ShellError.failed(255, "ssh: connect to host mini port 22: Operation timed out")
        await store.choosePause("mini", entry: PauseEntry())
        XCTAssertEqual(store.pauseLines(now: Date()),
                       [.failed(host: "mini", message: "Could not send the choice for mini: ssh: connect to host mini port 22: Operation timed out. The orchestrator reports it taking jobs.", paused: false)])
    }
}
