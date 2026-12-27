#if DEBUG
import AppKit

/// Implemented by the message list, which knows where its rows are.
@MainActor
public protocol DebugMessageRows {
    var itemIdsOnScreen: [String] { get }
}

/// In-process window capture for the debug IPC (`GET /screenshot`).
///
/// Renders the app's own view hierarchy via `cacheDisplay(in:to:)` instead of
/// asking the window server, which means:
///   - no Screen Recording (TCC) permission is needed;
///   - it can never capture anything but Parlotte (no leaking the desktop);
///   - it works when the window is occluded or fully transparent
///     (`--headless`), since nothing is read back from the screen.
/// Attached sheets (SwiftUI `.sheet`, `.alert`, `.confirmationDialog`) are
/// separate windows on macOS; they're composited on top at their position.
@MainActor
enum DebugScreenshot {
    static func pngData(scale: CGFloat) -> Data? {
        guard let window = mainWindow(), let content = window.contentView else { return nil }

        let canvasSize = window.frame.size
        guard let canvas = makeRep(size: canvasSize, scale: scale) else { return nil }

        var layers: [(NSBitmapImageRep, NSRect)] = []
        if let base = render(content, scale: scale) {
            layers.append((base, content.frame))
        }
        var sheet = window.attachedSheet
        while let s = sheet, let view = s.contentView {
            if let rep = render(view, scale: scale) {
                let origin = NSPoint(
                    x: s.frame.minX - window.frame.minX,
                    y: s.frame.minY - window.frame.minY
                )
                layers.append((rep, NSRect(origin: origin, size: s.frame.size)))
            }
            sheet = s.attachedSheet
        }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext(bitmapImageRep: canvas) else { return nil }
        NSGraphicsContext.current = ctx
        // Views with no background of their own (e.g. the detail column) show
        // the window background through. It's a dynamic color, so resolve it
        // under the window's appearance — not the process default, which
        // follows the system and painted a light-mode window dark.
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            window.backgroundColor.setFill()
            NSRect(origin: .zero, size: canvasSize).fill()
        }
        for (index, (rep, rect)) in layers.enumerated() {
            // Sheets don't draw their background either.
            if index > 0 {
                window.effectiveAppearance.performAsCurrentDrawingAppearance {
                    window.backgroundColor.setFill()
                    rect.fill()
                    NSColor.separatorColor.setStroke()
                    NSBezierPath(rect: rect).stroke()
                }
            }
            rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        ctx.flushGraphics()
        return canvas.representation(using: .png, properties: [:])
    }

    /// The main app window: the largest visible, non-panel, non-sheet window.
    static func mainWindow() -> NSWindow? {
        // `NSApp` is nil when no application exists (e.g. the test runner).
        guard let app = NSApp else { return nil }
        return app.windows
            .filter { $0.isVisible && !($0 is NSPanel) && $0.sheetParent == nil && $0.contentView != nil }
            .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    /// The main window, or the innermost sheet on it.
    static func frontWindow() -> NSWindow? {
        var window = mainWindow()
        while let sheet = window?.attachedSheet { window = sheet }
        return window
    }

    /// The open room's message list: the widest scroll view in the main window
    /// (the other one is the sidebar).
    static func messageScrollView() -> NSScrollView? { widestScrollView(in: mainWindow()) }

    static func widestScrollView(in window: NSWindow?) -> NSScrollView? {
        func scrollViews(in view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView { return [scroll] }
            return view.subviews.flatMap(scrollViews)
        }
        guard let content = window?.contentView else { return nil }
        return scrollViews(in: content).max { $0.frame.width < $1.frame.width }
    }

    static func messageRows() -> (any DebugMessageRows)? {
        func find(in view: NSView) -> (any DebugMessageRows)? {
            if let rows = view as? any DebugMessageRows { return rows }
            for subview in view.subviews { if let rows = find(in: subview) { return rows } }
            return nil
        }
        return messageScrollView().flatMap(find)
    }

    private static func render(_ view: NSView, scale: CGFloat) -> NSBitmapImageRep? {
        view.layoutSubtreeIfNeeded()
        guard let rep = makeRep(size: view.bounds.size, scale: scale) else { return nil }
        // Dynamic colors resolve against the *current drawing* appearance,
        // which off-screen defaults to the system's — so with the app forced
        // to light while macOS is dark, half the views painted dark. Render
        // under the view's own effective appearance, as the window server does.
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: rep)
        }
        return rep
    }

    private static func makeRep(size: NSSize, scale: CGFloat) -> NSBitmapImageRep? {
        let w = Int((size.width * scale).rounded()), h = Int((size.height * scale).rounded())
        guard w > 0, h > 0 else { return nil }
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )
        // Point size stays logical so drawing code renders at `scale`x.
        rep?.size = size
        return rep
    }
}
#endif
