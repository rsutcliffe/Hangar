import Foundation

enum SafeLink {
    /// Job and run links come from GitHub's API and, on the phone, from iCloud; only https links on github.com are opened.
    static func github(_ s: String?) -> URL? {
        guard let s, let u = URL(string: s), u.scheme == "https", let h = u.host?.lowercased(), h == "github.com" || h == "www.github.com" else { return nil }
        return u
    }
}
