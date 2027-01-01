import Foundation

/// Builds the signed-in user's GitHub pull request queue across **every**
/// repository the token can see — not just the configured org/repo.
///
/// Auth reuses `GitHubTokenSource` (config token → `gh` CLI → env → Keychain →
/// Device Flow), so an SSO-authorized `gh` login is all that is needed.
public actor GitHubPullRequestService {
    private let client: GitHubGraphQLClient

    public init(config: GitHubProviderConfig, deviceFlowPrompt: ((String, URL) async -> Void)? = nil) {
        self.client = GitHubGraphQLClient(config: config, deviceFlowPrompt: deviceFlowPrompt)
    }

    /// The three `search` queries the queue is built from. `@me` resolves
    /// server-side to the token's owner, so no viewer lookup is needed.
    private static func searchQueries(includeDrafts: Bool) -> (created: String, assigned: String, review: String) {
        let base = "is:pr is:open archived:false"
        let draftFilter = includeDrafts ? "" : " -is:draft"
        return (
            created: "\(base)\(draftFilter) author:@me sort:updated-desc",
            assigned: "\(base) assignee:@me sort:updated-desc",
            review: "\(base) review-requested:@me sort:updated-desc"
        )
    }

    private static let pullRequestFragment = """
    fragment PullRequestFields on PullRequest {
      number
      title
      url
      isDraft
      state
      createdAt
      updatedAt
      mergeable
      baseRefName
      headRefName
      author { login }
      repository { name owner { login } }
      comments(last: 3) {
        totalCount
        nodes { databaseId author { login } body createdAt url }
      }
      reviews(last: 3) {
        nodes { databaseId author { login } body state submittedAt url }
      }
      reviewThreads(last: 3) {
        totalCount
        nodes {
          comments(last: 1) { nodes { databaseId author { login } body createdAt url path } }
        }
      }
      reviewRequests(first: 5) {
        nodes {
          requestedReviewer {
            ... on User { login name }
            ... on Team { name }
          }
        }
      }
      latestReviews(first: 5) {
        nodes { state author { login } }
      }
    }
    """

    /// Fetch the queue. Never partially throws — a failure in any single search
    /// surfaces as a `PullRequestQueueError` alongside whatever else succeeded.
    ///
    /// - Parameters:
    ///   - limit: Max results per search query. GitHub's search API caps a single
    ///     page at 100; beyond that the queue would need cursor paging.
    ///   - includeDrafts: Draft PRs you authored are usually noise in a review
    ///     queue; PRs assigned to you are included regardless.
    public func getMyPullRequests(limit: Int = 100, includeDrafts: Bool = true, fullSync: Bool = false) async -> PullRequestQueue {
        let queries = Self.searchQueries(includeDrafts: includeDrafts)
        let outcome = await runSearches([
            Search(query: queries.created, relation: .createdByMe),
            Search(query: queries.assigned, relation: .assignedToMe),
            Search(query: queries.review, relation: .assignedToMe),
        ], limit: limit, fullSync: fullSync)

        var queue = PullRequestQueue()
        for pr in outcome.pullRequests { queue.insert(pr) }
        if let message = outcome.error {
            dbg.error("GitHub getMyPullRequests failed: \(message)", category: "github")
            queue.errors.append(PullRequestQueueError(source: .gitHub, message: message))
        }
        dbg.info("GitHub getMyPullRequests → \(queue.pullRequests.count) PRs", category: "github")
        return queue
    }

    /// The wider queue the Code section shows: everything `getMyPullRequests`
    /// returns, plus PRs the user is merely involved in and every open PR in
    /// the given owners' repositories (`user:<owner>` matches orgs and users).
    ///
    /// Owners are deduplicated case-insensitively. Each extra owner costs one
    /// search point, so a handful is fine and dozens is not.
    public func getOpenPullRequests(owners: [String], limit: Int = 100, fullSync: Bool = false) async -> PullRequestQueue {
        var queue = await getMyPullRequests(limit: limit, fullSync: fullSync)

        var seen: Set<String> = []
        let ownerList = owners
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }

        var searches: [Search] = [
            Search(query: "is:pr is:open archived:false involves:@me sort:updated-desc", relation: .involved)
        ]
        searches += ownerList.map {
            Search(query: "is:pr is:open archived:false user:\($0) sort:updated-desc", relation: .organization)
        }

        let outcome = await runSearches(searches, limit: limit, fullSync: fullSync)
        for pr in outcome.pullRequests { queue.insert(pr) }
        if let message = outcome.error {
            queue.errors.append(PullRequestQueueError(source: .gitHub, message: message))
        }
        dbg.info("GitHub getOpenPullRequests(owners: \(ownerList.count)) → \(queue.pullRequests.count) PRs", category: "github")
        return queue
    }

    private struct Search {
        let query: String
        let relation: PullRequestRelation
    }

    private struct SearchOutcome {
        var pullRequests: [UnifiedPullRequest] = []
        var error: String?
    }

    /// GitHub caps a single GraphQL request by the nodes it *could* return,
    /// and a dozen aliased searches at 100 rows each with nested comments
    /// blows past it ("Resource limits for this query exceeded"). Searches
    /// therefore run in small batches; when a batch trips the limit it is
    /// split in half and retried, down to one search at half the rows, so
    /// the queue degrades instead of failing.
    private func runSearches(_ searches: [Search], limit: Int, fullSync: Bool = false, batchSize: Int = 3) async -> SearchOutcome {
        var outcome = SearchOutcome()
        var index = 0
        while index < searches.count {
            let batch = Array(searches[index..<min(index + batchSize, searches.count)])
            do {
                outcome.pullRequests += try await execute(batch: batch, limit: limit, fullSync: fullSync)
                index += batch.count
            } catch {
                let message = error.localizedDescription
                let overLimit = message.localizedCaseInsensitiveContains("resource limits")
                if overLimit, batch.count > 1 {
                    // Re-run this window with a smaller batch.
                    let smaller = await runSearches(batch, limit: limit, fullSync: fullSync, batchSize: max(1, batch.count / 2))
                    outcome.pullRequests += smaller.pullRequests
                    if let inner = smaller.error { outcome.error = inner }
                    index += batch.count
                } else if overLimit, limit > 25 {
                    let smaller = await runSearches(batch, limit: limit / 2, fullSync: fullSync, batchSize: 1)
                    outcome.pullRequests += smaller.pullRequests
                    if let inner = smaller.error { outcome.error = inner }
                    index += batch.count
                } else {
                    dbg.error("GitHub search batch failed: \(message)", category: "github")
                    outcome.error = message
                    // A rate limit or auth failure will hit every batch; stop.
                    if message.localizedCaseInsensitiveContains("rate limit")
                        || message.contains("No GitHub authentication token") {
                        break
                    }
                    index += batch.count
                }
            }
        }
        return outcome
    }

    /// Run a batch of searches. A search synced in the last day asks GitHub
    /// only for rows updated since its last sync and merges them into the
    /// stored rows (`GitHubLocalCache`); otherwise, or on `fullSync`, it
    /// fetches everything and replaces them.
    private func execute(batch: [Search], limit: Int, fullSync: Bool) async throws -> [UnifiedPullRequest] {
        let cache = GitHubLocalCache.shared
        let now = Date()
        let plans: [(search: Search, key: String, stored: GitHubLocalCache.SearchSnapshot?, query: String)] = batch.map { search in
            let key = "pr-search|\(search.query)|\(limit)"
            let stored = fullSync ? nil : cache.searchSnapshot(for: key)
            let fresh = stored.map { now.timeIntervalSince($0.fullSyncAt) < GitHubLocalCache.fullResyncInterval } ?? false
            let query = fresh ? GitHubSearchDelta.deltaQuery(for: search.query, since: stored!.syncedAt) : search.query
            return (search, key, fresh ? stored : nil, query)
        }

        var aliases: [String] = []
        var declarations: [String] = ["$first: Int!"]
        var variables: [String: Any] = ["first": limit]
        for (index, plan) in plans.enumerated() {
            aliases.append("s\(index): search(query: $q\(index), type: ISSUE, first: $first) { nodes { ...PullRequestFields } }")
            declarations.append("$q\(index): String!")
            variables["q\(index)"] = plan.query
        }
        let query = """
        \(Self.pullRequestFragment)
        query(\(declarations.joined(separator: ", "))) {
          \(aliases.joined(separator: "\n  "))
        }
        """
        let data = try await client.executeRaw(query: query, variables: variables)
        var out: [UnifiedPullRequest] = []
        for (index, plan) in plans.enumerated() {
            let nodes = (data["s\(index)"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
            let rows: [[String: Any]]
            if let stored = plan.stored {
                rows = GitHubSearchDelta.merge(stored: GitHubSearchDelta.decode(stored.nodes), changes: nodes)
                cache.storeSearch(.init(nodes: GitHubSearchDelta.encode(rows), syncedAt: now, fullSyncAt: stored.fullSyncAt),
                                  for: plan.key)
                dbg.info("GitHub search delta: \(nodes.count) changed, \(rows.count) kept — \(plan.search.query)", category: "github")
            } else {
                rows = nodes
                cache.storeSearch(.init(nodes: GitHubSearchDelta.encode(rows), syncedAt: now, fullSyncAt: now), for: plan.key)
            }
            out += rows.compactMap { Self.map($0, relation: plan.search.relation) }
        }
        return out
    }

    /// Owners the signed-in user belongs to: their own login plus every
    /// organization membership the token can see. Feeds `getOpenPullRequests`.
    public func getViewerOwners() async throws -> [String] {
        let data = try await client.executeRaw(query: """
        query { viewer { login organizations(first: 50) { nodes { login } } } }
        """)
        guard let viewer = data["viewer"] as? [String: Any] else { return [] }
        var owners: [String] = []
        if let login = viewer["login"] as? String { owners.append(login) }
        let orgs = (viewer["organizations"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        owners.append(contentsOf: orgs.compactMap { $0["login"] as? String })
        return owners
    }

    /// One pull request by coordinates, in the queue's unified shape — used to
    /// open a PR the inbox points at that the queue has not loaded.
    public func getPullRequest(owner: String, repo: String, number: Int) async throws -> UnifiedPullRequest? {
        let query = """
        \(Self.pullRequestFragment)
        query($owner: String!, $repo: String!, $number: Int!) {
          repository(owner: $owner, name: $repo) {
            pullRequest(number: $number) { ...PullRequestFields }
          }
        }
        """
        let data = try await client.executeRaw(query: query, variables: [
            "owner": owner, "repo": repo, "number": number
        ])
        guard let node = (data["repository"] as? [String: Any])?["pullRequest"] as? [String: Any] else { return nil }
        return Self.map(node, relation: .involved)
    }

    /// Whether a usable GitHub token is reachable, without surfacing a login UI.
    public func isAuthenticated() async -> Bool {
        (try? await client.authenticate()) ?? false
    }

    // MARK: - PR detail (REST)

    /// Everything the in-app viewer needs for one PR: body, commits, comments
    /// and per-file diffs. REST rather than GraphQL because `/pulls/{n}/files`
    /// hands back ready-made unified-diff `patch` hunks per file.
    public func getPullRequestDetail(owner: String, repo: String, number: Int) async throws -> PullRequestDetail {
        let base = "/repos/\(owner)/\(repo)"
        let decoder = JSONDecoder()

        async let prData = client.executeREST(path: "\(base)/pulls/\(number)")
        async let commitsData = client.executeREST(path: "\(base)/pulls/\(number)/commits?per_page=100")
        async let commentsData = client.executeREST(path: "\(base)/issues/\(number)/comments?per_page=100")
        async let filesData = client.executeREST(path: "\(base)/pulls/\(number)/files?per_page=100")

        let pr = try decoder.decode(RestPullRequest.self, from: try await prData)
        let commits = try decoder.decode([RestCommit].self, from: try await commitsData)
        let comments = try decoder.decode([RestComment].self, from: try await commentsData)
        let files = try decoder.decode([RestFile].self, from: try await filesData)

        let diffFiles: [DiffFile] = files.map { file in
            if let patch = file.patch {
                return DiffParser.parseBareHunks(patch, fileName: file.filename)
            }
            // Binary or too-large — GitHub omits the patch.
            return DiffFile(headerLines: [], oldPath: file.filename, newPath: file.filename)
        }

        return PullRequestDetail(
            body: pr.body,
            commits: commits.map {
                PullRequestCommit(
                    id: $0.sha,
                    message: $0.commit.message,
                    authorName: $0.commit.author?.name ?? $0.author?.login,
                    date: PullRequestDateParser.parse($0.commit.author?.date)
                )
            },
            comments: comments.map {
                PullRequestComment(
                    id: String($0.id),
                    authorName: $0.user?.login ?? "unknown",
                    body: $0.body ?? "",
                    date: PullRequestDateParser.parse($0.createdAt),
                    isSystem: false
                )
            },
            files: diffFiles,
            truncated: files.count >= 100,
            headSHA: pr.head?.sha,
            baseRef: pr.base?.ref,
            baseSHA: pr.base?.sha
        )
    }

    // MARK: - Commits

    /// Repositories under each owner pushed to since `since`, with their
    /// latest default-branch commits. One GraphQL request for all owners.
    public func getRecentCommits(owners: [String], since: Date, perRepo: Int = 10, reposPerOwner: Int = 30,
                                 fullSync: Bool = false) async throws -> [RepositoryCommits] {
        var seen: Set<String> = []
        let ownerList = owners
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        guard !ownerList.isEmpty else { return [] }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        // Synced within the day: ask only for commits since the last sync and
        // merge them into the stored repositories.
        let cacheKey = "commits|\(ownerList.map { $0.lowercased() }.sorted().joined(separator: ","))|\(perRepo)|\(reposPerOwner)"
        let now = Date()
        let stored = fullSync ? nil : GitHubLocalCache.shared.searchSnapshot(for: cacheKey)
        let delta = stored.flatMap { now.timeIntervalSince($0.fullSyncAt) < GitHubLocalCache.fullResyncInterval ? $0 : nil }
        let fetchSince = delta.map { max(since, $0.syncedAt.addingTimeInterval(-GitHubSearchDelta.overlap)) } ?? since
        let sinceString = formatter.string(from: fetchSince)
        let sinceDay = String(sinceString.prefix(10))

        var aliases: [String] = []
        var declarations: [String] = ["$since: GitTimestamp!", "$perRepo: Int!", "$repos: Int!"]
        var variables: [String: Any] = ["since": sinceString, "perRepo": perRepo, "repos": reposPerOwner]
        for (index, owner) in ownerList.enumerated() {
            declarations.append("$owner\(index): String!")
            variables["owner\(index)"] = "user:\(owner) pushed:>=\(sinceDay) sort:updated-desc"
            aliases.append("""
            owner\(index): search(query: $owner\(index), type: REPOSITORY, first: $repos) {
              nodes {
                ... on Repository {
                  name url owner { login }
                  defaultBranchRef {
                    name
                    target {
                      ... on Commit {
                        history(first: $perRepo, since: $since) {
                          nodes { oid message messageHeadline committedDate url parents { totalCount } author { name user { login } } }
                        }
                      }
                    }
                  }
                }
              }
            }
            """)
        }
        let query = "query(\(declarations.joined(separator: ", "))) {\n\(aliases.joined(separator: "\n"))\n}"
        let data = try await client.executeRaw(query: query, variables: variables)

        var fetched: [[String: Any]] = []
        for index in ownerList.indices {
            fetched += (data["owner\(index)"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        }
        let windowStart = formatter.string(from: since)
        let repoNodes: [[String: Any]]
        if let delta {
            repoNodes = Self.mergeCommitNodes(stored: GitHubSearchDelta.decode(delta.nodes), changes: fetched,
                                              windowStart: windowStart, perRepo: perRepo)
            GitHubLocalCache.shared.storeSearch(.init(nodes: GitHubSearchDelta.encode(repoNodes), syncedAt: now,
                                                      fullSyncAt: delta.fullSyncAt), for: cacheKey)
            dbg.info("GitHub commits delta: \(fetched.count) repos changed, \(repoNodes.count) kept", category: "github")
        } else {
            repoNodes = fetched
            GitHubLocalCache.shared.storeSearch(.init(nodes: GitHubSearchDelta.encode(repoNodes), syncedAt: now,
                                                      fullSyncAt: now), for: cacheKey)
        }

        var out: [RepositoryCommits] = []
        do {
            for node in repoNodes {
                guard let name = node["name"] as? String,
                      let url = node["url"] as? String,
                      let owner = (node["owner"] as? [String: Any])?["login"] as? String
                else { continue }
                let branchRef = node["defaultBranchRef"] as? [String: Any]
                let history = ((branchRef?["target"] as? [String: Any])?["history"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
                let commits: [PullRequestCommit] = history.compactMap { commit in
                    guard let oid = commit["oid"] as? String else { return nil }
                    let parentCount = (commit["parents"] as? [String: Any])?["totalCount"] as? Int
                    let message = commit["message"] as? String ?? commit["messageHeadline"] as? String ?? ""
                    // Pull-request merge commits carry no change of their own.
                    if MergeCommitFilter.isMerge(message: message, parentCount: parentCount) { return nil }
                    let author = commit["author"] as? [String: Any]
                    let login = (author?["user"] as? [String: Any])?["login"] as? String
                    return PullRequestCommit(
                        id: oid,
                        message: commit["message"] as? String ?? commit["messageHeadline"] as? String ?? "",
                        authorName: login ?? author?["name"] as? String,
                        date: PullRequestDateParser.parse(commit["committedDate"] as? String),
                        url: commit["url"] as? String
                    )
                }
                guard !commits.isEmpty else { continue }
                out.append(RepositoryCommits(
                    source: .gitHub,
                    container: owner,
                    repository: name,
                    webUrl: url,
                    defaultBranch: branchRef?["name"] as? String,
                    commits: commits
                ))
            }
        }

        // and the org original); keep the first, newest activity first.
        var unique: [String: RepositoryCommits] = [:]
        for repo in out where unique[repo.id] == nil { unique[repo.id] = repo }
        let result = unique.values.sorted { $0.latestDate > $1.latestDate }
        dbg.info("GitHub getRecentCommits(owners: \(ownerList.count)) → \(result.count) repos", category: "github")
        return result
    }

    /// Fold newly fetched repository nodes into the stored ones: commits are
    /// matched by oid, anything older than the window drops, newest first,
    /// at most `perRepo` per repository.
    static func mergeCommitNodes(stored: [[String: Any]], changes: [[String: Any]],
                                 windowStart: String, perRepo: Int) -> [[String: Any]] {
        func history(_ node: [String: Any]) -> [[String: Any]] {
            ((node["defaultBranchRef"] as? [String: Any])?["target"] as? [String: Any])
                .flatMap { ($0["history"] as? [String: Any])?["nodes"] as? [[String: Any]] } ?? []
        }
        func with(_ node: [String: Any], history commits: [[String: Any]]) -> [String: Any] {
            var node = node
            var ref = node["defaultBranchRef"] as? [String: Any] ?? [:]
            var target = ref["target"] as? [String: Any] ?? [:]
            target["history"] = ["nodes": commits]
            ref["target"] = target
            node["defaultBranchRef"] = ref
            return node
        }
        var byURL: [String: [String: Any]] = [:]
        var order: [String] = []
        for node in stored + changes {
            guard let url = node["url"] as? String else { continue }
            guard let existing = byURL[url] else {
                order.append(url)
                byURL[url] = node
                continue
            }
            var commits: [String: [String: Any]] = [:]
            for commit in history(existing) + history(node) {
                if let oid = commit["oid"] as? String { commits[oid] = commit }
            }
            let merged = commits.values
                .filter { ($0["committedDate"] as? String ?? "") >= windowStart }
                .sorted { ($0["committedDate"] as? String ?? "") > ($1["committedDate"] as? String ?? "") }
            byURL[url] = with(node, history: Array(merged.prefix(perRepo)))
        }
        return order.compactMap { node -> [String: Any]? in
            guard let node = byURL[node] else { return nil }
            let kept = history(node).filter { ($0["committedDate"] as? String ?? "") >= windowStart }
            return kept.isEmpty ? nil : with(node, history: kept)
        }
    }


    /// Full message and per-file diff for one commit.
    public func getCommitDetail(owner: String, repo: String, sha: String) async throws -> CommitDetail {
        let data = try await client.executeREST(path: "/repos/\(owner)/\(repo)/commits/\(sha)")
        let commit = try JSONDecoder().decode(RestCommitDetail.self, from: data)
        let files = commit.files ?? []
        let diffFiles: [DiffFile] = files.map { file in
            if let patch = file.patch {
                return DiffParser.parseBareHunks(patch, fileName: file.filename)
            }
            return DiffFile(headerLines: [], oldPath: file.filename, newPath: file.filename)
        }
        return CommitDetail(
            message: commit.commit.message,
            files: diffFiles,
            changes: files.map { CommitChange(path: $0.filename, changeType: $0.status ?? "edit") },
            additions: commit.stats?.additions ?? 0,
            deletions: commit.stats?.deletions ?? 0,
            truncated: files.count >= 300
        )
    }

    private struct RestCommitDetail: Decodable {
        let commit: Inner
        let files: [File]?
        let stats: Stats?
        struct Inner: Decodable { let message: String }
        struct File: Decodable {
            let filename: String
            let status: String?
            let patch: String?
        }
        struct Stats: Decodable {
            let additions: Int?
            let deletions: Int?
        }
    }

    // MARK: - PR actions (REST + GraphQL)

    private enum ReviewEvent: String, Sendable {
        case approve = "APPROVE"
        case requestChanges = "REQUEST_CHANGES"
        case comment = "COMMENT"
    }

    /// Submits a review. GitHub requires a body for request-changes and
    /// comment reviews; approvals may be empty.
    private func submitReview(owner: String, repo: String, number: Int, event: ReviewEvent, body: String?) async throws {
        var payload: [String: Any] = ["event": event.rawValue]
        if let body, !body.isEmpty { payload["body"] = body }
        _ = try await client.executeREST(
            method: "POST",
            path: "/repos/\(owner)/\(repo)/pulls/\(number)/reviews",
            body: payload
        )
        dbg.info("GitHub submitReview \(owner)/\(repo)#\(number) \(event.rawValue)", category: "github")
    }

    public func approve(owner: String, repo: String, number: Int) async throws {
        try await submitReview(owner: owner, repo: repo, number: number, event: .approve, body: nil)
    }

    public func requestChanges(owner: String, repo: String, number: Int, body: String) async throws {
        try await submitReview(owner: owner, repo: repo, number: number, event: .requestChanges, body: body)
    }

    /// A plain conversation comment (not a review).
    public func comment(owner: String, repo: String, number: Int, body: String) async throws {
        _ = try await client.executeREST(
            method: "POST",
            path: "/repos/\(owner)/\(repo)/issues/\(number)/comments",
            body: ["body": body]
        )
    }

    /// Whether `branch` still holds `sha`, the commit a pull request was
    /// compared with. A force push that dropped it answers false. GitHub's own
    /// record of the base commit does not follow the branch, so the branch
    /// itself is compared, and never from the cache.
    public func branch(_ branch: String, holds sha: String, owner: String, repo: String) async throws -> Bool {
        let data = try await client.executeREST(path: Self.comparePath(owner: owner, repo: repo, sha: sha, branch: branch),
                                                useCache: false)
        return Self.holdsBase(compareStatus: try JSONDecoder().decode(RestCompare.self, from: data).status)
    }

    private struct RestCompare: Decodable { let status: String }

    static func comparePath(owner: String, repo: String, sha: String, branch: String) -> String {
        let allowed = CharacterSet(charactersIn: "-._~/abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        let name = branch.addingPercentEncoding(withAllowedCharacters: allowed) ?? branch
        return "/repos/\(owner)/\(repo)/compare/\(sha)...\(name)?per_page=1"
    }

    /// The branch moved on from the commit, or is at it. "behind" and
    /// "diverged" mean the commit is no longer in its history.
    static func holdsBase(compareStatus: String) -> Bool { compareStatus == "ahead" || compareStatus == "identical" }

    /// Merges the pull request. With `headSHA`, GitHub refuses the merge if
    /// the head has moved since it was read.
    public func merge(owner: String, repo: String, number: Int, method: PullRequestMergeMethod,
                      headSHA: String? = nil) async throws {
        var body: [String: Any] = ["merge_method": method.rawValue]
        if let headSHA, !headSHA.isEmpty { body["sha"] = headSHA }
        _ = try await client.executeREST(
            method: "PUT",
            path: "/repos/\(owner)/\(repo)/pulls/\(number)/merge",
            body: body
        )
        dbg.info("GitHub merged \(owner)/\(repo)#\(number) via \(method.rawValue)", category: "github")
    }

    public func close(owner: String, repo: String, number: Int) async throws {
        _ = try await client.executeREST(
            method: "PATCH",
            path: "/repos/\(owner)/\(repo)/pulls/\(number)",
            body: ["state": "closed"]
        )
    }

    /// Converts between draft and ready for review. Both mutations need the
    /// PR's node id, so this is one lookup plus one mutation.
    public func setReady(owner: String, repo: String, number: Int, ready: Bool) async throws {
        let lookup = try await client.executeRaw(query: """
        query($owner: String!, $repo: String!, $number: Int!) {
          repository(owner: $owner, name: $repo) { pullRequest(number: $number) { id } }
        }
        """, variables: ["owner": owner, "repo": repo, "number": number])
        guard let nodeId = ((lookup["repository"] as? [String: Any])?["pullRequest"] as? [String: Any])?["id"] as? String else {
            throw GitHubGraphQLError.noData
        }
        let mutation = ready
            ? "mutation($id: ID!) { markPullRequestReadyForReview(input: {pullRequestId: $id}) { pullRequest { isDraft } } }"
            : "mutation($id: ID!) { convertPullRequestToDraft(input: {pullRequestId: $id}) { pullRequest { isDraft } } }"
        _ = try await client.executeRaw(query: mutation, variables: ["id": nodeId])
    }

    /// CI checks and commit statuses on the head commit, normalized.
    public func getChecks(owner: String, repo: String, number: Int) async throws -> [PullRequestCheck] {
        let query = """
        query($owner: String!, $repo: String!, $number: Int!) {
          repository(owner: $owner, name: $repo) {
            pullRequest(number: $number) {
              commits(last: 1) {
                nodes {
                  commit {
                    statusCheckRollup {
                      contexts(first: 100) {
                        nodes {
                          __typename
                          ... on CheckRun {
                            name status conclusion detailsUrl
                            isRequired(pullRequestNumber: $number)
                          }
                          ... on StatusContext {
                            context state targetUrl
                            isRequired(pullRequestNumber: $number)
                          }
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }
        """
        let data = try await client.executeRaw(query: query, variables: ["owner": owner, "repo": repo, "number": number])
        let commits = (((data["repository"] as? [String: Any])?["pullRequest"] as? [String: Any])?["commits"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        let rollup = ((commits.first?["commit"] as? [String: Any])?["statusCheckRollup"] as? [String: Any])
        let contexts = (rollup?["contexts"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []

        return contexts.compactMap { node in
            let required = node["isRequired"] as? Bool ?? false
            switch node["__typename"] as? String {
            case "CheckRun":
                let name = node["name"] as? String ?? "check"
                let state: PullRequestCheckState
                if (node["status"] as? String)?.uppercased() != "COMPLETED" {
                    state = .pending
                } else {
                    switch (node["conclusion"] as? String)?.uppercased() {
                    case "SUCCESS": state = .success
                    case "FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE": state = .failure
                    case "SKIPPED": state = .skipped
                    default: state = .neutral
                    }
                }
                return PullRequestCheck(name: name, state: state, detailsUrl: node["detailsUrl"] as? String, isRequired: required)
            case "StatusContext":
                let name = node["context"] as? String ?? "status"
                let state: PullRequestCheckState
                switch (node["state"] as? String)?.uppercased() {
                case "SUCCESS": state = .success
                case "FAILURE", "ERROR": state = .failure
                case "PENDING", "EXPECTED": state = .pending
                default: state = .neutral
                }
                return PullRequestCheck(name: name, state: state, detailsUrl: node["targetUrl"] as? String, isRequired: required)
            default:
                return nil
            }
        }
    }

    private struct RestPullRequest: Decodable {
        let body: String?
        let head: Ref?
        let base: Ref?
        struct Ref: Decodable {
            let ref: String?
            let sha: String?
        }
    }

    private struct RestCommit: Decodable {
        let sha: String
        let commit: Inner
        let author: RestUser?
        struct Inner: Decodable {
            let message: String
            let author: Signature?
        }
        struct Signature: Decodable {
            let name: String?
            let date: String?
        }
    }

    private struct RestUser: Decodable {
        let login: String?
    }

    private struct RestComment: Decodable {
        let id: Int
        let user: RestUser?
        let body: String?
        let createdAt: String?
        enum CodingKeys: String, CodingKey {
            case id, user, body
            case createdAt = "created_at"
        }
    }

    private struct RestFile: Decodable {
        let filename: String
        let patch: String?
    }

    // MARK: - Issues

    /// Open issues involving the signed-in account (author, assignee or
    /// mention), newest activity first. Throws so the caller can distinguish a
    /// rate limit from "no issues".
    public func getMyIssues(limit: Int = 50) async throws -> [GitHubIssueSummary] {
        let query = """
        query($q: String!, $first: Int!) {
          search(query: $q, type: ISSUE, first: $first) {
            nodes {
              ... on Issue {
                number
                title
                url
                state
                updatedAt
                author { login }
                repository { nameWithOwner }
              }
            }
          }
        }
        """
        let data = try await client.executeRaw(query: query, variables: [
            "q": "is:issue is:open archived:false involves:@me sort:updated-desc",
            "first": limit
        ])

        let nodes = (data["search"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        let issues: [GitHubIssueSummary] = nodes.compactMap { node in
            guard
                let number = node["number"] as? Int,
                let url = node["url"] as? String,
                let repo = (node["repository"] as? [String: Any])?["nameWithOwner"] as? String
            else { return nil }
            return GitHubIssueSummary(
                number: number,
                title: node["title"] as? String ?? "(untitled)",
                repository: repo,
                state: (node["state"] as? String)?.capitalized ?? "Open",
                authorLogin: (node["author"] as? [String: Any])?["login"] as? String,
                updatedAt: PullRequestDateParser.parse(node["updatedAt"] as? String),
                webUrl: url
            )
        }
        dbg.info("GitHub getMyIssues → \(issues.count) issues", category: "github")
        return issues
    }

    // MARK: - Mapping

    private func absorb(
        _ data: [String: Any],
        key: String,
        relation: PullRequestRelation,
        into queue: inout PullRequestQueue
    ) {
        let nodes = (data[key] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        for node in nodes {
            // `search(type: ISSUE)` also returns issues; those decode without a
            // `number`/`repository` pair we can use, so skip anything incomplete.
            guard let pr = Self.map(node, relation: relation) else { continue }
            queue.insert(pr)
        }
    }

    private static func map(_ node: [String: Any], relation: PullRequestRelation) -> UnifiedPullRequest? {
        guard
            let number = node["number"] as? Int,
            let url = node["url"] as? String,
            let repository = node["repository"] as? [String: Any],
            let repoName = repository["name"] as? String,
            let owner = (repository["owner"] as? [String: Any])?["login"] as? String
        else { return nil }

        let isDraft = node["isDraft"] as? Bool ?? false
        let rawState = (node["state"] as? String)?.uppercased()
        let state: PullRequestState
        switch rawState {
        case "MERGED": state = .merged
        case "CLOSED": state = .closed
        default:       state = isDraft ? .draft : .open
        }

        // Reviewers = everyone a review is requested from, overlaid with whoever
        // has already left one, so the vote pips reflect current standing.
        var reviewersByName: [String: PullRequestReviewer] = [:]

        let requested = (node["reviewRequests"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        for entry in requested {
            guard let reviewer = entry["requestedReviewer"] as? [String: Any] else { continue }
            let name = (reviewer["name"] as? String) ?? (reviewer["login"] as? String)
            guard let name, !name.isEmpty else { continue }
            reviewersByName[name.lowercased()] = PullRequestReviewer(
                id: name,
                displayName: name,
                vote: .noVote,
                isRequired: true
            )
        }

        let reviews = (node["latestReviews"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        for review in reviews {
            guard let login = (review["author"] as? [String: Any])?["login"] as? String else { continue }
            reviewersByName[login.lowercased()] = PullRequestReviewer(
                id: login,
                displayName: login,
                vote: .fromGitHub(review["state"] as? String),
                isRequired: reviewersByName[login.lowercased()]?.isRequired ?? false
            )
        }

        let commentCount = ((node["comments"] as? [String: Any])?["totalCount"] as? Int ?? 0)
            + ((node["reviewThreads"] as? [String: Any])?["totalCount"] as? Int ?? 0)
        let recentComments = Self.recentComments(node)

        return UnifiedPullRequest(
            source: .gitHub,
            number: number,
            title: node["title"] as? String ?? "(untitled)",
            authorName: (node["author"] as? [String: Any])?["login"] as? String ?? "Unknown",
            container: owner,
            repository: repoName,
            sourceBranch: node["headRefName"] as? String ?? "",
            targetBranch: node["baseRefName"] as? String ?? "",
            createdAt: PullRequestDateParser.parse(node["createdAt"] as? String),
            updatedAt: PullRequestDateParser.parse(node["updatedAt"] as? String),
            state: state,
            hasConflicts: (node["mergeable"] as? String)?.uppercased() == "CONFLICTING",
            commentCount: commentCount,
            reviewers: Array(reviewersByName.values).sorted { $0.displayName < $1.displayName },
            webUrl: url,
            relations: [relation],
            recentComments: recentComments
        )
    }

    /// Conversation comments, review summaries and inline review comments,
    /// merged newest-first. Reviews with no body (a bare approve) are dropped:
    /// the vote pips already carry them.
    private static func recentComments(_ node: [String: Any]) -> [PullRequestComment] {
        var out: [PullRequestComment] = []

        func comment(_ entry: [String: Any], dateKey: String, prefix: String? = nil) -> PullRequestComment? {
            let body = (entry["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty, let id = entry["databaseId"] as? Int else { return nil }
            let path = entry["path"] as? String
            let text = path.map { "`\($0)` — \(body)" } ?? body
            return PullRequestComment(
                id: "\(prefix ?? "c")\(id)",
                authorName: (entry["author"] as? [String: Any])?["login"] as? String ?? "unknown",
                body: text,
                date: PullRequestDateParser.parse(entry[dateKey] as? String),
                isSystem: false,
                url: entry["url"] as? String
            )
        }

        let comments = (node["comments"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        out += comments.compactMap { comment($0, dateKey: "createdAt") }

        let reviews = (node["reviews"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        out += reviews.compactMap { comment($0, dateKey: "submittedAt", prefix: "r") }

        let threads = (node["reviewThreads"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        for thread in threads {
            let inline = (thread["comments"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
            out += inline.compactMap { comment($0, dateKey: "createdAt", prefix: "t") }
        }

        return out
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            .prefix(8)
            .map { $0 }
    }
}
