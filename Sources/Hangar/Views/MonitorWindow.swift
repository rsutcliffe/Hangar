import SwiftUI

struct MonitorWindow: View {
    @Bindable var store: MonitorStore
    @Environment(\.scenePhase) private var phase
    @Environment(\.openWindow) private var openWindow
    @State private var contentHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    @State private var width: CGFloat = RunnerGrid.minWidth

    var body: some View {
        // Scrolls only when the runners would not fit on screen; otherwise the window hugs its content. The footer (update
        // notice, Capacity, Settings) sits below the scroll area so it is never scrolled out of reach.
        VStack(spacing: 0) {
        ScrollView(.vertical) {
        TimelineView(.periodic(from: .now, by: 10)) { ctx in
            GlassEffectContainer(spacing: 10) {
                VStack(spacing: 12) {
                    header(now: ctx.date)
                    let priority = store.priorityStatus(now: ctx.date)
                    let priorityOn = PriorityRule.isOn(state: store.orchestrator, now: ctx.date)
                    if priority != .off {
                        PriorityLine(status: priority, canStop: priorityOn) { Task { await store.choosePriority(nil) } }
                    }
                    // What is running and waiting comes first: with many runner cards below, the window scrolls, and the work in
                    // progress must not be the part that scrolls out of sight.
                    let orchestrator = OrchestratorCard.sections(state: store.orchestrator, seen: store.orchestratorSeen,
                                                                 otherVersion: store.orchestratorOtherVersion, lost: store.orchestratorLost,
                                                                 now: ctx.date, startedAt: store.startedAt)
                    ForEach(store.pauseLines(now: ctx.date), id: \.host) { line in
                        PauseLine(status: line, now: ctx.date) { Task { await store.choosePause(line.host, entry: nil) } }
                    }
                    if !orchestrator.isEmpty {
                        OrchestratorCard(parts: orchestrator, now: ctx.date,
                                         pause: { host, entry in Task { await store.choosePause(host, entry: entry) } },
                                         resume: { host in Task { await store.choosePause(host, entry: nil) } })
                    }
                    if !store.onDemand.isEmpty { OnDemandCard(runners: store.onDemand, now: ctx.date, usual: store.usualSeconds) }
                    let throughput = store.orchestrator?.throughputSummary(failedSteps: store.failedSteps, now: ctx.date)
                    UpNextCard(queue: store.queue, now: ctx.date,
                               priority: priorityOn ? store.orchestrator?.priority?.repo : nil,
                               choices: PriorityRule.choices(state: store.orchestrator, now: ctx.date),
                               running: store.runners.filter { $0.job != nil && ($0.state == .running || $0.state == .stalled) }.count + store.onDemand.filter(\.busy).count,
                               doneLastHour: throughput?.doneLastHour) { repo in
                        Task { await store.choosePriority(repo) }
                    }
                    // Tall, so it sits below the work in progress.
                    if let t = throughput { ThroughputCard(summary: t, limit: store.runnerLimit(now: ctx.date)) }
                    if !store.runners.isEmpty {
                        CollapsibleSection(.runners, title: "Runners",
                                           summary: .runners(total: store.runners.count,
                                                             problems: ProblemBadge.count(store.runners, outages: store.outageTracker.outages)),
                                           card: false, spacing: 4) {
                            Text("\(store.runners.count)").font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.muted)
                        } content: {
                            // A Grid (not a lazy one) so the cards in a row share the tallest card's height.
                            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                                let columns = RunnerGrid.columns(width: width)
                                ForEach(Array(store.runners.chunked(into: columns).enumerated()), id: \.offset) { _, row in
                                    GridRow {
                                        ForEach(row) { r in
                                            RunnerCard(runner: r, now: ctx.date, dimmed: store.isStale(now: ctx.date),
                                                       onRestart: { store.restart(r.id) }, onDrain: { store.toggleDrain(r.id) },
                                                       loadLog: { try await store.log(for: r) })
                                        }
                                        // Keep equal columns when the last row is short.
                                        ForEach(0..<(columns - row.count), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity) }
                                    }
                                }
                            }
                        }
                    }
                    if store.hiddenStale > 0 {
                        Text(store.hiddenStale == 1 ? "1 runner offline for over a day is hidden." : "\(store.hiddenStale) runners offline for over a day are hidden.")
                            .font(.system(size: 11)).foregroundStyle(Theme.muted).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if store.showWelcome {
                        HStack(alignment: .firstTextBaseline) {
                            Text(Welcome.text).font(.system(size: 11)).foregroundStyle(Theme.muted)
                            Spacer()
                            Button("Got it") { store.dismissWelcome() }.buttonStyle(.plain).font(.system(size: 11, weight: .semibold))
                        }
                    }
                    if store.notificationsOff {
                        Text("Notifications are off for Hangar: stalls and failures won't alert you. Enable them in System Settings ▸ Notifications.")
                            .font(.system(size: 11)).foregroundStyle(Theme.problemText).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let t = store.tokenWarning {
                        Text(t).font(.system(size: 11)).foregroundStyle(Theme.problemText).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let e = store.errorMessage {
                        HStack(alignment: .firstTextBaseline) {
                            Text(e).font(.system(size: 11)).foregroundStyle(Theme.problemText).frame(maxWidth: .infinity, alignment: .leading)
                            // A Mac that does not answer is when its desktop is wanted.
                            ScreenSharingMenu(macs: store.screens).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text)
                            if store.needsLocalNetwork {
                                Button("Open Local Network settings") { NSWorkspace.shared.open(LocalNetwork.settingsURL) }
                                    .buttonStyle(.plain).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text)
                            }
                        }
                    }
                }
                .padding(.horizontal, 14).padding(.bottom, 14)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollIndicators(.automatic)
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: contentHeight > 0 ? min(contentHeight, max(200, maxContentHeight - footerHeight)) : nil)
        footer.padding(.horizontal, 20).padding(.bottom, 14)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
        }
        .foregroundStyle(Theme.text)
        .frame(minWidth: RunnerGrid.minWidth, idealWidth: RunnerGrid.minWidth, maxWidth: 1280)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .background {
            ZStack {
                Theme.windowShape.fill(Theme.glassFill)
                Color.clear.glassEffect(.regular, in: Theme.windowShape)
            }
            .ignoresSafeArea()
        }
        .background(WindowChrome())
        .onChange(of: phase) { _, p in store.windowVisible = (p == .active) }
    }

    /// Screen Sharing, and the two places the window doesn't otherwise show (also ⌥⌘C and ⌘,). Kept out of the title bar band, which swallows clicks.
    private var footer: some View {
        HStack(spacing: 14) {
            if let u = store.update {
                Button { NSWorkspace.shared.open(u.url) } label: { Label("Hangar \(u.version) is available", systemImage: "arrow.down.circle") }
                    .foregroundStyle(Theme.running).help("Open the release page to download it")
            }
            Spacer()
            ScreenSharingMenu(macs: store.screens)
            Button { openWindow(id: "capacity") } label: { Label("Capacity", systemImage: "chart.bar.xaxis") }
                .help("Capacity history (⌥⌘C)")
            SettingsLink { Label("Settings", systemImage: "gearshape") }
                .help("Settings (⌘,)")
        }
        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Theme.muted)
        .padding(.horizontal, 6)
    }

    /// Leave room for the title bar and Dock; beyond this the runner list scrolls.
    private var maxContentHeight: CGFloat { (NSScreen.main?.visibleFrame.height ?? 800) - 52 }

    private func header(now: Date) -> some View {
        let stale = store.isStale(now: now)
        return headerBody(now: now, stale: stale)
    }

    private func headerBody(now: Date, stale: Bool) -> some View {
        HStack {
            Text("Hangar").font(.system(size: 13, weight: .semibold))
            Text(store.settingUp ? "setting up…" : Freshness.ageText(lastSuccess: store.lastSuccess, now: now))
                .font(.system(size: 11)).foregroundStyle(stale ? Theme.problemText : Theme.muted)
            Spacer()
            let a = store.queue.count(for: .arm64), x = store.queue.count(for: .x86)
            let stuck = store.queue.stuckCount
            (Text("\(store.queue.count)").fontWeight(.bold) + Text(" queued · arm64 \(a) · x86 \(x)").foregroundColor(Theme.muted)
                + (stuck > 0 ? Text(" · \(stuck) stuck").foregroundColor(Theme.problemText).fontWeight(.semibold) : Text("")))
                .font(.system(size: 12)).monospacedDigit()
                .padding(.vertical, 4).padding(.horizontal, 10)
                .background(Theme.pill, in: Capsule())
        }
        .frame(height: 28).padding(.leading, 70).padding(.trailing, 6)
        // Sit level with the traffic lights, which live in the title bar area above the content.
        .offset(y: -22).padding(.bottom, -22)
    }
}

enum RunnerGrid {
    static let minWidth: CGFloat = 644
    /// Three cards at the narrowest width; another for each further card's width and gap.
    static func columns(width: CGFloat) -> Int { max(3, Int((width - 28 + 10) / 208)) }
}

/// Clear, shadowed window with the title bar folded into the glass; traffic lights stay system-drawn.
/// Also keeps the window on screen: it grows when runners are added, so pull it back into the visible area.
private struct WindowChrome: NSViewRepresentable {
    final class Coordinator {
        var observer: NSObjectProtocol?
        deinit { observer.map(NotificationCenter.default.removeObserver) }

        func keepOnScreen(_ w: NSWindow) {
            guard let area = w.screen?.visibleFrame else { return }
            var f = w.frame
            f.origin.y = max(f.origin.y, area.minY)                      // bottom edge inside the visible area
            f.origin.y = min(f.origin.y, area.maxY - f.height)           // top edge too (only bites if taller than the screen)
            f.origin.x = min(max(f.origin.x, area.minX), area.maxX - f.width)
            if f != w.frame { w.setFrame(f, display: true) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            guard let w = v.window else { return }
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = true
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.styleMask.insert(.fullSizeContentView)
            w.isMovableByWindowBackground = true
            let c = context.coordinator
            c.observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: w, queue: .main) { [weak c, weak w] _ in
                if let c, let w { c.keepOnScreen(w) }
            }
            c.keepOnScreen(w)
        }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {}
}

extension Array {
    /// Consecutive slices of at most `size` elements.
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [] }
        return stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}

/// One item per other Mac; choosing one opens macOS Screen Sharing to it. Absent when Hangar watches only this Mac.
struct ScreenSharingMenu: View {
    let macs: [ScreenSharing.Mac]

    var body: some View {
        if !macs.isEmpty {
            Menu {
                ForEach(macs) { mac in
                    Button { NSWorkspace.shared.open(mac.url) } label: { Text(verbatim: mac.name) }
                }
            } label: {
                HStack(spacing: 3) {
                    Label("Screen Sharing", systemImage: "rectangle.on.rectangle")
                    Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
                }
            }
            // A plain button, so it takes the size and colour of the controls beside it (a borderless menu ignores both).
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("See and control a Mac's desktop with macOS Screen Sharing")
        }
    }
}
