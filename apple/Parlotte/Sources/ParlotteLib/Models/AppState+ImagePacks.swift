import ParlotteSDK

extension AppState {
    /// The custom emoji and stickers that can be sent in the open room.
    public var imagePacks: [ImagePack] { selectedRoomId.flatMap { imagePacksByRoom[$0] } ?? [] }

    /// Look again for the open room's packs: when it's opened, and after each
    /// sync, which may have brought some.
    public func loadImagePacks() async {
        guard let client, let roomId = selectedRoomId else { return }
        let epoch = sessionEpoch
        guard let packs = try? await client.imagePacks(roomId: roomId), epoch == sessionEpoch,
              imagePacksByRoom[roomId] != packs else { return }
        imagePacksByRoom[roomId] = packs
        guard selectedRoomId == roomId else { return }
        composer.customEmoji = customEmoji
        threadComposer.customEmoji = customEmoji
    }

    /// For use within text.
    public var customEmoji: [PackImage] {
        // Packs can have copies of each other's.
        var seen = Set<[String]>()
        return imagePacks.flatMap(\.images).filter { $0.isEmoticon && seen.insert([$0.shortcode, $0.url]).inserted }
    }

    /// A composer with nothing in it.
    func emptyComposer() -> Composer {
        var composer = Composer()
        composer.customEmoji = customEmoji
        return composer
    }

    /// Returns whether it was sent.
    @discardableResult
    public func sendSticker(_ image: PackImage, in place: ComposerPlace = .room, replyingTo eventId: String? = nil) async -> Bool {
        let root = place == .thread ? thread?.rootEventId : nil
        guard let client, let roomId = selectedRoomId, place == .room || root != nil else { return false }
        self[composer: place].isPickingImage = false
        if root == nil { returnToLatest() }
        do {
            try await client.timelineSendSticker(roomId: roomId, thread: root, inReplyTo: eventId, image: image)
            return true
        } catch {
            errorMessage = error.displayMessage
            return false
        }
    }

    /// The custom emoji named in the new text of a message: those it already
    /// had, or else those of the room.
    func customEmoji(in text: String, editing message: MessageInfo?) -> [PackImage] {
        let present = MessageRenderCache.attributedString(for: message?.formattedBody)?.emotes ?? []
        let images = present.map {
            PackImage(shortcode: $0.name, body: $0.description, url: $0.url, isEmoticon: true, isSticker: false, info: nil)
        }
        return (images + customEmoji).named(in: text)
    }
}

extension MessageInfo {
    /// What to start from when it's edited. Other apps can write something
    /// else for a custom emoji than its ":name:".
    public var editableText: String {
        guard let text = MessageRenderCache.attributedString(for: formattedBody), !text.emotes.isEmpty else { return body }
        return String(text.characters)
    }
}

extension [PackImage] {
    /// Those with their ":name:" in the text; the first one for each name.
    func named(in text: String) -> [PackImage] {
        guard text.contains(":") else { return [] }
        var seen = Set<String>()
        return filter { text.contains(":\($0.shortcode):") && seen.insert($0.shortcode).inserted }
    }

    /// Best first: names that start with `term`, then those that have it in them.
    func matching(_ term: String) -> [PackImage] {
        let term = term.lowercased()
        let found = compactMap { image -> (isStart: Bool, image: PackImage)? in
            let name = image.shortcode.lowercased()
            guard name.contains(term) else { return nil }
            return (name.hasPrefix(term), image)
        }
        return found.filter(\.isStart).map(\.image) + found.filter { !$0.isStart }.map(\.image)
    }
}
