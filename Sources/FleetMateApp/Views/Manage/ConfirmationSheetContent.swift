import SwiftUI
import AppKit
import FleetMateCore

/// Text colours for warnings and failures that meet 4.5:1 in light, dark and increased contrast.
/// The values come from `ConfirmationDisplay` where a test checks the ratios.
enum ConfirmationColor {
    static func text(_ palette: ConfirmationDisplay.Palette) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let increased = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            let hex: String
            switch (dark, increased) {
            case (true, true): hex = palette.darkIncreasedText
            case (true, false): hex = palette.darkText
            case (false, true): hex = palette.lightIncreasedText
            case (false, false): hex = palette.lightText
            }
            let value = UInt32(hex, radix: 16) ?? 0
            return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
        })
    }
    static var warning: Color { text(ConfirmationDisplay.warning) }
    static var failure: Color { text(ConfirmationDisplay.failure) }
}

/// What the confirmation sheet draws, from one saved `ConfirmedRun` and nothing else, so it can be
/// drawn without the app's state. The buttons only call back.
struct ConfirmationSheetContent: View {
    let confirmed: ConfirmedRun
    let reconfirm: Bool
    let notice: String?
    let armed: Bool
    let onCancel: () -> Void
    let onRun: () -> Void

    @FocusState private var cancelFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(confirmed.title).appFont(.headline).accessibilityAddTraits(.isHeader)
            Text(confirmed.explanation).appFont(.callout).foregroundStyle(.secondary)
            Text(confirmed.ratingBasis.note).appFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Label: \(confirmed.labelDisplay)").appFont(.caption).foregroundStyle(.secondary).lineLimit(3)
                .accessibilityLabel("Label: \(ConfirmationDisplay.spoken(confirmed.labelDisplay))")

            if reconfirm {
                Label(RunAttempt.machinesChanged.message ?? "", systemImage: "exclamationmark.triangle")
                    .appFont(.callout).foregroundStyle(ConfirmationColor.warning).fixedSize(horizontal: false, vertical: true)
            }
            if let notice {
                Label(notice, systemImage: "xmark.octagon")
                    .appFont(.callout).foregroundStyle(ConfirmationColor.failure).fixedSize(horizontal: false, vertical: true)
            }

            if let words = confirmed.displayWords {
                Text("Program and arguments (a value that is not shown is marked \(PlaceholderCommand.hiddenMark), read as hidden value)")
                    .appFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                            Text("\(index): \(word)").appFont(.footnote, design: .monospaced).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityLabel("Word \(index): \(ConfirmationDisplay.spoken(word))")
                        }
                    }
                }
                .frame(minHeight: 60, idealHeight: Self.idealHeight(rows: words.count, row: 20), maxHeight: 180)
                .scrollIndicators(.visible)
            } else {
                Text(confirmed.scriptHeading).appFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("A \(ConfirmationDisplay.spaceMark) stands for a space that could hide text, and \\u{...} for a character that is not plain ASCII. Long lines wrap. Scroll each box to read all of it; its scroll bar shows when there is more.")
                    .appFont(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(confirmed.scriptDisplayLines.enumerated()), id: \.offset) { index, line in
                            Text("\(index + 1)  \(line)").appFont(.footnote, design: .monospaced).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityLabel("Line \(index + 1): \(ConfirmationDisplay.spoken(line))")
                        }
                    }
                }
                .frame(minHeight: 80, idealHeight: Self.idealHeight(rows: confirmed.scriptDisplayLines.count, row: 18), maxHeight: 220)
                .scrollIndicators(.visible)
            }

            Text("\(confirmed.targets.count) machine\(confirmed.targets.count == 1 ? "" : "s"), addresses from the last scan (scroll to see them all)")
                .appFont(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(confirmed.targets.enumerated()), id: \.offset) { _, target in
                        Text("\(ConfirmationDisplay.line(target.name))  \(ConfirmationDisplay.line(target.user))@\(ConfirmationDisplay.line(target.address)):\(target.port)  (\(target.sourceLabel))")
                            .appFont(.footnote, design: .monospaced)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(minHeight: 60, idealHeight: Self.idealHeight(rows: confirmed.targets.count, row: 18), maxHeight: 160)
            .scrollIndicators(.visible)

            if !confirmed.unresolved.isEmpty {
                Label("No address from the last scan for \(confirmed.unresolved.map { ConfirmationDisplay.line($0) }.joined(separator: ", ")). The run cannot start until that is fixed or those machines are deselected.", systemImage: "xmark.octagon")
                    .appFont(.callout).foregroundStyle(ConfirmationColor.failure).fixedSize(horizontal: false, vertical: true)
            }
            if !confirmed.offline.isEmpty {
                Text("Selected but not online, so left out: \(confirmed.offline.map { ConfirmationDisplay.line($0) }.joined(separator: ", ")).")
                    .appFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            Label(ConfirmedRun.connectionNotice, systemImage: "exclamationmark.triangle")
                .appFont(.callout)
                .foregroundStyle(ConfirmationColor.warning)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Warning: \(ConfirmedRun.connectionNotice)")

            HStack {
                // Cancel is the default for every command. Return and Space press Cancel, so a key held
                // down or repeating when the sheet opens cancels. Run has no keyboard shortcut.
                Button("Cancel") { onCancel() }.keyboardShortcut(.defaultAction).focused($cancelFocused)
                Spacer()
                Button("Run on \(confirmed.targets.count)", role: confirmed.trust == .destructive ? .destructive : nil) { onRun() }
                    .buttonStyle(.borderedProminent)
                    .disabled(confirmed.targets.isEmpty || !confirmed.unresolved.isEmpty || !armed)
                    .accessibilityHint(confirmed.title)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear { cancelFocused = true }
    }

    /// Room for every row, so a short list opens with nothing cut off and a long one opens at its
    /// largest size and scrolls. The sheet takes each box's ideal height, which is otherwise its minimum.
    private static func idealHeight(rows: Int, row: CGFloat) -> CGFloat {
        CGFloat(rows) * row + 8
    }

}
