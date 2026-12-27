import Foundation

enum LogText {
    static let lines = 200

    /// The last lines, without terminal colour codes.
    static func tail(_ text: String, lines: Int = lines) -> String {
        let plain = text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        // "\r\n" is one character to Swift, so it is made a plain newline before splitting.
        let all = plain.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        let kept = all.last?.isEmpty == true ? all.dropLast() : all[...]
        return kept.suffix(lines).joined(separator: "\n")
    }
}

/// Which job a GitHub job page is for: github.com/{owner}/{repo}/actions/runs/{run}/job/{job}.
struct JobRef: Equatable, Sendable {
    var owner: String
    var repo: String
    var job: Int

    init?(_ url: URL?) {
        guard let url, url.host == "github.com" else { return nil }
        let p = url.pathComponents.filter { $0 != "/" }
        guard p.count == 7, p[2] == "actions", p[3] == "runs", p[5] == "job", let job = Int(p[6]),
              Config.isSafeName(p[0]), Config.isSafeName(p[1]) else { return nil }
        owner = p[0]; repo = p[1]; self.job = job
    }
}
