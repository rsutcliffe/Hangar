import SwiftUI

/// Work on its way through: waiting, running, done. The waiting stage says whether the queue is moving.
struct WorkFlow: Equatable {
    enum Tone: Equatable { case clear, moving, slowing, stuck }

    /// Jobs normally start within seconds, so five minutes is slow and fifteen is stuck.
    static let slowAfter: TimeInterval = 5 * 60
    static let stuckAfter: TimeInterval = 15 * 60

    var waiting: Int
    var longestWait: TimeInterval = 0
    /// Waiting jobs that no online runner can take.
    var noRunner = 0
    var running: Int
    var doneLastHour: Int? = nil

    var tone: Tone {
        if waiting == 0 { return .clear }
        if noRunner > 0 || longestWait >= Self.stuckAfter { return .stuck }
        return longestWait >= Self.slowAfter ? .slowing : .moving
    }

    var word: String {
        switch tone {
        case .clear: "Clear"
        case .moving: "Moving"
        case .slowing: "Slowing"
        case .stuck: "Stuck"
        }
    }

    var waitingDetail: String {
        if waiting == 0 { return "" }       // "0 Waiting, Clear" already says it
        if noRunner > 0 { return noRunner == 1 ? "1 has no runner" : "\(noRunner) have no runner" }
        return "Longest \(Format.duration(longestWait))"
    }

    var spoken: String {
        "\(waiting) waiting, \(word.lowercased())\(waitingDetail.isEmpty ? "" : ", " + waitingDetail.lowercased()). \(running) running."
            + (doneLastHour.map { " \($0) done in the last hour." } ?? "")
    }
}

/// The three stages in a row with arrows, or stacked where they do not fit.
struct WorkFlowStrip: View {
    var flow: WorkFlow

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 10) { stages(arrow: "arrow.right") }
            VStack(alignment: .leading, spacing: 8) { stages(arrow: "arrow.down") }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(flow.spoken)
    }

    @ViewBuilder private func stages(arrow: String) -> some View {
        stage("\(flow.waiting)", "Waiting", flow.waitingDetail, pill: true)
        Image(systemName: arrow).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 8)
        stage("\(flow.running)", "Running", "", pill: false)
        Image(systemName: arrow).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 8)
        stage(flow.doneLastHour.map { $0.formatted() } ?? "—", "Done, last hour", "", pill: false)
    }

    private func stage(_ count: String, _ label: String, _ detail: String, pill: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            // The pill has a line of its own: beside the figure it squeezed the figure out on a narrow phone.
            Text(verbatim: count).font(.title2.weight(.semibold)).monospacedDigit().lineLimit(1).fixedSize()
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            if pill {
                Text(flow.word).font(.caption.weight(.semibold)).lineLimit(1).fixedSize()
                    .foregroundStyle(flow.tone == .stuck ? Theme.onProblem : flow.tone == .slowing ? Theme.warnText : Color.primary)
                    .padding(.horizontal, 7).padding(.vertical, 1)
                    .background(flow.tone == .stuck ? AnyShapeStyle(Theme.problem) : flow.tone == .slowing ? AnyShapeStyle(Theme.warn.opacity(0.2)) : AnyShapeStyle(Theme.pill),
                                in: Capsule())
                    .padding(.top, 2)
            }
            if !detail.isEmpty {
                Text(verbatim: detail).font(.caption).lineLimit(1).fixedSize()
                    .foregroundStyle(flow.tone == .stuck ? Theme.problemText : flow.tone == .slowing ? Theme.warnText : Color.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
