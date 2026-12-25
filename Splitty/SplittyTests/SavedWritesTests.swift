import Foundation
import Testing
@testable import Splitty

/// The outbox outlives an app update, and `LocalStore` drops a write it cannot decode, so a
/// change to `PendingWrite` must still read what the versions in the store wrote.
struct SavedWritesTests {
    @Test(arguments: ["createExpense", "editExpense", "deleteExpense", "settle", "deleteSettlement",
                      "editSettlement", "editFollowing", "deleteFollowing"])
    func aWriteSavedByAnOlderVersionStillDecodes(action: String) throws {
        let json = try #require(Self.olderWrites[action])

        let write = try JSONDecoder().decode(PendingWrite.self, from: Data(json.utf8))

        #expect(write.groupId == (["editSettlement", "editFollowing", "deleteFollowing"].contains(action) ? 9 : 3))
        #expect(write.problem == nil)
        switch (action, write.action) {
        case ("createExpense", .createExpense(let request, let row)):
            #expect(request.clientId == write.id)
            #expect(row.id == -1_000_000)
            // Tried five times without an answer, so the server may hold it.
            #expect(write.mayBeApplied)
        case ("editExpense", .editExpense(let request, let base, let row)):
            #expect(request.amountCents == 6_900)
            #expect(request.baseVersion == 1)
            #expect(base.amount == 68)
            #expect(row.amount == 69)
            #expect(!write.mayBeApplied)
        case ("deleteExpense", .deleteExpense(let base)):
            #expect(base.id == 58)
        case ("settle", .settle(let draft, let row)):
            #expect(draft == SettleDraft(payeeId: 3, amountCents: 500, date: draft.date, currency: .gbp, payerId: 1))
            #expect(row.type == .payment)
        case ("deleteSettlement", .deleteSettlement(let base)):
            #expect(base.id == 59)
        case ("editSettlement", .editSettlement(let request, let base, let row)):
            #expect(request.amountCents == 600)
            #expect(base.amount == 5)
            #expect(row.amount == 6)
            #expect(write.mayBeApplied)
        case ("editFollowing", .editFollowing(let request, let base, let row, let later)):
            #expect(request.reach?.scope == .following)
            #expect(base.amount == 30)
            #expect(row.amount == 36)
            #expect(later.isEmpty)
        case ("deleteFollowing", .deleteFollowing(let base, let later)):
            #expect(base.id == 183)
            #expect(later.isEmpty)
        default:
            Issue.record("\(action) decoded as \(write.action)")
        }
    }

    @Test func theWritesOfThisVersionDecodeAsTheyWereSaved() throws {
        let member = GroupMember(id: 5, userId: 2, name: "Bob", email: "bob@example.com", avatarUrl: "")
        let base = GroupEdit(name: "Trip", currency: .usd)
        let actions: [(Int?, PendingWrite.Action, PendingWrite.Problem?)] = [
            (1, .editGroup(GroupEdit(name: "Lisbon", currency: .eur), base: base), nil),
            (1, .leaveGroup(name: "Trip"), .outstandingBalance),
            (1, .removeMember(member), nil),
            (nil, .editProfile(ProfileEdit(name: "Ana", photo: .set(file: "a.jpg"))), nil),
            (nil, .editProfile(ProfileEdit(photo: .remove)), .refused(message: "No")),
            (-1_000_000, .createGroup(Group(
                id: -1_000_000, name: "Trip", description: nil, currency: .eur, netBalanceCents: 0,
                createdAt: "2026-12-25T08:00:00Z", members: [member], clientId: UUID()
            )), nil),
            (1, .deleteExpense(base: TestExpense.make(id: 1, paidBy: 1, amount: 1, splitAmounts: [1: 1])), .repeatStartsTooEarly)
        ]
        for (groupId, action, problem) in actions {
            let write = PendingWrite(id: UUID(), groupId: groupId, action: action, problem: problem)
            #expect(try JSONDecoder().decode(PendingWrite.self, from: JSONEncoder().encode(write)) == write)
        }
    }

    /// Written to the store by the app before payments could be edited offline, one of each
    /// kind of write it had, with the splits cut to two.
    private static let olderWrites: [String: String] = [
        "createExpense": #"""
        {"action": {"createExpense": {"_0": {"amountCents": 1200, "category": "general",
        "clientId": "E997DA82-02D5-4117-9E54-25F030E185D4", "currency": "GBP", "date": 819862781.066401,
        "description": "Offline snacks", "groupId": 3, "paidBy": 1, "splitMode": "equal",
        "splits": [{"amountCents": 300, "userId": 1}, {"amountCents": 300, "userId": 2}]}, "row": {"amount": 12,
        "category": "general", "clientId": "E997DA82-02D5-4117-9E54-25F030E185D4", "createdAt": "2026-12-25T03:40:02Z",
        "date": "2026-12-25T03:39:41Z", "description": "Offline snacks", "groupId": 3, "id": -1000000, "paidBy": 1,
        "paidByUser": {"avatarUrl": "https://example.com/1.png", "createdAt": "2026-12-25T03:40:02Z",
        "email": "john@example.com", "id": 1, "name": "Johnny Doe", "updatedAt": "2026-12-25T03:40:02Z"},
        "splitMode": "equal", "splits": [{"amount": 3, "expenseId": -1000000, "id": -100000001,
        "user": {"avatarUrl": "https://example.com/1.png", "createdAt": "2026-12-25T03:40:02Z",
        "email": "john@example.com", "id": 1, "name": "Johnny Doe", "updatedAt": "2026-12-25T03:40:02Z"}, "userId": 1},
        {"amount": 3, "expenseId": -1000000, "id": -100000002, "user": {"avatarUrl": "https://example.com/2.png",
        "createdAt": "2026-12-25T03:40:02Z", "email": "jane@example.com", "id": 2, "name": "Jane Smith",
        "updatedAt": "2026-12-25T03:40:02Z"}, "userId": 2}], "type": "expense", "updatedAt": "2026-12-25T03:40:02Z"}}},
        "attempts": 5, "createdAt": 819862802.778936, "groupId": 3, "id": "E997DA82-02D5-4117-9E54-25F030E185D4"}
        """#,
        "editExpense": #"""
        {"action": {"editExpense": {"_0": {"amountCents": 6900, "baseVersion": 1, "currency": "GBP", "expenseId": 57,
        "groupId": 3, "paidBy": 3, "splitMode": "equal", "splits": [{"amountCents": 1725, "userId": 1},
        {"amountCents": 1725, "userId": 2}]}, "base": {"amount": 68, "category": "dining_out",
        "createdAt": "2026-12-25T03:35:51.203206Z", "date": "2026-12-20T00:00:00Z", "description": "Pizza",
        "groupId": 3, "id": 57, "paidBy": 3, "paidByUser": {"avatarUrl": "https://example.com/3.png",
        "createdAt": "2026-12-25T03:35:51.027061Z", "email": "bob@example.com", "id": 3, "name": "Bob Wilson",
        "updatedAt": "2026-12-25T03:35:51.027061Z"}, "splitMode": "equal", "splits": [{"amount": 17, "expenseId": 57,
        "id": 143, "user": {"avatarUrl": "https://example.com/1.png", "createdAt": "2026-12-25T03:35:51.027047Z",
        "email": "john@example.com", "id": 1, "name": "John Doe", "updatedAt": "2026-12-25T03:35:51.027047Z"},
        "userId": 1}, {"amount": 17, "expenseId": 57, "id": 144, "user": {"avatarUrl": "https://example.com/2.png",
        "createdAt": "2026-12-25T03:35:51.02706Z", "email": "jane@example.com", "id": 2, "name": "Jane Smith",
        "updatedAt": "2026-12-25T03:35:51.02706Z"}, "userId": 2}], "type": "expense",
        "updatedAt": "2026-12-25T03:35:51.203206Z", "version": 1}, "row": {"amount": 69, "category": "dining_out",
        "createdAt": "2026-12-25T03:35:51.203206Z", "date": "2026-12-20T00:00:00Z", "description": "Pizza",
        "groupId": 3, "id": 57, "paidBy": 3, "paidByUser": {"avatarUrl": "https://example.com/3.png",
        "createdAt": "2026-12-25T03:41:07Z", "email": "bob@example.com", "id": 3, "name": "Bob Wilson",
        "updatedAt": "2026-12-25T03:41:07Z"}, "splitMode": "equal", "splits": [{"amount": 17.25, "expenseId": 57,
        "id": -5701, "user": {"avatarUrl": "https://example.com/1.png", "createdAt": "2026-12-25T03:41:07Z",
        "email": "john@example.com", "id": 1, "name": "Johnny Doe", "updatedAt": "2026-12-25T03:41:07Z"}, "userId": 1},
        {"amount": 17.25, "expenseId": 57, "id": -5702, "user": {"avatarUrl": "https://example.com/2.png",
        "createdAt": "2026-12-25T03:41:07Z", "email": "jane@example.com", "id": 2, "name": "Jane Smith",
        "updatedAt": "2026-12-25T03:41:07Z"}, "userId": 2}], "type": "expense", "updatedAt": "2026-12-25T03:41:07Z",
        "version": 1}}}, "attempts": 0, "createdAt": 819862867.749304, "groupId": 3,
        "id": "1276ECE6-0BE3-400D-9F15-F48A8DF9246E"}
        """#,
        "deleteExpense": #"""
        {"action": {"deleteExpense": {"base": {"amount": 24, "category": "games",
        "createdAt": "2026-12-25T03:35:51.203329Z", "date": "2026-12-21T00:00:00Z", "description": "Board game rental",
        "groupId": 3, "id": 58, "paidBy": 4, "paidByUser": {"avatarUrl": "https://example.com/4.png",
        "createdAt": "2026-12-25T03:35:51.027061Z", "email": "alice@example.com", "id": 4, "name": "Alice Brown",
        "updatedAt": "2026-12-25T03:35:51.027061Z"}, "splitMode": "equal", "splits": [{"amount": 8, "expenseId": 58,
        "id": 147, "user": {"avatarUrl": "https://example.com/1.png", "createdAt": "2026-12-25T03:35:51.027047Z",
        "email": "john@example.com", "id": 1, "name": "John Doe", "updatedAt": "2026-12-25T03:35:51.027047Z"},
        "userId": 1}, {"amount": 8, "expenseId": 58, "id": 148, "user": {"avatarUrl": "https://example.com/2.png",
        "createdAt": "2026-12-25T03:35:51.02706Z", "email": "jane@example.com", "id": 2, "name": "Jane Smith",
        "updatedAt": "2026-12-25T03:35:51.02706Z"}, "userId": 2}], "type": "expense",
        "updatedAt": "2026-12-25T03:35:51.203329Z", "version": 1}}}, "attempts": 0, "createdAt": 819862826.677481,
        "groupId": 3, "id": "F2A03229-9B0E-41AF-AF1D-D1ABEE0D3581"}
        """#,
        "settle": #"""
        {"action": {"settle": {"_0": {"amountCents": 500, "currency": "GBP", "date": 819862879.472231, "payeeId": 3,
        "payerId": 1}, "row": {"amount": 5, "category": "payment", "clientId": "14C2C55C-C5F7-4D8D-BB4D-1AC87B3E6C9B",
        "createdAt": "2026-12-25T03:41:39Z", "date": "2026-12-25T03:41:19Z", "description": "Payment to ", "groupId": 3,
        "id": -1000001, "paidBy": 1, "paidByUser": {"createdAt": "2026-12-25T03:41:39Z", "email": "", "id": 1,
        "name": "", "updatedAt": "2026-12-25T03:41:39Z"}, "splits": [{"amount": 5, "expenseId": -1000001,
        "id": -10000010, "user": {"createdAt": "2026-12-25T03:41:39Z", "email": "", "id": 1, "name": "",
        "updatedAt": "2026-12-25T03:41:39Z"}, "userId": 1}, {"amount": -5, "expenseId": -1000001, "id": -10000011,
        "user": {"createdAt": "2026-12-25T03:41:39Z", "email": "", "id": 3, "name": "",
        "updatedAt": "2026-12-25T03:41:39Z"}, "userId": 3}], "type": "payment", "updatedAt": "2026-12-25T03:41:39Z"}}},
        "attempts": 0, "createdAt": 819862899.522682, "groupId": 3, "id": "14C2C55C-C5F7-4D8D-BB4D-1AC87B3E6C9B"}
        """#,
        "deleteSettlement": #"""
        {"action": {"deleteSettlement": {"base": {"amount": 17, "category": "payment",
        "createdAt": "2026-12-25T03:35:51.203396Z", "date": "2026-12-22T00:00:00Z",
        "description": "Payment to Bob Wilson", "groupId": 3, "id": 59, "paidBy": 1,
        "paidByUser": {"avatarUrl": "https://example.com/1.png", "createdAt": "2026-12-25T03:35:51.027047Z",
        "email": "john@example.com", "id": 1, "name": "John Doe", "updatedAt": "2026-12-25T03:35:51.027047Z"},
        "splits": [{"amount": 17, "expenseId": 59, "id": 150, "user": {"avatarUrl": "https://example.com/1.png",
        "createdAt": "2026-12-25T03:35:51.027047Z", "email": "john@example.com", "id": 1, "name": "John Doe",
        "updatedAt": "2026-12-25T03:35:51.027047Z"}, "userId": 1}, {"amount": -17, "expenseId": 59, "id": 151,
        "user": {"avatarUrl": "https://example.com/3.png", "createdAt": "2026-12-25T03:35:51.027061Z",
        "email": "bob@example.com", "id": 3, "name": "Bob Wilson", "updatedAt": "2026-12-25T03:35:51.027061Z"},
        "userId": 3}], "type": "payment", "updatedAt": "2026-12-25T03:35:51.203396Z", "version": 1}}}, "attempts": 0,
        "createdAt": 819862848.796186, "groupId": 3, "id": "4EF25F09-5F00-49A6-A76D-E939D6AF169D"}
        """#,
        // Written by the version before groups and the profile could be changed offline.
        "editSettlement": #"""
        {"action": {"editSettlement": {"_0": {"amountCents": 600, "baseVersion": 1, "currency": "USD", "expenseId": 181,
        "groupId": 9}, "base": {"amount": 5, "category": "payment", "createdAt": "2026-12-25T08:42:57.35506Z", "date":
        "2026-12-24T12:00:00Z", "description": "Payment to John Doe", "groupId": 9, "id": 181, "paidBy": 2,
        "paidByUser": {"avatarUrl": "https://example.com/2.png", "createdAt": "2026-12-25T08:34:27.204476Z", "email":
        "jane@example.com", "id": 2, "name": "Jane Smith", "updatedAt": "2026-12-25T08:34:27.204476Z"}, "splits":
        [{"amount": 5, "expenseId": 181, "id": 558, "user": {"avatarUrl": "https://example.com/2.png", "createdAt":
        "2026-12-25T08:34:27.204476Z", "email": "jane@example.com", "id": 2, "name": "Jane Smith", "updatedAt":
        "2026-12-25T08:34:27.204476Z"}, "userId": 2}, {"amount": -5, "expenseId": 181, "id": 559, "user": {"avatarUrl":
        "https://example.com/1.png", "createdAt": "2026-12-25T08:34:27.204427Z", "email": "john@example.com", "id": 1,
        "name": "John Doe", "updatedAt": "2026-12-25T08:34:27.204427Z"}, "userId": 1}], "type": "payment", "updatedAt":
        "2026-12-25T08:42:57.35506Z", "version": 1}, "row": {"amount": 6, "category": "payment", "createdAt":
        "2026-12-25T08:42:57.35506Z", "date": "2026-12-24T12:00:00Z", "description": "Payment to John Doe", "groupId":
        9, "id": 181, "paidBy": 2, "paidByUser": {"avatarUrl": "https://example.com/2.png", "createdAt":
        "2026-12-25T08:34:27.204476Z", "email": "jane@example.com", "id": 2, "name": "Jane Smith", "updatedAt":
        "2026-12-25T08:34:27.204476Z"}, "splits": [{"amount": 6, "expenseId": 181, "id": 558, "user": {"avatarUrl":
        "https://example.com/2.png", "createdAt": "2026-12-25T08:34:27.204476Z", "email": "jane@example.com", "id": 2,
        "name": "Jane Smith", "updatedAt": "2026-12-25T08:34:27.204476Z"}, "userId": 2}, {"amount": -6, "expenseId":
        181, "id": 559, "user": {"avatarUrl": "https://example.com/1.png", "createdAt": "2026-12-25T08:34:27.204427Z",
        "email": "john@example.com", "id": 1, "name": "John Doe", "updatedAt": "2026-12-25T08:34:27.204427Z"}, "userId":
        1}], "type": "payment", "updatedAt": "2026-12-25T08:42:57.35506Z", "version": 1}}}, "attempts": 6, "createdAt":
        819881039.424386, "groupId": 9, "id": "911CCB25-A87E-4B76-AF8D-B426D388F9F1", "mayHaveLanded": true}
        """#,
        "editFollowing": #"""
        {"action": {"editFollowing": {"_0": {"amountCents": 3600, "baseVersion": 1, "currency": "USD", "expenseId": 182,
        "groupId": 9, "paidBy": 1, "reach": {"following": {"timeZone": "America/Sao_Paulo"}}, "splitMode": "equal",
        "splits": [{"amountCents": 1200, "userId": 1}, {"amountCents": 1200, "userId": 2}]}, "base": {"amount": 30,
        "category": "general", "createdAt": "2026-12-25T08:42:57.553304Z", "description": "Fuel", "groupId": 9, "id":
        182, "paidBy": 1, "paidByUser": {"avatarUrl": "https://example.com/1.png", "createdAt":
        "2026-12-25T08:34:27.204427Z", "email": "john@example.com", "id": 1, "name": "John Doe", "updatedAt":
        "2026-12-25T08:34:27.204427Z"}, "recurringExpenseId": 1, "repeat": "weekly", "splitMode": "equal", "splits":
        [{"amount": 10, "expenseId": 182, "id": 560, "user": {"avatarUrl": "https://example.com/1.png", "createdAt":
        "2026-12-25T08:34:27.204427Z", "email": "john@example.com", "id": 1, "name": "John Doe", "updatedAt":
        "2026-12-25T08:34:27.204427Z"}, "userId": 1}, {"amount": 10, "expenseId": 182, "id": 561, "user": {"avatarUrl":
        "https://example.com/2.png", "createdAt": "2026-12-25T08:34:27.204476Z", "email": "jane@example.com", "id": 2,
        "name": "Jane Smith", "updatedAt": "2026-12-25T08:34:27.204476Z"}, "userId": 2}], "type": "expense",
        "updatedAt": "2026-12-25T08:42:57.553304Z", "version": 1}, "later": [], "row": {"amount": 36, "category":
        "general", "createdAt": "2026-12-25T08:42:57.553304Z", "description": "Fuel", "groupId": 9, "id": 182, "paidBy":
        1, "paidByUser": {"avatarUrl": "https://example.com/1.png", "createdAt": "2026-12-25T08:45:29Z", "email":
        "john@example.com", "id": 1, "name": "John Doe", "updatedAt": "2026-12-25T08:45:29Z"}, "recurringExpenseId": 1,
        "repeat": "weekly", "splitMode": "equal", "splits": [{"amount": 12, "expenseId": 182, "id": -18201, "user":
        {"avatarUrl": "https://example.com/1.png", "createdAt": "2026-12-25T08:45:29Z", "email": "john@example.com",
        "id": 1, "name": "John Doe", "updatedAt": "2026-12-25T08:45:29Z"}, "userId": 1}, {"amount": 12, "expenseId":
        182, "id": -18202, "user": {"avatarUrl": "https://example.com/2.png", "createdAt": "2026-12-25T08:45:29Z",
        "email": "jane@example.com", "id": 2, "name": "Jane Smith", "updatedAt": "2026-12-25T08:45:29Z"}, "userId": 2}],
        "type": "expense", "updatedAt": "2026-12-25T08:45:29Z", "version": 1}}}, "attempts": 0, "createdAt":
        819881129.384386, "groupId": 9, "id": "15CD6194-D82A-4079-B230-C6F068D40175"}
        """#,
        "deleteFollowing": #"""
        {"action": {"deleteFollowing": {"base": {"amount": 30, "category": "general", "createdAt":
        "2026-12-25T08:42:57.628407Z", "description": "Parking", "groupId": 9, "id": 183, "paidBy": 1, "paidByUser":
        {"avatarUrl": "https://example.com/1.png", "createdAt": "2026-12-25T08:34:27.204427Z", "email":
        "john@example.com", "id": 1, "name": "John Doe", "updatedAt": "2026-12-25T08:34:27.204427Z"},
        "recurringExpenseId": 2, "repeat": "weekly", "splitMode": "equal", "splits": [{"amount": 10, "expenseId": 183,
        "id": 563, "user": {"avatarUrl": "https://example.com/1.png", "createdAt": "2026-12-25T08:34:27.204427Z",
        "email": "john@example.com", "id": 1, "name": "John Doe", "updatedAt": "2026-12-25T08:34:27.204427Z"}, "userId":
        1}, {"amount": 10, "expenseId": 183, "id": 564, "user": {"avatarUrl": "https://example.com/2.png", "createdAt":
        "2026-12-25T08:34:27.204476Z", "email": "jane@example.com", "id": 2, "name": "Jane Smith", "updatedAt":
        "2026-12-25T08:34:27.204476Z"}, "userId": 2}], "type": "expense", "updatedAt": "2026-12-25T08:42:57.628407Z",
        "version": 1}, "later": []}}, "attempts": 0, "createdAt": 819881262.212239, "groupId": 9, "id":
        "D2818030-E6C1-408C-9D8D-B8D06AE2423B"}
        """#
    ]
}
