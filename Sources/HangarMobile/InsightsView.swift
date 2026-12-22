import SwiftUI

/// The slower questions on their own tab: why jobs waited, whether the fleet is the right size, which days and jobs went wrong.
struct InsightsView: View {
    var snapshot: PhoneSnapshot?
    var now: Date
    @Environment(\.horizontalSizeClass) private var width

    var body: some View {
        if let insights = snapshot?.insights, !insights.isEmpty {
            let stale = snapshot?.isStale(now: now) ?? false
            Group {
                if width == .regular {
                    HStack(alignment: .top, spacing: 20) {
                        VStack(spacing: 28) { reasons(insights); waits(insights); calendar(insights) }
                        VStack(spacing: 28) { load(insights); fleet(insights); failures(insights) }
                    }
                } else {
                    VStack(spacing: 28) { reasons(insights); load(insights); fleet(insights); waits(insights); calendar(insights); failures(insights) }
                }
            }
            .opacity(stale ? 0.45 : 1)
            .padding(.top, 8)
        } else {
            ContentUnavailableView {
                Label("No insights yet", systemImage: "chart.bar.xaxis")
            } description: {
                Text("They come from the runner orchestrator's figures. Update Hangar on your Mac, and check it shows an Orchestrator section.")
            }
            .padding(.top, 60)
        }
    }

    @ViewBuilder private func reasons(_ i: Insights) -> some View {
        if !i.reasons.isEmpty { SectionBox(title: "Why jobs waited today") { WaitReasons(insights: i).padding(16) } }
    }
    @ViewBuilder private func load(_ i: Insights) -> some View {
        if !i.load.isEmpty { SectionBox(title: "Load map", trailing: "last 6 hours") { LoadMapChart(insights: i).padding(16) } }
    }
    @ViewBuilder private func fleet(_ i: Insights) -> some View {
        if !i.busiest.isEmpty, !i.budgets.isEmpty { SectionBox(title: "Would fewer Macs have coped?") { FleetCurveChart(insights: i).padding(16) } }
    }
    @ViewBuilder private func waits(_ i: Insights) -> some View {
        if !i.waits.isEmpty { SectionBox(title: "Every wait today") { WaitStripChart(insights: i).padding(16) } }
    }
    @ViewBuilder private func calendar(_ i: Insights) -> some View {
        if !i.days.isEmpty { SectionBox(title: "Waiting calendar") { WaitingCalendar(insights: i, now: now).padding(16) } }
    }
    @ViewBuilder private func failures(_ i: Insights) -> some View {
        if !i.failureRows.isEmpty { SectionBox(title: "Failure grid") { FailureGrid(insights: i).padding(16) } }
    }
}
