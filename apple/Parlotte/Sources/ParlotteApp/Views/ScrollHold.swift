import AppKit
import ParlotteLib
import SwiftUI

/// Keeps what the user is reading still while the message list changes above
/// it: older messages loading, images arriving, a late decryption.
///
/// This is the one place the list reaches into AppKit. SwiftUI can only
/// correct a scroll offset on the update *after* the layout that changed the
/// content (`ScrollPosition.scrollTo`), and a trackpad event landing in between
/// overwrites the correction, so the list jumped by the whole loaded page. The
/// clip view can be moved in the same pass, before anything is drawn, and
/// scroll events simply continue from there.
struct ScrollHold: NSViewRepresentable {
    let layout: MessageRowLayout
    /// Whether the list follows new content while at the very bottom.
    let followsBottom: Bool

    func makeNSView(context: Context) -> HoldView { HoldView() }
    func updateNSView(_ view: HoldView, context: Context) {
        view.followsBottom = followsBottom
        view.update(layout)
    }

    final class HoldView: NSView {
        var followsBottom = true
        private var pending = MessageRowLayout()
        /// The layout the current scroll offset belongs to.
        private var settled = MessageRowLayout()
        private var observers: [any NSObjectProtocol] = []
        private var viewportHeight: CGFloat = 0
        /// Where the reader is. Not always the clip view's offset: when the
        /// list gets shorter, AppKit first moves someone near the end up to
        /// the new end, and only then tells about the new height.
        private var readerOffset: CGFloat = 0
        private var documentHeight: CGFloat = 0

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard window != nil, let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            viewportHeight = scroll.contentView.bounds.height
            readerOffset = scroll.contentView.bounds.minY
            documentHeight = document.frame.height
            document.postsFrameChangedNotifications = true
            scroll.contentView.postsFrameChangedNotifications = true
            scroll.contentView.postsBoundsChangedNotifications = true
            observe(NSView.frameDidChangeNotification, of: document) {
                $0.documentHeight = $0.enclosingScrollView?.documentView?.frame.height ?? 0
                $0.settle()
            }
            observe(NSView.frameDidChangeNotification, of: scroll.contentView) { $0.viewportResized() }
            observe(NSView.boundsDidChangeNotification, of: scroll.contentView) { $0.scrolled() }
            settle()
        }

        private func observe(
            _ name: Notification.Name, of view: NSView, _ changed: @escaping @MainActor (HoldView) -> Void
        ) {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: view, queue: nil
            ) { [weak self] _ in
                // Posted synchronously by AppKit, on the main thread.
                MainActor.assumeIsolated { if let self { changed(self) } }
            })
        }

        private func scrolled() {
            guard let scroll = enclosingScrollView, scroll.documentView?.frame.height == documentHeight else { return }
            readerOffset = scroll.contentView.bounds.minY
        }

        /// The list got less room: the composer grew, a banner appeared, or
        /// the window shrank. AppKit keeps the top in place, which would hide
        /// the latest message from someone who was looking at it.
        private func viewportResized() {
            guard let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            let clip = scroll.contentView
            let old = viewportHeight
            viewportHeight = clip.bounds.height
            guard followsBottom, viewportHeight < old,
                  clip.bounds.minY + old >= document.frame.height - 1 else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: max(0, document.frame.height - viewportHeight)))
            scroll.reflectScrolledClipView(clip)
        }

        func update(_ layout: MessageRowLayout) {
            pending = layout
            settle()
        }

        /// The row positions and the document's height arrive separately, in
        /// either order; act once they agree.
        private func settle() {
            guard pending != settled,
                  let scroll = enclosingScrollView, let document = scroll.documentView,
                  abs(document.frame.height - pending.height) < 1 else { return }
            let clip = scroll.contentView
            let old = settled
            settled = pending
            let now = clip.bounds.minY
            let bottom = max(0, pending.height - clip.bounds.height)
            let isClamped = readerOffset > now && abs(now - bottom) < 1
            let offset = isClamped ? readerOffset : now
            let wasAtBottom = offset + clip.bounds.height >= old.height - 1
            // `defaultScrollAnchor` may have followed the list's end already.
            let isAnchored = !isClamped && abs(now - bottom) < 1
            let target: CGFloat
            if followsBottom, wasAtBottom || isAnchored {
                target = bottom
            } else {
                guard let shift = pending.shift(from: old, readingAt: offset) else { return }
                target = max(0, offset + shift)
            }
            guard abs(target - now) >= 0.5 else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: target))
            scroll.reflectScrolledClipView(clip)
        }

        /// The messages entirely in view.
        var itemIdsOnScreen: [String] {
            guard let clip = enclosingScrollView?.contentView.bounds else { return [] }
            let bottoms = settled.rows.dropFirst().map(\.top) + [settled.height]
            return zip(settled.rows, bottoms).filter { $0.top >= clip.minY - 1 && $1 <= clip.maxY + 8 }.map(\.0.id)
        }
    }
}

#if DEBUG
extension ScrollHold.HoldView: DebugMessageRows {}
#endif

/// Where each message sits in the list's content, top to bottom.
struct MessageRowLayout: Equatable {
    struct Row: Equatable {
        let id: String
        let top: CGFloat
    }

    var rows: [Row] = []
    var height: CGFloat = 0

    /// How far the message being read moved since `old`. It's the first one
    /// starting below the viewport's top edge, provided it still exists. The
    /// oldest loaded message comes last: it loses its date separator and
    /// sender header when others appear above it, so its text moves within it.
    func shift(from old: MessageRowLayout, readingAt offset: CGFloat) -> CGFloat? {
        let tops = Dictionary(rows.map { ($0.id, $0.top) }, uniquingKeysWith: { first, _ in first })
        let below = old.rows.dropFirst().filter { $0.top >= offset }
        let above = old.rows.dropFirst().filter { $0.top < offset }.reversed()
        for row in Array(below) + Array(above) + old.rows.prefix(1) {
            if let top = tops[row.id] { return top - row.top }
        }
        return nil
    }
}

private struct MessageRowsKey: PreferenceKey {
    static let defaultValue: [MessageRowLayout.Row] = []
    static func reduce(value: inout [MessageRowLayout.Row], nextValue: () -> [MessageRowLayout.Row]) {
        value += nextValue()
    }
}

private let listSpace = "parlotte.messageList"

extension View {
    /// Marks a message row for `holdsScrollPosition()`.
    func messageRow(id: String) -> some View {
        background(GeometryReader { geometry in
            Color.clear.preference(
                key: MessageRowsKey.self,
                value: [.init(id: id, top: geometry.frame(in: .named(listSpace)).minY)]
            )
        })
    }

    /// Apply to the scroll view's whole content; see `ScrollHold`.
    func holdsScrollPosition(followsBottom: Bool) -> some View {
        coordinateSpace(name: listSpace)
            .backgroundPreferenceValue(MessageRowsKey.self) { rows in
                GeometryReader { geometry in
                    ScrollHold(layout: .init(rows: rows, height: geometry.size.height), followsBottom: followsBottom)
                }
            }
    }
}
