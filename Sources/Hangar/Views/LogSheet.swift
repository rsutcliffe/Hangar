import SwiftUI

/// The end of a job's log or a runner's worker log. Held in memory only.
struct LogSheet: View {
    let title: String
    let load: @MainActor () async throws -> String
    @Environment(\.dismiss) private var dismiss
    @State private var text: String?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: title).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: text ?? failure ?? "Reading the log…")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(failure == nil ? Theme.text : Theme.problemText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottomLeading)
            HStack {
                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text ?? "", forType: .string) }
                    .disabled(text == nil)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 720, height: 460)
        .task {
            do { text = try await load() }
            catch { failure = "Could not read the log: \((error as? LocalizedError)?.errorDescription ?? "the request failed")" }
        }
    }
}
