import ParlotteSDK

extension RoomNotificationMode {
    /// In the order menus and pickers list them.
    public static let choices: [RoomNotificationMode] = [.allMessages, .mentionsOnly, .muted]

    public var label: String {
        switch self {
        case .allMessages: return "All Messages"
        case .mentionsOnly: return "Mentions Only"
        case .muted: return "Muted"
        }
    }
}

extension RoomInfo {
    /// Show `mode` before the core has recounted: a muted room has no badge.
    mutating func applyNotificationMode(_ mode: RoomNotificationMode) {
        notificationMode = mode
        if mode == .muted { unreadCount = 0 }
    }
}
