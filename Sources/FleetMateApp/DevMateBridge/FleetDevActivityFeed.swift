import AppKit
import DevMateCore
import DevMateUI
import SwiftUI

/// Development's recent comments for the Recent Activity popover: who
/// commented, the start of what they said, and the pull request it is on.
/// Choosing one shows that pull request in Development.
struct FleetDevActivityFeed: View {
    @ObservedObject var devMate: FleetDevMate
    let hideMine: Bool
    let onOpen: () -> Void

    var body: some View {
        let entries = devMate.development.recentActivity(hideMine: hideMine)
        if entries.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "bubble.left.and.bubble.right").appFont(.title2).foregroundStyle(.secondary)
                Text(devMate.development.isLoadingPulls ? "Loading…" : "No recent comments.")
                    .appFont(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.vertical, 40)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { entry in
                        FleetDevActivityRow(entry: entry,
                                            isSelected: devMate.development.selectedPull == entry.pull.id) {
                            devMate.development.segment = .pullRequests
                            devMate.development.reveal(entry.pull)
                            onOpen()
                        }
                        Divider().padding(.leading, 12)
                    }
                }
            }
        }
    }
}

private struct FleetDevActivityRow: View {
    let entry: DevActivityEntry
    let isSelected: Bool
    let onSelect: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(entry.comment.author).appFont(fixed: 11, weight: .semibold).lineLimit(1)
                    Spacer(minLength: 4)
                    if let date = entry.comment.date {
                        Text(date, format: .relative(presentation: .named)).appFont(.caption2).foregroundStyle(.secondary)
                    }
                    if isHovering, let url = entry.comment.url.flatMap(URL.init) {
                        Button { NSWorkspace.shared.openInBrowser(url) } label: {
                            Image(systemName: "arrow.up.right.square").appFont(fixed: 10)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Open this comment in the browser")
                    }
                }
                Text(entry.comment.body.strippedOfHtml)
                    .appFont(fixed: 11).lineLimit(3).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Text(entry.pull.reference).appFont(.caption2, weight: .medium).monospacedDigit()
                    Text(entry.pull.title).appFont(.caption2).lineLimit(1)
                    Text("·").foregroundStyle(.secondary)
                    Text(entry.pull.repo).appFont(.caption2, design: .monospaced).lineLimit(1)
                }
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Color.accentColor.opacity(0.14) : (isHovering ? Color.secondary.opacity(0.07) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

extension String {
    /// Quick tag strip for one-line comments (Azure DevOps sends HTML).
    var strippedOfHtml: String {
        replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
