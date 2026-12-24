import DevMateCore
import DevMateUI
import FleetMateCore
import Foundation

/// Global search hits from DevMate: pull requests, commits and runs from
/// Development, and issues from Projects' other hosts. Azure DevOps work
/// items come from FleetMate's own org-wide list, as before.
extension FleetDevMate {
    func searchResults(_ query: String, limit: Int) -> [GlobalSearchResult] {
        var hits: [String: DevLightboxItem] = [:]
        var results: [GlobalSearchResult] = []
        for hit in development.search(query, limit: limit) {
            let category: GlobalSearchResult.Category = switch hit.category {
            case .pullRequests: .pullRequests
            case .commits: .commits
            case .pipelines: .pipelines
            }
            let id = "dev-\(hit.id)"
            hits[id] = hit.item
            results.append(GlobalSearchResult(category: category, id: id, title: hit.title, subtitle: hit.subtitle,
                                              matchLabel: hit.matched, devHitID: id))
        }
        for item in projects.search(query).prefix(limit) where projects.host(of: item)?.kind != .azureDevOps {
            let id = "issue-\(item.id)"
            issueHits[id] = item.id
            results.append(GlobalSearchResult(category: .issues, id: id, title: item.title,
                                              subtitle: ["#\(item.number)", item.container, item.stateName]
                                                .joined(separator: " · "),
                                              matchLabel: "Title: \(item.title)", devHitID: id))
        }
        searchHits = hits
        return results
    }

    /// Opens a hit `searchResults` returned, in DevMate's lightbox.
    func openSearchHit(_ id: String) {
        if let item = searchHits[id] {
            development.openLightbox(item)
        } else if let item = issueHits[id] {
            projects.openLightbox(item)
        }
    }
}
