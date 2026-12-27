import SwiftUI

/// Pure SwiftUI message list.
///
/// 1. **Stick to bottom** is `defaultScrollAnchor(.bottom)` alone: it opens at
///    the last message and stays there while the content or viewport changes
///    size, until the user scrolls away. Don't add a `scrollTo(bottom)` on
///    appear or on new messages "to be safe": on macOS, a `scrollTo` issued
///    while the anchor has already put us at the bottom throws the list back
///    up, so rooms opened short of their last message.
/// 2. **Hold the reading position** in scrollback while content above changes
///    height: `ScrollHold`.
/// 3. **Load ahead while the list is still.** Showing a page of history takes
///    a few frames, which is only noticeable mid-scroll. So whenever the list
///    rests with less than a few viewports above, `loadOlder` runs until there
///    is enough. This also fills the window when a room's latest events
///    include few messages, and there is nothing to scroll.
/// 4. **Load while scrolling** when the reader uses up much of that without
///    pausing. It costs a few frames, but reaching the top before the page is
///    there is worse: macOS ends the scroll, and the reader has to start over.
struct MessageScrollView<Content: View>: View {
    let lastItemId: String?
    /// Whether the last item is the user's own: sending jumps to the bottom
    /// even from scrollback.
    let lastItemIsOwn: Bool
    let content: Content
    /// Loads one page, returning whether that worked; does nothing while
    /// another one is loading. `nil`: there is nothing to load.
    let loadOlder: (() async -> Bool)?

    init(
        lastItemId: String?,
        lastItemIsOwn: Bool = false,
        loadOlder: (() async -> Bool)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.lastItemId = lastItemId
        self.lastItemIsOwn = lastItemIsOwn
        self.loadOlder = loadOlder
        self.content = content()
    }

    // Stable sentinel id so scroll-to-bottom always has an
    // unambiguous target even on empty rooms or during content churn.
    private static var bottomId: String { "parlotte.messageScroll.bottom" }

    @State private var isPinned = true
    /// Scrolled up far enough to offer a way back.
    @State private var isAway = false
    @State private var isScrolling = false
    @State private var isLowOnHistory = false

    /// How much history to have ready above the reader, in viewports: what to
    /// load up to while the list is still, and when not to wait for that. The
    /// gap keeps loads out of ordinary scrolling.
    private static var viewportsAhead: CGFloat { 5 }
    private static var viewportsAheadWhileScrolling: CGFloat { 3 }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    content

                    // Bottom sentinel — the scroll-to-bottom target.
                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomId)
                }
                .holdsScrollPosition()
            }
            // Pin content to the bottom: when a conversation is shorter than the
            // viewport, the messages sit just above the composer (like every
            // chat app) instead of clustering at the top with a big empty gap
            // below. Longer conversations still open scrolled to the latest.
            .defaultScrollAnchor(.bottom)
            // The bar can only show the history loaded so far, so it would shrink
            // and jump back with every page: scrolling up seemed to lead nowhere.
            // `.hidden` isn't enough, macOS still shows it with a mouse attached.
            .scrollIndicators(.never)
            // Clip scroll content to the view's bounds. Without this the last
            // message can draw past the bottom edge onto the sibling typing
            // indicator below it ("bob is typing…" overlapping the message).
            .clipped()
            .onScrollGeometryChange(for: Metrics.self, of: Metrics.init) { old, new in
                if new.distanceToBottom < 200 { isAway = false }
                // Only a scroll changes whether the reader is at the bottom;
                // growth is the anchor's business. The slack forgives a nudge.
                guard old.contentHeight == new.contentHeight,
                      old.viewportHeight == new.viewportHeight else { return }
                isPinned = new.distanceToBottom < 40
                isAway = new.distanceToBottom >= 200
                // While a room opens, the offset can briefly lie past the end
                // and then settle; that isn't the user scrolling up.
                if old.distanceToBottom > -1, new.offset < old.offset,
                   new.offset < new.viewportHeight * Self.viewportsAheadWhileScrolling {
                    if let loadOlder { Task { await loadOlder() } }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if isAway {
                    JumpToLatestButton { proxy.scrollTo(Self.bottomId, anchor: .bottom) }
                        .padding(Spacing.lg)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: isAway)
            .onScrollPhaseChange { _, phase in
                isScrolling = phase.isScrolling
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                let viewport = geometry.containerSize.height
                return viewport > 0 && geometry.visibleRect.minY < viewport * Self.viewportsAhead
            } action: { _, isLow in
                isLowOnHistory = isLow
            }
            .task(id: isLowOnHistory && !isScrolling && loadOlder != nil) {
                // One page may hold few messages, or none that are displayed.
                while isLowOnHistory, !isScrolling, let loadOlder, !Task.isCancelled {
                    let loaded = await loadOlder()
                    try? await Task.sleep(for: loaded ? .milliseconds(100) : .seconds(1))
                }
            }
            .onChange(of: lastItemId) { _, _ in
                // At the bottom the anchor follows new messages. In scrollback
                // stay put, unless the user sent the message themselves.
                guard lastItemIsOwn, !isPinned else { return }
                DispatchQueue.main.async {
                    proxy.scrollTo(Self.bottomId, anchor: .bottom)
                }
            }
        }
    }
}

private struct JumpToLatestButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isHovered ? AppColor.accent : AppColor.textSecondary)
                .frame(width: 34, height: 34)
                .background(Circle().fill(AppColor.surfaceRaised))
                .overlay(Circle().strokeBorder(AppColor.border, lineWidth: 1))
                .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Jump to the latest message")
        .accessibilityLabel("Jump to the latest message")
    }
}

/// The scroll geometry that decides pinning and loading older messages.
private struct Metrics: Equatable {
    let contentHeight: CGFloat
    let viewportHeight: CGFloat
    let distanceToBottom: CGFloat
    let offset: CGFloat

    init(_ geometry: ScrollGeometry) {
        contentHeight = geometry.contentSize.height
        viewportHeight = geometry.containerSize.height
        distanceToBottom = geometry.contentSize.height - geometry.visibleRect.maxY
        offset = geometry.visibleRect.minY
    }
}
