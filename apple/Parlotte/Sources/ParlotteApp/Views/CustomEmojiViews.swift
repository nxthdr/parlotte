import ParlotteLib
import ParlotteSDK
import SwiftUI

/// When to load images: also when back online, if it had failed.
private struct Request: Equatable {
    let images: [UUID]
    let isOnline: Bool
}

/// A custom emoji or sticker, in a square that has its size from the start.
struct RemoteImageView: View {
    @Environment(AppState.self) private var appState
    let source: String
    let size: RemoteImage.Size
    let width: CGFloat

    var body: some View {
        let remote = appState.remoteImage(source, size: size)
        Group {
            if let image = remote.image {
                Image(decorative: image, scale: 1).resizable()
            } else {
                RoundedRectangle(cornerRadius: width / 6)
                    .fill(AppColor.textTertiary.opacity(0.15))
                    .overlay {
                        if remote.hasFailed {
                            Image(systemName: "photo")
                                .font(.system(size: width / 3))
                                .foregroundStyle(AppColor.textTertiary)
                        }
                    }
            }
        }
        .frame(width: width, height: width)
        .task(id: Request(images: [remote.id], isOnline: appState.isSyncActive)) {
            await appState.loadRemoteImage(source, size: size)
        }
    }
}

struct StickerView: View {
    let message: MessageInfo

    static let width: CGFloat = 150

    var body: some View {
        if let source = message.mediaSource {
            RemoteImageView(source: source, size: .sticker, width: Self.width)
                .help(message.body)
                .accessibilityElement()
                .accessibilityLabel("Sticker: \(message.body)")
        }
    }
}

/// What people react with: an emoji, or the address of a custom one.
struct ReactionKey: View {
    let key: String
    let size: CGFloat

    var body: some View {
        if key.hasPrefix("mxc://") {
            RemoteImageView(source: key, size: .emoji, width: size + 3)
                .accessibilityElement()
                .accessibilityLabel("Custom emoji")
        } else {
            Text(key)
                .font(.system(size: size))
                .lineLimit(1)
        }
    }
}

/// A formatted message, with its custom emoji.
struct FormattedText: View {
    @Environment(AppState.self) private var appState
    let content: AttributedString
    var prefix = ""

    var body: some View {
        let runs = content.runs[EmoteAttribute.self].map { (emote: $0.0, range: $0.1) }
        let urls = Set(runs.compactMap(\.emote?.url)).sorted()
        if urls.isEmpty {
            Text(prefix) + Text(content)
        } else {
            text(runs)
                .task(id: Request(
                    images: urls.map { appState.remoteImage($0, size: .emoji).id }, isOnline: appState.isSyncActive
                )) {
                    await withTaskGroup(of: Void.self) { group in
                        for url in urls { group.addTask { await appState.loadRemoteImage(url, size: .emoji) } }
                    }
                }
        }
    }

    private func text(_ runs: [(emote: Emote?, range: Range<AttributedString.Index>)]) -> Text {
        // On their own they are shown large.
        let isAlone = prefix.isEmpty && runs.count <= 12 && runs.allSatisfy { run in
            run.emote != nil || content.characters[run.range].allSatisfy(\.isWhitespace)
        }
        return runs.reduce(Text(prefix)) { text, run in
            guard let emote = run.emote else { return text + Text(AttributedString(content[run.range])) }
            let remote = appState.remoteImage(emote.url, size: .emoji)
            if remote.hasFailed { return text + Text(":\(emote.name):") }
            return text + image(remote.image, label: emote.description ?? emote.name, size: isAlone ? 40 : 20)
        }
    }

    private func image(_ image: CGImage?, label: String, size: CGFloat) -> Text {
        let pixels = CGFloat(RemoteImage.Size.emoji.rawValue)
        return Text(Image(image ?? Self.placeholder, scale: pixels / size, label: Text(label)).interpolation(.high))
            // Among text, centered on it.
            .baselineOffset(size > 20 ? 0 : -5)
    }

    /// Nothing to see, but as large.
    private static let placeholder: CGImage = {
        let pixels = RemoteImage.Size.emoji.rawValue
        return CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!.makeImage()!
    }()
}

/// A panel over the end of the message list to pick a custom emoji or sticker.
struct ImagePicker: View {
    @Environment(AppState.self) private var appState
    let place: ComposerPlace
    @Binding var replyingTo: MessageInfo?

    var body: some View {
        if appState[composer: place].isPickingImage, !appState.imagePacks.isEmpty {
            ImagePickerPanel(place: place, replyingTo: $replyingTo)
        }
    }
}

private struct ImagePickerPanel: View {
    @Environment(AppState.self) private var appState
    let place: ComposerPlace
    @Binding var replyingTo: MessageInfo?
    @State private var showsStickers = false
    @State private var search = ""
    @FocusState private var isSearching: Bool

    private var hasBoth: Bool {
        let images = appState.imagePacks.flatMap(\.images)
        return images.contains(where: \.isEmoticon) && images.contains(where: \.isSticker)
    }

    private var isEncrypted: Bool {
        appState.rooms.first { $0.id == appState.selectedRoomId }?.isEncrypted == true
    }

    var body: some View {
        let stickers = hasBoth ? showsStickers : !appState.imagePacks.flatMap(\.images).contains(where: \.isEmoticon)
        let packs = shown(stickers: stickers)
        return VStack(spacing: Spacing.sm) {
            if hasBoth {
                Picker("Kind", selection: $showsStickers) {
                    Text("Emoji").tag(false)
                    Text("Stickers").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            TextField("Search", text: $search)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($isSearching)
                .padding(.horizontal, Spacing.sm)
                .padding(.vertical, 6)
                .background(AppColor.surfaceHover, in: RoundedRectangle(cornerRadius: Radius.sm))
                .onSubmit { if let first = packs.first?.images.first { pick(first, isSticker: stickers) } }

            if packs.isEmpty {
                Text("Nothing found")
                    .font(.system(size: 12))
                    .foregroundStyle(AppColor.textTertiary)
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Spacing.sm) {
                        ForEach(packs, id: \.id) { pack in
                            Text(pack.name)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(AppColor.textSecondary)
                                .lineLimit(1)
                            grid(pack.images, isSticker: stickers)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if isEncrypted {
                Text("Your homeserver can see which of these are used.")
                    .font(.system(size: 10))
                    .foregroundStyle(AppColor.textTertiary)
            }
        }
        .padding(Spacing.md)
        .frame(width: 320, height: 340)
        .background {
            RoundedRectangle(cornerRadius: Radius.lg)
                .fill(AppColor.surfaceRaised)
                .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
        }
        .overlay(RoundedRectangle(cornerRadius: Radius.lg).strokeBorder(AppColor.border))
        .onExitCommand { close() }
        .onAppear { isSearching = true }
    }

    private func shown(stickers: Bool) -> [ImagePack] {
        let term = search.trimmingCharacters(in: .whitespaces).lowercased()
        return appState.imagePacks.compactMap { pack in
            var pack = pack
            pack.images = pack.images.filter { image in
                (stickers ? image.isSticker : image.isEmoticon) && (term.isEmpty
                    || image.shortcode.lowercased().contains(term) || image.body?.lowercased().contains(term) == true)
            }
            return pack.images.isEmpty ? nil : pack
        }
    }

    private func grid(_ images: [PackImage], isSticker: Bool) -> some View {
        let width: CGFloat = isSticker ? 88 : 30
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: width), spacing: Spacing.xs)], spacing: Spacing.xs) {
            ForEach(images, id: \.shortcode) { image in
                Button { pick(image, isSticker: isSticker) } label: {
                    RemoteImageView(source: image.url, size: isSticker ? .sticker : .emoji, width: width - 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isSticker ? image.body ?? image.shortcode : ":\(image.shortcode):")
                .accessibilityLabel(image.body ?? image.shortcode)
            }
        }
    }

    private func pick(_ image: PackImage, isSticker: Bool) {
        guard isSticker else {
            appState.insert(image, in: place)
            return close()
        }
        let reply = replyingTo?.eventId
        Task {
            if await appState.sendSticker(image, in: place, replyingTo: reply), replyingTo?.eventId == reply { replyingTo = nil }
        }
        close()
    }

    private func close() {
        appState[composer: place].isPickingImage = false
        appState.composerToFocus = place
    }
}
