import XCTest
import Security
@testable import Hangar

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
