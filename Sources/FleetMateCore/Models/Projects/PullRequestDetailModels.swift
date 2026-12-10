import Foundation

// MARK: - Unified PR detail

/// Everything the in-app PR viewer shows for one pull request, provider-
/// agnostic: DevOps and GitHub both reduce to this shape.
public struct PullRequestDetail: Sendable {
    /// Markdown (GitHub) or HTML (Azure DevOps) — MarkdownTextView detects.
    public var body: String?
    public var commits: [PullRequestCommit]
    public var comments: [PullRequestComment]
    public var files: [DiffFile]
    /// True when the file list or a file's content was capped for size.
    public var truncated: Bool
    /// The head commit it was read at, when the host says.
    public var headSHA: String?
    /// The branch it merges into, when the host says.
    public var baseRef: String?
    /// The base commit, when the host says.
    public var baseSHA: String?

    public init(body: String? = nil,
                commits: [PullRequestCommit] = [],
                comments: [PullRequestComment] = [],
                files: [DiffFile] = [],
                truncated: Bool = false,
                headSHA: String? = nil,
                baseRef: String? = nil,
                baseSHA: String? = nil) {
        self.headSHA = headSHA
        self.baseRef = baseRef
        self.baseSHA = baseSHA
        self.body = body
        self.commits = commits
        self.comments = comments
        self.files = files
        self.truncated = truncated
    }
}

public struct PullRequestCommit: Sendable, Identifiable, Hashable {
    /// Full SHA.
    public let id: String
    public let message: String
    public let authorName: String?
    public let date: Date?
    /// Browser link to the commit, when the provider hands one back.
    public let url: String?

    public var shortSha: String { String(id.prefix(8)) }
    /// First line of the message.
    public var subject: String {
        message.split(separator: "\n").first.map(String.init) ?? message
    }

    public init(id: String, message: String, authorName: String?, date: Date?, url: String? = nil) {
        self.id = id
        self.message = message
        self.authorName = authorName
        self.date = date
        self.url = url
    }
}

public struct PullRequestComment: Sendable, Identifiable, Hashable {
    public let id: String
    public let authorName: String
    /// Markdown (GitHub) or HTML (Azure DevOps).
    public let body: String
    public let date: Date?
    /// Vote/status noise like "X approved the pull request" — rendered
    /// smaller and gray rather than as a conversation entry.
    public let isSystem: Bool
    /// Deep link to the comment, when the provider hands one back.
    public let url: String?

    public init(id: String, authorName: String, body: String, date: Date?, isSystem: Bool, url: String? = nil) {
        self.id = id
        self.authorName = authorName
        self.body = body
        self.date = date
        self.isSystem = isSystem
        self.url = url
    }
}
