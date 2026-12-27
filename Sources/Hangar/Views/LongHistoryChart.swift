import Charts
import SwiftUI

/// Day by day over the last 30 or 90 days.
struct LongHistorySection: View {
    let history: LongHistory
    let now: Date
    @State private var count = 30

    var body: some View {
        let days = history.days(count, now: now)
        if !days.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Divider().overlay(Theme.line)
                HStack {
                    Text("Longer history").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Picker("Days shown", selection: $count) { Text("30 days").tag(30); Text("90 days").tag(90) }
                        .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
                }
                Text("Only the hours Hangar was open are counted.").font(.system(size: 10)).foregroundStyle(Theme.muted)
                chart("Average jobs running", days: days, color: Theme.running) { $0.averageRunning }
                chart("Longest wait, minutes", days: days, color: Theme.problem) { Double($0.longestWaitSeconds) / 60 }
            }
        }
    }

    private func chart(_ title: String, days: [LongHistory.Day], color: Color, value: @escaping (LongHistory.Day) -> Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11)).foregroundStyle(Theme.muted)
            Chart(days) { d in
                BarMark(x: .value("Day", d.date, unit: .day), y: .value(title, value(d))).foregroundStyle(color)
            }
            .chartXScale(domain: now.addingTimeInterval(-Double(count - 1) * 86400)...now.addingTimeInterval(86400))
            .frame(height: 70)
        }
    }
}
