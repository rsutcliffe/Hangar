import SwiftUI

/// One line under the window's header, with at most one button. It is not part of any section, so collapsing never hides it.
struct StatusLine: View {
    let text: String
    var failed = false
    /// The button's title, its tooltip and what it does; nil for no button.
    var button: (title: String, help: String, action: () -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            // A Mac's error message can be part of it, so it is never read as Markdown.
            Text(verbatim: text).font(.system(size: 12, weight: .semibold)).foregroundStyle(failed ? Theme.problemText : Theme.text)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if let button {
                Button(button.title, action: button.action).buttonStyle(.plain).font(.system(size: 11, weight: .semibold))
                    .padding(.vertical, 2).padding(.horizontal, 10).background(Theme.pill, in: Capsule())
                    .help(button.help)
            }
        }
        .padding(.vertical, 10).padding(.horizontal, 16)
        .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
    }
}

/// Where priority stands, under the window's header.
struct PriorityLine: View {
    let status: PriorityStatus
    /// The orchestrator reports a priority now, whatever was last asked of it.
    let canStop: Bool
    let stop: () -> Void

    static func text(_ status: PriorityStatus) -> String? {
        switch status {
        case .off: nil
        case .asking: "Asking the orchestrator…"
        case .on(let repo, let until): "\(repo) first until \(until.formatted(date: .omitted, time: .shortened))"
        case .failed(let message): message
        }
    }

    var body: some View {
        if let text = Self.text(status) {
            StatusLine(text: text, failed: failed, button: canStop ? ("Stop", "End the priority", stop) : nil)
        }
    }

    private var failed: Bool { if case .failed = status { true } else { false } }
}

/// One Mac that is paused for CI, or was just asked to pause or resume, under the window's header. A pause that waits for
/// Resume stays here until it is resumed, so it cannot be forgotten behind a collapsed section.
struct PauseLine: View {
    let status: PauseStatus
    let now: Date
    let resume: () -> Void

    static func text(_ status: PauseStatus, now: Date, calendar: Calendar = .current) -> String {
        switch status {
        case .asking(let host, let pausing):
            return pausing ? "Asking the orchestrator to pause \(host)…" : "Asking the orchestrator to resume \(host)…"
        case .paused(let host, let until):
            guard let until else { return "\(host) is paused for CI until you resume it" }
            let time = until.formatted(date: .omitted, time: .shortened)
            if calendar.isDate(until, inSameDayAs: now) { return "\(host) is paused for CI until \(time)" }
            if calendar.isDate(until, inSameDayAs: now.addingTimeInterval(86_400)) { return "\(host) is paused for CI until \(time) tomorrow" }
            return "\(host) is paused for CI until \(until.formatted(date: .abbreviated, time: .shortened))"
        case .failed(_, let message, _):
            return message
        }
    }

    /// Resume is offered whenever the orchestrator reports the Mac paused, under a failure line too.
    static func canResume(_ status: PauseStatus) -> Bool {
        switch status {
        case .asking: false
        case .paused: true
        case .failed(_, _, let paused): paused
        }
    }

    var body: some View {
        StatusLine(text: Self.text(status, now: now), failed: failed,
                   button: Self.canResume(status) ? ("Resume", "Let \(status.host) take CI jobs again", resume) : nil)
    }

    private var failed: Bool { if case .failed = status { true } else { false } }
}
