import XCTest
import Security
@testable import Hangar

final class FormatTests: XCTestCase {
    func testDuration() {
        XCTAssertEqual(Format.duration(30), "<1m")
        XCTAssertEqual(Format.duration(14 * 60), "14m")
        XCTAssertEqual(Format.duration(65 * 60), "1h 5m")
        XCTAssertEqual(Format.duration(120 * 60), "2h")
        XCTAssertEqual(Format.gb(8), "8 GB")
        XCTAssertEqual(Format.gb(5.1), "5.1 GB")
    }
}

final class StateRulesTests: XCTestCase {
    let now = Date()
    func obs(busy: Bool = true, silent: TimeInterval = 20, failed: Bool = false, vm: Bool = true, gh: Bool = true) -> RunnerObservation {
        let job = ActiveJob(id: 1, repo: "r", workflow: "w", runNumber: 1, branch: "main", totalSteps: 9, currentStep: 4,
                            startedAt: now - 900, lastOutputAt: now - silent, failedStep: failed ? 4 : nil, exitCode: nil)
        return RunnerObservation(id: "arm-01", arch: .arm64, cpus: 4, memoryGB: 8, vmRunning: vm, ghOnline: gh, busy: busy,
                                 job: busy || failed ? job : nil, cpuPercent: 10, memUsedGB: 1, lastJobEndedAt: nil)
    }
    func derive(_ o: RunnerObservation, _ i: RunnerIntent = .init(), seen: Date? = nil) -> RunnerState {
        StateRules.derive(o, intent: i, failureSeenAt: seen, now: now, stallThreshold: 600)
    }
    func testRunningStalledIdle() {
        XCTAssertEqual(derive(obs()), .running)
        XCTAssertEqual(derive(obs(silent: 600)), .stalled)
        XCTAssertEqual(derive(obs(busy: false)), .idle)
    }
    func testOfflineAndPaused() {
        XCTAssertEqual(derive(obs(vm: false)), .offline)
        XCTAssertEqual(derive(obs(gh: false)), .offline)
        XCTAssertEqual(derive(obs(busy: false), RunnerIntent(paused: true)), .paused)
    }
    func testFailedHeldTwoAndAHalfMinutes() {
        XCTAssertEqual(derive(obs(busy: false, failed: true), seen: now - 100), .failed)
        XCTAssertEqual(derive(obs(busy: false, failed: true), seen: now - 151), .idle)
    }
    func testRestarting() {
        XCTAssertEqual(derive(obs(), RunnerIntent(restartingSince: now - 30)), .running)   // back online
        XCTAssertEqual(derive(obs(vm: false), RunnerIntent(restartingSince: now - 30)), .restarting)
        XCTAssertEqual(derive(obs(busy: false), RunnerIntent(restartingSince: now - 30)), .idle)
    }
}

final class ThroughputTitleTests: XCTestCase {
    /// A five-minute peak called "now" contradicted the header's live queue count.
    func testAFiveMinutePeakIsNotCalledNow() {
        for title in [ThroughputCard.runningTitle, ThroughputCard.waitingTitle] {
            XCTAssertFalse(title.localizedCaseInsensitiveContains("now"), title)
            XCTAssertTrue(title.contains("5 min peak"), title)
        }
    }
}

final class StaleRuleTests: XCTestCase {
    func testHide() {
        let now = Date()
        XCTAssertTrue(StaleRule.isStale(state: .offline, lastActive: nil, now: now))
        XCTAssertTrue(StaleRule.isStale(state: .offline, lastActive: now - 25 * 3600, now: now))
        XCTAssertFalse(StaleRule.isStale(state: .offline, lastActive: now - 3600, now: now))     // just crashed: stay visible
        XCTAssertFalse(StaleRule.isStale(state: .idle, lastActive: nil, now: now))
    }
}

final class ConfigTests: XCTestCase {
    func testSafety() {
        XCTAssertTrue(Config.isSafeName("arm-01")); XCTAssertFalse(Config.isSafeName("a;rm -rf /"))
        XCTAssertTrue(Config.isSafePath("~/actions-runner")); XCTAssertFalse(Config.isSafePath("~/a b; ls")); XCTAssertFalse(Config.isSafePath("../x"))
        XCTAssertEqual(Config.list("a, b c\nd"), ["a", "b", "c", "d"])
        XCTAssertEqual(Config().profiles, ["default"]); XCTAssertEqual(Config().hosts, ["local"])
        XCTAssertTrue(Config.isSafeHost("192.0.2.10")); XCTAssertTrue(Config.isSafeHost("me@mac-mini.local"))
        XCTAssertFalse(Config.isSafeHost("-oProxyCommand=x")); XCTAssertFalse(Config.isSafeHost("a b;c"))
    }
}

final class AccessibilityTests: XCTestCase {
    func testSummary() {
        let now = Date()
        let job = ActiveJob(id: 1, repo: "web", workflow: "test", runNumber: 1190, branch: "main", totalSteps: 7, currentStep: 3,
                            startedAt: now - 1500, lastOutputAt: now - 840)
        var r = Runner(id: "arm-02", arch: .arm64, cpus: 4, memoryGB: 8, state: .stalled, job: job)
        XCTAssertEqual(r.accessibilitySummary(now: now), "arm-02, Stalled, test · web #1190, no output for 14m")
        r.state = .running; r.job?.lastOutputAt = now
        XCTAssertEqual(r.accessibilitySummary(now: now), "arm-02, Running, test · web #1190, step 3 of 7, 42 percent")
        XCTAssertEqual(Runner(id: "x", arch: .x86, cpus: 2, memoryGB: 4, state: .offline).accessibilitySummary(now: now), "x, Offline")
        var s = Runner(id: "y", arch: .x86, cpus: 2, memoryGB: 4, state: .idle); s.standby = true
        XCTAssertEqual(s.accessibilitySummary(now: now), "y, Idle, standby")
    }
}

final class QueueAnalysisTests: XCTestCase {
    func runner(_ n: String, online: Bool = true, repo: String = "ts", _ labels: [String]) -> GHRunner {
        var r = GHRunner(name: n, online: online, busy: false, labels: labels); r.repo = repo; return r
    }
    let rs: [GHRunner] = []
    func testSubsetMatchIsCaseInsensitive() {
        let runners = [runner("a", ["self-hosted", "Linux", "ARM64", "api-ci", "db-tests"]),
                       runner("b", ["self-hosted", "Linux", "ARM64", "api-ci"])]
        XCTAssertEqual(QueueAnalysis.eligible(labels: ["self-hosted", "linux", "api-ci"], repo: "ts", runners: runners), ["a", "b"])
        XCTAssertEqual(QueueAnalysis.eligible(labels: ["self-hosted", "linux", "db-tests"], repo: "ts", runners: runners), ["a"])
    }
    func testOfflineRunnersNeverCount() {
        let runners = [runner("a", online: false, ["self-hosted", "db-tests"]), runner("b", ["self-hosted"])]
        XCTAssertEqual(QueueAnalysis.eligible(labels: ["self-hosted", "db-tests"], repo: "ts", runners: runners), [])
        XCTAssertEqual(QueueAnalysis.missingLabels(labels: ["self-hosted", "db-tests"], repo: "ts", runners: runners), ["db-tests"])
    }
    func testRunnersOnlyServeTheirOwnRepo() {
        let runners = [runner("a", repo: "gadgets", ["self-hosted"])]
        XCTAssertEqual(QueueAnalysis.eligible(labels: ["self-hosted"], repo: "ts", runners: runners), [])
        XCTAssertEqual(QueueAnalysis.eligible(labels: ["self-hosted"], repo: "gadgets", runners: runners), ["a"])
    }
    func testQueueCarriesEligibilityAndStuckCount() {
        let now = Date()
        func job(_ id: Int, _ labels: [String]) -> GHJob {
            GHJob(id: id, runId: 1, repo: "ts", workflow: "CI", runNumber: 1, branch: "main", status: "queued", conclusion: nil,
                  labels: labels, runnerName: nil, createdAt: now, startedAt: nil, completedAt: nil, steps: [], name: "j\(id)")
        }
        let runners = [runner("a", ["self-hosted", "Linux", "x"])]
        let q = LiveBackend.queue(from: [job(1, ["self-hosted", "linux", "x"]), job(2, ["self-hosted", "gpu"])], runners: runners)
        XCTAssertEqual(q.map(\.eligible), [["a"], []])
        XCTAssertEqual(q.stuckCount, 1)
        XCTAssertEqual(q[1].missingLabels, ["gpu"])
        XCTAssertNil(LiveBackend.queue(from: [job(3, ["self-hosted"])], runners: nil)[0].eligible)    // unknown, not "stuck"
    }
    func testNotes() {
        var j = QueuedJob(id: 1, repo: "ts", workflow: "CI", branch: "main", runNumber: 1, arch: .arm64, queuedAt: Date(), labels: ["self-hosted"])
        XCTAssertNil(UpNextCard.note(for: j))
        j.eligible = ["m4-a"]
        XCTAssertEqual(UpNextCard.note(for: j)?.text, "Only m4-a can run this")
        j.eligible = ["a", "b"]; XCTAssertNil(UpNextCard.note(for: j))
        j.eligible = []; j.missingLabels = ["gpu"]
        XCTAssertEqual(UpNextCard.note(for: j)?.text, "No online runner has: gpu"); XCTAssertEqual(UpNextCard.note(for: j)?.stuck, true)
    }
}

final class FailureDetailTests: XCTestCase {
    func json(_ s: String) -> Data { Data(s.utf8) }

    func testParsesStepNamesAndJobLink() {
        let run = GitHubService.Run(id: 9, name: "CI", number: 5, branch: "main", status: "completed", conclusion: "failure", updatedAt: Date())
        let jobs = try! GitHubService.parseJobs(json(#"""
        {"jobs":[{"id":1,"status":"completed","conclusion":"failure","labels":["self-hosted"],"runner_name":"r",
          "created_at":"2026-10-14T09:50:00Z","started_at":"2026-10-14T09:51:00Z","completed_at":"2026-10-14T09:53:00Z",
          "html_url":"https://github.com/o/r/actions/runs/9/job/1",
          "steps":[{"number":1,"name":"Set up job","status":"completed","conclusion":"success"},
                   {"number":2,"name":"Checkout","status":"completed","conclusion":"failure"}]}]}
        """#), repo: "r", run: run)
        let a = LiveBackend.activeJob(jobs[0], lastOutput: nil)
        XCTAssertEqual(a.failedStep, 2)
        XCTAssertEqual(a.failedStepName, "Checkout")
        XCTAssertEqual(a.url?.absoluteString, "https://github.com/o/r/actions/runs/9/job/1")
        XCTAssertEqual(RunnerCard.failureText(a), "Failed: Checkout")
    }

    func testFallsBackToStepNumberWhenNoName() {
        var a = ActiveJob(id: 1, repo: "r", workflow: "w", runNumber: 1, branch: "main", totalSteps: 3, currentStep: 2,
                          startedAt: Date(), lastOutputAt: Date(), failedStep: 2, exitCode: nil)
        XCTAssertEqual(RunnerCard.failureText(a), "Failed at step 2")
        a.exitCode = 1
        XCTAssertEqual(RunnerCard.failureText(a), "Exit 1 at step 2")
    }

    func testOnlyGitHubHttpsLinksOpen() {
        XCTAssertNotNil(GitHubLink.safe("https://github.com/o/r/actions/runs/1"))
        XCTAssertNotNil(GitHubLink.safe("https://www.github.com/o/r"))
        XCTAssertNil(GitHubLink.safe("http://github.com/o/r"))                 // not https
        XCTAssertNil(GitHubLink.safe("https://github.com.evil.example/o/r"))   // look-alike host
        XCTAssertNil(GitHubLink.safe("https://evil.example/github.com"))
        XCTAssertNil(GitHubLink.safe("file:///etc/passwd"))
        XCTAssertNil(GitHubLink.safe(""))
    }
}

private final class FakeLoginItem: LoginItemService {
    var state: LoginItemState = .off
    var failNext = false
    var openedSettings = false
    func set(_ on: Bool) throws {
        if failNext { failNext = false; throw NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "denied"]) }
        state = on ? .on : .off
    }
    func openLoginItemsSettings() { openedSettings = true }
}

@MainActor
final class LoginItemTests: XCTestCase {
    func testToggleFollowsTheSystemState() {
        let f = FakeLoginItem(); let m = LoginItemModel(service: f)
        XCTAssertFalse(m.isOn)
        m.setOn(true); XCTAssertTrue(m.isOn); XCTAssertEqual(m.state, .on)
        m.setOn(false); XCTAssertFalse(m.isOn)
    }
    func testChangeMadeInSystemSettingsIsPickedUpOnRefresh() {
        let f = FakeLoginItem(); let m = LoginItemModel(service: f)
        f.state = .needsApproval; m.refresh()
        XCTAssertTrue(m.isOn); XCTAssertEqual(m.state, .needsApproval)
        m.openSettings(); XCTAssertTrue(f.openedSettings)
        f.state = .off; m.refresh(); XCTAssertFalse(m.isOn)
    }
    func testFailureIsShownAndStateStaysTrue() {
        let f = FakeLoginItem(); f.failNext = true
        let m = LoginItemModel(service: f)
        m.setOn(true)
        XCTAssertNotNil(m.error); XCTAssertFalse(m.isOn)
    }
}

final class ProblemBadgeTests: XCTestCase {
    func r(_ s: RunnerState) -> Runner { Runner(id: "x", arch: .arm64, cpus: 1, memoryGB: 1, state: s) }
    func testCountsStalledAndFailedOnly() {
        XCTAssertEqual(ProblemBadge.count([r(.running), r(.stalled), r(.failed), r(.idle), r(.paused), r(.offline), r(.restarting)]), 2)
        XCTAssertEqual(ProblemBadge.count([]), 0)
    }
    func testLabelIsNilAtZero() {
        XCTAssertNil(ProblemBadge.label(0)); XCTAssertEqual(ProblemBadge.label(3), "3")
    }
}

final class UtilisationLogTests: XCTestCase {
    let base = Date(timeIntervalSince1970: 1_800_000_000)      // an arbitrary instant

    func testBucketsByHourAndKeepsPeaks() {
        var log = UtilisationLog()
        log.record(at: base, runners: [("a", true), ("b", false)], queueLength: 3, longestWait: 120)
        log.record(at: base + 60, runners: [("a", false), ("b", false)], queueLength: 1, longestWait: 30)
        let h = log.recent(count: 1, now: base)[0].bucket!
        XCTAssertEqual(h.total, ["a": 2, "b": 2]); XCTAssertEqual(h.busy, ["a": 1])
        XCTAssertEqual(h.peakQueue, 3); XCTAssertEqual(h.longestWaitSeconds, 120)
        XCTAssertEqual(UtilisationLog.busyFraction(h, runner: "a")!, 0.5, accuracy: 0.001)
        XCTAssertNil(UtilisationLog.busyFraction(h, runner: "zzz"))
    }
    func testNextHourIsAnotherBucketAndGapsAreNil() {
        var log = UtilisationLog()
        log.record(at: base, runners: [("a", true)], queueLength: 0, longestWait: 0)
        log.record(at: base + 3 * 3600, runners: [("a", true)], queueLength: 0, longestWait: 0)
        let r = log.recent(count: 4, now: base + 3 * 3600)
        XCTAssertEqual(r.map { $0.bucket != nil }, [true, false, false, true])
        XCTAssertEqual(r.count, 4)
    }
    func testRetentionDropsAnythingOlderThanADay() {
        var log = UtilisationLog()
        log.record(at: base, runners: [("a", true)], queueLength: 1, longestWait: 1)
        log.record(at: base + 26 * 3600, runners: [("a", true)], queueLength: 1, longestWait: 1)
        XCTAssertEqual(log.hours.count, 1)
        var kept = UtilisationLog()
        kept.record(at: base, runners: [("a", true)], queueLength: 1, longestWait: 1)
        kept.record(at: base + 23 * 3600, runners: [("a", true)], queueLength: 1, longestWait: 1)
        XCTAssertEqual(kept.hours.count, 2)
    }
    func testJSONRoundTripAndMissingFile() throws {
        var log = UtilisationLog()
        log.record(at: base, runners: [("a", true), ("b", false)], queueLength: 2, longestWait: 90)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-test-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("utilisation.json")
        log.save(to: url)
        XCTAssertEqual(UtilisationLog.load(from: url, now: base), log)
        XCTAssertEqual(UtilisationLog.load(from: dir.appendingPathComponent("none.json"), now: base), UtilisationLog())
        try? FileManager.default.removeItem(at: dir)
    }
    func testStoredDataHoldsNoJobContent() throws {
        var log = UtilisationLog()
        log.record(at: base, runners: [("m4-runner", true)], queueLength: 2, longestWait: 90)
        let json = String(decoding: try JSONEncoder().encode(log), as: UTF8.self)
        XCTAssertTrue(json.contains("m4-runner"))
        // The one name it may hold is the longest-waiting job's, passed in as `longestWaitJob`; nothing else from a workflow.
        for forbidden in ["repo", "branch", "workflow", "token", "http"] { XCTAssertFalse(json.contains(forbidden), forbidden) }
    }
    func testSummaryText() {
        var b = HourBucket(); b.total = ["a": 4]; b.busy = ["a": 3]; b.peakQueue = 5; b.longestWaitSeconds = 600
        XCTAssertEqual(CapacityView.summary(hours: [b, nil], runner: "a"), "75% busy · seen in 1 of 2 hours")
        XCTAssertEqual(CapacityView.summary(hours: [nil], runner: "a"), "not seen")
    }

    // A percentage with no history length read as "45% of the day" when it covered one hour of it.
    func testRunnersNotSeenLatelyAreListedApart() {
        var log = UtilisationLog()
        log.record(at: base, runners: [("old", true), ("here", false)], queueLength: 0, longestWait: 0)
        log.record(at: base + 5 * 3600, runners: [("here", false)], queueLength: 0, longestWait: 0)
        let hours = log.recent(count: 24, now: base + 5 * 3600)
        let split = CapacityView.split(["here", "old"], hours: hours)
        XCTAssertEqual(split.current, ["here"]); XCTAssertEqual(split.past, ["old"])
        XCTAssertEqual(CapacityView.lastSeen("old", hours: hours), hours.first { $0.bucket?.total["old"] != nil }?.hour)
    }

    func testARunnerSeenInTheHourBeforeTheLatestIsStillCurrent() {
        var log = UtilisationLog()
        log.record(at: base, runners: [("a", true)], queueLength: 0, longestWait: 0)
        log.record(at: base + 3600, runners: [("b", true)], queueLength: 0, longestWait: 0)
        // Hangar closed since: "current" is judged from the latest recorded hour, not from now.
        let split = CapacityView.split(["a", "b"], hours: log.recent(count: 24, now: base + 6 * 3600))
        XCTAssertEqual(split.current, ["a", "b"]); XCTAssertEqual(split.past, [])
    }

    // Once every installed runner is gone, later hours hold only on-demand work: the old ones must not stay "current".
    func testRetiredRunnersArePastOnceOnlyOnDemandWorkIsRecorded() {
        var log = UtilisationLog()
        log.record(at: base, runners: [("old", true)], queueLength: 0, longestWait: 0, onDemand: [])
        for h in 1...5 { log.record(at: base + Double(h) * 3600, runners: [], queueLength: 0, longestWait: 0, onDemand: ["iMac · a-plain"]) }
        let split = CapacityView.split(["old"], hours: log.recent(count: 24, now: base + 5 * 3600))
        XCTAssertEqual(split.current, []); XCTAssertEqual(split.past, ["old"])
    }

    // On-demand runners did all the queued work and appeared nowhere in Capacity.
    func testOnDemandJobsRunningAreRecordedByMacAndSet() {
        var log = UtilisationLog()
        log.record(at: base, runners: [], queueLength: 0, longestWait: 0, onDemand: ["iMac · a-plain", "iMac · a-plain", "mac-mini · b-stack"])
        log.record(at: base + 60, runners: [], queueLength: 0, longestWait: 0, onDemand: ["iMac · a-plain"])
        log.record(at: base + 120, runners: [], queueLength: 0, longestWait: 0, onDemand: [])
        let hours = log.recent(count: 24, now: base + 120)
        XCTAssertEqual(UtilisationLog.onDemandAverage(hours.last!.bucket, group: "iMac · a-plain")!, 1.0, accuracy: 0.001)
        XCTAssertEqual(UtilisationLog.onDemandAverage(hours.last!.bucket, group: "mac-mini · b-stack")!, 1.0 / 3, accuracy: 0.001)
        XCTAssertEqual(log.onDemandGroups, ["iMac · a-plain", "mac-mini · b-stack"])
        XCTAssertEqual(CapacityView.macSummary(hours.map(\.bucket), mac: "iMac"), "average 1.0 running · a-plain 100%")
    }

    func testAnHourRecordedBeforeOnDemandWasCountedIsNotZero() {
        var b = HourBucket(); b.total = ["a": 4]
        XCTAssertNil(UtilisationLog.onDemandAverage(b, group: "iMac · a-plain"))
        XCTAssertEqual(CapacityView.macSummary([b], mac: "iMac"), "not recorded")
    }

    func testBusyOnDemandRunnersAreGroupedAndAnUnknownMacIsLeftOut() {
        let runners = [OnDemandRunner(name: "x-plain-1795691053763142000", repo: "r", set: "x-plain", busy: true, job: nil, host: "iMac"),
                       OnDemandRunner(name: "x-plain-1795691053763142001", repo: "r", set: "x-plain", busy: false, job: nil, host: "iMac"),
                       OnDemandRunner(name: "y-stack-1795691053763142002", repo: "r", set: "y-stack", busy: true, job: nil, host: nil)]
        XCTAssertEqual(UtilisationLog.onDemandKeys(runners), ["iMac · x-plain"])
    }

    func testHistoryOlderThanADayAndUnknownMacEntriesArePruned() {
        var log = UtilisationLog()
        log.record(at: base, runners: [], queueLength: 0, longestWait: 0, onDemand: ["iMac · a-plain"])
        log.record(at: base + 25 * 3600, runners: [], queueLength: 0, longestWait: 0, onDemand: ["Mac not known · b-plain", "iMac · c-plain"])
        XCTAssertEqual(log.hours.count, 1)
        XCTAssertEqual(log.onDemandGroups, ["iMac · c-plain"])
    }

    /// An older build named a Mac "user@192" when its name could not be read; those entries go.
    func testEntriesUnderAnSSHTargetArePruned() {
        var log = UtilisationLog()
        log.record(at: base, runners: [], queueLength: 0, longestWait: 0, onDemand: ["me@192 · a", "iMac · a"])
        XCTAssertEqual(log.onDemandMacs, ["iMac"])
    }

    func testAMacWhoseNameIsNotReadKeepsItsLastNameOrItsAddress() {
        let ip = "me@192.168.1.5"
        XCTAssertEqual(LiveBackend.label(probed: "iMac.local", hostname: "", cached: nil, target: ip), "iMac")
        XCTAssertEqual(LiveBackend.label(probed: nil, hostname: "", cached: "iMac", target: ip), "iMac")
        XCTAssertEqual(LiveBackend.label(probed: nil, hostname: "", cached: nil, target: ip), "192.168.1.5")
        XCTAssertEqual(LiveBackend.label(probed: nil, hostname: "", cached: nil, target: "me@mac-mini.local"), "mac-mini")
        XCTAssertEqual(LiveBackend.label(probed: nil, hostname: "", cached: nil, target: nil), "this Mac")
    }

    func testAMacIdleForSixHoursIsNotListed() {
        var log = UtilisationLog()
        log.record(at: base, runners: [], queueLength: 0, longestWait: 0, onDemand: ["m4 · old"])
        log.record(at: base + 3600, runners: [], queueLength: 0, longestWait: 0, onDemand: ["iMac · new"])
        let hours = log.recent(count: 24, now: base + 6 * 3600)
        XCTAssertEqual(CapacityView.recentMacs(log.onDemandMacs, hours: hours), ["iMac"])
    }

    func testAMacsRowAddsUpItsQueuesAndNamesTheBusiest() {
        var log = UtilisationLog()
        log.record(at: base, runners: [], queueLength: 0, longestWait: 0, onDemand: ["iMac · a", "iMac · a", "iMac · b", "m4 · a"])
        let bucket = log.recent(count: 1, now: base).last!.bucket
        XCTAssertEqual(UtilisationLog.onDemandAverage(bucket, mac: "iMac"), 3)
        XCTAssertEqual(CapacityView.macSummary([bucket], mac: "iMac"), "average 3.0 running · a 67% · b 33%")
    }

    func testLongestWaitKeepsTheJobAndTimeOfThatPeak() {
        var log = UtilisationLog()
        log.record(at: base, runners: [], queueLength: 1, longestWait: 600, longestWaitJob: "web · CI / build")
        log.record(at: base + 60, runners: [], queueLength: 1, longestWait: 30, longestWaitJob: "web · other")
        let hours = log.recent(count: 1, now: base)
        XCTAssertEqual(hours[0].bucket?.longestWaitJob, "web · CI / build")
        XCTAssertEqual(hours[0].bucket?.longestWaitAt, base)
        XCTAssertEqual(CapacityView.queueSummary(hours, format: { _ in "T" }), "peak 1 queued · longest wait 10m (web · CI / build, T)")
    }

    func testLongestWaitFromAnOlderHistoryNamesItsHour() {
        var b = HourBucket(); b.peakQueue = 5; b.longestWaitSeconds = 600
        XCTAssertEqual(CapacityView.queueSummary([(hour: base, bucket: b)], format: { _ in "H" }), "peak 5 queued · longest wait 10m (in the hour from H)")
    }

    // The saved history must survive the new fields: a decode failure would silently wipe eight days.
    func testHistorySavedByTheLastVersionStillLoads() throws {
        let old = #"{"hours":{"500000":{"busy":{"a":1},"total":{"a":2},"peakQueue":3,"longestWaitSeconds":9}}}"#
        let log = try JSONDecoder().decode(UtilisationLog.self, from: Data(old.utf8))
        XCTAssertEqual(log.hours[500000]?.peakQueue, 3)
        XCTAssertNil(log.hours[500000]?.onDemandPolls)
    }
}

final class FreshnessTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 2_000_000)
    func testStaleAfterThreeMissedPollsOrThreeIntervals() {
        XCTAssertFalse(Freshness.isStale(lastSuccess: now - 20, now: now, pollSeconds: 15, consecutiveFailures: 0))
        XCTAssertFalse(Freshness.isStale(lastSuccess: now - 44, now: now, pollSeconds: 15, consecutiveFailures: 2))
        XCTAssertTrue(Freshness.isStale(lastSuccess: now - 46, now: now, pollSeconds: 15, consecutiveFailures: 0))
        XCTAssertTrue(Freshness.isStale(lastSuccess: now - 5, now: now, pollSeconds: 15, consecutiveFailures: 3))
        XCTAssertFalse(Freshness.isStale(lastSuccess: nil, now: now, pollSeconds: 15, consecutiveFailures: 0))
        XCTAssertTrue(Freshness.isStale(lastSuccess: nil, now: now, pollSeconds: 15, consecutiveFailures: 3))
    }
    func testAgeText() {
        XCTAssertEqual(Freshness.ageText(lastSuccess: nil, now: now), "waiting for first update")
        XCTAssertEqual(Freshness.ageText(lastSuccess: now - 2, now: now), "updated just now")
        XCTAssertEqual(Freshness.ageText(lastSuccess: now - 40, now: now), "updated 40s ago")
        XCTAssertEqual(Freshness.ageText(lastSuccess: now - 125, now: now), "updated 2m ago")
    }
}

final class QuietHoursTests: XCTestCase {
    func q(_ h: Int, _ m: Int = 0, s: Int = 22, e: Int = 7, on: Bool = true) -> Bool {
        QuietHours.isQuiet(hour: h, minute: m, startHour: s, endHour: e, enabled: on)
    }
    func testWindowCrossingMidnight() {
        XCTAssertTrue(q(22)); XCTAssertTrue(q(23, 59)); XCTAssertTrue(q(0)); XCTAssertTrue(q(6, 59))
        XCTAssertFalse(q(7)); XCTAssertFalse(q(12)); XCTAssertFalse(q(21, 59))
    }
    func testSameDayWindowAndDisabledAndEmpty() {
        XCTAssertTrue(q(13, s: 12, e: 14)); XCTAssertFalse(q(14, s: 12, e: 14)); XCTAssertFalse(q(11, 59, s: 12, e: 14))
        XCTAssertFalse(q(23, on: false))
        XCTAssertFalse(q(3, s: 5, e: 5))                                  // start == end: no window
    }
}

final class JobHistoryTests: XCTestCase {
    let k = JobHistory.key(repo: "r", workflow: "w", job: "j")
    func testMedianNeedsFiveSamplesAndKeepsTwenty() {
        var h = JobHistory()
        for s in [100.0, 200, 300, 400] { h.recordSuccess(jobKey: k, runner: "a", seconds: s) }
        XCTAssertNil(h.median(jobKey: k))
        h.recordSuccess(jobKey: k, runner: "a", seconds: 500)
        XCTAssertEqual(h.median(jobKey: k), 300)
        for _ in 0..<30 { h.recordSuccess(jobKey: k, runner: "a", seconds: 100) }
        XCTAssertEqual(h.durations[k]?.count, 20); XCTAssertEqual(h.median(jobKey: k), 100)
    }
    func testLongRunNeedsTwiceTheMedianAndTenMinutes() {
        var h = JobHistory()
        for _ in 0..<5 { h.recordSuccess(jobKey: k, runner: "a", seconds: 400) }
        XCTAssertNil(h.longRunFactor(jobKey: k, elapsed: 700))            // not over 2x
        XCTAssertEqual(h.longRunFactor(jobKey: k, elapsed: 1000)!, 2.5, accuracy: 0.001)
        var quick = JobHistory(); for _ in 0..<5 { quick.recordSuccess(jobKey: k, runner: "a", seconds: 60) }
        XCTAssertNil(quick.longRunFactor(jobKey: k, elapsed: 300))        // over 2x but under ten minutes
        XCTAssertNil(JobHistory().longRunFactor(jobKey: k, elapsed: 5000)) // no history: silent
    }
    func testStreakAppearsAtThreeResetsOnSuccessAndIsPerRunner() {
        var h = JobHistory()
        h.recordFailure(jobKey: k, runner: "a"); h.recordFailure(jobKey: k, runner: "a")
        XCTAssertNil(h.streak(runner: "a"))
        h.recordFailure(jobKey: k, runner: "a"); XCTAssertEqual(h.streak(runner: "a"), 3)
        XCTAssertNil(h.streak(runner: "b")); XCTAssertNil(h.streak(runner: "aa"))     // prefix must not leak across runners
        h.recordSuccess(jobKey: k, runner: "a", seconds: 100); XCTAssertNil(h.streak(runner: "a"))
    }
    func testRoundTripHoldsOnlyNamesAndNumbers() throws {
        var h = JobHistory(); h.recordSuccess(jobKey: k, runner: "a", seconds: 12); h.recordFailure(jobKey: k, runner: "a")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-jobs-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("jobs.json"); defer { try? FileManager.default.removeItem(at: dir) }
        h.save(to: url); XCTAssertEqual(JobHistory.load(from: url), h)
        let json = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        for bad in ["token", "http", "Bearer", "log"] { XCTAssertFalse(json.contains(bad)) }
    }
}

final class ChunkTests: XCTestCase {
    func testChunksOfThreeKeepOrderAndTheShortLastRow() {
        XCTAssertEqual([1, 2, 3, 4, 5].chunked(into: 3), [[1, 2, 3], [4, 5]])
        XCTAssertEqual([1, 2, 3].chunked(into: 3), [[1, 2, 3]])
        XCTAssertEqual([Int]().chunked(into: 3), [])
        XCTAssertEqual([1, 2].chunked(into: 0), [])
    }
}

final class FailureLogTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func rec(_ id: Int, runner: String = "a", step: String? = "Checkout", at: Date? = nil) -> FailureRecord {
        FailureRecord(jobID: id, runner: runner, repo: "widgets", workflow: "CI", job: "unit", stepName: step, stepNumber: 2, at: at ?? t0, url: "https://github.com/example-org/widgets/actions/runs/1/job/\(id)")
    }
    func testRecordedOnceHoweverManyPollsSeeIt() {
        var log = FailureLog()
        XCTAssertTrue(log.record(rec(1), now: t0)); XCTAssertFalse(log.record(rec(1), now: t0 + 15)); XCTAssertFalse(log.record(rec(1), now: t0 + 30))
        XCTAssertEqual(log.entries.count, 1)
    }
    func testNewestFirstAndFilterByRunner() {
        var log = FailureLog()
        log.record(rec(1, runner: "a", at: t0 - 100), now: t0); log.record(rec(2, runner: "b", at: t0 - 10), now: t0); log.record(rec(3, runner: "a", at: t0 - 50), now: t0)
        XCTAssertEqual(log.recent(10).map(\.jobID), [2, 3, 1])
        XCTAssertEqual(log.recent(10, runner: "a").map(\.jobID), [3, 1])
        XCTAssertEqual(log.recent(1).map(\.jobID), [2])
    }
    func testRetentionThirtyDaysAndTwoHundredEntries() {
        var log = FailureLog()
        log.record(rec(1, at: t0 - 31 * 86_400), now: t0)
        XCTAssertTrue(log.entries.isEmpty, "older than 30 days is dropped")
        log.record(rec(2, at: t0 - 29 * 86_400), now: t0)
        XCTAssertEqual(log.entries.count, 1)
        for i in 100..<400 { log.record(rec(i, at: t0 - Double(i)), now: t0) }
        XCTAssertEqual(log.entries.count, 200)
        XCTAssertEqual(log.entries.first?.jobID, 100, "the newest are the ones kept")
    }
    func testReasonFallsBackToTheStepNumber() {
        XCTAssertEqual(rec(1).reason, "Checkout")
        XCTAssertEqual(rec(1, step: nil).reason, "step 2")
        var r = rec(1, step: ""); r.stepNumber = nil
        XCTAssertEqual(r.reason, "unknown step")
        XCTAssertEqual(rec(1).title, "CI / unit")
        var same = rec(1); same.job = "CI"; XCTAssertEqual(same.title, "CI")
    }
    func testRoundTripAndWhatIsStored() throws {
        var log = FailureLog(); log.record(rec(1), now: t0)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hangar-fail-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("failures.json"); defer { try? FileManager.default.removeItem(at: dir) }
        log.save(to: url); XCTAssertEqual(FailureLog.load(from: url, now: t0), log)
        XCTAssertEqual(FailureLog.load(from: dir.appendingPathComponent("none.json"), now: t0), FailureLog())
        let json = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        for bad in ["token", "Bearer", "output", "log"] { XCTAssertFalse(json.contains(bad), bad) }
        XCTAssertTrue(json.contains("Checkout"))
    }
    func testStoreRecordsAFailureFromAPollOnlyOnce() async {
        let job = ActiveJob(id: 55, repo: "widgets", workflow: "CI", runNumber: 1, branch: "main", totalSteps: 5, currentStep: 2,
                            startedAt: Date().addingTimeInterval(-300), lastOutputAt: Date().addingTimeInterval(-60), failedStep: 2, exitCode: nil,
                            failedStepName: "Checkout", url: nil, jobName: "unit")
        let obs = RunnerObservation(id: "runner-a", arch: .arm64, cpus: 2, memoryGB: 4, vmRunning: true, ghOnline: true, busy: false,
                                    job: job, cpuPercent: 1, memUsedGB: 1, lastJobEndedAt: nil)
        let snap = BackendSnapshot(runners: [obs], queue: [])
        let s = await MainActor.run { () -> MonitorStore in let s = MonitorStore(backend: FakeBackend([.success(snap), .success(snap), .success(snap)])); s.recordHistory = false; return s }
        for _ in 0..<3 { await s.refresh() }
        // The store also loads the real failures file from this Mac, so look only at this test's job.
        let entries = await s.failures.entries.filter { $0.jobID == 55 }
        XCTAssertEqual(entries.count, 1); XCTAssertEqual(entries.first?.stepName, "Checkout"); XCTAssertEqual(entries.first?.runner, "runner-a")
    }
}

final class WelcomeTests: XCTestCase {
    func testShownOnceThenNever() {
        let d = UserDefaults(suiteName: "hangar-welcome-\(UUID().uuidString)")!
        XCTAssertTrue(Welcome.shouldShow(d))
        Welcome.dismiss(d)
        XCTAssertFalse(Welcome.shouldShow(d))
    }
    func testTextNamesBothPermissions() {
        XCTAssertTrue(Welcome.text.contains("Notifications")); XCTAssertTrue(Welcome.text.contains("Local Network"))
    }
}

final class ThroughputTests: XCTestCase {
    typealias Bucket = OrchestratorState.Bucket
    typealias Failure = OrchestratorState.Failure

    func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }
    /// Four minutes into the 09:15 bucket.
    var heartbeat: Date { date("2026-11-26T09:19:00Z") }

    /// A bucket `back` places before the one holding the heartbeat.
    func bucket(_ back: Int, completed: Int = 0, failed: Int = 0, running: Int = 0, waiting: Int = 0) -> Bucket {
        Bucket(start: date("2026-11-26T09:15:00Z").addingTimeInterval(Double(-300 * back)),
               completed: completed, failed: failed, running: running, waiting: waiting)
    }

    func summary(_ buckets: [Bucket]?, failures: [Failure]? = nil, days: [OrchestratorState.Day]? = nil,
                 steps: [RunnerJobKey: String] = [:], after: TimeInterval = 30) -> OrchestratorState.Throughput? {
        OrchestratorState(version: 1, heartbeat: heartbeat, throughput: buckets, failures: failures, days: days)
            .throughputSummary(failedSteps: steps, now: heartbeat.addingTimeInterval(after))
    }

    func failure(_ job: String, run: Int?, runner: String = "stack-1", at minute: Int, fault: String = "") -> Failure {
        Failure(time: date("2026-11-26T09:00:00Z").addingTimeInterval(Double(minute * 60)), set: "stack", repo: "widgets",
                job: job, jobId: "j-\(job)", runner: runner, runId: run, fault: fault)
    }

    func testFailuresGroupByRun() throws {
        let s = try XCTUnwrap(summary([], failures: [failure("unit", run: 7, at: 1), failure("lint", run: 8, at: 2),
                                                     failure("report", run: 7, at: 3), failure("status", run: 7, at: 4)]))
        XCTAssertEqual(s.failures.map(\.job), ["lint", "unit"], "newest run first, each named by its earliest job")
        XCTAssertEqual(s.failures.map(\.more), [0, 2])
        XCTAssertEqual(s.failureTotal, 2)
        XCTAssertEqual(s.failures.last?.time, date("2026-11-26T09:01:00Z"))
        let many = try XCTUnwrap(summary([], failures: (1...8).map { failure("job-\($0)", run: $0, at: $0) }))
        XCTAssertEqual(many.failures.map(\.job), ["job-8", "job-7", "job-6", "job-5", "job-4", "job-3"])
        XCTAssertEqual(many.failureTotal, 8)
    }

    func testRunIdZeroDoesNotGroup() throws {
        let s = try XCTUnwrap(summary([], failures: [failure("a", run: 0, at: 1), failure("b", run: 0, at: 2),
                                                     failure("c", run: nil, at: 3), failure("d", run: nil, at: 4)],
                                      steps: [.init(runId: 0, runner: "stack-1"): "never shown"]))
        XCTAssertEqual(s.failures.map(\.job), ["d", "c", "b", "a"])
        XCTAssertEqual(s.failures.map(\.more), [0, 0, 0, 0])
        XCTAssertEqual(s.failures.map(\.detail), Array(repeating: OrchestratorState.notTheRunner, count: 4))
    }

    // With the heartbeat at 09:19, the tile's six hours start with the 03:20 bucket: 340 minutes before 09:00.
    func testFailuresOlderThanSixHoursAreLeftOut() throws {
        let s = try XCTUnwrap(summary([bucket(71, failed: 1), bucket(72, failed: 1)],
                                      failures: [failure("days-old", run: 1, at: -3000), failure("just-outside", run: 2, at: -341),
                                                 failure("at-the-edge", run: 3, at: -340), failure("recent", run: 4, at: 5),
                                                 Failure(job: "no-time", runId: 5)]))
        XCTAssertEqual(s.failed6h, 1)
        XCTAssertEqual(s.failures.map(\.job), ["recent", "at-the-edge"])
        XCTAssertEqual(s.failureTotal, 2)
        // Five older runs must not fill the list or the count.
        let many = try XCTUnwrap(summary([], failures: (1...19).map { failure("old-\($0)", run: $0, at: -1000 + $0) } + [failure("new", run: 50, at: 1)]))
        XCTAssertEqual(many.failures.map(\.job), ["new"])
        XCTAssertEqual(many.failureTotal, 1)
    }

    func testNoFailureInSixHours() throws {
        let old = try XCTUnwrap(summary([bucket(0)], failures: [failure("old", run: 1, at: -3000)]))
        XCTAssertEqual(old.failures, [])
        XCTAssertEqual(old.failureTotal, 0, "the section stays, to say there were none in the six hours")
        XCTAssertEqual(try XCTUnwrap(summary([], failures: [])).failureTotal, 0)
        XCTAssertNil(try XCTUnwrap(summary([], failures: nil)).failureTotal, "no list in the file: nothing can be said")
    }

    func testRunStraddlingSixHours() throws {
        let s = try XCTUnwrap(summary([], failures: [failure("before", run: 7, at: -345, fault: "memory_kill"), failure("other", run: 8, at: -300),
                                                     failure("inside", run: 7, at: 2), failure("report", run: 7, at: 3)]))
        XCTAssertEqual(s.failures.map(\.job), ["inside", "other"], "named, timed and ordered by its first job inside the six hours")
        XCTAssertEqual(s.failures.first?.time, date("2026-11-26T09:02:00Z"))
        XCTAssertEqual(s.failures.first?.more, 2, "every other failed job of the run that the file keeps, the older one too")
        XCTAssertEqual(s.failures.first?.detail, "Out of memory (another job)")
        XCTAssertEqual(s.failureTotal, 2)
    }

    func testTileCountsRunsNotJobs() throws {
        // Three failed jobs of one run: the bucket counts the run once.
        let s = try XCTUnwrap(summary([bucket(1, completed: 3, failed: 1), bucket(0, completed: 1, failed: 0)],
                                      failures: [failure("a", run: 7, at: 11), failure("b", run: 7, at: 12), failure("c", run: 7, at: 13)]))
        XCTAssertEqual(s.failed6h, 1)
        XCTAssertEqual(s.points.map(\.failed), [1, 0])
        XCTAssertEqual(s.doneLastHour, 4)
    }

    func testDoneLastHourSumsTwelve() throws {
        let s = try XCTUnwrap(summary((0..<20).reversed().map { bucket($0, completed: 1, running: $0 + 2, waiting: $0 + 1) }))
        XCTAssertEqual(s.doneLastHour, 12)
        XCTAssertEqual(s.runningNow, 2)
        XCTAssertEqual(s.waitingNow, 1)
        XCTAssertEqual(s.points.count, 20)
    }

    func testWindowsUseTimeNotCount() throws {
        // Gaps and old buckets: six entries, of which the last twelve-by-count would take them all.
        let s = try XCTUnwrap(summary([bucket(100, completed: 1000, failed: 1000), bucket(72, completed: 500, failed: 500),
                                       bucket(71, completed: 100, failed: 4), bucket(12, completed: 50, failed: 2),
                                       bucket(11, completed: 7), bucket(2, completed: 2, failed: 1, running: 3, waiting: 4)]))
        XCTAssertEqual(s.doneLastHour, 9)
        XCTAssertEqual(s.failed6h, 7)
        XCTAssertEqual(s.points.map(\.completed), [100, 50, 7, 2])
        XCTAssertEqual(s.points.map(\.segment), [0, 1, 1, 2])
        XCTAssertNil(s.runningNow, "no bucket for the heartbeat's own five minutes")
        XCTAssertNil(s.waitingNow)
        XCTAssertEqual(s.domain, date("2026-11-26T03:20:00Z")...date("2026-11-26T09:20:00Z"))
        // Only buckets from long ago: nothing is passed off as current.
        let old = try XCTUnwrap(summary([bucket(200, completed: 5, running: 5)]))
        XCTAssertEqual(old.points, [])
        XCTAssertNil(old.doneLastHour); XCTAssertNil(old.failed6h); XCTAssertNil(old.runningNow)
    }

    func testStaleStateHidesCard() {
        XCTAssertNotNil(summary([bucket(0)], after: 300))
        XCTAssertNil(summary([bucket(0)], after: 301))
    }

    func testStepNameWhenSeen() throws {
        func job(_ id: Int, run: Int, runner: String?, conclusion: String?, steps: [(String?, String)]) -> GHJob {
            GHJob(id: id, runId: run, repo: "widgets", workflow: "CI", runNumber: 1, branch: "main", status: "completed",
                  conclusion: conclusion, labels: [], runnerName: runner, createdAt: heartbeat, startedAt: nil, completedAt: nil,
                  steps: steps.enumerated().map { .init(number: $0.offset + 1, status: "completed", conclusion: $0.element.0, name: $0.element.1) })
        }
        let steps = LiveBackend.failedSteps(jobs: [
            job(1, run: 7, runner: "stack-1", conclusion: "failure", steps: [("success", "Check out"), ("failure", "Run unit tests"), ("failure", "Upload")]),
            job(2, run: 7, runner: "stack-2", conclusion: "success", steps: [("failure", "Allowed to fail")]),
            job(3, run: 8, runner: nil, conclusion: "failure", steps: [("failure", "No runner")]),
            job(4, run: 9, runner: "stack-3", conclusion: "failure", steps: [("failure", "")]),
        ])
        XCTAssertEqual(steps, [.init(runId: 7, runner: "stack-1"): "Run unit tests"])
        let s = try XCTUnwrap(summary([], failures: [failure("unit", run: 7, at: 1)], steps: steps))
        XCTAssertEqual(s.failures.map(\.detail), ["Run unit tests"])
        let both = try XCTUnwrap(summary([], failures: [failure("unit", run: 7, at: 1, fault: "runner_error")], steps: steps))
        XCTAssertEqual(both.failures.map(\.detail), ["Runner fault: runner error · Run unit tests"])
    }

    func testNoStepNameWhenNotSeen() throws {
        let steps: [RunnerJobKey: String] = [.init(runId: 7, runner: "stack-2"): "Other runner", .init(runId: 8, runner: "stack-1"): "Other run"]
        let s = try XCTUnwrap(summary([], failures: [failure("unit", run: 7, at: 1)], steps: steps))
        XCTAssertEqual(s.failures.map(\.detail), [OrchestratorState.notTheRunner])
        // A later job of the run does not lend its step to the earliest one.
        let later = try XCTUnwrap(summary([], failures: [failure("unit", run: 7, at: 1), failure("report", run: 7, runner: "stack-2", at: 2)], steps: steps))
        XCTAssertEqual(later.failures.map(\.detail), [OrchestratorState.notTheRunner])
    }

    func testFaultLabel() throws {
        XCTAssertEqual(OrchestratorState.faultLabel("memory_kill"), "Out of memory")
        XCTAssertEqual(OrchestratorState.faultLabel("failed_start"), "Runner fault: failed start")
        XCTAssertEqual(OrchestratorState.faultLabel("hung_release"), "Runner fault: hung release")
        XCTAssertEqual(OrchestratorState.faultLabel("something_new"), "Runner fault: something new")
        XCTAssertNil(OrchestratorState.faultLabel(""))
        XCTAssertNil(OrchestratorState.faultLabel(nil))
        // A fault on a later job of the run is not lost, nor pinned on the job named.
        let s = try XCTUnwrap(summary([], failures: [failure("unit", run: 7, at: 1), failure("report", run: 7, at: 2, fault: "memory_kill")]))
        XCTAssertEqual(s.failures.map(\.detail), ["Out of memory (another job)"])
    }

    func testNoThroughputHidesCard() throws {
        XCTAssertNil(summary(nil, failures: [failure("unit", run: 7, at: 1)]))
        XCTAssertNil(try XCTUnwrap(OrchestratorState.parse(#"{"version":1,"heartbeat":"2026-11-26T09:19:00Z"}"#)).throughputSummary(failedSteps: [:], now: heartbeat))
        let empty = try XCTUnwrap(summary([]), "an empty array still has a card")
        XCTAssertNil(empty.doneLastHour); XCTAssertNil(empty.typicalWait); XCTAssertEqual(empty.failures, [])
    }

    func testTypicalWaitIsTodays() throws {
        let days = [OrchestratorState.Day(date: "2026-11-25", sets: ["a": .init(runs: 4, waitP50Sec: 90)])]
        XCTAssertNil(try XCTUnwrap(summary([], days: days)).typicalWait, "yesterday's is not today's")
        let today = days + [.init(date: "2026-11-26", sets: ["a": .init(runs: 4, waitP50Sec: 75)])]
        XCTAssertEqual(try XCTUnwrap(summary([], days: today)).typicalWait, "1m 15s")
    }

    func testHostileValues() throws {
        let one = try XCTUnwrap(summary([bucket(0, completed: .max, failed: -5, running: .min, waiting: .max),
                                         bucket(1, completed: .max), Bucket(), bucket(-3, completed: 9),
                                         bucket(1, completed: 2)]))
        XCTAssertEqual(one.points.map(\.completed), [2, 1_000_000], "sorted; a repeated start keeps the last; no start or a future one is dropped")
        XCTAssertEqual(one.points.last?.failed, 0)
        XCTAssertEqual(one.runningNow, 0)
        XCTAssertEqual(one.waitingNow, 1_000_000)
        XCTAssertEqual(one.doneLastHour, 1_000_002)
    }

    func testChartHoverAndSpokenText() throws {
        let points = try XCTUnwrap(summary([bucket(3, completed: 4), bucket(1, completed: 1), bucket(0, completed: 2)])).points
        let time = { (d: Date) in d.formatted(date: .omitted, time: .shortened) }
        XCTAssertEqual(OrchestratorState.hoverText(at: date("2026-11-26T09:13:00Z"), points: points, value: \.completed),
                       "\(time(date("2026-11-26T09:10:00Z"))) · 1")
        XCTAssertEqual(OrchestratorState.hoverText(at: date("2026-11-26T09:07:00Z"), points: points, value: \.completed),
                       "\(time(date("2026-11-26T09:05:00Z"))) · no data")
        XCTAssertEqual(OrchestratorState.spoken("Jobs completed", points: points, value: \.completed), "Jobs completed: latest 2, peak 4")
        XCTAssertEqual(OrchestratorState.spoken("Jobs waiting", points: [], value: \.waiting), "Jobs waiting: no data")
    }
}

/// A collapsed section is one line, so that line has to carry what is wrong.
final class SectionSummaryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_795_000_000)

    func testOrchestratorKeepsItsProblemsInSight() {
        typealias C = OrchestratorCard
        XCTAssertEqual(SectionSummary.orchestrator([.noProblems]), SectionSummary(text: "No problems"))
        let row = C.Row(host: "h", text: "x", age: "1m")
        XCTAssertEqual(SectionSummary.orchestrator([.problems([row]), .typicalWait("w")]), SectionSummary(problem: "1 problem"))
        XCTAssertEqual(SectionSummary.orchestrator([.problems([row, row])]), SectionSummary(problem: "2 problems"))
        XCTAssertEqual(SectionSummary.orchestrator([.notReporting("d")]), SectionSummary(problem: "Orchestrator not reporting"))
        XCTAssertEqual(SectionSummary.orchestrator([.cannotReach("mini", "d")]), SectionSummary(problem: "Cannot reach mini"))
        XCTAssertEqual(SectionSummary.orchestrator([.needsUpdate]), SectionSummary(problem: "Hangar needs updating"))
    }

    func testOnDemandCountsBusyAndWaitingRunners() {
        func runner(_ n: Int, busy: Bool) -> OnDemandRunner { OnDemandRunner(name: "s-\(n)", repo: "r", set: "s", busy: busy, job: nil) }
        XCTAssertEqual(SectionSummary.onDemand([runner(1, busy: true), runner(2, busy: true)]), SectionSummary(text: "2 running"))
        XCTAssertEqual(SectionSummary.onDemand([runner(1, busy: true), runner(2, busy: false)]), SectionSummary(text: "1 running · 1 idle"))
        XCTAssertEqual(SectionSummary.onDemand([runner(1, busy: false)]), SectionSummary(text: "1 idle"))
    }

    func testUpNextSaysHowLongAndWhatIsStuck() {
        func job(_ id: Int, waited: TimeInterval, stuck: Bool = false) -> QueuedJob {
            var j = QueuedJob(id: id, repo: "r", workflow: "w", branch: "b", runNumber: 1, arch: .arm64,
                              queuedAt: now.addingTimeInterval(-waited), labels: [])
            if stuck { j.eligible = [] }
            return j
        }
        XCTAssertEqual(SectionSummary.upNext([], now: now), SectionSummary(text: "Queue is empty"))
        XCTAssertEqual(SectionSummary.upNext([job(1, waited: 60), job(2, waited: 1800)], now: now),
                       SectionSummary(text: "2 waiting · longest 30m"))
        XCTAssertEqual(SectionSummary.upNext([job(1, waited: 60, stuck: true)], now: now),
                       SectionSummary(text: "1 waiting · longest 1m", problem: "1 stuck"))
    }

    func testThroughputShowsFailuresApartAndNothingItDoesNotKnow() {
        XCTAssertEqual(SectionSummary.throughput(doneLastHour: 41, failed6h: 7),
                       SectionSummary(text: "41 done last hour", problem: "7 failed in 6 hours"))
        XCTAssertEqual(SectionSummary.throughput(doneLastHour: 3, failed6h: 0), SectionSummary(text: "3 done last hour"))
        XCTAssertEqual(SectionSummary.throughput(doneLastHour: nil, failed6h: nil), SectionSummary())
    }

    func testRunnersSayHowManyNeedAttention() {
        XCTAssertEqual(SectionSummary.runners(total: 1, problems: 0), SectionSummary(text: "1 runner"))
        XCTAssertEqual(SectionSummary.runners(total: 3, problems: 1), SectionSummary(text: "3 runners", problem: "1 needs attention"))
        XCTAssertEqual(SectionSummary.runners(total: 3, problems: 2), SectionSummary(text: "3 runners", problem: "2 need attention"))
    }

    /// The saved choice is found again only while these names stay as they are.
    func testEachSectionRemembersItselfUnderItsOwnName() {
        XCTAssertEqual(CardSection.allCases.map(\.key),
                       ["collapsed.orchestrator", "collapsed.onDemand", "collapsed.upNext", "collapsed.throughput", "collapsed.runners"])
    }
}

final class MenuBarTests: XCTestCase {
    func testTheMenuNamesTheProblemsThenTheWork() {
        XCTAssertEqual(MenuBarSummary.title(problems: 0), "No problems")
        XCTAssertEqual(MenuBarSummary.title(problems: 2), "2 problems")
        XCTAssertEqual(MenuBarSummary.lines(runners: [], outages: [], queued: 3, stuck: 1, onDemandBusy: 2), ["2 running · 3 queued · 1 stuck"])
    }
}

final class LogTests: XCTestCase {
    func testTheEndOfALogLosesColourCodesAndCarriageReturns() {
        XCTAssertEqual(LogText.tail("a\r\n\u{1B}[31mb\u{1B}[0m\r\nc\n", lines: 2), "b\nc")
    }

    func testAJobPageNamesItsRepoAndJob() {
        let ref = JobRef(URL(string: "https://github.com/example-org/widgets/actions/runs/7/job/70"))
        XCTAssertEqual(ref?.owner, "example-org"); XCTAssertEqual(ref?.repo, "widgets"); XCTAssertEqual(ref?.job, 70)
        XCTAssertNil(JobRef(URL(string: "https://evil.example/example-org/widgets/actions/runs/7/job/70")))
        XCTAssertNil(JobRef(URL(string: "https://github.com/example-org/widgets/actions/runs/7")))
    }

    func testTheWorkerLogCommandHasNothingForTheOuterShellToExpand() {
        XCTAssertFalse(HostService.workerLogScript.contains("$"))
        XCTAssertFalse(HostService.workerLogScript.contains("\""))
    }
}

final class LongHistoryTests: XCTestCase {
    private var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }

    func testADayAddsUpItsHoursAndOldOnesAreDropped() {
        let noon = Date(timeIntervalSince1970: 1_800_014_400)
        var log = LongHistory()
        log.record(at: noon.addingTimeInterval(-91 * 86400), running: 9, queueLength: 9, longestWait: 9)
        log.record(at: noon, running: 1, queueLength: 2, longestWait: 60)
        log.record(at: noon.addingTimeInterval(3600), running: 3, queueLength: 1, longestWait: 30)
        XCTAssertEqual(log.hours.count, 2)
        let days = log.days(30, now: noon.addingTimeInterval(3600), calendar: utc)
        XCTAssertEqual(days.map(\.averageRunning), [2]); XCTAssertEqual(days.first?.peakQueue, 2); XCTAssertEqual(days.first?.longestWaitSeconds, 60)
    }

    func testItIsSavedBesideTheDaysHistoryAndReadsBack() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("long-\(UUID().uuidString)/utilisation.json")
        let beside = LongHistory.beside(url)
        XCTAssertEqual(beside?.deletingLastPathComponent(), url.deletingLastPathComponent())
        var log = LongHistory()
        log.record(at: Date(), running: 1, queueLength: 0, longestWait: 0)
        log.save(to: beside)
        XCTAssertEqual(LongHistory.load(from: beside), log)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

final class PhoneAlertTests: XCTestCase {
    func testEachKindHasItsOwnZoneAndGeneralWords() {
        XCTAssertEqual(AlertKind.allCases.map(\.zoneName), ["alerts-failed", "alerts-stalled"])
        XCTAssertEqual(AlertKind.failed.body, "A job failed. Open Hangar for details.")
    }
}

