import SwiftUI

@main
struct HangarApp: App {
    @State private var store: MonitorStore
    @AppStorage(Config.Key.menuBar) private var menuBar = false

    init() {
        let args = CommandLine.arguments
        let demo = args.contains("--demo")
        if args.contains("--light") { NSApplication.shared.appearance = NSAppearance(named: .aqua) }     // for checking Light mode
        if args.contains("--dark") { NSApplication.shared.appearance = NSAppearance(named: .darkAqua) }
        let scenario: DemoBackend.Scenario = args.contains("--scenario-failed") ? .failed : args.contains("--scenario-unreachable") ? .unreachable : args.contains("--scenario-locked") ? .locked : args.contains("--scenario-offline") ? .offline : args.contains("--scenario-permission") ? .permission : args.contains("--scenario-pressure") ? .pressure : .stalled
        let backend: MonitorBackend = demo ? DemoBackend(scenario: scenario) : LiveBackend()
        URLCache.shared.removeAllCachedResponses()       // releases before 0.3.5 left private repo replies on disk here
        let s = MonitorStore(backend: backend)
        var action: ((MonitorStore) -> Void)?
        if demo, args.contains("--scenario-restarting") { action = { $0.restart("arm-02") } }
        if demo, args.contains("--scenario-paused") { action = { $0.toggleDrain("x86-01") } }
        if demo, args.contains("--scenario-priority") { action = { store in Task { await store.choosePriority("web") } } }
        if demo, args.contains("--scenario-pause") { action = { store in Task { await store.choosePause("mac-mini", entry: PauseEntry()) } } }
        if demo { s.recordHistory = false; s.memorySustain = 0; s.loadDemoHistory() }
        // The app is also the unit tests' host: there it must not contact real hosts, notify, or write the user's settings.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil { s.start(demoAction: action) }
        if demo, args.contains("--welcome") { s.showWelcome = true }
        _store = State(initialValue: s)
    }

    var body: some Scene {
        WindowGroup("Hangar", id: "main") {
            MonitorWindow(store: store)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(before: .toolbar) {
                Button("Refresh Now") { Task { await store.refresh() } }
                    .keyboardShortcut("r")
            }
            CommandGroup(after: .windowList) {
                CapacityMenuItem()
            }
        }
        Window("Capacity", id: "capacity") {
            CapacityView(store: store)
        }
        .windowResizability(.contentSize)
        Settings { SettingsView(store: store) }
        MenuBarExtra(isInserted: $menuBar) { MenuBarMenu(store: store) } label: { MenuBarLabel(store: store) }
    }
}

private struct CapacityMenuItem: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Capacity") { openWindow(id: "capacity") }.keyboardShortcut("c", modifiers: [.command, .option])
    }
}
