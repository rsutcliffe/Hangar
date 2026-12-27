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

final class ProcParserTests: XCTestCase {
    func testCPU() {
        let a = ProcParser.cpuTimes(fromStatLine: "cpu  100 0 100 700 100 0 0 0 0 0")!
        let b = ProcParser.cpuTimes(fromStatLine: "cpu  200 0 200 1400 200 0 0 0 0 0")!
        XCTAssertEqual(ProcParser.cpuPercent(prev: a, now: b)!, 20, accuracy: 0.01)
        XCTAssertNil(ProcParser.cpuTimes(fromStatLine: "intr 1"))
    }
    func testMem() {
        let t = "MemTotal:        8388608 kB\nMemAvailable:    3145728 kB\n"
        XCTAssertEqual(ProcParser.memUsedGB(fromMeminfo: t)!, 5.0, accuracy: 0.001)
    }
}

final class GitHubParseTests: XCTestCase {
    func json(_ s: String) -> Any { try! JSONSerialization.jsonObject(with: Data(s.utf8)) }
    func testRunnersRunsJobsAndQueue() {
        let runners = GitHubService.parseRunners(json(#"{"runners":[{"name":"arm-01-x","status":"online","busy":true,"labels":[{"name":"self-hosted"},{"name":"ARM64"}]}]}"#))
        XCTAssertEqual(runners, [GHRunner(name: "arm-01-x", online: true, busy: true, labels: ["self-hosted", "ARM64"])])
        XCTAssertFalse(runners[0].isStandby)
        XCTAssertTrue(GHRunner(name: "x", online: true, busy: false, labels: ["self-hosted", "MacBook-Standby"]).isStandby)
        let runs = GitHubService.parseRuns(json(#"{"workflow_runs":[{"id":9,"name":"build","run_number":482,"head_branch":"main","status":"in_progress","updated_at":"2026-10-14T10:00:00Z"}]}"#))
        XCTAssertEqual(runs.first?.number, 482)
        let jobs = GitHubService.parseJobs(json(#"""
        {"jobs":[
         {"id":1,"status":"in_progress","labels":["self-hosted","ARM64"],"runner_name":"arm-01-x","created_at":"2026-10-14T09:50:00Z","started_at":"2026-10-14T09:51:00Z",
          "steps":[{"number":1,"status":"completed","conclusion":"success"},{"number":2,"status":"in_progress"},{"number":3,"status":"queued"}]},
         {"id":2,"status":"queued","labels":["self-hosted","X64"],"created_at":"2026-10-14T09:55:00Z","steps":[]},
         {"id":3,"status":"queued","labels":["ubuntu-latest"],"created_at":"2026-10-14T09:56:00Z","steps":[]}]}
        """#), repo: "api", run: runs[0])
        XCTAssertEqual(jobs.count, 3)
        let q = LiveBackend.queue(from: jobs)
        XCTAssertEqual(q.map(\.id), [2])                // hosted-runner job excluded
        XCTAssertEqual(q.first?.arch, .x86)
        let a = LiveBackend.activeJob(jobs[0], lastOutput: nil)
        XCTAssertEqual(a.currentStep, 2); XCTAssertEqual(a.totalSteps, 3)
    }
    func testAssembleAcrossMachines() {
        let now = Date()
        let job = GHJob(id: 1, runId: 9, repo: "gadgets", workflow: "build", runNumber: 482, branch: "main", status: "in_progress", conclusion: nil,
                        labels: ["self-hosted"], runnerName: "m4-web-ci", createdAt: now, startedAt: now, completedAt: nil,
                        steps: [.init(number: 1, status: "in_progress", conclusion: nil)])
        let vm = LiveBackend.Machine(label: "mac-mini", info: VMInfo(running: true, arch: .arm64, cpus: 6, memoryGB: 12),
            snap: VMSnapshot(cpuPercent: 12, memUsedGB: 3, runners: [
                RunnerFacts(dir: "/h/a", name: "m4-web-ci", owner: "example-org", repo: "gadgets", listenerRunning: true, lastOutputAt: now)]),
            native: false, host: HostSpec("192.0.2.10"), profile: "default")
        let nat = LiveBackend.Machine(label: "mac-mini", info: nil,
            snap: VMSnapshot(cpuPercent: 40, memUsedGB: 9, runners: [
                RunnerFacts(dir: "/Users/u/actions-runner", name: "mini-native", owner: "example-org", repo: "vault", listenerRunning: true, lastOutputAt: nil)],
                             hostname: "mac-mini.local", cpus: 10, memTotalGB: 16),
            native: true, host: HostSpec("192.0.2.10"), profile: nil)
        let snap = LiveBackend.assemble(machines: [vm, nat], runners: [GHRunner(name: "m4-web-ci", online: true, busy: true, labels: [], repo: "gadgets"),
                                                                        GHRunner(name: "mini-native", online: true, busy: false, labels: [], repo: "vault")],
                                        jobs: [job], now: now)
        XCTAssertEqual(snap.runners.map(\.id), ["m4-web-ci", "mini-native"])
        XCTAssertEqual(snap.runners[0].job?.id, 1); XCTAssertEqual(snap.runners[0].cpus, 6)
        XCTAssertFalse(snap.runners[0].standby)
        XCTAssertEqual(snap.runners[1].cpus, 10); XCTAssertEqual(snap.runners[1].memoryGB, 16, accuracy: 0.001); XCTAssertTrue(snap.runners[1].native)
    }
    func testLastRanComesFromTheWorkerLogWhenIdle() {
        let now = Date(), ended = now.addingTimeInterval(-90)
        func machine(_ lastOutput: Date?) -> LiveBackend.Machine {
            LiveBackend.Machine(label: "mini", info: VMInfo(running: true, arch: .arm64, cpus: 2, memoryGB: 4),
                snap: VMSnapshot(cpuPercent: 0, memUsedGB: 1, runners: [
                    RunnerFacts(dir: "/h/a", name: "r1", owner: "o", repo: "gadgets", listenerRunning: true, lastOutputAt: lastOutput)]),
                native: false, host: HostSpec("192.0.2.10"), profile: "default")
        }
        let gh = [GHRunner(name: "r1", online: true, busy: false, labels: [], repo: "gadgets")]
        XCTAssertEqual(LiveBackend.assemble(machines: [machine(ended)], runners: gh, jobs: [], now: now).runners[0].lastJobEndedAt, ended,
                       "a job shorter than a poll still counts")
        XCTAssertNil(LiveBackend.assemble(machines: [machine(nil)], runners: gh, jobs: [], now: now).runners[0].lastJobEndedAt)
        let running = GHJob(id: 1, runId: 9, repo: "gadgets", workflow: "build", runNumber: 1, branch: "main", status: "in_progress", conclusion: nil,
                            labels: [], runnerName: "r1", createdAt: now, startedAt: now, completedAt: nil, steps: [])
        XCTAssertNil(LiveBackend.assemble(machines: [machine(ended)], runners: gh, jobs: [running], now: now).runners[0].lastJobEndedAt,
                     "while a job runs the log time is mid-job, not an end")
    }
    func testRunnersWithTheSameNameInTwoReposStayApart() {
        let now = Date()
        func facts(_ repo: String) -> RunnerFacts { RunnerFacts(dir: "/h/\(repo)", name: "mini", owner: "o", repo: repo, listenerRunning: true, lastOutputAt: nil) }
        let m = LiveBackend.Machine(label: "mini", info: VMInfo(running: true, arch: .arm64, cpus: 2, memoryGB: 4),
            snap: VMSnapshot(cpuPercent: 0, memUsedGB: 1, runners: [facts("alpha"), facts("beta")]),
            native: false, host: HostSpec("192.0.2.10"), profile: "default")
        let gh = [GHRunner(name: "mini", online: true, busy: true, labels: [], repo: "alpha"),
                  GHRunner(name: "mini", online: false, busy: false, labels: [], repo: "beta")]
        let snap = LiveBackend.assemble(machines: [m], runners: gh, jobs: [], now: now)
        XCTAssertEqual(snap.runners.map(\.id), ["mini (alpha)", "mini (beta)"])
        XCTAssertEqual(snap.runners.map(\.busy), [true, false])
        XCTAssertEqual(snap.runners.map(\.ghOnline), [true, false])
        XCTAssertEqual(LiveBackend.runnerID(facts("alpha"), duplicates: []), "mini", "a unique name is left as it is")
    }
}

final class SnapshotParserTests: XCTestCase {
    func testParseVM() {
        let out = """
        cpu  200 0 200 1400 200 0 0 0 0 0
        ---
        MemTotal:        8388608 kB
        MemAvailable:    3145728 kB
        ---
        1000
        H|colima
        R|/home/u/actions-runner-gadgets|colima-app-ci|https://github.com/example-org/gadgets|1|940
        R|/home/u/actions-runner|colima-db-ci|https://github.com/example-org/widgets|0|none

        """
        let prev = ProcParser.cpuTimes(fromStatLine: "cpu  100 0 100 700 100 0 0 0 0 0")
        let (snap, _) = SnapshotParser.parseVM(out, prevCPU: prev)!
        XCTAssertEqual(snap.cpuPercent, 20, accuracy: 0.01)
        XCTAssertEqual(snap.memUsedGB, 5, accuracy: 0.001)
        XCTAssertEqual(snap.hostname, "colima")
        XCTAssertEqual(snap.runners.map(\.name), ["colima-app-ci", "colima-db-ci"])
        XCTAssertEqual(snap.runners[0].lastOutputAt!.timeIntervalSinceNow, -60, accuracy: 2)
        XCTAssertNil(snap.runners[1].lastOutputAt); XCTAssertFalse(snap.runners[1].listenerRunning)
        XCTAssertNil(SnapshotParser.ownerRepo(fromURL: "https://github.com/a;b/c"))
    }
    func testParseNative() {
        let out = """
        H|mac-mini.local
        D|2000
        N|10|17179869184
        C|45.5
        M|8589934592
        R|/Users/u/actions-runner|mini-native|https://github.com/example-org/vault|1|1990

        """
        let s = SnapshotParser.parseNative(out)!
        XCTAssertEqual(s.cpus, 10); XCTAssertEqual(s.memTotalGB!, 16, accuracy: 0.001)
        XCTAssertEqual(s.memUsedGB, 8, accuracy: 0.001); XCTAssertEqual(s.cpuPercent, 45.5, accuracy: 0.01)
        XCTAssertEqual(s.runners.first?.repo, "vault")
        XCTAssertNil(SnapshotParser.parseNative("NONE\n"))
        XCTAssertEqual(SnapshotParser.shortName("mac-mini.local"), "mac-mini")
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

final class SSHArgumentTests: XCTestCase {
    /// One connection per Mac is kept open and shared, so a poll does not pay a new handshake for every command.
    func testCommandsShareOneConnectionPerMac() {
        let args = HostService.sshArguments(target: "me@mini.local", command: "true")
        XCTAssertEqual(Array(args.suffix(3)), ["--", "me@mini.local", "true"])
        for option in ["BatchMode=yes", "ConnectTimeout=5", "ControlMaster=auto", "ControlPersist=120", "ControlPath=~/.ssh/hangar-%C",
                       "ServerAliveInterval=5", "ServerAliveCountMax=2"] {
            XCTAssertTrue(args.contains(option), option)
        }
    }
    /// macOS refuses a socket path of 104 bytes or more; %C is 40 characters.
    func testTheSocketPathFitsForALongUserName() {
        let path = "/Users/" + String(repeating: "u", count: 32) + "/.ssh/hangar-" + String(repeating: "c", count: 40)
        XCTAssertLessThan(path.utf8.count, 104)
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

final class StallCPUTests: XCTestCase {
    let now = Date()
    func obs(silent: TimeInterval, cpuSupported: Bool) -> RunnerObservation {
        let job = ActiveJob(id: 1, repo: "r", workflow: "w", runNumber: 1, branch: "main", totalSteps: 9, currentStep: 4,
                            startedAt: now - 3000, lastOutputAt: now - silent)
        return RunnerObservation(id: "a", arch: .arm64, cpus: 4, memoryGB: 8, vmRunning: true, ghOnline: true, busy: true,
                                 job: job, cpuPercent: 10, memUsedGB: 1, lastJobEndedAt: nil, cpuSupported: cpuSupported)
    }
    func state(_ o: RunnerObservation, avg: Double?) -> RunnerState {
        StateRules.derive(o, intent: .init(), failureSeenAt: nil, now: now, stallThreshold: 600, runnerCPUAvg: avg)
    }
    func testSilentButBusyStaysRunning() { XCTAssertEqual(state(obs(silent: 900, cpuSupported: true), avg: 80), .running) }
    func testSilentAndIdleStalls() { XCTAssertEqual(state(obs(silent: 900, cpuSupported: true), avg: 1), .stalled) }
    func testNotSilentNeverStalls() { XCTAssertEqual(state(obs(silent: 60, cpuSupported: true), avg: 0), .running) }
    func testCPUReadableButNoSamplesYetWaits() { XCTAssertEqual(state(obs(silent: 900, cpuSupported: true), avg: nil), .running) }
    func testCPUUnreadableFallsBackToSilence() { XCTAssertEqual(state(obs(silent: 900, cpuSupported: false), avg: nil), .stalled) }
    func testBoundary() {
        XCTAssertEqual(state(obs(silent: 900, cpuSupported: true), avg: 4.99), .stalled)
        XCTAssertEqual(state(obs(silent: 900, cpuSupported: true), avg: 5.0), .running)
    }
    func testAverageNeedsTwoSamples() {
        XCTAssertNil(MonitorStore.average([3], minimum: 2))
        XCTAssertEqual(MonitorStore.average([2, 4, 6], minimum: 2)!, 4, accuracy: 0.001)
    }
}

final class RunnerCPUTests: XCTestCase {
    func testRate() {
        let t0 = Date()
        XCTAssertNil(CPURate.percent(prev: nil, now: (10, t0)))
        XCTAssertEqual(CPURate.percent(prev: (10, t0), now: (25, t0 + 30))!, 50, accuracy: 0.001)
        XCTAssertNil(CPURate.percent(prev: (25, t0), now: (10, t0 + 30)))          // counter fell: processes exited
        XCTAssertNil(CPURate.percent(prev: (10, t0), now: (11, t0 + 0.2)))         // too little time elapsed
    }
    func testRunnerLineCarriesCPUSeconds() {
        let out = """
        H|vm
        D|2000
        R|/h/actions-runner|n1|https://github.com/o/r|1|1990|102.50
        R|/h/actions-runner-2|n2|https://github.com/o/r|0|none|none
        """
        let s = SnapshotParser.parseNative(out)!
        XCTAssertEqual(s.runners[0].cpuSeconds!, 102.5, accuracy: 0.001)
        XCTAssertNil(s.runners[1].cpuSeconds)
    }
    /// Runs the real awk program the probe sends, on both ps time formats.
    func testProcessTreeSumWithTheProbeAwk() throws {
        let ps = """
          1     0 5
        100     1 0:02.50
        101   100 1:30.00
        102   101 7
        200     1 99
        300   200 4
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/awk")
        p.arguments = ["-v", "root=100", HostService.treeAwk]
        let i = Pipe(), o = Pipe()
        p.standardInput = i; p.standardOutput = o
        try p.run()
        i.fileHandleForWriting.write(Data(ps.utf8)); try i.fileHandleForWriting.close()
        let out = String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        XCTAssertEqual(Double(out)!, 99.5, accuracy: 0.01)     // 2.5 + 90 + 7; the unrelated tree is excluded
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
    func json(_ s: String) -> Any { try! JSONSerialization.jsonObject(with: Data(s.utf8)) }

    func testParsesStepNamesAndJobLink() {
        let run = GitHubService.Run(id: 9, name: "CI", number: 5, branch: "main", status: "completed", conclusion: "failure", updatedAt: Date())
        let jobs = GitHubService.parseJobs(json(#"""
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

final class TokenExpiryTests: XCTestCase {
    let utc = TimeZone(identifier: "UTC")!
    func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0, _ s: Int = 0) -> Date {
        var c = Calendar(identifier: .gregorian); c.timeZone = utc
        return c.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: mi, second: s))!
    }
    func testParsesTheReportedFormatsLeniently() {
        let want = date(2027, 1, 12, 14, 14, 1)
        XCTAssertEqual(TokenExpiry.parse("2027-01-12 14:14:01 UTC"), want)
        XCTAssertEqual(TokenExpiry.parse("2027-01-12 14:14:01 GMT"), want)
        XCTAssertEqual(TokenExpiry.parse("2027-01-12 14:14:01 +0000"), want)
        XCTAssertEqual(TokenExpiry.parse("2027-01-12T14:14:01Z"), want)
        XCTAssertEqual(TokenExpiry.parse(" 2027-01-12 "), date(2027, 1, 12))
        XCTAssertNil(TokenExpiry.parse("never")); XCTAssertNil(TokenExpiry.parse(""))
    }
    func testWarningWindow() {
        let exp = date(2027, 1, 12)
        XCTAssertNil(TokenExpiry.warning(expiry: nil, now: date(2026, 12, 1)))
        XCTAssertNil(TokenExpiry.warning(expiry: exp, now: date(2026, 12, 1)))                         // 42 days out
        XCTAssertNil(TokenExpiry.warning(expiry: exp, now: date(2026, 12, 28)))                        // 15 days out
        XCTAssertEqual(TokenExpiry.warning(expiry: exp, now: date(2026, 12, 29)), "The GitHub token expires in 14 days")   // edge: shown
        XCTAssertEqual(TokenExpiry.warning(expiry: exp, now: date(2026, 12, 30)), "The GitHub token expires in 13 days")
        XCTAssertEqual(TokenExpiry.warning(expiry: exp, now: date(2027, 1, 3)), "The GitHub token expires in 9 days")
        XCTAssertEqual(TokenExpiry.warning(expiry: exp, now: date(2027, 1, 11, 20)), "The GitHub token expires within a day")
        XCTAssertEqual(TokenExpiry.warning(expiry: exp, now: date(2027, 1, 13)), "The GitHub token has expired")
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

final class RateLimitTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 2_000_000)
    func testRetryAfterWinsAndResetEpochWorks() {
        XCTAssertEqual(RateLimit.delay(retryAfter: "30", resetEpoch: "9999999999", now: now), 30)
        XCTAssertEqual(RateLimit.delay(retryAfter: nil, resetEpoch: "\(Int(now.timeIntervalSince1970) + 120)", now: now), 120)
        XCTAssertNil(RateLimit.delay(retryAfter: nil, resetEpoch: nil, now: now))
        XCTAssertNil(RateLimit.delay(retryAfter: "soon", resetEpoch: nil, now: now))
    }
    func testDelayIsCappedAndNeverNegative() {
        XCTAssertEqual(RateLimit.delay(retryAfter: "99999", resetEpoch: nil, now: now), 900)
        XCTAssertEqual(RateLimit.delay(retryAfter: nil, resetEpoch: "\(Int(now.timeIntervalSince1970) - 50)", now: now), 1)
    }
    func testOnlyBriefNetworkErrorsAreRetried() {
        XCTAssertTrue(RateLimit.isTransient(URLError(.timedOut)))
        XCTAssertTrue(RateLimit.isTransient(URLError(.networkConnectionLost)))
        XCTAssertFalse(RateLimit.isTransient(URLError(.badURL)))
        XCTAssertFalse(RateLimit.isTransient(GitHubError.unauthorized))
    }
    func testMessageNamesTheTime() {
        let msg = GitHubError.rateLimited(until: now).errorDescription!
        XCTAssertTrue(msg.hasPrefix("GitHub rate limit: next poll at "))
        XCTAssertEqual(GitHubError.rateLimited(until: nil).errorDescription, "GitHub rate limit reached")
    }
}

final class ConnectionReportTests: XCTestCase {
    func testHostLines() {
        XCTAssertTrue(ConnectionReport.host("mac-mini", error: nil, runners: 3).ok)
        XCTAssertEqual(ConnectionReport.host("mac-mini", error: nil, runners: 1).text, "mac-mini: reachable, 1 runner found.")
        XCTAssertTrue(ConnectionReport.host("mac-mini", error: nil, runners: 0).ok)
        XCTAssertEqual(ConnectionReport.host("mac-mini", error: nil, runners: 0).text, "mac-mini: reachable, no permanent runners.")
        let down = ConnectionReport.host("mac-mini", error: "timed out", runners: 0)
        XCTAssertFalse(down.ok); XCTAssertTrue(down.text.contains("SSH key login"))
    }
    func testRepoLinesNameWhatToFix() {
        XCTAssertTrue(ConnectionReport.repo("widgets", error: nil).ok)
        XCTAssertTrue(ConnectionReport.repo("widgets", error: GitHubError.http(403)).text.contains("Administration: read"))
        XCTAssertTrue(ConnectionReport.repo("widgets", error: GitHubError.http(404)).text.contains("not found"))
        XCTAssertTrue(ConnectionReport.repo("widgets", error: GitHubError.unauthorized).text.contains("rejected"))
        XCTAssertTrue(ConnectionReport.repo("widgets", error: GitHubError.rateLimited(until: nil)).text.contains("rate limit"))
    }
    func testAllOKAndNoSecretsInAnyLine() {
        var r = ConnectionReport(lines: [ConnectionReport.host("a", error: nil, runners: 1), ConnectionReport.repo("w", error: nil)])
        XCTAssertTrue(r.allOK)
        r.lines.append(ConnectionReport.noToken)
        XCTAssertFalse(r.allOK)
        XCTAssertFalse(ConnectionReport().allOK)
        let all = (r.lines.map(\.text) + [ConnectionReport.repo("w", error: GitHubError.unauthorized).text]).joined()
        for bad in ["ghp_", "github_pat_", "Bearer"] { XCTAssertFalse(all.contains(bad)) }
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

final class DiskRuleTests: XCTestCase {
    func testWarnsBelowTenGBOrAtNinetyPercent() {
        XCTAssertNil(DiskRule.warning(freeKB: 47_000_000, usedPct: 76))
        XCTAssertEqual(DiskRule.warning(freeKB: 3_832_728, usedPct: 81), "Disk low: 3.7 GB free")
        XCTAssertEqual(DiskRule.warning(freeKB: 50_000_000, usedPct: 90), "Disk 90% full")
        XCTAssertNil(DiskRule.warning(freeKB: 50_000_000, usedPct: 89))
        XCTAssertNotNil(DiskRule.warning(freeKB: 10_485_759, usedPct: 10))          // just under 10 GB
        XCTAssertNil(DiskRule.warning(freeKB: 10_485_760, usedPct: 10))             // exactly 10 GB is fine
        XCTAssertNil(DiskRule.warning(freeKB: nil, usedPct: 99))                    // unknown: say nothing
    }
    func testVMDiskIsNamedAsTheVMDisk() {
        XCTAssertEqual(DiskRule.warning(freeKB: 8_900_000, usedPct: 54, vm: true), "VM disk low: 8.5 GB free")
        XCTAssertEqual(DiskRule.warning(freeKB: 50_000_000, usedPct: 92, vm: true), "VM disk 92% full")
    }
    func testRunnersSharingADiskShowItsWarningOnlyOnce() async {
        func obs(_ id: String, host: String, free: Int) -> RunnerObservation {
            RunnerObservation(id: id, arch: .arm64, cpus: 2, memoryGB: 4, vmRunning: true, ghOnline: true, busy: false, host: host,
                              job: nil, cpuPercent: 1, memUsedGB: 1, lastJobEndedAt: nil, diskFreeKB: free, diskUsedPct: 54)
        }
        let snap = BackendSnapshot(runners: [obs("a", host: "box", free: 8_900_000), obs("b", host: "box", free: 8_900_000),
                                             obs("c", host: "other", free: 8_900_000)], queue: [])
        let s = await MainActor.run { () -> MonitorStore in let s = MonitorStore(backend: FakeBackend([.success(snap)])); s.recordHistory = false; return s }
        await s.refresh()
        let notes = await s.runners.sorted { $0.id < $1.id }.map { $0.notes.map(\.text) }
        XCTAssertEqual(notes[0], ["VM disk low: 8.5 GB free"])
        XCTAssertEqual(notes[1], [])                                           // same host, same figures
        XCTAssertEqual(notes[2], ["VM disk low: 8.5 GB free"])                  // a different host is its own disk
    }
    func testProbeLineCarriesDiskAndVersion() {
        let out = """
        H|vm
        D|2000
        R|/h/actions-runner|r1|https://github.com/o/r|1|1990|12.00|3832728|81|2.337.0
        R|/h/actions-runner-2|r2|https://github.com/o/r|0|none|none|||
        """
        let s = SnapshotParser.parseNative(out)!
        XCTAssertEqual(s.runners[0].diskFreeKB, 3_832_728); XCTAssertEqual(s.runners[0].diskUsedPct, 81)
        XCTAssertEqual(s.runners[0].version, "2.337.0")
        XCTAssertNil(s.runners[1].diskFreeKB); XCTAssertNil(s.runners[1].version)
    }
    func testNotesShowDiskFirstAndCapAtTwoOnTheCard() {
        var r = Runner(id: "a", arch: .arm64, cpus: 1, memoryGB: 1, state: .idle)
        r.diskFreeKB = 1_000_000; r.diskUsedPct = 95; r.failStreak = 4; r.longRunFactor = 2.4
        XCTAssertEqual(r.notes.map(\.text), ["Disk low: 1.0 GB free", "Failed 4 times in a row here", "Running 2.4x longer than usual"])
    }
}

final class VersionCheckTests: XCTestCase {
    func testParsesTagsAndCompares() {
        XCTAssertEqual(VersionCheck.parse("v2.338.0"), [2, 338, 0]); XCTAssertEqual(VersionCheck.parse("2.337.0"), [2, 337, 0])
        XCTAssertNil(VersionCheck.parse("latest")); XCTAssertNil(VersionCheck.parse(""))
        XCTAssertTrue(VersionCheck.isBehind(current: "2.337.0", latest: "v2.338.0"))
        XCTAssertTrue(VersionCheck.isBehind(current: "2.9.0", latest: "2.10.0"))              // numeric, not text, order
        XCTAssertFalse(VersionCheck.isBehind(current: "2.338.0", latest: "2.338.0"))
        XCTAssertFalse(VersionCheck.isBehind(current: "2.339.0", latest: "2.338.0"))
        XCTAssertFalse(VersionCheck.isBehind(current: "garbage", latest: "2.338.0"))
    }
    func testUpdateNoteIsMutedNotUrgent() {
        var r = Runner(id: "a", arch: .arm64, cpus: 1, memoryGB: 1, state: .idle)
        r.version = "2.337.0"; r.latestVersion = "2.338.0"
        XCTAssertEqual(r.notes, [Runner.Note(text: "Runner update available: 2.338.0", urgent: false, help: "GitHub Actions runner 2.337.0 is installed; 2.338.0 is the latest release")])
        r.version = "2.338.0"; XCTAssertTrue(r.notes.isEmpty)
    }
    func testRunnerUpdateIsQuietForTwoWeeksThenOverdue() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var r = Runner(id: "a", arch: .arm64, cpus: 1, memoryGB: 1, state: .idle)
        r.version = "2.337.0"; r.latestVersion = "2.338.0"
        r.latestPublished = now.addingTimeInterval(-10 * 86400)
        XCTAssertTrue(r.notes(now: now).isEmpty)                                    // still within the time a runner takes to update itself
        r.latestPublished = now.addingTimeInterval(-15 * 86400)
        XCTAssertEqual(r.notes(now: now).map(\.text), ["Runner update overdue: 2.338.0"])
        XCTAssertTrue(r.notes(now: now)[0].urgent)
        r.version = "2.338.0"; XCTAssertTrue(r.notes(now: now).isEmpty)             // caught up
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

// MARK: - Live-path tests: recorded (anonymised) GitHub responses through the real client, and the poll loop with a fake backend

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Reply { var status = 200; var headers: [String: String] = [:]; var body = "{}" }
    nonisolated(unsafe) static var replies: [String: Reply] = [:]          // "path?query" -> reply
    nonisolated(unsafe) static var seen: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.seen.append(request)
        let url = request.url!
        let key = url.path + (url.query.map { "?" + $0 } ?? "")
        let r = Self.replies[key] ?? Reply(status: 404, body: #"{"message":"Not Found"}"#)
        let resp = HTTPURLResponse(url: url, statusCode: r.status, httpVersion: "HTTP/1.1", headerFields: r.headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(r.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: c)
    }
}

final class GitHubClientTests: XCTestCase {
    override func setUp() { StubURLProtocol.replies = [:]; StubURLProtocol.seen = [] }

    func testRunnersAndJobsThroughTheRealClient() async throws {
        StubURLProtocol.replies["/repos/example-org/widgets/actions/runners?per_page=100"] = .init(
            headers: ["GitHub-Authentication-Token-Expiration": "2027-01-12 14:14:01 UTC"],
            body: #"{"total_count":2,"runners":[{"name":"runner-a","status":"online","busy":true,"labels":[{"name":"self-hosted"},{"name":"ARM64"}]},{"name":"runner-b","status":"offline","busy":false,"labels":[{"name":"self-hosted"},{"name":"macbook-standby"}]}]}"#)
        StubURLProtocol.replies["/repos/example-org/widgets/actions/runs?per_page=20"] = .init(
            body: #"{"workflow_runs":[{"id":7,"name":"CI","run_number":12,"head_branch":"main","status":"in_progress","updated_at":"2026-10-14T10:00:00Z"},{"id":6,"name":"CI","run_number":11,"head_branch":"main","status":"completed","conclusion":"success","updated_at":"2026-10-14T09:00:00Z"}]}"#)
        StubURLProtocol.replies["/repos/example-org/widgets/actions/runs?status=queued&per_page=100"] = .init(body: #"{"workflow_runs":[]}"#)
        StubURLProtocol.replies["/repos/example-org/widgets/actions/runs?status=in_progress&per_page=100"] = .init(body: #"{"workflow_runs":[]}"#)
        StubURLProtocol.replies["/repos/example-org/widgets/actions/runs/7/jobs?per_page=100"] = .init(
            body: #"{"jobs":[{"id":70,"name":"unit","status":"in_progress","labels":["self-hosted","ARM64"],"runner_name":"runner-a","created_at":"2026-10-14T09:50:00Z","started_at":"2026-10-14T09:51:00Z","html_url":"https://github.com/example-org/widgets/actions/runs/7/job/70","steps":[{"number":1,"name":"Checkout","status":"completed","conclusion":"success"},{"number":2,"name":"Test","status":"in_progress"}]}]}"#)
        let gh = GitHubService(session: StubURLProtocol.session())

        let runners = try await gh.runners(owner: "example-org", repo: "widgets", token: "test-token")
        XCTAssertEqual(runners.map(\.name), ["runner-a", "runner-b"])
        XCTAssertTrue(runners[1].isStandby); XCTAssertTrue(runners[0].busy)

        let jobs = try await gh.jobs(owner: "example-org", repo: "widgets", token: "test-token", now: Date(timeIntervalSince1970: 1_792_000_000))
        XCTAssertEqual(jobs.count, 1)                                  // the completed success run is not fetched
        XCTAssertEqual(jobs[0].steps.map(\.name), ["Checkout", "Test"])
        XCTAssertEqual(GitHubLink.safe(jobs[0].htmlURL)?.host, "github.com")

        let exp = await gh.tokenExpiry()
        XCTAssertNotNil(exp)
        // The token goes only in the Authorization header, never in the URL.
        XCTAssertTrue(StubURLProtocol.seen.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer test-token" })
        XCTAssertTrue(StubURLProtocol.seen.allSatisfy { !($0.url!.absoluteString.contains("test-token")) })
        XCTAssertTrue(StubURLProtocol.seen.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalCacheData })
        let outcomes = await gh.outcomes(owner: "example-org", repo: "widgets")
        XCTAssertEqual(outcomes, [6: true])
    }

    func testStatusCodesMapToHelpfulErrors() async {
        let gh = GitHubService(session: StubURLProtocol.session())
        let path = "/repos/example-org/widgets/actions/runners?per_page=100"
        for (status, expect) in [(401, "rejected"), (403, "permission"), (404, "not found")] {
            StubURLProtocol.replies[path] = .init(status: status, body: "{}")
            do { _ = try await gh.runners(owner: "example-org", repo: "widgets", token: "t"); XCTFail("expected an error") }
            catch { XCTAssertTrue(((error as? LocalizedError)?.errorDescription ?? "").lowercased().contains(expect), "status \(status)") }
        }
    }

    func testRateLimitCarriesTheWaitFromTheHeaders() async {
        let gh = GitHubService(session: StubURLProtocol.session())
        let reset = Int(Date().timeIntervalSince1970) + 120
        StubURLProtocol.replies["/repos/example-org/widgets/actions/runners?per_page=100"] = .init(
            status: 403, headers: ["x-ratelimit-remaining": "0", "x-ratelimit-reset": "\(reset)"], body: "{}")
        do { _ = try await gh.runners(owner: "example-org", repo: "widgets", token: "t"); XCTFail("expected a rate limit") }
        catch GitHubError.rateLimited(let until) {
            let wait = until!.timeIntervalSinceNow
            XCTAssertTrue(wait > 100 && wait <= 121, "wait was \(wait)")
        } catch { XCTFail("wrong error \(error)") }
    }

    func testAFailedReleaseLookupIsNotRetriedForAQuarterOfAnHour() async {
        let gh = GitHubService(session: StubURLProtocol.session())          // no replies: every request is a 404
        let start = Date(timeIntervalSince1970: 1_792_000_000)
        for t in [0, 15, 899, 900] {
            _ = await gh.latestRunnerRelease(now: start.addingTimeInterval(TimeInterval(t)))
            _ = await gh.latestAppRelease(now: start.addingTimeInterval(TimeInterval(t)))
        }
        XCTAssertEqual(StubURLProtocol.seen.count, 4)                        // at 0 s and at 900 s only
    }

    func testLatestRunnerVersionIsCachedAndSendsNoToken() async {
        StubURLProtocol.replies["/repos/actions/runner/releases/latest"] = .init(body: #"{"tag_name":"v2.338.0","published_at":"2026-10-06T13:55:11Z"}"#)
        let gh = GitHubService(session: StubURLProtocol.session())
        let a = await gh.latestRunnerRelease()?.version, b = await gh.latestRunnerRelease()?.version
        XCTAssertEqual(a, "2.338.0"); XCTAssertEqual(b, "2.338.0")
        let rel = await gh.latestRunnerRelease()
        XCTAssertEqual(rel?.published, ISO8601DateFormatter().date(from: "2026-10-06T13:55:11Z"))
        XCTAssertEqual(StubURLProtocol.seen.count, 1)                       // second call served from the cache
        XCTAssertNil(StubURLProtocol.seen[0].value(forHTTPHeaderField: "Authorization"))
    }

    func testAnUnreadableLatestVersionIsIgnored() async {
        StubURLProtocol.replies["/repos/actions/runner/releases/latest"] = .init(body: #"{"tag_name":"nightly"}"#)
        let v = await GitHubService(session: StubURLProtocol.session()).latestRunnerRelease()
        XCTAssertNil(v)
    }

    private func runsBody(_ runs: [(id: Int, updated: String)]) -> String {
        let items = runs.map { #"{"id":\#($0.id),"name":"CI","run_number":\#($0.id),"head_branch":"b","status":"queued","updated_at":"\#($0.updated)"}"# }
        return #"{"workflow_runs":[\#(items.joined(separator: ","))]}"#
    }

    /// People know a pull request by its number, not by the CI run's.
    func testARunForAPullRequestIsNamedByItsNumber() {
        func parsed(_ extra: String) -> GitHubService.Run? {
            let json = #"{"workflow_runs":[{"id":1,"name":"CI","run_number":4402,"head_branch":"b","status":"queued"\#(extra)}]}"#
            return GitHubService.parseRuns(try! JSONSerialization.jsonObject(with: Data(json.utf8))).first
        }
        XCTAssertEqual(parsed(#","event":"pull_request","pull_requests":[{"number":3158}]"#)?.prNumber, 3158)
        XCTAssertNil(parsed(#","event":"pull_request","pull_requests":[]"#)?.prNumber, "GitHub lists none for a fork")
        XCTAssertNil(parsed(#","event":"push","pull_requests":[{"number":3158}]"#)?.prNumber, "a push is not that pull request's run")
        var job = QueuedJob(id: 1, repo: "app", workflow: "CI", branch: "b", runNumber: 4402, arch: .arm64, queuedAt: Date(), labels: [])
        XCTAssertEqual(job.numberLabel, "#4402")
        job.prNumber = 3158
        XCTAssertEqual(job.numberLabel, "PR 3158")
    }

    func testAQueuedRunIsReadOnceUntilItChanges() async throws {
        let base = "/repos/example-org/widgets/actions/runs"
        StubURLProtocol.replies[base + "?per_page=20"] = .init(body: runsBody([(9, "2026-10-14T10:00:00Z")]))
        StubURLProtocol.replies[base + "?status=queued&per_page=100"] = .init(body: runsBody([(9, "2026-10-14T10:00:00Z")]))
        StubURLProtocol.replies[base + "?status=in_progress&per_page=100"] = .init(body: #"{"workflow_runs":[]}"#)
        StubURLProtocol.replies[base + "/9/jobs?per_page=100"] = .init(body: #"{"jobs":[]}"#)       // queued by GitHub with no jobs
        let gh = GitHubService(session: StubURLProtocol.session())
        func jobCalls() -> Int { StubURLProtocol.seen.filter { $0.url!.path.hasSuffix("/9/jobs") }.count }
        _ = try await gh.jobs(owner: "example-org", repo: "widgets", token: "t")
        _ = try await gh.jobs(owner: "example-org", repo: "widgets", token: "t")
        XCTAssertEqual(jobCalls(), 1, "an unchanged queued run is not asked for again")
        StubURLProtocol.replies[base + "?per_page=20"] = .init(body: runsBody([(9, "2026-10-14T10:05:00Z")]))
        StubURLProtocol.replies[base + "?status=queued&per_page=100"] = .init(body: runsBody([(9, "2026-10-14T10:05:00Z")]))
        _ = try await gh.jobs(owner: "example-org", repo: "widgets", token: "t")
        XCTAssertEqual(jobCalls(), 2, "a changed run is read again")
    }

    /// GitHub can leave a run "queued", with the same `updated_at`, while one of its jobs runs.
    func testABusyRunnerWithNoJobMakesCachedQueuedRunsBeReadAgain() async throws {
        let base = "/repos/example-org/widgets/actions/runs"
        let runs = runsBody([(9, "2026-10-14T10:00:00Z"), (8, "2026-10-14T09:00:00Z")])
        StubURLProtocol.replies[base + "?per_page=20"] = .init(body: runs)
        StubURLProtocol.replies[base + "?status=queued&per_page=100"] = .init(body: runs)
        StubURLProtocol.replies[base + "?status=in_progress&per_page=100"] = .init(body: #"{"workflow_runs":[]}"#)
        func job(_ id: Int, _ rest: String) -> StubURLProtocol.Reply {
            .init(body: #"{"jobs":[{"id":\#(id),"name":"unit","labels":["self-hosted"],"created_at":"2026-10-14T08:00:00Z",\#(rest)}]}"#)
        }
        StubURLProtocol.replies[base + "/9/jobs?per_page=100"] = job(90, #""status":"queued""#)
        StubURLProtocol.replies[base + "/8/jobs?per_page=100"] = job(80, #""status":"queued""#)
        let gh = GitHubService(session: StubURLProtocol.session())
        func calls(_ run: Int) -> Int { StubURLProtocol.seen.filter { $0.url!.path.hasSuffix("/\(run)/jobs") }.count }
        _ = try await gh.jobs(owner: "example-org", repo: "widgets", token: "t")
        StubURLProtocol.replies[base + "/9/jobs?per_page=100"] = job(90, #""status":"in_progress","runner_name":"r1""#)
        var jobs = try await gh.jobs(owner: "example-org", repo: "widgets", token: "t", busy: ["r1"])
        XCTAssertEqual(jobs.first { $0.id == 90 }?.runnerName, "r1")
        XCTAssertEqual(jobs.map(\.id).sorted(), [80, 90])
        XCTAssertEqual(calls(8), 1, "reading stops once every busy runner has its job")
        StubURLProtocol.replies[base + "/9/jobs?per_page=100"] = job(90, #""status":"completed","runner_name":"r1""#)
        jobs = try await gh.jobs(owner: "example-org", repo: "widgets", token: "t")
        XCTAssertEqual(jobs.first { $0.id == 90 }?.status, "completed", "a queued run with a running job is not cached")
        XCTAssertEqual(calls(9), 3)
        XCTAssertEqual(calls(8), 1)
    }

    func testAnOldQueuedRunOutsideTheNewestTwentyIsStillSeen() async throws {
        let base = "/repos/example-org/widgets/actions/runs"
        StubURLProtocol.replies[base + "?per_page=20"] = .init(body: #"{"workflow_runs":[]}"#)
        StubURLProtocol.replies[base + "?status=queued&per_page=100"] = .init(body: runsBody([(3, "2026-10-14T08:00:00Z")]))
        StubURLProtocol.replies[base + "?status=in_progress&per_page=100"] = .init(body: #"{"workflow_runs":[]}"#)
        StubURLProtocol.replies[base + "/3/jobs?per_page=100"] = .init(
            body: #"{"jobs":[{"id":30,"name":"unit","status":"queued","labels":["self-hosted"],"created_at":"2026-10-14T08:00:00Z"}]}"#)
        let jobs = try await GitHubService(session: StubURLProtocol.session()).jobs(owner: "example-org", repo: "widgets", token: "t")
        XCTAssertEqual(jobs.map(\.id), [30])
    }

    /// A long-running job (a browser suite of half an hour) belongs to a run that a busy repo has pushed out of the newest twenty;
    /// without its own request the runner shows "Running a job" with no job name or progress.
    func testAnInProgressRunOutsideTheNewestTwentyIsStillSeen() async throws {
        let base = "/repos/example-org/widgets/actions/runs"
        StubURLProtocol.replies[base + "?per_page=20"] = .init(body: #"{"workflow_runs":[]}"#)
        StubURLProtocol.replies[base + "?status=queued&per_page=100"] = .init(body: #"{"workflow_runs":[]}"#)
        StubURLProtocol.replies[base + "?status=in_progress&per_page=100"] = .init(
            body: #"{"workflow_runs":[{"id":7,"name":"Browser tests","run_number":154,"head_branch":"docs/x","status":"in_progress","updated_at":"2026-10-14T08:00:00Z"}]}"#)
        StubURLProtocol.replies[base + "/7/jobs?per_page=100"] = .init(
            body: #"{"jobs":[{"id":70,"name":"Playwright","status":"in_progress","labels":["bidproof-stack"],"runner_name":"bidproof-stack-1795015470612973000","created_at":"2026-10-14T08:00:00Z","started_at":"2026-10-14T08:01:00Z","steps":[{"number":1,"status":"completed","conclusion":"success"},{"number":2,"status":"in_progress"}]}]}"#)
        let jobs = try await GitHubService(session: StubURLProtocol.session()).jobs(owner: "example-org", repo: "widgets", token: "t")
        XCTAssertEqual(jobs.map(\.id), [70])
        XCTAssertEqual(jobs.first?.runnerName, "bidproof-stack-1795015470612973000")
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

final class LocalNetworkTests: XCTestCase {
    func testWhichAddressesTheMacOSPermissionCovers() {
        for h in ["192.168.1.100", "10.0.0.5", "172.16.0.1", "172.31.255.1", "169.254.1.1", "mac-mini.local", "nas.home.arpa", "box.LAN"] {
            XCTAssertTrue(LocalNetwork.isLocalAddress(h), h)
        }
        for h in ["172.15.0.1", "172.32.0.1", "8.8.8.8", "build.example.com", "300.1.1.1", ""] {
            XCTAssertFalse(LocalNetwork.isLocalAddress(h), h)
        }
    }
    func testUserIsStrippedFromTheTarget() {
        XCTAssertEqual(LocalNetwork.hostName(fromTarget: "me@mac-mini.local"), "mac-mini.local")
        XCTAssertEqual(LocalNetwork.hostName(fromTarget: "192.168.1.100"), "192.168.1.100")
    }
    func testNoRouteToALocalHostPointsAtThePermission() {
        let p = LocalNetwork.explain(target: "192.168.1.100", reason: "ssh: connect to host 192.168.1.100 port 22: No route to host")
        XCTAssertTrue(p.needsLocalNetwork)
        XCTAssertTrue(p.message.contains("Local Network")); XCTAssertTrue(p.message.contains("192.168.1.100"))
    }
    func testOtherFailuresKeepTheirRealText() {
        let off = LocalNetwork.explain(target: "192.168.1.100", reason: "ssh: connect to host 192.168.1.100 port 22: Operation timed out")
        XCTAssertFalse(off.needsLocalNetwork); XCTAssertTrue(off.message.contains("Operation timed out"))
        let key = LocalNetwork.explain(target: "me@mac-mini.local", reason: "Permission denied (publickey)")
        XCTAssertFalse(key.needsLocalNetwork); XCTAssertTrue(key.message.contains("refused Hangar's SSH key"))
        let remote = LocalNetwork.explain(target: "build.example.com", reason: "No route to host")
        XCTAssertFalse(remote.needsLocalNetwork, "a public host is not governed by the Local Network permission")
        XCTAssertEqual(LocalNetwork.explain(target: "x", reason: "").message, "x unreachable")
    }
    func testARefusedKeySaysTheMacMayBeWaitingForItsDiskPassword() {
        let p = LocalNetwork.explain(target: "me@mac-mini.local", reason: "me@mac-mini.local: Permission denied (publickey,password).")
        XCTAssertFalse(p.needsLocalNetwork)
        XCTAssertEqual(p.message, "mac-mini.local refused Hangar's SSH key. If it has just restarted, it is waiting for its disk password: unlock it over SSH, then log in at its desktop.")
    }
    func testSettingsLinkIsTheSystemPane() {
        XCTAssertEqual(LocalNetwork.settingsURL.scheme, "x-apple.systempreferences")
        XCTAssertTrue(LocalNetwork.settingsURL.absoluteString.contains("Privacy_LocalNetwork"))
    }
    func testPrimingReturnsPromptlyEvenWhenNothingAnswers() async {
        let start = Date()
        await LocalNetwork.prime(target: "192.0.2.1", timeout: 1)         // documentation address: never answers
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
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

final class UpdateCheckTests: XCTestCase {
    let page = "https://github.com/rsutcliffe/Hangar/releases/tag/v0.1.3"
    func data(_ s: String) -> Data { Data(s.utf8) }

    func testParsesALatestRelease() {
        let r = GitHubService.parseAppRelease(data(#"{"tag_name":"v0.1.3","name":"Hangar 0.1.3: Test","html_url":"\#(page)","draft":false,"prerelease":false}"#))
        XCTAssertEqual(r?.version, "0.1.3"); XCTAssertEqual(r?.url.absoluteString, page)
    }
    func testRejectsDraftsPrereleasesBadTagsAndForeignLinks() {
        XCTAssertNil(GitHubService.parseAppRelease(data(#"{"tag_name":"v0.1.3","html_url":"\#(page)","draft":true}"#)))
        XCTAssertNil(GitHubService.parseAppRelease(data(#"{"tag_name":"v0.1.3","html_url":"\#(page)","prerelease":true}"#)))
        XCTAssertNil(GitHubService.parseAppRelease(data(#"{"tag_name":"nightly","html_url":"\#(page)"}"#)))
        XCTAssertNil(GitHubService.parseAppRelease(data(#"{"tag_name":"v0.1.3","html_url":"https://evil.example/x"}"#)))
        XCTAssertNil(GitHubService.parseAppRelease(data("not json")))
    }
    func testOnlyANewerReleaseIsOffered() {
        let r = AppRelease(version: "0.1.3", name: "", url: URL(string: page)!)
        XCTAssertEqual(AppInfo.update(current: "0.1.2", latest: r)?.version, "0.1.3")
        XCTAssertNil(AppInfo.update(current: "0.1.3", latest: r))
        XCTAssertNil(AppInfo.update(current: "0.2.0", latest: r))
        XCTAssertNil(AppInfo.update(current: "0.1.2", latest: nil))
        XCTAssertEqual(AppInfo.update(current: "0.1.9", latest: AppRelease(version: "0.1.10", name: "", url: URL(string: page)!))?.version, "0.1.10")
    }
    func testOnByDefaultAndSwitchedOffInSettings() {
        let d = UserDefaults(suiteName: "hangar-upd-\(UUID().uuidString)")!
        XCTAssertTrue(Config.load(d).checkUpdates)
        d.set(false, forKey: Config.Key.checkUpdates)
        XCTAssertFalse(Config.load(d).checkUpdates)
    }
    func testClientFetchesCachesAndSendsNoToken() async {
        StubURLProtocol.replies = [:]; StubURLProtocol.seen = []
        StubURLProtocol.replies["/repos/rsutcliffe/Hangar/releases/latest"] = .init(body: #"{"tag_name":"v0.1.3","html_url":"\#(page)"}"#)
        let gh = GitHubService(session: StubURLProtocol.session())
        let a = await gh.latestAppRelease(), b = await gh.latestAppRelease()
        XCTAssertEqual(a?.version, "0.1.3"); XCTAssertEqual(b, a)
        XCTAssertEqual(StubURLProtocol.seen.count, 1, "second call is served from the cache")
        XCTAssertNil(StubURLProtocol.seen[0].value(forHTTPHeaderField: "Authorization"))
    }

    func testOutputFromBeforeTheJobStartedDoesNotCountAsItsOutput() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let j = GHJob(id: 1, runId: 1, repo: "r", workflow: "W", runNumber: 1, branch: "main", status: "in_progress", conclusion: nil,
                      labels: [], runnerName: "a", createdAt: start, startedAt: start, completedAt: nil, steps: [])
        // The runner's newest log is the previous job's, written an hour before this one began.
        XCTAssertEqual(LiveBackend.activeJob(j, lastOutput: start.addingTimeInterval(-3600)).lastOutputAt, start)
        XCTAssertEqual(LiveBackend.activeJob(j, lastOutput: start.addingTimeInterval(90)).lastOutputAt, start.addingTimeInterval(90))
        XCTAssertEqual(LiveBackend.activeJob(j, lastOutput: nil).lastOutputAt, start)
    }

    func testFailureTimeShowsTheDateAndTime() {
        let d = Date(timeIntervalSince1970: 1_792_470_000)            // 2026-10-20 04:20 UTC
        let utc = TimeZone(identifier: "UTC")!, gb = Locale(identifier: "en_GB")
        XCTAssertEqual(Format.shortDateTime(d, locale: gb, timeZone: utc), "20 Oct at 04:20")
    }

    func testHostMemoryParsesSysctlOutput() {
        let m = HostMemory.parse("1\nvm.swapusage: total = 5120.00M  used = 4172.31M  free = 947.69M  (encrypted)\n17179869184\n")!
        XCTAssertEqual(m.pressureLevel, 1); XCTAssertEqual(m.swapTotalMB, 5120, accuracy: 0.01)
        XCTAssertEqual(m.swapUsedMB, 4172.31, accuracy: 0.01); XCTAssertEqual(m.ramGB, 16, accuracy: 0.001)
        XCTAssertEqual(HostMemory.parse("1\ntotal = 2.00G  used = 1.00G  free = 1.00G\n8589934592")?.swapTotalMB, 2048)
        XCTAssertNil(HostMemory.parse("")); XCTAssertNil(HostMemory.parse("x\ny\nz"))
        let withName = "1\ntotal = 1024.00M  used = 497.00M  free = 527.00M  (encrypted)\n17179869184\niMac.local\n"
        XCTAssertEqual(HostMemory.parseName(withName), "iMac.local"); XCTAssertEqual(SnapshotParser.shortName(HostMemory.parseName(withName)!), "iMac")
        XCTAssertNil(HostMemory.parseName("1\ntotal = 1.00M  used = 1.00M  free = 0.00M\n1024\n"))
    }
    func testMemoryRuleWarnsOnPressureOrMostlyFullSwap() {
        func m(_ level: Int, _ used: Double, _ total: Double) -> HostMemory { HostMemory(pressureLevel: level, swapUsedMB: used, swapTotalMB: total, ramGB: 16) }
        XCTAssertNil(MemoryRule.warning(nil))
        XCTAssertNil(MemoryRule.warning(m(1, 500, 5120)))                          // swap barely used
        XCTAssertNil(MemoryRule.warning(m(1, 1500, 2000)))                         // mostly full but small: nothing to worry about
        XCTAssertEqual(MemoryRule.warning(m(1, 4172, 5120))?.text, "Mac swap 81% full")
        XCTAssertEqual(MemoryRule.warning(m(2, 0, 0))?.text, "Mac memory pressure: high")
        XCTAssertEqual(MemoryRule.warning(m(4, 0, 0))?.text, "Mac memory pressure: critical")
    }
    func testOvercommitWarnsOnlyWhenVMsExceedMacRAM() {
        func m(_ committed: Double) -> HostMemory { HostMemory(pressureLevel: 1, swapUsedMB: 0, swapTotalMB: 2048, ramGB: 16, vmCommittedGB: committed) }
        XCTAssertNil(MemoryRule.overcommit(nil))
        XCTAssertNil(MemoryRule.overcommit(m(0)))                                  // unknown
        XCTAssertNil(MemoryRule.overcommit(m(16)))                                 // exactly the Mac's RAM
        XCTAssertEqual(MemoryRule.overcommit(m(24))?.text, "VMs promised 24 GB on a 16 GB Mac")
        XCTAssertNil(MemoryRule.warning(m(24)))                                    // not a "low on memory" notification
    }
    func testMemoryNoteShowsOnOneRunnerPerHostWhateverTheProbeOrder() async {
        func obs(_ id: String) -> RunnerObservation {
            RunnerObservation(id: id, arch: .arm64, cpus: 2, memoryGB: 4, vmRunning: true, ghOnline: true, busy: false, host: "box",
                              job: nil, cpuPercent: 1, memUsedGB: 1, lastJobEndedAt: nil,
                              hostMemory: HostMemory(pressureLevel: 2, swapUsedMB: 4000, swapTotalMB: 5000, ramGB: 16))
        }
        for order in [["b", "a", "c"], ["c", "a", "b"]] {
            let snap = BackendSnapshot(runners: order.map(obs), queue: [])
            let s = await MainActor.run { () -> MonitorStore in let s = MonitorStore(backend: FakeBackend([.success(snap)])); s.recordHistory = false; s.memorySustain = 0; return s }
            await s.refresh()
            let withNote = await s.runners.filter { !$0.notes.filter { $0.text.hasPrefix("Mac memory") }.isEmpty }.map(\.id)
            XCTAssertEqual(withNote, ["a"])
        }
    }

    func testFailureStreakLeavesTheMainWindowAnHourAfterTheLastFailure() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        XCTAssertEqual(StreakRule.shown(10, lastFailure: now.addingTimeInterval(-59 * 60), now: now), 10)
        XCTAssertEqual(StreakRule.shown(10, lastFailure: now.addingTimeInterval(-3600), now: now), 10)     // exactly an hour: still shown
        XCTAssertNil(StreakRule.shown(10, lastFailure: now.addingTimeInterval(-3601), now: now))
        XCTAssertNil(StreakRule.shown(10, lastFailure: nil, now: now))                                       // no recorded failure: not current
        XCTAssertNil(StreakRule.shown(nil, lastFailure: now, now: now))
        var log = FailureLog()
        func rec(_ id: Int, _ runner: String, _ ago: TimeInterval) -> FailureRecord {
            FailureRecord(jobID: id, runner: runner, repo: "r", workflow: "W", job: "j", stepName: nil, stepNumber: nil, at: now.addingTimeInterval(-ago), url: nil)
        }
        log.record(rec(1, "a", 7200), now: now); log.record(rec(2, "a", 600), now: now); log.record(rec(3, "b", 90_000), now: now)
        XCTAssertEqual(log.lastFailure(runner: "a"), now.addingTimeInterval(-600))
        XCTAssertNil(log.lastFailure(runner: "c"))
    }

    func testThrottleHoldsIdleRunnersOnlyWhileAnotherJobRunsUnderPressure() {
        func c(_ id: String, busy: Bool = false, held: Bool = false) -> ThrottleRule.Candidate { .init(id: id, busy: busy, canHold: !busy && !held, held: held) }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        // Pressure with one job running: the idle ones wait, the busy one is not touched.
        XCTAssertEqual(ThrottleRule.decide([c("a", busy: true), c("b"), c("c")], protect: true, underPressure: true, calmSince: nil, now: now).hold, ["b", "c"])
        // Switched off, or no pressure, or nothing running: nothing is held.
        XCTAssertTrue(ThrottleRule.decide([c("a", busy: true), c("b")], protect: false, underPressure: true, calmSince: nil, now: now).hold.isEmpty)
        XCTAssertTrue(ThrottleRule.decide([c("a", busy: true), c("b")], protect: true, underPressure: false, calmSince: now, now: now).hold.isEmpty)
        XCTAssertTrue(ThrottleRule.decide([c("a"), c("b")], protect: true, underPressure: true, calmSince: nil, now: now).hold.isEmpty)
    }
    func testThrottleReleasesAfterFiveCalmMinutesOrWhenNothingRuns() {
        func c(_ id: String, busy: Bool = false, held: Bool = false) -> ThrottleRule.Candidate { .init(id: id, busy: busy, canHold: false, held: held) }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let held = [c("a", busy: true), c("b", held: true)]
        XCTAssertTrue(ThrottleRule.decide(held, protect: true, underPressure: true, calmSince: nil, now: now).release.isEmpty)               // still pressured, job still running
        XCTAssertTrue(ThrottleRule.decide(held, protect: true, underPressure: false, calmSince: now.addingTimeInterval(-299), now: now).release.isEmpty)
        XCTAssertEqual(ThrottleRule.decide(held, protect: true, underPressure: false, calmSince: now.addingTimeInterval(-300), now: now).release, ["b"])
        XCTAssertEqual(ThrottleRule.decide([c("a"), c("b", held: true)], protect: true, underPressure: true, calmSince: nil, now: now).release, ["b"])   // nothing running: do not strand queued work
        XCTAssertEqual(ThrottleRule.decide(held, protect: false, underPressure: true, calmSince: nil, now: now).release, ["b"])                         // setting switched off
    }
    func testStoreHoldsAnIdleRunnerUnderPressureAndNeverTouchesABusyOne() async {
        // The test host shares the installed app's settings, so the user's own value is put back (or left absent).
        let was = UserDefaults.standard.object(forKey: Config.Key.protectJobs)
        UserDefaults.standard.set(true, forKey: Config.Key.protectJobs)
        defer { UserDefaults.standard.set(was, forKey: Config.Key.protectJobs) }      // setting nil removes the key
        func obs(_ id: String, busy: Bool) -> RunnerObservation {
            RunnerObservation(id: id, arch: .arm64, cpus: 2, memoryGB: 4, vmRunning: true, ghOnline: true, busy: busy, host: "box",
                              job: nil, cpuPercent: 1, memUsedGB: 1, lastJobEndedAt: nil,
                              hostMemory: HostMemory(pressureLevel: 2, swapUsedMB: 4000, swapTotalMB: 5000, ramGB: 16))
        }
        let snap = BackendSnapshot(runners: [obs("a", busy: true), obs("b", busy: false)], queue: [])
        let backend = FakeBackend([.success(snap)])
        let s = await MainActor.run { () -> MonitorStore in let s = MonitorStore(backend: backend); s.recordHistory = false; s.memorySustain = 0; return s }
        await s.refresh()
        let held = await s.runners.filter(\.held).map(\.id)
        XCTAssertEqual(held, ["b"])
    }

    func testARepeatOfTheSameFailingJobIsQuiet() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        func rec(_ id: Int, _ runner: String, _ job: String, _ ago: TimeInterval) -> FailureRecord {
            FailureRecord(jobID: id, runner: runner, repo: "r", workflow: "CI", job: job, stepName: nil, stepNumber: nil, at: now.addingTimeInterval(-ago), url: nil)
        }
        var log = FailureLog()
        XCTAssertFalse(log.isRepeat(rec(1, "a", "e2e", 0)))                              // the first failure still alerts
        log.record(rec(1, "a", "e2e", 3600), now: now)
        XCTAssertTrue(log.isRepeat(rec(2, "a", "e2e", 0)))                               // an hour later, same job: quiet
        XCTAssertTrue(log.isRepeat(rec(3, "b", "e2e", 0)))                               // on another runner too
        XCTAssertFalse(log.isRepeat(rec(4, "a", "unit", 0)))                             // a different job alerts
        log.record(rec(5, "a", "e2e", 4 * 3600 + 1), now: now)
        XCTAssertFalse(FailureLog().isRepeat(rec(6, "a", "e2e", 0)))
        var old = FailureLog(); old.record(rec(7, "a", "e2e", 4 * 3600), now: now)
        XCTAssertFalse(old.isRepeat(rec(8, "a", "e2e", 0)))                              // last failure 4h ago: the incident is over, alert again
        XCTAssertFalse(log.isRepeat(rec(1, "a", "e2e", 3600)))                           // a job is never a repeat of itself
    }

    func testNotifyGateCooldownBurstCapAndPersistence() throws {
        let t0 = Date(timeIntervalSince1970: 2_000_000_000)
        var g = NotifyGate()
        XCTAssertEqual(g.allow("a", cooldown: 3600, now: t0), .send)
        XCTAssertEqual(g.allow("a", cooldown: 3600, now: t0.addingTimeInterval(3599)), .suppressed)      // same thing, inside the cooldown
        XCTAssertEqual(g.allow("a", cooldown: 3600, now: t0.addingTimeInterval(3601)), .send)            // after it
        // Persisted: a reopened Hangar still knows what it said.
        var reopened = try JSONDecoder().decode(NotifyGate.self, from: JSONEncoder().encode(g))
        XCTAssertEqual(reopened.allow("a", cooldown: 3600, now: t0.addingTimeInterval(3700)), .suppressed)
        // Burst cap: four go out in ten minutes, the rest fold into one summary.
        var b = NotifyGate()
        for k in 0..<4 { XCTAssertEqual(b.allow("k\(k)", cooldown: 60, now: t0), .send) }
        XCTAssertEqual(b.allow("k4", cooldown: 60, now: t0), .burst(needsSummary: true))
        XCTAssertEqual(b.allow("k5", cooldown: 60, now: t0.addingTimeInterval(1)), .burst(needsSummary: false))
        XCTAssertEqual(b.allow("k6", cooldown: 60, now: t0.addingTimeInterval(601)), .send)               // the window has passed
        XCTAssertEqual(b.allow("k4", cooldown: 3600, now: t0.addingTimeInterval(700)), .suppressed)       // a folded alert is not repeated later
    }

    func testAShortMemoryWarningIsNotReportedUntilItHasLasted() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let warn = HostMemory(pressureLevel: 2, swapUsedMB: 100, swapTotalMB: 5000, ramGB: 16)
        XCTAssertEqual(MemoryRule.debounced(warn, since: nil, now: now)?.pressureLevel, 1)                                  // first sighting
        XCTAssertEqual(MemoryRule.debounced(warn, since: now.addingTimeInterval(-299), now: now)?.pressureLevel, 1)        // under 5 minutes
        XCTAssertEqual(MemoryRule.debounced(warn, since: now.addingTimeInterval(-300), now: now)?.pressureLevel, 2)        // sustained
        let ok = HostMemory(pressureLevel: 1, swapUsedMB: 100, swapTotalMB: 5000, ramGB: 16)
        XCTAssertEqual(MemoryRule.debounced(ok, since: now.addingTimeInterval(-3600), now: now), ok)
        XCTAssertNil(MemoryRule.debounced(nil, since: nil, now: now))
        // Through the store with the real five-minute rule: a first poll at level 2 says nothing yet.
        func obs(_ id: String) -> RunnerObservation {
            RunnerObservation(id: id, arch: .arm64, cpus: 2, memoryGB: 4, vmRunning: true, ghOnline: true, busy: false, host: "box",
                              job: nil, cpuPercent: 1, memUsedGB: 1, lastJobEndedAt: nil, hostMemory: warn)
        }
        let snap = BackendSnapshot(runners: [obs("a")], queue: [])
        let s = await MainActor.run { () -> MonitorStore in let s = MonitorStore(backend: FakeBackend([.success(snap)])); s.recordHistory = false; return s }
        await s.refresh()
        let notes = await s.runners.flatMap { $0.notes.map(\.text) }
        XCTAssertFalse(notes.contains { $0.hasPrefix("Mac memory") }, "\(notes)")
    }

    func testARepoTheTokenCannotReadIsAWarningNotAFailedPoll() {
        XCTAssertEqual(LiveBackend.repoWarning(repo: "BidProof", error: GitHubError.http(404)),
                       "BidProof: the token cannot read this repo (it needs Actions and Administration: read)")
        XCTAssertNotNil(LiveBackend.repoWarning(repo: "BidProof", error: GitHubError.http(403)))
        XCTAssertNil(LiveBackend.repoWarning(repo: "BidProof", error: GitHubError.unauthorized))           // a bad token hits every repo
        XCTAssertNil(LiveBackend.repoWarning(repo: "BidProof", error: GitHubError.rateLimited(until: nil)))
        XCTAssertNil(LiveBackend.repoWarning(repo: "BidProof", error: GitHubError.http(500)))
        XCTAssertNil(LiveBackend.repoWarning(repo: "BidProof", error: URLError(.notConnectedToInternet)))
    }
}

/// A job shorter than a poll is never seen running, so its success has to come from GitHub's job list.
final class ShortJobSuccessTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let key = JobHistory.key(repo: "gadgets", workflow: "CI", job: "CI status")

    func job(_ id: Int, _ conclusion: String, ago: TimeInterval, runner: String = "m4-web-ci") -> GHJob {
        let done = now.addingTimeInterval(-ago)
        return GHJob(id: id, runId: id, repo: "gadgets", workflow: "CI", runNumber: id, branch: "main", status: "completed", conclusion: conclusion,
                     labels: ["self-hosted"], runnerName: runner, createdAt: done.addingTimeInterval(-5), startedAt: done.addingTimeInterval(-4),
                     completedAt: done, steps: [], name: "CI status")
    }

    func succeededKeys(_ jobs: [GHJob]) -> [String] {
        let vm = LiveBackend.Machine(label: "mac-mini", info: VMInfo(running: true, arch: .arm64, cpus: 6, memoryGB: 12),
            snap: VMSnapshot(cpuPercent: 1, memUsedGB: 1, runners: [
                RunnerFacts(dir: "/h/a", name: "m4-web-ci", owner: "example-org", repo: "gadgets", listenerRunning: true, lastOutputAt: now)]),
            native: false, host: HostSpec("192.0.2.10"), profile: "default")
        let gh = [GHRunner(name: "m4-web-ci", online: true, busy: false, labels: [], repo: "gadgets")]
        return LiveBackend.assemble(machines: [vm], runners: gh, jobs: jobs, now: now).runners[0].succeededKeys
    }

    func testNewestCompletedJobSucceededGivesItsKey() {
        XCTAssertEqual(succeededKeys([job(1, "failure", ago: 3000), job(2, "success", ago: 600)]), [key])
    }
    func testSuccessOlderThanAFailureDoesNotClear() {
        XCTAssertEqual(succeededKeys([job(1, "success", ago: 3000), job(2, "failure", ago: 600)]), [])
    }
    func testRunningJobAndOtherRunnersAreIgnored() {
        var running = job(3, "success", ago: 10); running.status = "in_progress"; running.conclusion = nil; running.completedAt = nil
        XCTAssertEqual(succeededKeys([running]), [])
        XCTAssertEqual(succeededKeys([job(4, "success", ago: 10, runner: "other-runner")]), [])
    }
    func testClearStreakIsPerRunnerAndKey() {
        var h = JobHistory()
        for _ in 0..<3 { h.recordFailure(jobKey: key, runner: "a"); h.recordFailure(jobKey: key, runner: "b") }
        h.clearStreak(jobKey: key, runner: "a")
        XCTAssertNil(h.streak(runner: "a")); XCTAssertEqual(h.streak(runner: "b"), 3)
        h.clearStreak(jobKey: key, runner: "a")      // idempotent
        XCTAssertNil(h.streak(runner: "a"))
    }
}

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

final class RepoMemoryTests: XCTestCase {
    // GitHub ignores capital letters in owner and repo names: saved under two spellings, each of
    // its on-demand runners was read twice and shown twice.
    func testSavedSpellingsThatDifferOnlyInCapitalsAreOneRepo() {
        let merged = RepoMemory.merge(found: [], remembered: ["o/app", "o/APP", "O/APP"])
        XCTAssertEqual(RepoMemory.encode(merged), ["O/APP"], "one entry, the same one every time")
    }

    func testTheSpellingSeenInARunnerFolderWins() {
        let merged = RepoMemory.merge(found: [LiveBackend.RepoRef(owner: "o", repo: "app")], remembered: ["o/APP"])
        XCTAssertEqual(RepoMemory.encode(merged), ["o/app"])
    }

    func testARunnerFolderTakesTheChosenSpelling() {
        let found: Set = [LiveBackend.RepoRef(owner: "o", repo: "app"), LiveBackend.RepoRef(owner: "o", repo: "APP")]
        let repos = RepoMemory.merge(found: found, remembered: [])
        XCTAssertEqual(repos.count, 1)
        for ref in found { XCTAssertEqual(RepoMemory.spelled(ref, in: repos), repos.first) }
        let other = LiveBackend.RepoRef(owner: "o", repo: "other")
        XCTAssertEqual(RepoMemory.spelled(other, in: repos), other, "an unknown repo is left as it is")
    }

    func testWatchedRepoLinesSplitOnNewlinesAndCommas() {
        XCTAssertEqual(RepoMemory.lines("o/a\n o/b , o/c\n\n"), ["o/a", "o/b", "o/c"])
    }

    typealias Ref = LiveBackend.RepoRef

    func testAStoppedVmDoesNotMakeItsReposDisappear() {
        // The mini's runner VM is stopped when idle, so no runner folder names BidProof or HOCI; they must still be polled.
        let found: Set<Ref> = [Ref(owner: "o", repo: "TenantShield")]
        let merged = RepoMemory.merge(found: found, remembered: ["o/BidProof", "o/HOCI", "o/TenantShield"])
        XCTAssertEqual(merged, [Ref(owner: "o", repo: "TenantShield"), Ref(owner: "o", repo: "BidProof"), Ref(owner: "o", repo: "HOCI")])
    }

    func testAFoundRepoIsRememberedForNextTime() {
        let found: Set<Ref> = [Ref(owner: "o", repo: "b"), Ref(owner: "o", repo: "a")]
        XCTAssertEqual(RepoMemory.encode(found), ["o/a", "o/b"], "sorted, so it does not churn between polls")
    }

    func testOnlyBoringNamesAreRememberedBecauseTheyEndUpInURLs() {
        XCTAssertEqual(RepoMemory.parse("o/r-1_x.y"), Ref(owner: "o", repo: "r-1_x.y"))
        for bad in ["", "noslash", "a/b/c", "/b", "a/", "a/b c", "a/../b", "a/b?x=1", "a/b;rm"] {
            XCTAssertNil(RepoMemory.parse(bad), bad)
        }
        let merged = RepoMemory.merge(found: [], remembered: ["good/repo", "bad name/x", "also/bad;"])
        XCTAssertEqual(merged, [Ref(owner: "good", repo: "repo")])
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

final class ScreenSharingTests: XCTestCase {
    func testURLFromSSHTarget() {
        XCTAssertEqual(ScreenSharing.url(forTarget: "me@mac-mini.local")?.absoluteString, "vnc://me@mac-mini.local")
        XCTAssertEqual(ScreenSharing.url(forTarget: "mac-mini")?.absoluteString, "vnc://mac-mini")
        XCTAssertEqual(ScreenSharing.url(forTarget: "me@192.168.1.5")?.absoluteString, "vnc://me@192.168.1.5")
    }

    func testNoURLForThisMacOrAnUnsafeTarget() {
        for bad in ["local", "", "a@b@c", "@host", "me@", "-oProxyCommand=x", "host/path", "host:22", "host?x=1"] {
            XCTAssertNil(ScreenSharing.url(forTarget: bad), bad)
        }
    }

    func testMacsKeepSettingOrderAndUseProbedNames() {
        let macs = ScreenSharing.macs(hosts: ["local", "me@mac-mini.local", "me@192.168.1.5"], labels: ["me@192.168.1.5": "iMac"])
        XCTAssertEqual(macs.map(\.name), ["mac-mini", "iMac"])
        XCTAssertEqual(macs.map(\.url.absoluteString), ["vnc://me@mac-mini.local", "vnc://me@192.168.1.5"])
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

final class PollingSpeedTests: XCTestCase {
    override func setUp() { StubURLProtocol.replies = [:]; StubURLProtocol.seen = [] }
    private let path = "/repos/example-org/widgets/actions/runners?per_page=100"
    private func runner(_ name: String, total: Int) -> String {
        #"{"total_count":\#(total),"runners":[{"name":"\#(name)","status":"online","busy":false,"labels":[]}]}"#
    }

    func testAnUnchangedReplyIsAskedForByETagAndReused() async throws {
        StubURLProtocol.replies[path] = .init(headers: ["ETag": "W/\"a\""], body: runner("r1", total: 1))
        let gh = GitHubService(session: StubURLProtocol.session())
        _ = try await gh.runners(owner: "example-org", repo: "widgets", token: "t")
        StubURLProtocol.replies[path] = .init(status: 304, body: "")
        let again = try await gh.runners(owner: "example-org", repo: "widgets", token: "t")
        XCTAssertEqual(again.map(\.name), ["r1"])
        XCTAssertEqual(StubURLProtocol.seen.last?.value(forHTTPHeaderField: "If-None-Match"), "W/\"a\"")
    }

    func testRunnersPastTheFirstPageAreRead() async throws {
        StubURLProtocol.replies[path] = .init(body: runner("r1", total: 2))
        StubURLProtocol.replies[path + "&page=2"] = .init(body: runner("r2", total: 2))
        let found = try await GitHubService(session: StubURLProtocol.session()).runners(owner: "example-org", repo: "widgets", token: "t")
        XCTAssertEqual(found.map(\.name), ["r1", "r2"])
    }

    func testTheTwoOrchestratorFilesAreToldApart() {
        let both = HostService.splitFiles("{\"a\":1}\n\u{1E}{\"b\":2}\n")
        XCTAssertEqual(both.state, "{\"a\":1}\n"); XCTAssertEqual(both.config, "{\"b\":2}\n")
        XCTAssertNil(HostService.splitFiles("{}\u{1E}").config)
        XCTAssertNil(HostService.splitFiles(nil).state)
    }

    func testWorkDoneTogetherKeepsItsOrder() async {
        let out = await LiveBackend.together([30, 1, 10]) { ms -> Int in try? await Task.sleep(for: .milliseconds(ms)); return ms }
        XCTAssertEqual(out, [30, 1, 10])
    }
}

