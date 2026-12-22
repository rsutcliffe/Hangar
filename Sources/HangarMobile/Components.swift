import SwiftUI

/// A titled group of rows, in the shape of the system's grouped lists. Every section of the screen is one of these.
struct SectionBox<Content: View>: View {
    var title: String
    /// A short count or state beside the title.
    var trailing = ""
    /// Tints the box, for the problems section.
    var tint: Color? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                Text(verbatim: trailing).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(tint.map { AnyShapeStyle($0.opacity(0.12)) } ?? AnyShapeStyle(Color(.secondarySystemGroupedBackground)),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }
}

/// Rows with a hairline between them.
struct Rows<Item, Row: View>: View {
    var items: [Item]
    @ViewBuilder var row: (Item) -> Row

    var body: some View {
        ForEach(Array(items.enumerated()), id: \.offset) { index, item in
            if index > 0 { Divider().padding(.leading, 16) }
            row(item).padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
    }
}

/// The one line a section shows when it has nothing to list.
struct EmptyRow: View {
    var text: String
    var body: some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary)
            .padding(.horizontal, 16).padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A short label in a capsule: "On demand", or in red "No runner".
struct Tag: View {
    var text: String
    var problem = false
    var body: some View {
        Text(verbatim: text).font(.caption.weight(problem ? .semibold : .regular))
            .foregroundStyle(problem ? Theme.onProblem : Color.primary)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(problem ? Theme.problem : Theme.pill, in: Capsule())
    }
}

/// A row that opens its job on GitHub when it has a safe link; a plain row otherwise.
struct OpensOnGitHub<Label: View>: View {
    var url: String?
    @ViewBuilder var label: Label

    var body: some View {
        if let link = SafeLink.github(url) {
            Button { GitHubOpener.open(link) } label: { label.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isLink)
                .accessibilityHint("Opens the job on GitHub")
        } else {
            label
        }
    }
}

/// Opens a job in GitHub's app when the phone will hand it the link, and in the browser only when it will not. The
/// browser is often not signed in, and GitHub answers 404 there for a private repository.
@MainActor enum GitHubOpener {
    static func open(_ job: URL) {
        let app = UIApplication.shared
        app.open(job, options: [.universalLinksOnly: true]) { opened in
            if opened { return }
            // GitHub's app may take the run's page where it does not take one job's.
            guard let run = SafeLink.runPage(job) else { app.open(job); return }
            app.open(run, options: [.universalLinksOnly: true]) { opened in
                if !opened { app.open(job) }
            }
        }
    }
}

/// A row's title, with a small arrow after it when the row opens a link.
func rowTitle(_ text: String, link: String?) -> Text {
    guard SafeLink.github(link) != nil else { return Text(verbatim: text) }
    return Text(verbatim: text + " ") + Text(Image(systemName: "arrow.up.right")).font(.footnote.weight(.semibold)).foregroundColor(.secondary)
}

/// A large number over its label, as the Mac's throughput tiles.
struct Figure: View {
    var value: String
    var label: String
    var problem = false
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: value).font(.title2.weight(.semibold)).monospacedDigit()
                .foregroundStyle(problem ? Theme.problem : Color.primary).lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

extension Date {
    /// "20 seconds ago", "3 minutes ago".
    func ago(from now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(self))
        if seconds < 5 { return "just now" }
        if seconds < 60 { return "\(Int(seconds / 5) * 5) seconds ago" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return minutes == 1 ? "1 minute ago" : "\(minutes) minutes ago" }
        return "\(Format.duration(seconds)) ago"
    }
}
