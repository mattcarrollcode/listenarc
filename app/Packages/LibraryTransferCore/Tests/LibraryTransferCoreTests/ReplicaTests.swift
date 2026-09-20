import Foundation
import Testing
@testable import LibraryTransferCore

struct ReplicaTests {
    @Test func rewindWinsCausallyEvenWhenClockGoesBackwards() throws {
        var register = ReplicaRegister()
        let now = Date(timeIntervalSince1970: 10_000)
        try register.write(Data("120".utf8), author: "phone", counter: 1, now: now)
        try register.write(Data("20".utf8), author: "tablet", counter: 1, now: now.addingTimeInterval(-100))
        #expect(register.selected?.value == Data("20".utf8))
        #expect(register.heads.count == 1)
    }
    @Test func concurrentRemovalWinsAndExplicitReaddWorks() throws {
        var phone = ReplicaRegister()
        let now = Date(timeIntervalSince1970: 10_000)
        try phone.write(Data("queued".utf8), author: "phone", counter: 1, now: now)
        var tablet = phone
        try phone.write(nil, author: "phone", counter: 2, now: now)
        try tablet.write(Data("moved".utf8), author: "tablet", counter: 1, now: now.addingTimeInterval(1))
        var reverse = tablet; try reverse.merge(phone, now: now)
        try phone.merge(tablet, now: now)
        #expect(phone == reverse)
        #expect(phone.selected?.value == nil)
        #expect(phone.heads.count == 2)
        try phone.write(Data("re-added".utf8), author: "phone", counter: 3, now: now)
        #expect(phone.selected?.value == Data("re-added".utf8))
        #expect(phone.heads.count == 1)
        try phone.merge(tablet, now: now)
        #expect(phone.selected?.value == Data("re-added".utf8))
    }
    @Test func duplicateDeliveryIsIdempotentAndConflictingIDRejected() throws {
        var register = ReplicaRegister()
        let revision = try register.write(Data([1]), author: "phone", counter: 1)
        try register.receive(revision)
        #expect(register.heads.count == 1)
        var conflicting = revision; conflicting.value = Data([2])
        #expect(throws: (any Error).self) { try register.receive(conflicting) }
    }
    @Test func concurrentCandidatesSurviveSerializationAndMergeOrder() throws {
        var a = ReplicaRegister(); var b = ReplicaRegister(); var c = ReplicaRegister()
        let now = Date(timeIntervalSince1970: 10_000)
        try a.write(Data([1]), author: "a", counter: 1, now: now)
        try b.write(Data([2]), author: "b", counter: 1, now: now)
        try c.write(Data([3]), author: "c", counter: 1, now: now)
        var left = a; try left.merge(b, now: now); try left.merge(c, now: now)
        var right = c; try right.merge(a, now: now); try right.merge(b, now: now)
        #expect(left == right)
        #expect(left.heads.count == 3)
        #expect(try JSONDecoder().decode(ReplicaRegister.self, from: JSONEncoder().encode(left)) == right)
    }
}
