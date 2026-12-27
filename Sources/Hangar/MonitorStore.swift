import os
import AppKit
import Foundation
import Observation

@Observable @MainActor
final class MonitorStore {
    private(set) var runners: [Runner] = []
    private(set) var queue: [QueuedJob] = []
    private(set) var onDemand: [OnDemandRunner] = []
    private(set) var orchestrator: OrchestratorState?
    private(set) var orchestratorSeen = false
    private(set) var orchestratorOtherVersion = false
    private(set) var orchestratorLost: OrchestratorState.Lost?
    private(set) var runnerBudgets: [String: Int]?

    /// The most on-demand runners that may run now; nil when unknown.
    func runnerLimit(now: Date) -> Int? {
        RunnerLimit.now(budgets: runnerBudgets, paused: Set(PauseRule.reported(orchestrator, now: now).keys))
    }
    /// Kept across polls: GitHub's jobs for a finished run are only read for ten minutes, and the throughput card lists
    /// failures for longer than that.
    private(set) var failedSteps: [RunnerJobKey: String] = [:]
    /// What was last asked about priority, until the orchestrator's report shows it.
    private var priorityAsked: PriorityAsk?
    private var priorityWriteError: String?
    /// The latest write, so the next one can follow it, and how many are still going.
    private var priorityWrite: Task<Void, Error>?
    private var priorityWrites = 0
    /// What was last asked about each Mac's pause, until the orchestrator's report shows it; the same shape as priority's.
    private var pauseAsks: [String: PauseAsk] = [:]
    private var pauseWriteErrors: [String: String] = [:]
    private var pauseWrite: Task<Void, Error>?
    private var pauseWrites = 0
    /// How often the orchestrator's file alone is read while a choice is unconfirmed. A test sets it short.
    var priorityReadInterval: TimeInterval = 5
    private var orchestratorAnnouncer = OrchestratorAnnouncer()
    let startedAt = Date()
    private(set) var lastUpdated: Date?
    private(set) var errorMessage: String?
    private(set) var notificationsOff = false
    private(set) var tokenWarning: String?
    private(set) var needsLocalNetwork = false
    private(set) var update: AppRelease?
    /// The other Macs, for the Screen Sharing menu. Set before the poll, so it is there when no Mac answers.
    private(set) var screens: [ScreenSharing.Mac] = []
    private var hostLabels: [String: String] = [:]
    /// Macs that did not answer the last poll.
    private(set) var unreachable: [String] = []
    /// Why the last write of a reading to iCloud failed; nil after one that worked.
    private(set) var shareError: String?
    private var share = PhoneShare()
    private(set) var settingUp = false
    var showWelcome = false
    private(set) var tokenExpiry: Date?
    private(set) var lastSuccess: Date?
    private(set) var consecutiveFailures = 0
    private var backoffUntil: Date?

    func isStale(now: Date = Date()) -> Bool {
        Freshness.isStale(lastSuccess: lastSuccess, now: now, pollSeconds: Config.load().pollSeconds, consecutiveFailures: consecutiveFailures)
    }

    private let backend: MonitorBackend
    private let notifier = NotificationService()
    private var intents: [String: RunnerIntent] = [:]
    private var awaitingResult = PendingSuccesses()
    private var failureSeen: [Int: Date] = [:]          // job id -> first seen failed
    private var dismissedFailures: Set<Int> = []
    private var quietFailures: Set<Int> = []              // job ids that failed again: shown on the card, no notification
    private var history: [String: [Double]] = [:]
    private var runnerCPUHistory: [String: [Double]] = [:]      // last 3 per-runner CPU samples
    private var lastEnded: [String: Date] = [:]
    private var lastSeen: [String: Date] = [:]
    private(set) var outageTracker = OutageTracker()
    /// Runners left off the window: offline with nothing heard from them for a day.
    private(set) var hiddenStale = 0
    private var failedRestarts: Set<String> = []
    private(set) var jobHistory = JobHistory.load()
    private(set) var failures = FailureLog.load()
    private var savedJobHistory: JobHistory?
    private var savedFailures: FailureLog?
    private var latestRunner: String?
    private var noticesSent: Set<String> = []
    private var pressureSince: [String: Date] = [:]        // host -> when its memory warning began (cleared when it ends)
    /// How long a warning has to last before it is reported. A test or the demo can set 0.
    var memorySustain: TimeInterval = MemoryRule.sustain
    private var calmSince: [String: Date] = [:]            // host -> when its memory last became normal
    private var staleHeld: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "heldRunners") ?? [])
    private(set) var utilisation = UtilisationLog.load()
    var recordHistory = true
    private var lastActive: [String: Date] = {
        (UserDefaults.standard.dictionary(forKey: "lastActive") as? [String: Double] ?? [:]).mapValues(Date.init(timeIntervalSince1970:))
    }()
    private var pollTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshAgain = false
    var windowVisible = true

    init(backend: MonitorBackend) { self.backend = backend }

    /// Write the capacity history now (also called when the app quits or loses focus). Does nothing in demo mode.
    func flushHistory(to url: URL? = UtilisationLog.defaultURL(), failuresTo failuresURL: URL? = FailureLog.defaultURL()) {
        guard recordHistory else { return }
        utilisation.save(to: url)
        failures.save(to: failuresURL)
    }

    func start(demoAction: ((MonitorStore) -> Void)? = nil) {
        for name in [NSApplication.willTerminateNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushHistory() }
            }
        }
        notifier.requestAuthorization { [weak self] in self?.notificationsOff = true }
        showWelcome = demoAction == nil && recordHistory && Welcome.shouldShow()
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            var first = true
            // Touch each SSH host once before the first poll, so macOS asks for Local Network access now.
            if self.recordHistory {
                self.settingUp = true
                await withTaskGroup(of: Void.self) { g in
                    for t in Config.load().hosts where t != "local" { g.addTask { await LocalNetwork.prime(target: t) } }
                }
                self.settingUp = false
            }
            while !Task.isCancelled {
                await self.refresh()
                if first { first = false; demoAction?(self) }
                var secs = self.windowVisible ? max(5, Config.load().pollSeconds) : 60
                if let until = self.backoffUntil { secs = max(secs, Int(until.timeIntervalSinceNow.rounded(.up))) }
                try? await Task.sleep(for: .seconds(secs))
            }
        }
    }

    /// One poll at a time. A call made during a poll asks for one more after it, and waits for that one.
    func refresh() async {
        if let running = refreshTask {
            refreshAgain = true
            await running.value
            return
        }
        let task = Task {
            repeat {
                refreshAgain = false
                let config = Config.load()
                await poll(config: config)
                await shareWithPhone(config: config)
            } while refreshAgain && !Task.isCancelled
            refreshTask = nil
        }
        refreshTask = task
        // Only the caller that started the poll cancels it: others are only waiting.
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Writes the reading for the iPhone and iPad app, failed polls included, so it never shows old good news as current.
    private func shareWithPhone(config: Config) async {
        guard config.shareWithPhone, recordHistory, CloudSnapshot.containerID != nil else { return }
        let next = phoneSnapshot(now: Date()), previous = share.last
        guard PhoneShare.due(next, after: previous) else { return }
        share.wrote(next)        // claimed before the write, so a poll that overlaps it does not write too
        do {
            try await CloudSnapshot.save(next)
            if previous == nil || shareError != nil { NSLog("Hangar: reading written to iCloud") }
            shareError = nil
        } catch {
            share.wrote(previous)
            shareError = error.localizedDescription
            NSLog("Hangar: iCloud write failed: %@", String(describing: error))
        }
    }

    private func poll(config: Config) async {
        screens = ScreenSharing.macs(hosts: config.hosts, labels: hostLabels)
        var attempt = 0
        while true {
            do {
                let began = ContinuousClock.now
                let snap = try await backend.poll(config: config)
                Logger(subsystem: "io.github.rsutcliffe.hangar", category: "poll").info("poll took \(String(describing: ContinuousClock.now - began), privacy: .public)")
                errorMessage = snap.warnings.isEmpty ? nil : snap.warnings.joined(separator: "; ")
                tokenExpiry = snap.tokenExpiry
            needsLocalNetwork = snap.needsLocalNetwork
            update = config.checkUpdates ? AppInfo.update(current: AppInfo.version, latest: snap.latestApp) : nil
            latestRunner = snap.latestRunner
                tokenWarning = TokenExpiry.warning(expiry: snap.tokenExpiry, now: Date())
                apply(snap, config: config, now: Date())
                lastSuccess = Date(); consecutiveFailures = 0; backoffUntil = nil
                return
            } catch {
                if Task.isCancelled { return }        // stopped on purpose: not a failed poll
                // One quick retry for a brief network failure; anything else waits for the next poll.
                if attempt == 0, RateLimit.isTransient(error) { attempt += 1; try? await Task.sleep(for: .seconds(2)); continue }
                consecutiveFailures += 1
                orchestratorAnnouncer.pollFailed()
                if case GitHubError.rateLimited(let until) = error { backoffUntil = until }
                errorMessage = (error as? LocalizedError)?.errorDescription ?? "Poll failed"
                return
            }
        }
    }

    func priorityStatus(now: Date) -> PriorityStatus {
        PriorityRule.status(state: orchestrator, asked: priorityAsked, writeError: priorityWriteError, now: now)
    }

    /// Asks the orchestrator to put `repo` first, or with nil to stop, then reads its file until it says so. A poll also asks
    /// GitHub and may be slow or fail, so it is not waited for. A later choice takes over from this one.
    func choosePriority(_ repo: String?) async {
        let now = Date()
        if let repo, !PriorityRule.choices(state: orchestrator, now: now).contains(repo) { return }
        let config = Config.load(), ask = PriorityAsk(repo: repo, since: now)
        priorityAsked = ask; priorityWriteError = nil
        // One write at a time, in the order chosen: the last choice is the last thing written. One already overtaken is skipped.
        let previous = priorityWrite
        let write = Task { [backend] in
            _ = await previous?.result
            guard priorityAsked == ask else { return }
            try await backend.setPriority(repo, config: config)
        }
        priorityWrite = write
        priorityWrites += 1
        do {
            try await write.value
            priorityWrites -= 1
        } catch {
            priorityWrites -= 1
            guard priorityAsked == ask else { return }
            priorityWriteError = Self.writeErrorText(error)
            return
        }
        while priorityAsked == ask, Date().timeIntervalSince(ask.since) < PriorityRule.confirmWithin {
            try? await Task.sleep(for: .seconds(priorityReadInterval))
            if Task.isCancelled { return }
            guard let state = await backend.readOrchestrator(config: config), priorityAsked == ask else { continue }
            orchestrator = Self.newer(held: orchestrator, polled: state)
            forgetPriorityOnceShown(now: Date())
            await shareWithPhone(config: config)
        }
    }

    /// A confirmed choice is forgotten, so that priority ending later does not read as a failure to apply it.
    private func forgetPriorityOnceShown(now: Date) {
        // Not while a write is going: choosing what is already on matches at once, and a write that then fails must still be said.
        if let ask = priorityAsked, priorityWrites == 0, priorityWriteError == nil,
           PriorityRule.confirms(orchestrator, ask.repo, now: now) { priorityAsked = nil }
    }

    /// Why a write to the orchestrator's Mac failed, in one line: the last line of what the command said.
    private static func writeErrorText(_ error: Error) -> String {
        if case ShellError.failed(_, let message) = error {
            return message.split(separator: "\n").last.map(String.init) ?? "the command failed"
        }
        return (error as? LocalizedError)?.errorDescription ?? "the command failed"
    }

    func pauseLines(now: Date) -> [PauseStatus] {
        PauseRule.lines(state: orchestrator, asks: pauseAsks, writeErrors: pauseWriteErrors, now: now)
    }

    /// Asks the orchestrator to pause `host` as `entry` says, or with nil to resume it, then reads its file until it says so.
    /// The whole set of paused Macs is written each time, worked out when the write starts, so two choices made close
    /// together both hold. A later choice for the same Mac takes over from this one.
    func choosePause(_ host: String, entry: PauseEntry?) async {
        let now = Date()
        guard PauseRule.hosts(state: orchestrator, now: now).contains(host) else { return }
        let config = Config.load(), ask = PauseAsk(host: host, entry: entry, since: now)
        pauseAsks[host] = ask; pauseWriteErrors[host] = nil
        // One write at a time, in the order chosen. One already overtaken for its Mac is skipped: the later write carries it.
        let previous = pauseWrite
        let write = Task { [backend] in
            _ = await previous?.result
            guard pauseAsks[host] == ask else { return }
            let pauses = PauseRule.merged(state: orchestrator, asks: Array(pauseAsks.values), failed: Set(pauseWriteErrors.keys), now: Date())
            try await backend.setPauses(pauses, config: config)
        }
        pauseWrite = write
        pauseWrites += 1
        do {
            try await write.value
            pauseWrites -= 1
        } catch {
            pauseWrites -= 1
            if pauseAsks[host] == ask { pauseWriteErrors[host] = Self.writeErrorText(error) }
            return
        }
        while pauseAsks[host] == ask, Date().timeIntervalSince(ask.since) < PauseRule.confirmWithin {
            try? await Task.sleep(for: .seconds(priorityReadInterval))
            if Task.isCancelled { return }
            guard let state = await backend.readOrchestrator(config: config), pauseAsks[host] == ask else { continue }
            orchestrator = Self.newer(held: orchestrator, polled: state)
            forgetPausesOnceShown(now: Date())
            await shareWithPhone(config: config)
        }
    }

    /// A confirmed choice is forgotten, so that a timed pause ending later does not read as a failure to apply it.
    private func forgetPausesOnceShown(now: Date) {
        guard pauseWrites == 0 else { return }        // as for priority: not while a write is going
        pauseAsks = pauseAsks.filter { pauseWriteErrors[$0.key] != nil || !PauseRule.confirms(orchestrator, $0.value, now: now) }
    }

    private func apply(_ snapshot: BackendSnapshot, config: Config, now: Date) {
        var snap = snapshot
        for host in Set(snap.runners.map(\.host)) {
            let level = snap.runners.first { $0.host == host && $0.hostMemory != nil }?.hostMemory?.pressureLevel
            if let level { if level >= 2 { pressureSince[host] = pressureSince[host] ?? now } else { pressureSince[host] = nil } }
        }
        snap.runners = snap.runners.map { o in
            var o = o
            o.hostMemory = MemoryRule.debounced(o.hostMemory, since: pressureSince[o.host], now: now, sustain: memorySustain)
            return o
        }
        queue = snap.queue.sorted { $0.queuedAt < $1.queuedAt }
        // An on-demand job that has gone waits for GitHub's result, as a runner card's job does.
        let stillThere = Set(snap.onDemand.compactMap { $0.job?.id }), failed = Set(snap.onDemandFailures.map(\.job.id))
        for was in onDemand {
            guard let job = was.job, !stillThere.contains(job.id), !failed.contains(job.id) else { continue }
            awaitingResult.add(job, runner: was.set, now: now)
        }
        onDemand = snap.onDemand
        hostLabels = snap.hostLabels
        unreachable = snap.unreachable
        screens = ScreenSharing.macs(hosts: config.hosts, labels: hostLabels)
        throttle(snap, config: config, now: now)
        var out: [Runner] = []
        // Runners in one Colima VM share its root disk, so they report identical figures: say it once, on the first.
        // The same pick every poll (probe order is not stable), so a note does not jump between cards.
        var diskOwner: [String: String] = [:], memoryOwner: [String: String] = [:]
        for o in snap.runners.sorted(by: { $0.id < $1.id }) {
            if o.diskFreeKB != nil { diskOwner[Self.diskKey(o)] = diskOwner[Self.diskKey(o)] ?? o.id }
            if o.hostMemory != nil { memoryOwner[o.host] = memoryOwner[o.host] ?? o.id }
        }
        var hidden = 0, recovered: [String] = []
        for o in snap.runners {
            var obs = o
            let showDisk = o.diskFreeKB == nil || diskOwner[Self.diskKey(o)] == o.id
            let showMemory = o.hostMemory != nil && memoryOwner[o.host] == o.id
            var h = history[o.id, default: []]; h.append(o.cpuPercent); history[o.id] = Array(h.suffix(10))
            var intent = intents[o.id] ?? RunnerIntent()

            if let j = obs.job, j.failedStep != nil || j.exitCode != nil {
                if dismissedFailures.contains(j.id) { obs.job = nil }
                else if failureSeen[j.id] == nil {
                    failureSeen[j.id] = min(now, j.lastOutputAt)                // hold counts from when it failed
                    jobHistory.recordFailure(jobKey: j.historyKey, runner: o.id)
                    let record = FailureRecord(jobID: j.id, runner: o.id, repo: j.repo, workflow: j.workflow, job: j.jobName,
                                               stepName: j.failedStepName, stepNumber: j.failedStep, at: min(now, j.lastOutputAt),
                                               url: j.url?.absoluteString)
                    if failures.isRepeat(record) { quietFailures.insert(j.id) }
                    failures.record(record, now: now)
                }
            }
            let seen = obs.job.flatMap { failureSeen[$0.id] }
            if let c = o.runnerCPU { runnerCPUHistory[o.id] = Array((runnerCPUHistory[o.id, default: []] + [c]).suffix(3)) }
            let cpuAvg = Self.average(runnerCPUHistory[o.id] ?? [], minimum: 2)
            var state = StateRules.derive(obs, intent: intent, failureSeenAt: seen, now: now, stallThreshold: config.stallThreshold,
                                          runnerCPUAvg: cpuAvg)
            if let since = intent.restartingSince, state != .restarting {
                if state == .offline, RestartWatch.timedOut(since: since, now: now) {
                    if failedRestarts.insert(o.id).inserted { notifier.notifyRestartFailed(runner: o.id, host: o.host) }
                }
                intent.restartingSince = nil
            }
            if state != .offline { failedRestarts.remove(o.id) }

            if intent.draining, !intent.paused, state == .idle {
                intent.paused = true; state = .paused
                stopService(o.id, config: config)
            }
            intents[o.id] = intent

            let shown = [.running, .stalled, .failed].contains(state) ? obs.job : nil
            // A short job is never seen running, so GitHub's job list also ends a streak when the newest run succeeded.
            for key in o.succeededKeys { jobHistory.clearStreak(jobKey: key, runner: o.id) }
            // A job that has left the card teaches its duration only once GitHub says it succeeded (below).
            if let was = runners.first(where: { $0.id == o.id }), let prev = was.job, prev.id != shown?.id,
               prev.failedStep == nil, was.state == .running || was.state == .stalled {
                awaitingResult.add(prev, runner: o.id, now: now)
            }
            let longRun = (state == .running || state == .stalled) ? shown.flatMap { jobHistory.longRunFactor(jobKey: $0.historyKey, elapsed: now.timeIntervalSince($0.startedAt)) } : nil
            let streak = StreakRule.shown(jobHistory.streak(runner: o.id), lastFailure: failures.lastFailure(runner: o.id), now: now)
            notices(o, showDisk: showDisk, showMemory: showMemory, longRun: longRun, streak: streak, job: shown, config: config, now: now)
            if let p = runners.first(where: { $0.id == o.id }), p.job != nil, shown == nil, state != .restarting { lastEnded[o.id] = now }
            if let j = shown {
                let silent = Int(now.timeIntervalSince(j.lastOutputAt) / 60)
                if state == .stalled { notifier.notify(.stalled, jobId: j.id, runner: o.id, job: j, silentMinutes: silent) }
                if state == .failed, !quietFailures.contains(j.id) { notifier.notify(.failed, jobId: j.id, runner: o.id, job: j, silentMinutes: 0) }
            }
            let stalled = runners.first { $0.id == o.id && $0.state == .stalled }?.job?.id
            recovered += NotificationIDs.recovered(runner: o.id, state: state, stalledJob: stalled, job: shown?.id)
            if outageTracker.observe(id: o.id, state: state) { notifier.notifyOffline(runner: o.id, host: o.host) }
            if o.listenerRunning || o.busy { lastActive[o.id] = now }
            if StaleRule.isStale(state: state, lastActive: lastActive[o.id], now: now) { hidden += 1; continue }
            out.append(Runner(id: o.id, arch: o.arch, cpus: o.cpus, memoryGB: o.memoryGB, state: state,
                              draining: intent.draining, job: shown, cpuHistory: history[o.id] ?? [],
                              memUsedGB: o.memUsedGB, lastJobEndedAt: o.lastJobEndedAt ?? lastEnded[o.id],
                              failedAt: seen, host: o.host, standby: o.standby, runnerCPU: cpuAvg,
                              restartFailed: failedRestarts.contains(o.id), diskFreeKB: showDisk ? o.diskFreeKB : nil, diskUsedPct: showDisk ? o.diskUsedPct : nil, diskIsVM: !o.native, held: intent.held, hostMemory: showMemory ? o.hostMemory : nil,
                              version: o.version, latestVersion: snap.latestRunner, latestPublished: snap.latestRunnerPublished, usualSeconds: shown.flatMap { jobHistory.median(jobKey: $0.historyKey) }, longRunFactor: longRun, failStreak: streak))
        }
        hiddenStale = hidden
        notifier.remove(recovered)
        for done in awaitingResult.resolve(jobs: snap.jobOutcomes, runs: snap.runOutcomes, now: now) {
            jobHistory.recordSuccess(jobKey: done.jobKey, runner: done.runner, seconds: done.seconds)
        }
        prune(snap, carried: out, now: now)
        if recordHistory {
            let longest = queue.map { now.timeIntervalSince($0.queuedAt) }.max() ?? 0
            utilisation.record(at: now, runners: out.filter { $0.state != .unreachable }.map { ($0.id, $0.job != nil && ($0.state == .running || $0.state == .stalled)) },
                               queueLength: queue.count, longestWait: longest,
                               longestWaitJob: queue.min { $0.queuedAt < $1.queuedAt }.map { "\($0.repo) · \($0.workflow) / \($0.job)" },
                               onDemand: UtilisationLog.onDemandKeys(snap.onDemand))
            for f in Self.record(snap.onDemandFailures, into: &failures, now: now) {
                notifier.notify(.failed, jobId: f.job.id, runner: f.set, job: f.job, silentMinutes: 0)
            }
            if Int(now.timeIntervalSince1970) / 60 % 5 == 0 || utilisation.hours.count <= 1 { utilisation.save() }
        }
        if recordHistory {                                       // written when they change, not on every poll
            if savedJobHistory != jobHistory { jobHistory.save(); savedJobHistory = jobHistory }
            if savedFailures != failures { failures.save(); savedFailures = failures }
        }
        for r in out { lastSeen[r.id] = now }
        out += HostRetention.carryOver(previous: runners, current: out, unreachable: Set(snap.unreachable), lastSeen: lastSeen)
        runners = out
        orchestratorNotices(snap, config: config, now: now)        // last, so runner alerts reach the burst cap first
        lastUpdated = now
        let problems = ProblemBadge.count(out, outages: outageTracker.outages)
        NSApplication.shared.dockTile.badgeLabel = ProblemBadge.label(problems)
        notifier.setBadge(problems)
        if recordHistory { UserDefaults.standard.set(lastActive.mapValues(\.timeIntervalSince1970), forKey: "lastActive") }
    }

    /// Adds on-demand failures to the list, under the set's name, and returns those to notify about: new ones that are not
    /// the same job failing again (the same rule as for runners with cards).
    static func record(_ found: [OnDemandFailure], into log: inout FailureLog, now: Date) -> [OnDemandFailure] {
        found.filter { f in
            let j = f.job
            let record = FailureRecord(jobID: j.id, runner: f.set, repo: j.repo, workflow: j.workflow, job: j.jobName,
                                       stepName: j.failedStepName, stepNumber: j.failedStep, at: f.failedAt, url: j.url?.absoluteString)
            let repeated = log.isRepeat(record)
            return log.record(record, now: now) && !repeated
        }
    }

    /// Keeps a Mac under memory pressure to the job it is already running. See ThrottleRule.
    private func throttle(_ snap: BackendSnapshot, config: Config, now: Date) {
        func resume(_ id: String) {
            Task { await perform { try await backend.setRunnerService(id, running: true, config: config) } }
        }
        // A previous run of Hangar may have held runners and then quit: it cannot have resumed them, so do that first.
        for o in snap.runners where staleHeld.remove(o.id) != nil { resume(o.id) }
        for (host, rs) in Dictionary(grouping: snap.runners, by: \.host) {
            let memory = rs.compactMap(\.hostMemory).first
            let underPressure = (memory?.pressureLevel ?? 1) >= 2
            if memory != nil { if underPressure { calmSince[host] = nil } else if calmSince[host] == nil { calmSince[host] = now } }
            let candidates = rs.map { o -> ThrottleRule.Candidate in
                let i = intents[o.id] ?? RunnerIntent()
                let free = !o.busy && o.ghOnline && o.listenerRunning && !i.draining && !i.paused && i.restartingSince == nil
                return .init(id: o.id, busy: o.busy, canHold: free, held: i.held)
            }
            let d = ThrottleRule.decide(candidates, protect: config.protectJobs, underPressure: underPressure, calmSince: calmSince[host], now: now)
            for id in d.hold {
                var i = intents[id] ?? RunnerIntent(); i.held = true; i.paused = true; intents[id] = i
                stopService(id, config: config)
            }
            for id in d.release {
                var i = intents[id] ?? RunnerIntent(); i.held = false; i.paused = false; i.restartingSince = now; intents[id] = i
                resume(id)
            }
            if !d.hold.isEmpty {
                notifier.notifyNotice(key: "held|\(host)", title: "Idle runners held back", body: "\(host.isEmpty ? "This Mac" : host) is low on memory. \(d.hold.joined(separator: ", ")) paused until it eases, so the running job can finish.")
            }
        }
        if recordHistory { UserDefaults.standard.set(intents.filter(\.value.held).map(\.key), forKey: "heldRunners") }
    }

    nonisolated static func diskKey(_ o: RunnerObservation) -> String { "\(o.host)|\(o.native)|\(o.diskFreeKB ?? -1)|\(o.diskUsedPct ?? -1)" }

    nonisolated static func average(_ xs: [Double], minimum: Int) -> Double? {
        xs.count >= minimum ? xs.reduce(0, +) / Double(xs.count) : nil
    }

    /// Demo only: seed a day of readings so the Capacity window has something to show.
    func loadDemoHistory() {
        utilisation = UtilisationLog.demo(now: Date())
        failures = FailureLog.demo(now: Date())
        jobHistory.durations[JobHistory.key(repo: "api-server", workflow: "build", job: "")] = [300, 290, 310, 305, 295, 300]
        jobHistory.streaks[JobHistory.streakKey(runner: "arm-02", jobKey: JobHistory.key(repo: "web", workflow: "test", job: ""))] = 3
    }

    func diagnose() async -> ConnectionReport { await backend.diagnose(config: Config.load()) }

    func dismissWelcome() { showWelcome = false; Welcome.dismiss() }

    // MARK: actions

    func restart(_ id: String) {
        guard let r = runners.first(where: { $0.id == id }), r.state != .restarting, r.state != .unreachable else { return }
        if let j = r.job { dismissedFailures.insert(j.id) }
        var i = intents[id] ?? RunnerIntent()
        i.restartingSince = Date(); i.paused = false; i.draining = false
        failedRestarts.remove(id)
        intents[id] = i
        setState(id, .restarting)
        let config = Config.load()
        Task { await perform { try await backend.restart(id, config: config) } }
    }

    func toggleDrain(_ id: String) {
        guard let r = runners.first(where: { $0.id == id }), r.state != .restarting, r.state != .unreachable else { return }
        var i = intents[id] ?? RunnerIntent()
        let config = Config.load()
        if i.draining || i.paused {
            let stopped = i.paused       // a runner still draining was never stopped
            i.draining = false; i.paused = false; i.held = false
            if stopped { i.restartingSince = Date() }
            intents[id] = i
            setState(id, stopped ? .restarting : r.state, draining: false)
            Task { await perform { try await backend.setRunnerService(id, running: true, config: config) } }
        } else {
            i.draining = true
            if r.state == .idle { i.paused = true; stopService(id, config: config) }
            intents[id] = i
            setState(id, i.paused ? .paused : r.state, draining: true)
            if !i.paused { Task { await refresh() } }       // a stop refreshes when it has finished
        }
    }

    /// Non-urgent notices go out once, and wait while quiet hours are on. They are shown as notes on the card regardless.
    private func notices(_ o: RunnerObservation, showDisk: Bool, showMemory: Bool, longRun: Double?, streak: Int?, job: ActiveJob?, config: Config, now: Date) {
        let quiet = QuietHours.isQuiet(now, config: config)
        func once(_ key: String, active: Bool, title: String, body: String) {
            let k = "\(o.id)|\(key)"
            guard active else { noticesSent.remove(k); return }
            guard !quiet, noticesSent.insert(k).inserted else { return }           // quiet: not marked, so it is sent when quiet ends
            notifier.notifyNotice(key: k, title: title, body: body)
        }
        let disk = showDisk ? DiskRule.warning(freeKB: o.diskFreeKB, usedPct: o.diskUsedPct, vm: !o.native) : nil
        once("disk", active: disk != nil, title: o.native ? "Runner disk low" : "VM disk low", body: "\(o.id)\(o.host.isEmpty ? "" : " on \(o.host)"): \(disk ?? "")")
        let mem = showMemory ? MemoryRule.warning(o.hostMemory) : nil
        once("memory", active: mem != nil, title: "Mac low on memory", body: "\(o.host.isEmpty ? "This Mac" : o.host): \(mem?.text ?? ""). Jobs in its VMs will run slowly.")
        once("streak", active: streak != nil, title: "Same job keeps failing", body: "\(o.id) has failed the same job \(streak ?? 0) times in a row.")
        once("long", active: longRun != nil, title: "Job running long", body: "\(o.id): a job is taking \(String(format: "%.1f", longRun ?? 0))x longer than usual.")
    }

    private func orchestratorNotices(_ snap: BackendSnapshot, config: Config, now: Date) {
        orchestrator = Self.newer(held: orchestrator, polled: snap.orchestrator)
        orchestratorSeen = snap.orchestratorSeenOn != nil
        orchestratorOtherVersion = snap.orchestratorOtherVersion
        orchestratorLost = snap.orchestratorLost
        // A poll that could not read the config keeps the last budgets: they change only when the config is edited.
        if let budgets = snap.runnerBudgets { runnerBudgets = budgets }
        forgetPriorityOnceShown(now: now)
        forgetPausesOnceShown(now: now)
        failedSteps.merge(snap.failedSteps) { _, new in new }
        if failedSteps.count > 500 { failedSteps = snap.failedSteps }       // far more than the 20 failures the file keeps
        // Polls are at most the interval apart (60 s with the window hidden); two more minutes covers a slow one.
        let due = orchestratorAnnouncer.due(state: orchestrator, seen: orchestratorSeen, otherVersion: orchestratorOtherVersion,
                                            lost: orchestratorLost, startedAt: startedAt, now: now, awake: ProcessInfo.processInfo.systemUptime,
                                            maxGap: TimeInterval(max(config.pollSeconds, 60) + 120),
                                            quiet: QuietHours.isQuiet(now, config: config))
        for n in due { notifier.notifyNotice(key: n.key, title: n.title, body: n.body, critical: n.critical) }
    }

    /// A poll reads the file when it starts and then waits on GitHub, so a read made meanwhile can be newer than what it
    /// brings. A much later heartbeat than the poll's is a clock that was set back, so the poll is believed then.
    static func newer(held: OrchestratorState?, polled: OrchestratorState?) -> OrchestratorState? {
        guard let held, let polled else { return polled }
        let ahead = held.heartbeat.timeIntervalSince(polled.heartbeat)
        return ahead > 0 && ahead < OrchestratorState.staleAfter ? held : polled
    }

    private func stopService(_ id: String, config: Config) {
        Task {
            await perform {
                do { try await backend.setRunnerService(id, running: false, config: config) }
                catch {
                    // The service may still be taking jobs, so the card must not go on saying Paused.
                    intents[id]?.paused = false; intents[id]?.draining = false; intents[id]?.held = false
                    throw error
                }
            }
        }
    }

    /// Runs a side effect, then polls. A failure is shown after the poll, which would otherwise clear it.
    private func perform(_ op: () async throws -> Void) async {
        var failure: String?
        do { try await op() } catch { failure = Self.writeErrorText(error) }
        await refresh()
        if let failure { errorMessage = failure }
    }

    /// Forgets what is no longer needed about runners and jobs that have gone, so these do not grow while Hangar stays open.
    private func prune(_ snap: BackendSnapshot, carried: [Runner], now: Date) {
        let ids = Set(snap.runners.map(\.id)).union(carried.map(\.id))
        history = history.filter { ids.contains($0.key) }
        runnerCPUHistory = runnerCPUHistory.filter { ids.contains($0.key) }
        lastEnded = lastEnded.filter { ids.contains($0.key) }
        lastSeen = lastSeen.filter { ids.contains($0.key) }
        lastActive = lastActive.filter { now.timeIntervalSince($0.value) <= StaleRule.window }     // older reads the same as none
        let jobs = Set(snap.runners.compactMap { $0.job?.id })
        failureSeen = failureSeen.filter { jobs.contains($0.key) || now.timeIntervalSince($0.value) < 24 * 3600 }
        dismissedFailures.formIntersection(jobs.union(failureSeen.keys))
        quietFailures.formIntersection(jobs.union(failureSeen.keys))
    }

    private func setState(_ id: String, _ s: RunnerState, draining: Bool? = nil) {
        guard let i = runners.firstIndex(where: { $0.id == id }) else { return }
        runners[i].state = s
        if s == .restarting { runners[i].job = nil }
        if let d = draining { runners[i].draining = d }
    }
}
