import SwiftUI

/// Sizing rules that keep iPhone layouts as they are and stop content from stretching in wide windows.
enum AdaptiveLayout {
    static let readableWidth: CGFloat = 640

    /// Side margin that centres a readable column, or nil to keep the system margin.
    static func sideMargin(for width: CGFloat) -> CGFloat? {
        let margin = (width - readableWidth) / 2
        return margin > 20 ? margin : nil
    }

    /// Side length of the square scanner overlay.
    static func scannerSide(in size: CGSize) -> CGFloat {
        min(min(size.width, size.height) * 0.9, 480)
    }
}

extension View {
    /// Centres the scrollable content of a whole navigation stack, pushed screens included,
    /// while the margins stay scrollable. Apply to the NavigationStack.
    func readableContentMargins() -> some View {
        modifier(ReadableContentMargins())
    }
}

private struct ReadableContentMargins: ViewModifier {
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .contentMargins(.horizontal, AdaptiveLayout.sideMargin(for: width), for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}
