import Combine
import CoreGraphics
import AgentsMate

extension AgentLaneStore {
    /// Fires when something the window's own views read from the store changes: whether the dock is open, whether it
    /// fills the window, how narrow the sidebar may be, and whether there is any session at all.
    /// Every other view takes the store and observes it itself. Passing on every store change rebuilt the whole
    /// window, toolbar included, many times a second while sessions ran.
    var windowChanges: AnyPublisher<Void, Never> {
        Publishers.Merge4(
            $dockVisible.removeDuplicates().dropFirst().map { _ in () },
            $dockMaximized.removeDuplicates().dropFirst().map { _ in () },
            $sidebarMinimumWidth.removeDuplicates().dropFirst().map { _ in () },
            $lanes.map(\.isEmpty).removeDuplicates().dropFirst().map { _ in () })
            .eraseToAnyPublisher()
    }
}
