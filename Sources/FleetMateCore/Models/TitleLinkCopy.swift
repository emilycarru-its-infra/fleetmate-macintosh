import Foundation

/// Plain text for terminals and an HTML anchor for rich-text destinations.
public struct TitleLinkCopy: Sendable {
    public let text: String
    public let html: String

    public init?(title: String, link: String) {
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        text = title + "\n" + url.absoluteString
        html = "<a href=\"" + Quoting.htmlEscaped(url.absoluteString) + "\">" + Quoting.htmlEscaped(title) + "</a>"
    }
}
