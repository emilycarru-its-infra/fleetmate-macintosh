import SwiftUI
import FleetMateCore

/// Every comment that notified the signed-in person, across all tickets,
/// newest first, in the list's place in Inbox mode, laid out like Mail's
/// message list. The Unread Only filter lives in the Tickets toolbar.
struct TicketInboxView: View {
    @ObservedObject var inbox: TicketInboxModel
    var requiresSignIn = false
    /// The ticket open in the workspace. When it moves elsewhere the row
    /// deselects, so clicking that row opens its ticket again.
    var openTicketId: Int?
    /// Tickets whose comments are left out, under Assigned to Me.
    var hiddenTicketIds: Set<Int> = []
    var showAll: () -> Void = {}
    let onSelect: (TicketInboxItem) -> Void
    /// The selected comment as its notification email, opened under its row.
    var emailPage: ((TicketInboxItem) -> (html: String, baseURL: URL?))?

    static let unreadOnlyKey = "tickets.inboxUnreadOnly"
    @AppStorage(TicketInboxView.unreadOnlyKey) private var showUnreadOnly = false
    @State private var selectedItemId: Int?
    @State private var emailHeights: [Int: CGFloat] = [:]
    /// The comment whose email is open under its row, from its chevron.
    @State private var expandedItemId: Int?

    private var items: [TicketInboxItem] {
        var all = inbox.inbox?.sortedItems ?? []
        if !hiddenTicketIds.isEmpty {
            all = all.filter { !hiddenTicketIds.contains($0.ticketId) || $0.id == selectedItemId }
        }
        guard showUnreadOnly else { return all }
        return all.filter { !inbox.isRead($0) || $0.id == selectedItemId }
    }

    /// Unread comments Assigned to Me leaves out; the badge still counts them,
    /// so the footer says where they are.
    private var hiddenUnreadCount: Int {
        guard !hiddenTicketIds.isEmpty else { return 0 }
        return (inbox.inbox?.items ?? []).reduce(0) {
            $0 + (hiddenTicketIds.contains($1.ticketId) && $1.id != selectedItemId && !inbox.isRead($1) ? 1 : 0)
        }
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    hiddenFooter
                    footer
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if inbox.inbox == nil {
            ContentUnavailableView {
                Label(requiresSignIn ? "Sign In to See Your Inbox" : "Inbox Unavailable", systemImage: "tray")
            } description: {
                Text(requiresSignIn
                     ? "Your ticket session has expired. Reconnect to load comments that notify you."
                     : "Your TeamDynamix person record hasn't been found yet.")
            }
        } else if items.isEmpty {
            if inbox.isScanning {
                ProgressView("Reading ticket activity…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label(showUnreadOnly ? "No Unread Comments" : "No Comments", systemImage: "tray")
                } description: {
                    Text("Comments that notify you in the last \(TicketInbox.windowDays) days appear here.")
                }
            }
        } else {
            List(selection: $selectedItemId) {
                ForEach(items) { item in
                    TicketInboxRow(
                        item: item,
                        isRead: inbox.isRead(item),
                        showsEmailToggle: emailPage != nil,
                        isEmailOpen: expandedItemId == item.id,
                        toggleEmail: { toggleEmail(item) }
                    )
                    .tag(item.id)
                    .contextMenu { rowMenu(item) }
                    // Its own row, outside the selection, so the email keeps
                    // its colours instead of sitting under the blue highlight.
                    if item.id == expandedItemId, let page = emailPage?(item) {
                        TicketEmailView(
                            html: page.html,
                            baseURL: page.baseURL,
                            height: Binding(
                                get: { emailHeights[item.id] ?? 120 },
                                set: { emailHeights[item.id] = $0 }
                            )
                        )
                        .frame(height: emailHeights[item.id] ?? 120)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .padding(.leading, 15)
                        .padding(.vertical, 4)
                        .selectionDisabled()
                        .id("email-\(item.id)")
                        .transition(.opacity)
                    }
                }
            }
            .listStyle(.inset)
            .animation(.easeInOut(duration: 0.15), value: selectedItemId)
            .onChange(of: selectedItemId) { _, id in
                guard let id, let item = items.first(where: { $0.id == id }) else { return }
                inbox.markTicketOpened(item.ticketId)
                onSelect(item)
            }
            .onChange(of: openTicketId) { _, ticketId in
                guard let id = selectedItemId,
                      let item = inbox.inbox?.items.first(where: { $0.id == id }),
                      item.ticketId != ticketId else { return }
                selectedItemId = nil
            }
        }
    }

    /// The chevron opens the email under its row; opening the ticket is
    /// what a click on the row does.
    private func toggleEmail(_ item: TicketInboxItem) {
        withAnimation(.easeInOut(duration: 0.15)) {
            expandedItemId = expandedItemId == item.id ? nil : item.id
        }
    }

    @ViewBuilder
    private func rowMenu(_ item: TicketInboxItem) -> some View {
        if inbox.isRead(item) {
            Button("Mark as Unread") {
                if selectedItemId == item.id { selectedItemId = nil }
                inbox.markUnread(item)
            }
        } else {
            Button("Mark as Read") { inbox.markRead(item) }
        }
        Button("Mark All as Read") { inbox.markAllRead() }
            .disabled(inbox.unreadCount == 0)
        Divider()
        Button("Copy Ticket Number") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(String(item.ticketId), forType: .string)
        }
    }

    @ViewBuilder
    private var hiddenFooter: some View {
        let count = hiddenUnreadCount
        if count > 0 {
            HStack(spacing: 6) {
                Text("\(count) unread on tickets not assigned to you")
                    .foregroundStyle(.secondary)
                Button("Show All", action: showAll)
                    .buttonStyle(.link)
            }
            .appFont(.caption)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
        }
    }

    /// Shown only while checking or after a failure; a quiet inbox needs no status.
    @ViewBuilder
    private var footer: some View {
        if inbox.isScanning || inbox.errorMessage != nil {
            HStack(spacing: 6) {
                if inbox.isScanning {
                    ProgressView().controlSize(.mini)
                    if let progress = inbox.progress, progress.total > 0 {
                        Text("Checking \(progress.done) of \(progress.total) tickets").monospacedDigit()
                    } else {
                        Text("Checking for new comments")
                    }
                } else if let error = inbox.errorMessage {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).lineLimit(1).truncationMode(.tail).help(error)
                }
            }
            .appFont(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
        }
    }
}

/// One comment: who, when, which ticket, and the start of what they wrote.
private struct TicketInboxRow: View {
    let item: TicketInboxItem
    let isRead: Bool
    var showsEmailToggle = false
    var isEmailOpen = false
    var toggleEmail: () -> Void = {}

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle()
                .fill(isRead ? Color.clear : Color.accentColor)
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.author)
                        .fontWeight(isRead ? .regular : .semibold)
                        .lineLimit(1)
                    if item.isPrivate {
                        Image(systemName: "lock.fill")
                            .imageScale(.small)
                            .foregroundStyle(.secondary)
                            .help("Private comment")
                            .accessibilityLabel("Private")
                    }
                    Spacer(minLength: 6)
                    if let date = item.date {
                        Text(Self.shortDate(date))
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.ticketTitle)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text(verbatim: "#\(item.ticketId)")
                        .appFont(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                HStack(alignment: .top, spacing: 6) {
                    previewText
                    if showsEmailToggle {
                        Spacer(minLength: 4)
                        Button(action: toggleEmail) {
                            Image(systemName: "chevron.right")
                                .rotationEffect(.degrees(isEmailOpen ? 90 : 0))
                                .frame(width: 16, height: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help(isEmailOpen ? "Hide Email" : "Show Email")
                        .accessibilityLabel(isEmailOpen ? "Hide Email" : "Show Email")
                    }
                }
            }
        }
        .appFont(.body)
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: isEmailOpen ? "Hide Email" : "Show Email") {
            if showsEmailToggle { toggleEmail() }
        }
        .accessibilityValue(isRead ? "" : "Unread")
    }

    private var previewText: some View {
        Text(Self.preview(item.body))
            .appFont(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Mail's dates: a time today, "Yesterday", a weekday this week, then a date.
    static func shortDate(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: date, to: now).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(date: .numeric, time: .omitted)
    }

    /// The comment as one run of text: greetings and blank lines don't spend the two lines.
    static func preview(_ html: String) -> String {
        TicketsView.decodeHtml(html)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
