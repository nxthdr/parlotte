import ParlotteSDK
import SwiftUI

/// A message row that isn't built until the reader gets close to it.
///
/// Measuring and painting a page of long messages takes hundreds of
/// milliseconds, which froze the list mid-scroll. So rows start as empty space
/// of roughly the right height, and are built one by one while still off
/// screen; `ScrollHold` absorbs the difference in height. (`LazyVStack` has the
/// same idea, but its corrections move what is being read.)
///
/// Once built a row stays, along with its state, such as an unsent edit.
struct BuiltWhenNear<Content: View>: View {
    let message: MessageInfo
    @ViewBuilder let content: () -> Content

    @State private var isBuilt = false

    /// How far off screen, in viewports, rows are built.
    private static var margin: CGFloat { 1.5 }

    var body: some View {
        if isBuilt {
            content()
        } else {
            EstimatedRowLayout(message: message) {}
                .onGeometryChange(for: Bool.self) { proxy in
                    guard let viewport = proxy.bounds(of: .scrollView) else { return true }
                    let margin = viewport.height * Self.margin
                    return viewport.minY - margin < proxy.size.height && viewport.maxY + margin > 0
                } action: { isNear in
                    if isNear { isBuilt = true }
                }
        }
    }
}

/// Takes about the room the message will need. Only has to be close enough
/// for the list to know when to load more history.
private struct EstimatedRowLayout: SwiftUI.Layout {
    let message: MessageInfo

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        return CGSize(width: width, height: height(width: width))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {}

    private func height(width: CGFloat) -> CGFloat {
        if message.messageType == "image" { return 225 }
        if message.messageType == "sticker" { return StickerView.width + 4 }
        let charactersPerLine = max(10, Int((width - Layout.messageIndent - Layout.receiptGutter) / 7))
        let lines = message.body.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            .reduce(0) { $0 + 1 + $1.count / charactersPerLine }
        return CGFloat(lines) * 17 + 4
    }
}
