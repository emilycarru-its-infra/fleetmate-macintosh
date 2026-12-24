import SwiftUI

/// The capsule segmented control used for view-mode switching.
///
/// Extracted from TicketsView so Projects can use the same control rather than
/// growing a second, slightly-different copy. Generic over the selection type;
/// callers supply the options and how to label them.
struct SegmentedPill<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String
    /// Fixed segment width for equal-width switches (List / Board). Nil sizes
    /// each segment to its label, for controls whose labels differ in length.
    var segmentWidth: CGFloat? = 56
    /// Off, every option stays on show however narrow the window.
    var foldsWhenCompact = true
    /// An unread count shown after a segment's label; zero shows nothing.
    var badge: (Value) -> Int = { _ in 0 }

    @Namespace private var pillNS
    @Environment(\.compactModuleToolbar) private var compactToolbar

    var body: some View {
        // A narrow window folds a long switch into one pill naming the open
        // segment ("Repos ⌄"), so the window's module tab bar keeps its room.
        if foldsWhenCompact && compactToolbar && options.count > 2 {
            PillMenu(selection: $selection, options: options, label: label, badge: badge)
        } else {
            segments
        }
    }

    private var segments: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                HStack(spacing: 5) {
                    Text(label(option))
                        .appFont(fixed: 12, weight: selection == option ? .semibold : .regular)
                        .foregroundStyle(selection == option ? .primary : .secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if badge(option) > 0 { UnreadBadge(count: badge(option)) }
                }
                    .padding(.horizontal, segmentWidth == nil ? 12 : 0)
                    .frame(width: segmentWidth, height: 24)
                    .background {
                        if selection == option {
                            Capsule()
                                .fill(.primary.opacity(0.15))
                                .matchedGeometryEffect(id: "pill", in: pillNS)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.smooth(duration: 0.2)) {
                            selection = option
                        }
                    }
                    // A tap gesture alone is invisible to VoiceOver and
                    // UI scripting; expose each segment as a button.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(label(option))
                    .accessibilityValue(badge(option) > 0 ? "\(badge(option)) unread" : "")
                    .accessibilityAddTraits(selection == option ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { selection = option }
            }
        }
        .padding(3)
        .modifier(PillEnclosure())
    }
}

/// The pill's enclosing capsule — only where the system doesn't already draw
/// one. macOS 26 wraps every toolbar item in its own liquid-glass capsule, so
/// drawing our own inside it stacked three nested capsules (glass → gray →
/// selection) where the design wants two.
private struct PillEnclosure: ViewModifier {
    func body(content: Content) -> some View {
        content
    }
}

/// Toolbar-safe dropdown. The macOS 26 glass toolbar renders Menu and Picker
/// labels icon-only (an empty pill with a chevron), so this is a plain text
/// pill — same construction as SegmentedPill — that presents its options in
/// a popover.
struct PillMenu<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String
    var badge: (Value) -> Int = { _ in 0 }

    @State private var isPresented = false

    private var totalBadge: Int { options.reduce(0) { $0 + badge($1) } }

    var body: some View {
        HStack(spacing: 5) {
            Text(label(selection))
                .appFont(fixed: 12)
                .lineLimit(1)
            // Folded, the open segment's label carries every segment's count.
            if totalBadge > 0 { UnreadBadge(count: totalBadge) }
            Image(systemName: "chevron.up.chevron.down")
                .appFont(fixed: 9, weight: .semibold)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(Capsule().fill(.primary.opacity(0.08)))
        .contentShape(Capsule())
        .onTapGesture { isPresented.toggle() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label(selection))
        .accessibilityValue(totalBadge > 0 ? "\(totalBadge) unread" : "")
        .accessibilityHint("Shows the other choices")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { isPresented.toggle() }
        .autoClosingPopover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(options, id: \.self) { option in
                    Button {
                        selection = option
                        isPresented = false
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark")
                                .appFont(fixed: 10, weight: .semibold)
                                .opacity(selection == option ? 1 : 0)
                            Text(label(option))
                                .appFont(fixed: 12)
                            Spacer(minLength: 0)
                            if badge(option) > 0 { UnreadBadge(count: badge(option)) }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
            .frame(minWidth: 170, alignment: .leading)
        }
    }
}

/// True when the window is too narrow for every module's toolbar controls at
/// full width. ContentView sets it from the window width; a module's toolbar
/// reads it to fold segment switches into a menu and drop button titles, so
/// the module tab bar in the centre never has to give way.
private struct CompactModuleToolbarKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var compactModuleToolbar: Bool {
        get { self[CompactModuleToolbarKey.self] }
        set { self[CompactModuleToolbarKey.self] = newValue }
    }
}

/// Title and icon when there is room, icon only when there isn't. The title
/// stays the accessibility label either way, and callers pair it with
/// `.help` so the icon-only form still names itself on hover.
struct AdaptiveLabelStyle: LabelStyle {
    let iconOnly: Bool

    func makeBody(configuration: Configuration) -> some View {
        if iconOnly {
            Label(configuration).labelStyle(.iconOnly)
        } else {
            Label(configuration).labelStyle(.titleAndIcon)
        }
    }
}
