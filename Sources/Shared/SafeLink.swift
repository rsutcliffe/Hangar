import Foundation

enum SafeLink {
    /// Job and run links come from GitHub's API and, on the phone, from iCloud; only https links on github.com are opened.
    static func github(_ s: String?) -> URL? {
        guard let s, let u = URL(string: s), u.scheme == "https", let h = u.host?.lowercased(), h == "github.com" || h == "www.github.com" else { return nil }
        return u
    }

    /// A job's link cut back to its run (`.../actions/runs/<id>`); nil when the link is not a job's.
    static func runPage(_ job: URL) -> URL? {
        let parts = job.pathComponents
        guard let at = parts.firstIndex(of: "runs"), parts.count > at + 2, parts[at + 2] == "job",
              var out = URLComponents(url: job, resolvingAgainstBaseURL: false) else { return nil }
        out.path = "/" + parts[1...(at + 1)].joined(separator: "/")
        out.query = nil; out.fragment = nil
        return out.url
    }
}
