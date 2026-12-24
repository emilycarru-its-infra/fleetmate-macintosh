import Foundation

/// What a Ledgine request needs and Snipe-IT's does not: the domain a list is
/// read in, and the version a change is made to.
public enum LedgineRequest {
    /// The operations Ledgine refuses without the version of the record they change.
    public static let changesAVersion: Set<String> = ["assets update", "maintenances update", "files delete"]

    public enum RequestError: LocalizedError {
        case noDomain
        case unknownDomain(String, [String])
        case chooseDomain([String])
        case noVersion(String)

        public var errorDescription: String? {
            switch self {
            case .noDomain:
                return "Ledgine gives you no domain yet. An administrator adds you to one."
            case .unknownDomain(let name, let known):
                return "Ledgine shows you no domain '\(name)'. Yours: \(known.joined(separator: ", "))."
            case .chooseDomain(let known):
                return "Say which domain with --domain. Yours: \(known.joined(separator: ", "))."
            case .noVersion(let path):
                return "Ledgine returned no version for \(path), so nothing was changed."
            }
        }
    }

    /// The id of the domain named by its slug, name or id; with no name, the
    /// only one the person sees.
    public static func domainId(_ name: String?, _ api: InventoryTransport) async throws -> String {
        let wanted = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if UUID(uuidString: wanted) != nil { return wanted }
        let answer = try await api.perform("GET", path: "domains", query: [], body: nil, headers: [:])
        let rows = (try JSONSerialization.jsonObject(with: answer.data)) as? [[String: Any]] ?? []
        let domains = rows.compactMap { row -> (id: String, slug: String, name: String)? in
            guard let id = row["id"] as? String, let slug = row["slug"] as? String else { return nil }
            return (id, slug, row["name"] as? String ?? slug)
        }
        let slugs = domains.map(\.slug).sorted()
        guard !domains.isEmpty else { throw RequestError.noDomain }
        if wanted.isEmpty {
            guard domains.count == 1 else { throw RequestError.chooseDomain(slugs) }
            return domains[0].id
        }
        let folded = wanted.lowercased()
        guard let found = domains.first(where: { $0.slug.lowercased() == folded })
            ?? domains.first(where: { $0.name.lowercased() == folded }) else {
            throw RequestError.unknownDomain(wanted, slugs)
        }
        return found.id
    }

    /// `path` with its `{domain}` filled in. A domain already given in `query`
    /// is used as it is.
    public static func fillDomain(_ path: String, query: [URLQueryItem], name: String?,
                                  _ api: InventoryTransport) async throws -> String {
        guard path.contains("{domain}") else { return path }
        for parameter in ["domain_id", "domain"] where query.contains(where: { $0.name == parameter }) {
            return path.replacingOccurrences(of: "?\(parameter)={domain}", with: "")
        }
        return path.replacingOccurrences(of: "{domain}", with: InventoryApi.escape(try await domainId(name, api)))
    }

    /// The headers for a change to `path`: the version the record has now.
    public static func versionHeaders(_ path: String, _ api: InventoryTransport) async throws -> [String: String] {
        let current = try await api.perform("GET", path: path, query: [], body: nil, headers: [:])
        guard let etag = current.etag, !etag.isEmpty else { throw RequestError.noVersion(path) }
        return ["If-Match": etag]
    }
}
