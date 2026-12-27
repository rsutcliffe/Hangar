import Foundation

/// What Hangar asks of the orchestrator (priority and pauses) and what it says about it.
extension MonitorStore {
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
    static func writeErrorText(_ error: Error) -> String {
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

    func orchestratorNotices(_ snap: BackendSnapshot, config: Config, now: Date) {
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
}
