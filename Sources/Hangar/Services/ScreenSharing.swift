import Foundation

/// Opens macOS Screen Sharing on another Mac. Hangar only builds the address: Screen Sharing asks for the password itself.
enum ScreenSharing {
    struct Mac: Equatable, Identifiable {
        var name: String
        var url: URL
        var id: String { url.absoluteString }
    }

    /// "me@mac-mini.local" -> vnc://me@mac-mini.local; nil for "local" and for anything that is not a plain SSH target.
    static func url(forTarget target: String) -> URL? {
        let parts = target.split(separator: "@", omittingEmptySubsequences: false).map(String.init)
        guard target != "local", Config.isSafeHost(target), parts.count <= 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        var c = URLComponents()
        c.scheme = "vnc"
        c.host = parts.last
        if parts.count == 2 { c.user = parts[0] }
        return c.url
    }

    /// The other Macs in the hosts setting, in that order, each named as its last successful probe named it, else by its address.
    static func macs(hosts: [String], labels: [String: String]) -> [Mac] {
        hosts.compactMap { t in
            url(forTarget: t).map { Mac(name: labels[t] ?? SnapshotParser.shortName(LocalNetwork.hostName(fromTarget: t)), url: $0) }
        }
    }
}
