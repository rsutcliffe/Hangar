import Foundation

enum GitHubError: Error, Equatable, LocalizedError {
    case noToken, unauthorized, rateLimited(until: Date?), http(Int), badURL

    var errorDescription: String? {
        switch self {
        case .noToken: "No GitHub token set"
        case .unauthorized: "GitHub rejected the token"
        case .rateLimited(let until):
            until.map { "GitHub rate limit: next poll at \($0.formatted(date: .omitted, time: .shortened))" } ?? "GitHub rate limit reached"
        case .http(403): "Token lacks permission (needs Actions and Administration: read)"
        case .http(404): "Repo not found or token cannot see it"
        case .http(let c): "GitHub returned HTTP \(c)"
        case .badURL: "Invalid owner or repo name"
        }
    }
}

struct GHRunner: Equatable, Sendable {
    var name: String; var online: Bool; var busy: Bool; var labels: [String]
    /// The repo this runner is registered to (repo-level runners only take that repo's jobs).
    var repo = ""
    /// A fallback runner, marked with a "standby" label (e.g. `macbook-standby`). GitHub labels are case-insensitive.
    var isStandby: Bool { labels.contains { $0.localizedCaseInsensitiveContains("standby") } }
}

struct GHJob: Equatable, Sendable {
    var id: Int; var runId: Int; var repo: String; var workflow: String; var runNumber: Int
    var branch: String; var status: String; var conclusion: String?
    var labels: [String]; var runnerName: String?
    var createdAt: Date; var startedAt: Date?; var completedAt: Date?
    var steps: [Step]
    var name = ""
    var htmlURL = ""
    var prNumber: Int?
    struct Step: Equatable, Sendable { var number: Int; var status: String; var conclusion: String?; var name = "" }
}

actor GitHubService {
    private let session: URLSession
    private var expiry: Date?

    /// From the `GitHub-Authentication-Token-Expiration` header on the latest response; nil if the token has none.
    func tokenExpiry() -> Date? { expiry }
    /// No URLCache: replies are kept here with their ETags, in memory only, so nothing about private repos reaches disk
    /// and a large job list is never dropped for being too big to cache.
    private var cached: [String: (etag: String, data: Data)] = [:]

    init(session: URLSession = GitHubService.uncached()) { self.session = session }

    private static func uncached() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        return URLSession(configuration: c)
    }

    private var finished: [String: [Int: Bool]] = [:]
    /// Whether each completed run in the last `jobs` read succeeded.
    func outcomes(owner: String, repo: String) -> [Int: Bool] { finished["\(owner)/\(repo)"] ?? [:] }

    private func get(_ path: String, token: String) async throws -> Any {
        guard let url = URL(string: "https://api.github.com" + path) else { throw GitHubError.badURL }
        var req = URLRequest(url: url, timeoutInterval: 20)
        // Asks every time with the last ETag; an authorised 304 does not count against the rate limit.
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let known = cached[path]
        if let known { req.setValue(known.etag, forHTTPHeaderField: "If-None-Match") }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if let h = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "GitHub-Authentication-Token-Expiration") { expiry = TokenExpiry.parse(h) }
        switch code {
        case 200..<300:
            if let etag = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag") {
                if cached.count >= 500 { cached.removeAll() }        // shortcut: drops all; evict by age if runs churn past this
                cached[path] = (etag, data)
            }
            return try JSONSerialization.jsonObject(with: data)
        case 304 where known != nil: return try JSONSerialization.jsonObject(with: known!.data)
        case 401: throw GitHubError.unauthorized
        case 403, 429:
            let h = resp as? HTTPURLResponse
            let retry = h?.value(forHTTPHeaderField: "retry-after")
            if h?.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0" || retry != nil || code == 429 {
                let wait = RateLimit.delay(retryAfter: retry, resetEpoch: h?.value(forHTTPHeaderField: "x-ratelimit-reset"), now: Date())
                throw GitHubError.rateLimited(until: wait.map { Date().addingTimeInterval($0) })
            }
            throw GitHubError.http(code)
        default: throw GitHubError.http(code)
        }
    }

    private var latestRunner: (version: String, published: Date?, fetched: Date)?
    private var latestApp: (release: AppRelease, fetched: Date)?
    /// Last failed release lookups. They send no token, so GitHub allows 60 an hour: retrying on every poll would use them all.
    private var runnerFailed: Date?
    private var appFailed: Date?
    private static let releaseRetry: TimeInterval = 15 * 60

    /// Latest published Hangar release, from the public endpoint with no token, cached for six hours.
    func latestAppRelease(now: Date = Date()) async -> AppRelease? {
        if let c = latestApp, now.timeIntervalSince(c.fetched) < 6 * 3600 { return c.release }
        if let f = appFailed, now.timeIntervalSince(f) < Self.releaseRetry { return latestApp?.release }
        guard let url = URL(string: "https://api.github.com/repos/\(AppInfo.repo)/releases/latest") else { return latestApp?.release }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await session.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let r = Self.parseAppRelease(data) else { appFailed = now; return latestApp?.release }
        latestApp = (r, now)
        return r
    }

    static func parseAppRelease(_ data: Data) -> AppRelease? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = j["tag_name"] as? String, VersionCheck.parse(tag) != nil,
              j["draft"] as? Bool != true, j["prerelease"] as? Bool != true,
              let page = (j["html_url"] as? String).flatMap(GitHubLink.safe) else { return nil }
        return AppRelease(version: tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")), name: j["name"] as? String ?? "", url: page)
    }

    /// Latest actions/runner release, from a public endpoint, cached for six hours. nil if it cannot be read.
    func latestRunnerRelease(now: Date = Date()) async -> (version: String, published: Date?)? {
        if let c = latestRunner, now.timeIntervalSince(c.fetched) < 6 * 3600 { return (c.version, c.published) }
        let old = latestRunner.map { ($0.version, $0.published) }
        if let f = runnerFailed, now.timeIntervalSince(f) < Self.releaseRetry { return old }
        guard let url = URL(string: "https://api.github.com/repos/actions/runner/releases/latest") else { return old }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")        // no token: it is a public repo
        guard let (data, resp) = try? await session.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tag = j["tag_name"] as? String,
              VersionCheck.parse(tag) != nil else { runnerFailed = now; return old }
        let v = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        let published = Self.date(j["published_at"])
        latestRunner = (v, published, now)
        return (v, published)
    }

    /// Repo-level runners (needs Administration: read on the repo).
    func runners(owner: String, repo: String, token: String) async throws -> [GHRunner] {
        guard Config.isSafeName(owner), Config.isSafeName(repo) else { throw GitHubError.badURL }
        let path = "/repos/\(owner)/\(repo)/actions/runners?per_page=100"
        var out: [GHRunner] = []
        for page in 1...10 {
            let json = try await get(page == 1 ? path : path + "&page=\(page)", token: token)
            let found = Self.parseRunners(json)
            out += found
            if found.isEmpty || out.count >= (json as? [String: Any])?["total_count"] as? Int ?? 0 { break }
        }
        return out
    }

    /// A waiting run's jobs are read once while its `updated_at` stays the same, unless a busy runner has no job. This also
    /// stops a run that GitHub queued without creating any jobs from being asked for again on every poll. Per repo, so each
    /// poll replaces that repo's entries and finished runs drop out.
    private var queuedJobs: [String: [Int: (updated: Date, jobs: [GHJob])]] = [:]

    /// Recent runs for a repo, then the jobs for runs that matter (queued, running, recently failed).
    func jobs(owner: String, repo: String, token: String, busy: Set<String> = [], now: Date = Date()) async throws -> [GHJob] {
        guard Config.isSafeName(owner), Config.isSafeName(repo) else { throw GitHubError.badURL }
        let base = "/repos/\(owner)/\(repo)/actions/runs"
        // The 20 newest runs hold what is running and what just failed. Queued and in-progress runs are each asked for on their
        // own: a repo that pushes often moves an old run out of the newest 20 while it still waits or runs (a half-hour browser
        // suite did, and its runner showed "Running a job" with no job).
        var runs = Self.parseRuns(try await get(base + "?per_page=20", token: token))
        var known = Set(runs.map(\.id))
        for status in ["queued", "in_progress"] {
            let more = Self.parseRuns(try await get(base + "?status=\(status)&per_page=100", token: token)).filter { !known.contains($0.id) }
            known.formUnion(more.map(\.id))
            runs += more
        }
        finished["\(owner)/\(repo)"] = Dictionary(runs.compactMap { r in
            r.status == "completed" ? r.conclusion.map { (r.id, $0 == "success") } : nil }, uniquingKeysWith: { a, _ in a })
        let before = queuedJobs["\(owner)/\(repo)"] ?? [:]
        var kept: [Int: (updated: Date, jobs: [GHJob])] = [:]
        var out: [GHJob] = []
        var unchanged: [(run: Run, jobs: [GHJob])] = []
        var wanted: [Run] = []
        for run in runs where run.status != "completed" || (run.conclusion == "failure" && now.timeIntervalSince(run.updatedAt) < 600) {
            if run.status == "queued", run.updatedAt != .distantPast, let c = before[run.id], c.updated == run.updatedAt {
                unchanged.append((run, c.jobs)); continue
            }
            wanted.append(run)
        }
        for (run, jobs) in zip(wanted, try await jobLists(wanted, base: base, repo: repo, token: token)) {
            if Self.canKeep(run, jobs) { kept[run.id] = (run.updatedAt, jobs) }
            out += jobs
        }
        // GitHub can start a job and leave its run "queued" with the same `updated_at`. A busy runner with no job shows this,
        // so unchanged runs are read again until each has one. Runs that had no jobs are tried last.
        for hit in unchanged.filter({ !$0.jobs.isEmpty }) + unchanged.filter({ $0.jobs.isEmpty }) {
            if busy.subtracting(out.filter { $0.status == "in_progress" }.compactMap(\.runnerName)).isEmpty {
                kept[hit.run.id] = (hit.run.updatedAt, hit.jobs); out += hit.jobs
            } else {
                let jobs = try await jobList(hit.run, base: base, repo: repo, token: token)
                if Self.canKeep(hit.run, jobs) { kept[hit.run.id] = (hit.run.updatedAt, jobs) }
                out += jobs
            }
        }
        queuedJobs["\(owner)/\(repo)"] = kept
        return out
    }

    /// The jobs of several runs, in the order asked, at most six requests at once.
    private func jobLists(_ runs: [Run], base: String, repo: String, token: String) async throws -> [[GHJob]] {
        var out = [[GHJob]](repeating: [], count: runs.count)
        try await withThrowingTaskGroup(of: (Int, [GHJob]).self) { group in
            for (i, run) in runs.enumerated() {
                if i >= 6, let done = try await group.next() { out[done.0] = done.1 }
                group.addTask { (i, try await self.jobList(run, base: base, repo: repo, token: token)) }
            }
            for try await done in group { out[done.0] = done.1 }
        }
        return out
    }

    private func jobList(_ run: Run, base: String, repo: String, token: String) async throws -> [GHJob] {
        Self.parseJobs(try await get(base + "/\(run.id)/jobs?per_page=100", token: token), repo: repo, run: run)
    }

    /// A job can run on, and end, without its run's `updated_at` moving, so a run with a running job is not kept.
    private static func canKeep(_ run: Run, _ jobs: [GHJob]) -> Bool {
        run.status == "queued" && !jobs.contains { $0.status == "in_progress" }
    }

    // MARK: parsing (pure, unit-tested)

    struct Run: Equatable, Sendable {
        var id: Int; var name: String; var number: Int; var branch: String
        var status: String; var conclusion: String?; var updatedAt: Date
        var prNumber: Int?
    }

    static func date(_ s: Any?) -> Date? {
        guard let s = s as? String else { return nil }
        return try? Date(s, strategy: .iso8601)
    }

    static func parseRunners(_ json: Any) -> [GHRunner] {
        let list = (json as? [String: Any])?["runners"] as? [[String: Any]] ?? []
        return list.map {
            GHRunner(name: $0["name"] as? String ?? "", online: ($0["status"] as? String) == "online",
                     busy: $0["busy"] as? Bool ?? false,
                     labels: ($0["labels"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
        }
    }

    static func parseRuns(_ json: Any) -> [Run] {
        let list = (json as? [String: Any])?["workflow_runs"] as? [[String: Any]] ?? []
        return list.compactMap { r in
            guard let id = r["id"] as? Int else { return nil }
            return Run(id: id, name: r["name"] as? String ?? "", number: r["run_number"] as? Int ?? 0,
                       branch: r["head_branch"] as? String ?? "", status: r["status"] as? String ?? "",
                       conclusion: r["conclusion"] as? String, updatedAt: date(r["updated_at"]) ?? .distantPast,
                       // Only a pull request's own run: GitHub also lists pull requests against runs for other events.
                       prNumber: (r["event"] as? String)?.hasPrefix("pull_request") == true
                           ? (r["pull_requests"] as? [[String: Any]])?.first?["number"] as? Int : nil)
        }
    }

    static func parseJobs(_ json: Any, repo: String, run: Run) -> [GHJob] {
        let list = (json as? [String: Any])?["jobs"] as? [[String: Any]] ?? []
        return list.compactMap { j in
            guard let id = j["id"] as? Int, let created = date(j["created_at"]) else { return nil }
            let steps = (j["steps"] as? [[String: Any]] ?? []).map {
                GHJob.Step(number: $0["number"] as? Int ?? 0, status: $0["status"] as? String ?? "", conclusion: $0["conclusion"] as? String,
                            name: $0["name"] as? String ?? "")
            }
            return GHJob(id: id, runId: run.id, repo: repo, workflow: run.name, runNumber: run.number,
                         branch: run.branch, status: j["status"] as? String ?? "", conclusion: j["conclusion"] as? String,
                         labels: j["labels"] as? [String] ?? [], runnerName: j["runner_name"] as? String,
                         createdAt: created, startedAt: date(j["started_at"]), completedAt: date(j["completed_at"]), steps: steps,
                         name: j["name"] as? String ?? "", htmlURL: j["html_url"] as? String ?? "", prNumber: run.prNumber)
        }
    }
}

struct AppRelease: Equatable, Sendable {
    var version: String
    var name: String
    var url: URL
}

enum AppInfo {
    /// Where Hangar's releases are published (a public repository).
    static let repo = "rsutcliffe/Hangar"
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    /// The release to offer: only when it is newer than the running version.
    static func update(current: String, latest: AppRelease?) -> AppRelease? {
        guard let latest, VersionCheck.isBehind(current: current, latest: latest.version) else { return nil }
        return latest
    }
}
