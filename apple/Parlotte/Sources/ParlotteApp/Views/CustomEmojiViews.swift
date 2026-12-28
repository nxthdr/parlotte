import AppKit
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

/// A panel over the end of the message list to pick an emoji or a sticker.
struct ImagePicker: View {
    @Environment(AppState.self) private var appState
    let place: ComposerPlace
    @Binding var replyingTo: MessageInfo?

    var body: some View {
        if appState[composer: place].isPickingImage {
            ImagePickerPanel(place: place, replyingTo: $replyingTo)
        }
    }
}

/// Tells about clicks anywhere but on the view it's behind, which still do
/// what they always do. SwiftUI only has this for popovers.
private struct ClickOutside: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.action = action }

    final class MonitorView: NSView {
        var action: () -> Void = {}
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            // The press: selectable text keeps the release to itself.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                // Always on the main thread.
                MainActor.assumeIsolated {
                    if let self, !event.isOn(self), !PickerButtonArea.views.allObjects.contains(where: event.isOn) {
                        self.action()
                    }
                }
                return event
            }
        }
    }
}

/// Goes behind the buttons that open the panel, which close it themselves:
/// closed by the press, it would be opened again by the release.
struct PickerButtonArea: NSViewRepresentable {
    @MainActor fileprivate static let views = NSHashTable<NSView>.weakObjects()

    func makeNSView(context: Context) -> NSView {
        let view = AreaView()
        Self.views.add(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    /// Leaves the clicks to the button.
    private final class AreaView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

private extension NSEvent {
    @MainActor func isOn(_ view: NSView) -> Bool {
        view.window != nil && window == view.window && view.bounds.contains(view.convert(locationInWindow, from: nil))
    }
}

private struct ImagePickerPanel: View {
    @Environment(AppState.self) private var appState
    let place: ComposerPlace
    @Binding var replyingTo: MessageInfo?
    @State private var showsStickers = false

    var body: some View {
        let hasStickers = appState.imagePacks.flatMap(\.images).contains(where: \.isSticker)
        VStack(spacing: Spacing.sm) {
            if hasStickers {
                Picker("Kind", selection: $showsStickers) {
                    Text("Emoji").tag(false)
                    Text("Stickers").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            EmojiList(kind: hasStickers && showsStickers ? .sticker : .emoji, onPick: pick)
        }
        .padding(Spacing.md)
        .frame(width: 320, height: 360)
        .background {
            RoundedRectangle(cornerRadius: Radius.lg)
                .fill(AppColor.surfaceRaised)
                .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
        }
        .overlay(RoundedRectangle(cornerRadius: Radius.lg).strokeBorder(AppColor.border).allowsHitTesting(false))
        .background(ClickOutside { appState[composer: place].isPickingImage = false })
        .onExitCommand { close() }
    }

    private func pick(_ picked: EmojiList.Picked) {
        switch picked {
        case .emoji(let emoji): appState.insert(emoji, in: place)
        case .image(let image):
            guard showsStickers else {
                appState.insert(image, in: place)
                break
            }
            let reply = replyingTo?.eventId
            Task {
                if await appState.sendSticker(image, in: place, replyingTo: reply), replyingTo?.eventId == reply { replyingTo = nil }
            }
        }
        close()
    }

    private func close() {
        appState[composer: place].isPickingImage = false
        appState.composerToFocus = place
    }
}

/// What to react to a message with.
struct ReactionPicker: View {
    /// An emoji, or the address of a custom one.
    let onPick: (String) -> Void

    var body: some View {
        EmojiList(kind: .reaction) { picked in
            switch picked {
            case .emoji(let emoji): onPick(emoji)
            case .image(let image): onPick(image.url)
            }
        }
        .padding(Spacing.md)
        .frame(width: 320, height: 360)
    }
}

/// Standard emoji and those of the room, or its stickers, with a search.
private struct EmojiList: View {
    enum Kind { case emoji, reaction, sticker }
    enum Picked { case emoji(String), image(PackImage) }

    @Environment(AppState.self) private var appState
    let kind: Kind
    let onPick: (Picked) -> Void
    @State private var search = ""
    @FocusState private var isSearching: Bool

    private struct Item: Identifiable {
        /// Also apart from the same one in another group.
        let id: String
        let name: String
        let picked: Picked
    }

    private struct Group: Identifiable {
        let id: String
        let title: String
        let icon: String
        let items: [Item]

        init(id: String, title: String, icon: String = "", emoji: [EmojiSearch.Match]) {
            (self.id, self.title, self.icon) = (id, title, icon)
            items = emoji.map { Item(id: "\(id) \($0.emoji)", name: ":\($0.shortcode):", picked: .emoji($0.emoji)) }
        }

        init(pack: ImagePack, images: [PackImage], kind: Kind) {
            id = "pack \(pack.id)"
            title = pack.name
            icon = "star"
            items = images.map { image in
                Item(
                    id: "pack \(pack.id) \(image.shortcode)",
                    name: kind == .sticker ? image.body ?? image.shortcode : ":\(image.shortcode):", picked: .image(image)
                )
            }
        }
    }

    /// The same for everyone, so made once.
    private static let standard = EmojiSearch.groups.map { group, emoji in
        Group(id: "\(group)", title: group.title, icon: group.icon, emoji: emoji)
    }

    private static let quick = Group(
        id: "quick", title: "Quick Reactions",
        emoji: ["+1", "-1", "heart", "joy", "heart_eyes", "thinking", "tada", "clap", "fire", "eyes", "white_check_mark", "x"]
            .compactMap(EmojiSearch.match)
    )

    private var isEncrypted: Bool {
        appState.rooms.first { $0.id == appState.selectedRoomId }?.isEncrypted == true
    }

    var body: some View {
        let groups = groups
        let hasImages = appState.imagePacks.flatMap(\.images).contains { kind == .sticker ? $0.isSticker : $0.isEmoticon }
        VStack(spacing: Spacing.sm) {
            TextField("Search", text: $search)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($isSearching)
                .padding(.horizontal, Spacing.sm)
                .padding(.vertical, 6)
                .background(AppColor.surfaceHover, in: RoundedRectangle(cornerRadius: Radius.sm))
                .onSubmit { if let first = groups.first?.items.first { onPick(first.picked) } }

            if groups.isEmpty {
                Text("Nothing found")
                    .font(.system(size: 12))
                    .foregroundStyle(AppColor.textTertiary)
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { scroll in
                    VStack(spacing: Spacing.sm) {
                        ScrollView { grid(groups) }
                            // Back to the top for another kind or search.
                            .id("\(kind) \(search)")
                        if kind != .sticker, search.isEmpty { shortcuts(to: groups, scroll) }
                    }
                }
            }

            if isEncrypted, hasImages {
                Text("Your homeserver can see which \(kind == .sticker ? "stickers" : "custom emoji") are used.")
                    .font(.system(size: 10))
                    .foregroundStyle(AppColor.textTertiary)
            }
        }
        .onAppear { isSearching = true }
    }

    private var groups: [Group] {
        let term = search.trimmingCharacters(in: .whitespaces).lowercased()
        let packs = appState.imagePacks.compactMap { pack -> Group? in
            let images = pack.images.filter { image in
                (kind == .sticker ? image.isSticker : image.isEmoticon) && (term.isEmpty
                    || image.shortcode.lowercased().contains(term) || image.body?.lowercased().contains(term) == true)
            }
            return images.isEmpty ? nil : Group(pack: pack, images: images, kind: kind)
        }
        guard kind != .sticker else { return packs }
        guard !term.isEmpty else { return (kind == .reaction ? [Self.quick] : []) + Self.standard + packs }
        // Shortcodes have no spaces.
        let found = EmojiSearch.matches(for: term.replacingOccurrences(of: " ", with: "_"), limit: 80)
        return (found.isEmpty ? [] : [Group(id: "found", title: "Emoji", emoji: found)]) + packs
    }

    private func grid(_ groups: [Group]) -> some View {
        let width: CGFloat = kind == .sticker ? 88 : 30
        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: width), spacing: Spacing.xs)], alignment: .leading, spacing: Spacing.xs
        ) {
            ForEach(groups) { group in
                Section {
                    ForEach(group.items) { item in
                        Button { onPick(item.picked) } label: {
                            label(item.picked, width: width - 4).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(item.name)
                        .accessibilityLabel(item.name)
                    }
                } header: {
                    Text(group.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AppColor.textSecondary)
                        .lineLimit(1)
                        .padding(.top, Spacing.xs)
                        .id(group.id)
                }
            }
        }
    }

    @ViewBuilder
    private func label(_ picked: Picked, width: CGFloat) -> some View {
        switch picked {
        case .emoji(let emoji): Text(emoji).font(.system(size: 22)).frame(width: width, height: width)
        case .image(let image): RemoteImageView(source: image.url, size: kind == .sticker ? .sticker : .emoji, width: width)
        }
    }

    /// One for each group, and one for all packs.
    private func shortcuts(to groups: [Group], _ scroll: ScrollViewProxy) -> some View {
        let firstPack = groups.first { $0.id.hasPrefix("pack ") }
        return HStack(spacing: 0) {
            ForEach(Self.standard + (firstPack.map { [$0] } ?? [])) { group in
                let title = group.id == firstPack?.id ? "Custom emoji" : group.title
                Button { scroll.scrollTo(group.id, anchor: .top) } label: {
                    Image(systemName: group.icon)
                        .font(.system(size: 13))
                        .foregroundStyle(AppColor.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(title)
                .accessibilityLabel(title)
            }
        }
    }
}

private extension EmojiGroup {
    var title: String {
        switch self {
        case .smileysAndEmotion: "Smileys & Emotion"
        case .peopleAndBody: "People & Body"
        case .animalsAndNature: "Animals & Nature"
        case .foodAndDrink: "Food & Drink"
        case .travelAndPlaces: "Travel & Places"
        case .activities: "Activities"
        case .objects: "Objects"
        case .symbols: "Symbols"
        case .flags: "Flags"
        }
    }

    var icon: String {
        switch self {
        case .smileysAndEmotion: "face.smiling"
        case .peopleAndBody: "hand.raised"
        case .animalsAndNature: "pawprint"
        case .foodAndDrink: "fork.knife"
        case .travelAndPlaces: "car"
        case .activities: "soccerball"
        case .objects: "lightbulb"
        case .symbols: "heart"
        case .flags: "flag"
        }
    }
}
