import SwiftUI
import UserNotifications

/// The bell at the top of each page: switches this device's alerts on and off. Off until tapped.
struct AlertsButton: View {
    @AppStorage("phoneAlerts") private var on = false
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        Button { Task { await set(!on) } } label: {
            Label(on ? "Alerts on" : "Alerts off", systemImage: on ? "bell.fill" : "bell.slash")
        }
        .disabled(busy)
        .accessibilityHint(on ? "Stops alerts for failed and stalled jobs" : "Sends an alert when a job fails or a runner stalls")
        .alert("Alerts", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: failure ?? "") }
        // The push token can change, so ask again at each launch while alerts are on.
        .task { if on { UIApplication.shared.registerForRemoteNotifications() } }
    }

    private func set(_ wanted: Bool) async {
        busy = true
        defer { busy = false }
        do {
            if wanted {
                guard try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) else {
                    failure = "Notifications are off for Hangar. Switch them on in Settings, then tap the bell again."
                    return
                }
                UIApplication.shared.registerForRemoteNotifications()
            }
            try await CloudSnapshot.subscribe(wanted)
            on = wanted
        } catch {
            failure = "iCloud did not accept the change: \(error.localizedDescription)"
        }
    }
}
