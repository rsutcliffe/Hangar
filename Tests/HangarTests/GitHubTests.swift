import XCTest
import Security
@testable import Hangar

final class GitHubParseTests: XCTestCase {
    func json(_ s: String) -> Data { Data(s.utf8) }
    func testRunnersRunsJobsAndQueue() {
        let runners = try! GitHubService.parseRunners(json(#"{"runners":[{"name":"arm-01-x","status":"online","busy":true,"labels":[{"name":"self-hosted"},{"name":"ARM64"}]}]}"#))
        XCTAssertEqual(runners, [GHRunner(name: "arm-01-x", online: true, busy: true, labels: ["self-hosted", "ARM64"])])
        XCTAssertFalse(runners[0].isStandby)
        XCTAssertTrue(GHRunner(name: "x", online: true, busy: false, labels: ["self-hosted", "MacBook-Standby"]).isStandby)
        let runs = try! GitHubService.parseRuns(json(#"{"workflow_runs":[{"id":9,"name":"build","run_number":482,"head_branch":"main","status":"in_progress","updated_at":"2026-10-14T10:00:00Z"}]}"#))
        XCTAssertEqual(runs.first?.number, 482)
        let jobs = try! GitHubService.parseJobs(json(#"""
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
            return try! GitHubService.parseRuns(Data(json.utf8)).first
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
