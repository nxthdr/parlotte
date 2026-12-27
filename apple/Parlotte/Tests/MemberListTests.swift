import Testing
import ParlotteSDK
@testable import ParlotteLib

@Suite("Member list")
struct MemberListTests {
    private func member(_ localpart: String, _ name: String? = nil, role: String = "member") -> RoomMemberInfo {
        RoomMemberInfo(
            userId: "@\(localpart):example.com", displayName: name, avatarUrl: nil,
            powerLevel: role == "admin" ? 100 : role == "moderator" ? 50 : 0, role: role
        )
    }

    private func ids(_ members: [RoomMemberInfo]) -> [String] {
        members.map { String($0.userId.dropFirst().prefix { $0 != ":" }) }
    }

    @Test("Sorted by role, then by name whatever its case or accents; no name sorts by user id")
    func order() {
        let list = MemberList([
            member("m2", "zoe"), member("m1", "Émile"), member("fred"), member("m3", "alice"),
            member("mod", "Aaron", role: "moderator"), member("boss", "Zed", role: "admin"),
        ])
        #expect(ids(list.members) == ["boss", "mod", "m3", "m1", "fred", "m2"])
    }

    @Test("Same name: ordered by user id, so the order never jumps")
    func stable() {
        let a = member("a", "Sam"), b = member("b", "Sam")
        #expect(ids(MemberList([b, a]).members) == ["a", "b"])
        #expect(ids(MemberList([a, b]).members) == ["a", "b"])
    }

    @Test("Filters by name or user id, keeping the order", arguments: [
        ("emi", ["m1"]),            // accents and case don't matter
        ("  EMI ", ["m1"]),
        ("@m", ["mod", "m1"]),      // user id, with or without its @
        ("example.com", ["mod", "m1", "fred"]),
        ("fred", ["fred"]),
        ("", ["mod", "m1", "fred"]),
        ("nobody", []),
    ])
    func filter(query: String, expected: [String]) {
        let list = MemberList([member("fred"), member("m1", "Émile"), member("mod", "Aaron", role: "moderator")])
        #expect(ids(list.matching(query)) == expected)
    }

    @Test("Filtering 10,000 members takes a fraction of a keystroke, even unoptimised")
    func large() {
        let list = MemberList((0..<10_000).map { member("user\($0)", "Member number \($0)") })
        let clock = ContinuousClock()
        var found = 0
        let elapsed = clock.measure { found = list.matching("number 9999").count }
        #expect(found == 1)
        #expect(elapsed < .milliseconds(500), "took \(elapsed)")
    }
}
