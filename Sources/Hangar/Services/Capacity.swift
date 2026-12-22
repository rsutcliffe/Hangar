import Foundation

/// The most on-demand runners the Macs may run at once: each Mac's `budget` in the orchestrator's config. It is a ceiling,
/// not a promise: the orchestrator also admits by free memory, so fewer may run.
enum RunnerLimit {
    /// Each Mac's budget by the orchestrator's name for it; nil when the text is not a config with budgets. Only the
    /// names and budgets are read.
    static func budgets(_ text: String) -> [String: Int]? {
        struct File: Decodable {
            struct Host: Decodable { var name: String?; var budget: Int? }
            var hosts: [Host]?
        }
        guard let file = try? JSONDecoder().decode(File.self, from: Data(text.utf8)) else { return nil }
        var out: [String: Int] = [:]
        for h in file.hosts ?? [] {
            // Bounded, so no number from a file can stretch a chart's axis.
            if let name = h.name, !name.isEmpty, let budget = h.budget, budget > 0 { out[name] = min(budget, 1_000) }
        }
        return out.isEmpty ? nil : out
    }

    /// The limit now: the budgets of the Macs that are not paused. nil when no budget is known or every Mac is paused.
    static func now(budgets: [String: Int]?, paused: Set<String>) -> Int? {
        guard let budgets else { return nil }
        let total = budgets.filter { !paused.contains($0.key) }.values.reduce(0, +)
        return total > 0 ? total : nil
    }
}
