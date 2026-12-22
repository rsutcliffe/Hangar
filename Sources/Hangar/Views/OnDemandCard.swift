import SwiftUI

/// Runners the orchestrator started for single jobs. They are not in any host's runner folders, so they never get a card of
/// their own; this lists the live ones, with the job each is running or a note that it is waiting for one.
struct OnDemandCard: View {
    let runners: [OnDemandRunner]
    let now: Date
    /// How long a job usually takes, once learned.
    var usual: (ActiveJob) -> Double? = { _ in nil }

    /// What a row says about the runner's job.
    static func status(for r: OnDemandRunner) -> String {
        guard let j = r.job else { return r.busy ? "Running a job" : "Waiting for a job" }
        // The job comes early so a long row loses the branch first.
        let work = j.jobName.isEmpty ? j.workflow : "\(j.workflow) / \(j.jobName)"
        return "\(work) · \(j.repo) \(j.numberLabel) · \(j.branch)"
    }

    var body: some View {
        CollapsibleSection(.onDemand, title: "On-demand runners", summary: .onDemand(runners)) {
            Text("\(runners.count)").font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.muted)
        } content: {
            ForEach(runners.prefix(6)) { r in
                Divider().overlay(Theme.line)
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(r.set).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        if let host = r.host { Text(host).font(.system(size: 10)).foregroundStyle(Theme.muted).lineLimit(1) }
                    }
                    .frame(width: 130, alignment: .leading)
                    JobLink(url: r.job?.url) {
                        Text(Self.status(for: r)).font(.system(size: 12)).foregroundStyle(r.job == nil ? Theme.muted : Theme.text)
                            .lineLimit(1).truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let j = r.job {
                        Text("step \(j.currentStep)/\(j.totalSteps)").font(.system(size: 10)).monospacedDigit()
                            .foregroundStyle(Theme.muted)
                        VStack(alignment: .trailing, spacing: 0) {
                            Text(Format.duration(now.timeIntervalSince(j.startedAt))).font(.system(size: 12)).monospacedDigit()
                            if let u = usual(j) { Text("usually \(Format.duration(u))").font(.system(size: 10)).monospacedDigit().foregroundStyle(Theme.muted) }
                        }
                        .frame(minWidth: 44, alignment: .trailing)
                    }
                }
                .padding(.vertical, 8)
            }
            if runners.count > 6 {
                Text("+\(runners.count - 6) more").font(.system(size: 11)).foregroundStyle(Theme.muted).padding(.top, 2)
            }
        }
    }
}
