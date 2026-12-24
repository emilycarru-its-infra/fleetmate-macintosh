import SwiftUI
import AppKit

/// The Activity bar's Comments / Edits / Status / All control.
///
/// A segmented `Picker` makes every segment as wide as its longest label and
/// ignores a narrower frame, so it draws past the frame's edges. This one
/// sizes segments to their labels and reports the width it really needs.
struct ActivityFilterControl: NSViewRepresentable {
    @Binding var selection: FeedFilterType
    /// Widens the control to line up with other rows; its labels can still need more.
    var minimumWidth: CGFloat = 0

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: FeedFilterType.allCases.map(\.shortLabel),
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.changed(_:))
        )
        control.segmentDistribution = .fillProportionally
        control.setAccessibilityLabel("Activity filter")
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        control.selectedSegment = FeedFilterType.allCases.firstIndex(of: selection) ?? 0
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        let natural = nsView.intrinsicContentSize
        return CGSize(width: max(minimumWidth, natural.width), height: natural.height)
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<FeedFilterType>

        init(selection: Binding<FeedFilterType>) { self.selection = selection }

        @objc func changed(_ sender: NSSegmentedControl) {
            let cases = FeedFilterType.allCases
            guard cases.indices.contains(sender.selectedSegment) else { return }
            selection.wrappedValue = cases[sender.selectedSegment]
        }
    }
}
