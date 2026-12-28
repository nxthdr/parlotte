import CoreGraphics
import Foundation
import ImageIO

/// A custom emoji or sticker. Each view observes only its own, so that one
/// arriving redraws what shows it.
@Observable @MainActor
public final class RemoteImage {
    /// A square, with the image in the middle.
    public fileprivate(set) var image: CGImage?
    public fileprivate(set) var hasFailed = false
    @ObservationIgnored fileprivate var isLoading = false
    /// Changes when it was dropped from memory: it has to be loaded again.
    public nonisolated let id = UUID()

    /// How many pixels wide it's kept, which has to do for sharp screens.
    public enum Size: Int, Sendable { case emoji = 96, sticker = 320 }
}

/// Those that were shown lately. Not observed: see `RemoteImage`.
@MainActor
final class RemoteImageStore {
    private let images = NSCache<NSString, RemoteImage>()

    init() { images.totalCostLimit = 100 << 20 }

    func image(_ source: String, size: RemoteImage.Size) -> RemoteImage {
        let key = "\(size.rawValue) \(source)" as NSString
        if let image = images.object(forKey: key) { return image }
        let image = RemoteImage()
        images.setObject(image, forKey: key)
        return image
    }

    fileprivate func keep(_ image: RemoteImage, source: String, size: RemoteImage.Size) {
        images.setObject(image, forKey: "\(size.rawValue) \(source)" as NSString, cost: size.rawValue * size.rawValue * 4)
    }

    /// A message can bring a hundred, from servers that never answer. Each
    /// download takes a thread, so the rest of the app would wait for them.
    private static let maxDownloads = 4
    private var downloads = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    fileprivate func startDownload() async {
        if downloads < Self.maxDownloads {
            downloads += 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    fileprivate func endDownload() {
        // Its place goes to the last that asked: what's on screen now.
        if let next = waiting.popLast() { next.resume() } else { downloads -= 1 }
    }

    func removeAll() { images.removeAllObjects() }
}

extension AppState {
    public func remoteImage(_ source: String, size: RemoteImage.Size) -> RemoteImage {
        remoteImageStore.image(source, size: size)
    }

    /// Does nothing if it's there already; tries again if it had failed.
    public func loadRemoteImage(_ source: String, size: RemoteImage.Size) async {
        let remote = remoteImage(source, size: size)
        guard remote.image == nil, !remote.isLoading else { return }
        await remoteImageStore.startDownload()
        defer { remoteImageStore.endDownload() }
        // Scrolled away, or loaded for another view.
        guard let client, !Task.isCancelled, remote.image == nil, !remote.isLoading else { return }
        remote.isLoading = true
        let data = try? await client.downloadThumbnail(mxcUri: source, pixels: UInt32(size.rawValue))
        let image = await Task.detached { data.flatMap { squareImage(from: $0, pixels: size.rawValue) } }.value
        remote.isLoading = false
        remote.image = image
        remote.hasFailed = image == nil
        if image != nil { remoteImageStore.keep(remote, source: source, size: size) }
    }
}

/// The (first) image in `data`, made to fit in a square: what's around it
/// then doesn't move when it arrives.
func squareImage(from data: Data, pixels: Int) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
              kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceCreateThumbnailWithTransform: true,
              kCGImageSourceThumbnailMaxPixelSize: pixels,
          ] as CFDictionary),
          let context = CGContext(
              data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else { return nil }
    let scale = Double(pixels) / Double(max(image.width, image.height, 1))
    let width = Double(image.width) * scale, height = Double(image.height) * scale
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: (Double(pixels) - width) / 2, y: (Double(pixels) - height) / 2, width: width, height: height))
    return context.makeImage()
}
