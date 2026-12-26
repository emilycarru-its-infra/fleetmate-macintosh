import Foundation

/// The inventory system FleetMate's inventory operations run against.
///
/// Snipe-IT (the fork) is the system of record until Ledgine replaces it.
/// Switching is one setting, `inventory_backend`; the operation names the CLI
/// and agents use stay the same on either side.
public enum InventoryBackend: String, CaseIterable, Sendable {
    case snipe
    case ledgine

    public var displayName: String {
        switch self {
        case .snipe: return "Snipe-IT"
        case .ledgine: return "Ledgine"
        }
    }

    /// Reads a setting or option value: `snipe` (also `snipe-it`, `snipeit`
    /// or nothing) or `ledgine`. Nil for anything else.
    public static func parse(_ value: String?) -> InventoryBackend? {
        let raw = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch raw {
        case "", "snipe", "snipe-it", "snipeit": return .snipe
        case "ledgine": return .ledgine
        default: return nil
        }
    }

    /// The configured backend; Snipe-IT when nothing is set.
    public static func configured(_ config: FleetMateConfig) throws -> InventoryBackend {
        guard let backend = parse(config.inventoryBackend) else {
            let raw = (config.inventoryBackend ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            throw InventoryApiError.unknownBackend(raw)
        }
        return backend
    }
}

/// What a wipe says when `--location` or `--model` took its targets from
/// Snipe-IT, and whether the run stops.
///
/// Snipe-IT answers reads while it is read-only or no longer updated, so a
/// device that moved rooms or changed model since still comes back under the
/// old one, and one that arrived since is missing. Nothing in the answer says
/// so, and the mistake here is a wiped machine.
public struct SnipeTargetListCheck: Equatable, Sendable {
    public let lines: [String]
    public let refused: Bool

    /// Nil when the targets did not come from Snipe-IT: serials given by hand
    /// or by file, and every Ledgine run, are untouched.
    public static func check(backend: InventoryBackend, fromInventory: Bool,
                             confirm: Bool, accepted: Bool) -> SnipeTargetListCheck? {
        guard fromInventory, backend == .snipe else { return nil }
        var lines = ["Warning: these targets were read from Snipe-IT. If Snipe-IT is read-only or no longer kept up to date, devices that moved since are listed in the wrong place and newer ones are missing."]
        let refused = confirm && !accepted
        if refused {
            lines.append("Nothing was changed. Read the list in a dry run, then add --accept-snipe-list to act on it, or give the serials themselves.")
        }
        return SnipeTargetListCheck(lines: lines, refused: refused)
    }

    /// The same check for the backend the targets are really read from. An
    /// unreadable `inventory_backend` value falls back to Snipe-IT there, so
    /// it must be held back here as well.
    public static func check(config: FleetMateConfig, fromInventory: Bool,
                             confirm: Bool, accepted: Bool) -> SnipeTargetListCheck? {
        check(backend: config.selectedInventoryBackend, fromInventory: fromInventory,
              confirm: confirm, accepted: accepted)
    }
}

public enum InventoryApiError: LocalizedError {
    case unknownBackend(String)
    case notConfigured(InventoryBackend, String)
    case invalidPath(String)
    case http(status: Int, body: String)
    case rejected(body: String)

    public var errorDescription: String? {
        switch self {
        case .unknownBackend(let name):
            return "Unknown inventory_backend '\(name)'. Use snipe or ledgine."
        case .notConfigured(let backend, let detail):
            return "\(backend.displayName) is not configured: \(detail)"
        case .invalidPath(let path):
            return "Not a relative API path: \(path)"
        case .http(let status, let body):
            return "HTTP \(status): \(body.prefix(2000))"
        case .rejected(let body):
            return "The request was refused: \(body.prefix(2000))"
        }
    }
}

/// Sends one request to an inventory backend's REST API. `InventoryApi` is the
/// real one; tests answer with a fake, so no live inventory is ever called.
public protocol InventoryTransport: Sendable {
    var backend: InventoryBackend { get }
    func perform(_ method: String, path: String, query: [URLQueryItem], body: Data?,
                 headers: [String: String]) async throws -> InventoryApi.Response
}

/// Raw, authenticated access to the active inventory backend's REST API.
///
/// Snipe-IT authenticates with an Entra bearer token for `snipe_oidc_audience`
/// or the API key; Ledgine with a bearer token for `ledgine_oidc_audience`
/// or a scoped key sent as X-API-Key.
public final class InventoryApi: InventoryTransport, @unchecked Sendable {
    public let backend: InventoryBackend
    public let root: String
    private let audience: String?
    private let apiKey: String?
    private let session: URLSession

    public init(config: FleetMateConfig, backend: InventoryBackend? = nil) throws {
        let selected = try backend ?? InventoryBackend.configured(config)
        self.backend = selected
        let base: String?
        switch selected {
        case .snipe:
            base = config.snipeUrl
            audience = config.snipeOidcAudience
            apiKey = config.snipeApiKey
        case .ledgine:
            base = config.ledgineUrl
            audience = config.ledgineOidcAudience
            apiKey = config.ledgineApiKey
        }
        guard var url = base?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty else {
            throw InventoryApiError.notConfigured(selected, "set \(selected == .snipe ? "snipe_url" : "ledgine_url").")
        }
        while url.hasSuffix("/") { url.removeLast() }
        if !url.hasSuffix("/api/v1") { url += "/api/v1" }
        root = url
        guard (audience ?? "").isEmpty == false || (apiKey ?? "").isEmpty == false else {
            let prefix = selected == .snipe ? "snipe" : "ledgine"
            throw InventoryApiError.notConfigured(selected, "set \(prefix)_oidc_audience or \(prefix)_api_key.")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    /// Redirects are not followed: a redirect to another host would carry the
    /// API key or bearer with it. An inventory API never needs one.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    public struct Response: Sendable {
        public let status: Int
        public let data: Data
        public let contentType: String?
        /// The entity tag, which Ledgine requires back as If-Match on a change.
        public let etag: String?
        /// The total row count a paged list reports, when it does.
        public let totalCount: Int?

        public init(status: Int, data: Data, contentType: String? = nil, etag: String? = nil, totalCount: Int? = nil) {
            self.status = status
            self.data = data
            self.contentType = contentType
            self.etag = etag
            self.totalCount = totalCount
        }
    }

    public func perform(_ method: String, path: String, query: [URLQueryItem], body: Data?,
                        headers: [String: String]) async throws -> Response {
        try await send(method, path: path, query: query, body: body, headers: headers)
    }

    /// A path under the API root: not rooted, not a URL, no `.` or `..` segment.
    static func isRelativeApiPath(_ path: String) -> Bool {
        let plain = Quoting.strippingMarks(path)
        return !Quoting.hasPrefix(plain, "/") && !Quoting.contains(plain, "://")
            && !Quoting.segments(plain, separatedBy: "/").contains(where: { $0 == ".." || $0 == "." })
    }

    /// Send one request. `path` is relative to the API root and may carry a
    /// query string. A non-2xx answer throws; so does Snipe-IT's 200 answer
    /// whose body says `"status": "error"`, which is how it reports refusals.
    public func send(
        _ method: String, path: String, query: [URLQueryItem] = [],
        body: Data? = nil, headers: [String: String] = [:], contentType: String = "application/json"
    ) async throws -> Response {
        guard Self.isRelativeApiPath(path) else {
            throw InventoryApiError.invalidPath(path)
        }
        guard var components = URLComponents(string: "\(root)/\(path)") else {
            throw InventoryApiError.invalidPath(path)
        }
        if !query.isEmpty {
            components.queryItems = (components.queryItems ?? []) + query
        }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw InventoryApiError.invalidPath(path) }

        var request = URLRequest(url: url)
        request.httpMethod = method.uppercased()
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let audience, !audience.isEmpty {
            let token = try await AzTokenSource.shared.token(forResource: audience)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        } else if let apiKey {
            switch backend {
            case .snipe: request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            case .ledgine: request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
            }
        }

        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let text = String(decoding: data, as: UTF8.self)
        guard (200..<300).contains(status) else {
            throw InventoryApiError.http(status: status, body: text)
        }
        if backend == .snipe,
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (object["status"] as? String) == "error" {
            throw InventoryApiError.rejected(body: text)
        }
        return Response(status: status, data: data, contentType: http?.value(forHTTPHeaderField: "Content-Type"),
                        etag: http?.value(forHTTPHeaderField: "ETag"),
                        totalCount: http?.value(forHTTPHeaderField: "X-Total-Count").flatMap { Int($0) })
    }

    /// Attach a file to a record. Snipe-IT takes a multipart upload on the
    /// record; Ledgine takes base64 bytes on /attachments and needs the
    /// holding domain.
    public func upload(
        file: URL, snipeRecord: String, ledgineRecord: String, id: String,
        notes: String?, domain: String?
    ) async throws -> Response {
        let bytes = try Data(contentsOf: file)
        let name = file.lastPathComponent
        let mediaType = Self.mediaType(for: file.pathExtension)
        switch backend {
        case .snipe:
            let boundary = "FleetMate-\(UUID().uuidString)"
            var body = Data()
            func field(_ name: String, _ value: String) {
                body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
            }
            if let notes { field("notes", notes) }
            let safeName = Quoting.removing(["\""], from: name)
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file[]\"; filename=\"\(safeName)\"\r\nContent-Type: \(mediaType)\r\n\r\n".utf8))
            body.append(bytes)
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            return try await send("POST", path: "\(snipeRecord)/\(Self.escape(id))/files",
                                  body: body, contentType: "multipart/form-data; boundary=\(boundary)")
        case .ledgine:
            var fields: [String: Any] = [
                "record_kind": ledgineRecord, "record_id": id, "filename": name,
                "media_type": mediaType, "content_base64": bytes.base64EncodedString(),
            ]
            if let domain { fields["domain_id"] = domain }
            if let notes { fields["notes"] = notes }
            return try await send("POST", path: "attachments", body: try JSONSerialization.data(withJSONObject: fields))
        }
    }

    public static func escape(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? value
    }

    static func mediaType(for ext: String) -> String {
        switch ext.lowercased() {
        case "pdf": return "application/pdf"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "txt", "log": return "text/plain"
        case "csv": return "text/csv"
        case "json": return "application/json"
        case "doc": return "application/msword"
        case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "xls": return "application/vnd.ms-excel"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }
}
