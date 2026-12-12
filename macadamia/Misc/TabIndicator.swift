import SwiftUI
import UIKit

/// What a tab bar badge points out. Add a case for a new kind of indication.
enum TabIndication: Equatable {
    /// Something waits for the user, e.g. a Nostr payment from an unknown mint.
    case attention

    var color: UIColor {
        switch self {
        case .attention: .systemOrange
        }
    }

    var accessibilityValue: String {
        switch self {
        case .attention: String(localized: "Action needed")
        }
    }
}

extension View {
    /// Shows a dot badge in the indication's color on the tab at `index` (declaration order)
    /// and fades it in and out. Apply to the TabView; pass nil to hide it.
    func tabIndication(_ indication: TabIndication?, at index: Int) -> some View {
        background(TabBadgeBridge(indication: indication, index: index))
    }
}

/// SwiftUI's `.badge` can neither color nor animate, and it lives in the tab's content, which
/// loads only once the tab is opened. This sits on the TabView instead and drives the
/// UITabBarItem of the TabView's UITabBarController directly.
private struct TabBadgeBridge: UIViewRepresentable {
    let indication: TabIndication?
    let index: Int

    func makeUIView(context: Context) -> BridgeView { BridgeView() }

    func updateUIView(_ view: BridgeView, context: Context) {
        view.set(indication, at: index)
    }

    final class BridgeView: UIView {
        private var indication: TabIndication?
        private var index = 0
        private var hasApplied = false
        private var applied: TabIndication?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            apply(animated: false)
            // The TabView may attach its tab bar controller right after this view
            if !hasApplied { DispatchQueue.main.async { [weak self] in self?.apply(animated: false) } }
        }

        func set(_ indication: TabIndication?, at index: Int) {
            self.indication = indication
            self.index = index
            apply(animated: true)
        }

        private func apply(animated: Bool) {
            guard let tabBarController = findTabBarController(),
                  let items = tabBarController.tabBar.items, items.indices.contains(index),
                  !hasApplied || applied != indication else { return }
            let item = items[index]
            let indication = indication
            let change = {
                // An empty value draws a dot without a number
                item.badgeValue = indication == nil ? nil : ""
                if let indication { item.badgeColor = indication.color }
                item.accessibilityValue = indication?.accessibilityValue
            }
            // The first application shows the state as it is; later changes fade
            if animated, hasApplied {
                UIView.transition(with: tabBarController.tabBar, duration: 0.35,
                                  options: [.transitionCrossDissolve, .allowUserInteraction], animations: change)
            } else {
                change()
            }
            hasApplied = true
            applied = indication
        }

        /// The TabView's UITabBarController: a descendant of the controller hosting this view.
        private func findTabBarController() -> UITabBarController? {
            var responder: UIResponder? = self
            while let next = responder?.next, !(next is UIViewController) { responder = next }
            guard let host = responder?.next as? UIViewController else { return nil }
            var queue = [host]
            while !queue.isEmpty {
                let controller = queue.removeFirst()
                if let tabBarController = controller as? UITabBarController { return tabBarController }
                queue += controller.children
            }
            return nil
        }
    }
}
