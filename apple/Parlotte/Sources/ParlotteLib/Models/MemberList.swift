import Foundation
import ParlotteSDK

/// A room's members in display order (administrators, moderators, then
/// everyone else; by name within each), ready to be filtered as the user types.
///
/// Sorting and preparing the search text happen once, in `init`, which is the
/// slow part with thousands of members: call it off the main thread.
public struct MemberList: Sendable {
    private struct Entry {
        let member: RoomMemberInfo
        let rank: Int
        let name: String
        /// Name and user id, folded, as UTF-8 for `memmem`: 10,000 members take
        /// about a millisecond, against over 100 with `contains`.
        let haystack: [UInt8]
    }

    private let entries: [Entry]
    public let members: [RoomMemberInfo]

    public init(_ members: [RoomMemberInfo] = []) {
        entries = members.map { member in
            let name = member.shownName.foldedForSearch
            return Entry(
                member: member,
                rank: Self.rank(of: member.role),
                name: name,
                // A newline can't be typed, so no match spans both parts.
                haystack: Array("\(name)\n\(member.userId.foldedForSearch)".utf8)
            )
        }.sorted {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.member.userId < $1.member.userId
        }
        self.members = entries.map(\.member)
    }

    /// Members whose name or user id contains `query`, in display order.
    public func matching(_ query: String) -> [RoomMemberInfo] {
        let needle = Array(query.trimmingCharacters(in: .whitespacesAndNewlines).foldedForSearch.utf8)
        guard !needle.isEmpty else { return members }
        return entries.filter { entry in
            entry.haystack.withUnsafeBytes { memmem($0.baseAddress!, $0.count, needle, needle.count) != nil }
        }.map(\.member)
    }

    private static func rank(of role: String) -> Int {
        switch role {
        case "admin": return 0
        case "moderator": return 1
        default: return 2
        }
    }
}

extension RoomMemberInfo {
    /// The display name, or the user id's local part when there is none.
    public var shownName: String {
        if let displayName, !displayName.isEmpty { return displayName }
        guard userId.hasPrefix("@"), let colon = userId.firstIndex(of: ":") else { return userId }
        return String(userId[userId.index(after: userId.startIndex)..<colon])
    }
}
