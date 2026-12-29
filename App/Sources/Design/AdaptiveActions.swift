import SwiftUI

/// Places controls side-by-side when their full untruncated labels fit horizontally,
/// and automatically falls back to a clean vertical stack as soon as Dynamic Type or width requires it.
struct AdaptiveRow<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = DesignTokens.Spacing.sm, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: spacing) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: spacing) {
                    content()
                }
                VStack(alignment: .leading, spacing: spacing) {
                    content()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
