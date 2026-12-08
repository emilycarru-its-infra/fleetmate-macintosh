import Foundation

/// The host's own notes on a pull request (pushes, votes, reviewer and status
/// changes). Push notes say nothing the commit list does not, and a busy
/// branch leaves dozens of them, so they are dropped; the rest are folded so
/// each distinct note shows once with how many times it happened. The same
/// rule as DevMate's `PullActivity`.
public enum PullRequestSystemNotes {
    public struct Entry: Hashable, Identifiable, Sendable {
        public let text: String
        public let count: Int
        public let date: Date?
        public var id: String { text }
    }

    /// Azure DevOps system thread kinds that only restate the commit list.
    public static func isHiddenThreadType(_ threadType: String?) -> Bool {
        threadType?.lowercased() == "refupdate"
    }

    /// Whether one comment is a push note to hide. Only a system comment can
    /// be: one in a RefUpdate thread, or one whose text is the push sentence.
    /// A person's comment is never hidden, whatever its thread claims to be.
    public static func isPushNote(commentType: String?, text: String, threadType: String?) -> Bool {
        guard commentType?.lowercased() == "system" else { return false }
        return isHiddenThreadType(threadType) || isRefUpdateText(text)
    }

    /// "The reference refs/heads/<branch> was updated.", in plain text or HTML.
    public static func isRefUpdateText(_ text: String) -> Bool {
        plainText(text).range(of: #"^The reference refs/\S+ was updated\.?$"#,
                              options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func plainText(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The system notes among `comments`, push notes dropped, each distinct
    /// text once with its count and latest date, newest first.
    public static func entries(_ comments: [PullRequestComment]) -> [Entry] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        var dates: [String: Date] = [:]
        for comment in comments where comment.isSystem {
            let text = plainText(comment.body)
            guard !text.isEmpty, !isRefUpdateText(text) else { continue }
            if counts[text] == nil { order.append(text) }
            counts[text, default: 0] += 1
            if let date = comment.date, date > (dates[text] ?? .distantPast) { dates[text] = date }
        }
        return order.enumerated()
            .map { (offset: $0.offset, entry: Entry(text: $0.element, count: counts[$0.element] ?? 1, date: dates[$0.element])) }
            .sorted { lhs, rhs in
                let left = lhs.entry.date ?? .distantPast
                let right = rhs.entry.date ?? .distantPast
                return left == right ? lhs.offset < rhs.offset : left > right
            }
            .map(\.entry)
    }
}
