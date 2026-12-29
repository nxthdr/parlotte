import ParlotteSDK
import SwiftUI

extension Presence {
    var label: String {
        switch self {
        case .online: return "Online"
        case .away: return "Away"
        }
    }
}

/// The dot in the corner of someone's avatar: filled when they are online, a
/// ring when they are away, so that it doesn't take colour to tell.
private struct PresenceDot: View {
    let presence: Presence
    let size: CGFloat
    /// What the avatar is on, to set the dot apart from it.
    let background: Color

    var body: some View {
        ZStack {
            Circle().fill(background).frame(width: size + 4, height: size + 4)
            switch presence {
            case .online: Circle().fill(AppColor.online).frame(width: size, height: size)
            case .away: Circle().strokeBorder(AppColor.away, lineWidth: size * 0.28).frame(width: size, height: size)
            }
        }
        .help(presence.label)
        .accessibilityElement()
        .accessibilityLabel(presence.label)
    }
}

extension View {
    /// Nothing for someone who is offline, or whose server doesn't say.
    func presenceBadge(_ presence: Presence?, size: CGFloat, background: Color) -> some View {
        overlay(alignment: .bottomTrailing) {
            if let presence {
                PresenceDot(presence: presence, size: size, background: background)
                    .offset(x: 4, y: 4)
            }
        }
    }
}
