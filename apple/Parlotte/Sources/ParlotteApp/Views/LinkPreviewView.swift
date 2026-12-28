import ImageIO
import ParlotteLib
import ParlotteSDK
import SwiftUI

/// The page a message links to, once the homeserver has told about it.
struct LinkPreviewView: View {
    @Environment(AppState.self) private var appState
    let url: URL
    let roomId: String

    /// Asks again when the connection is back; what is known isn't asked for.
    private struct Request: Equatable { let url: URL; let isOnline: Bool }

    var body: some View {
        let page = appState.linkPreview(for: url).page
        Group {
            if let page {
                Link(destination: url) { card(page) }
                    .buttonStyle(.plain)
                    .help(url.absoluteString)
            } else {
                // Something for the task to belong to.
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .task(id: Request(url: url, isOnline: appState.isSyncActive)) {
            await appState.loadLinkPreview(for: url, roomId: roomId)
        }
    }

    private func card(_ page: UrlPreview) -> some View {
        HStack(alignment: .top, spacing: Spacing.md) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                // Not the name the page gives itself, which can be anyone's.
                Text(url.host() ?? "")
                    .font(.system(size: 11))
                    .foregroundStyle(AppColor.textTertiary)
                    .lineLimit(1)
                Text(page.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AppColor.accent)
                    .lineLimit(2)
                if let description = page.description {
                    Text(description)
                        .font(.system(size: 12))
                        .foregroundStyle(AppColor.textSecondary)
                        .lineLimit(2)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let image = page.image {
                Thumbnail(mxcUri: image)
            }
        }
        .padding(Spacing.md)
        .frame(maxWidth: 420, alignment: .leading)
        .background(AppColor.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.sm))
        .overlay(RoundedRectangle(cornerRadius: Radius.sm).strokeBorder(AppColor.border))
        .contentShape(Rectangle())
        .padding(.vertical, Spacing.xxs)
    }
}

/// Always the same size, so that nothing moves when the picture arrives.
private struct Thumbnail: View {
    @Environment(AppState.self) private var appState
    let mxcUri: String
    @State private var image: NSImage?

    /// Pages can have huge pictures: scaled down off the main thread, and not
    /// even opened beyond this many pixels.
    private nonisolated static let maxPixels = 40_000_000

    private nonisolated static func thumbnail(_ data: Data) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maxPixels / height else { return nil }
        // The shorter side has to fill the square, on a Retina screen.
        let longest = min(1024, 128 * max(width, height) / min(width, height))
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longest,
        ] as CFDictionary)
    }

    var body: some View {
        RoundedRectangle(cornerRadius: Radius.sm)
            .fill(AppColor.surfaceHover)
            .frame(width: 64, height: 64)
            .overlay {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Radius.sm))
            .accessibilityHidden(true)
            .task(id: mxcUri) {
                guard let data = await appState.loadMedia(mxcUri: mxcUri) else { return }
                image = await Self.thumbnail(data).map { NSImage(cgImage: $0, size: .zero) }
            }
    }
}
