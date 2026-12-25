import Foundation
import Testing
@testable import Splitty

/// The forms hold to what the API stores (its `TextLimits`), so nothing queued is refused later.
@Suite(.appLanguage(.english))
@MainActor
struct TextLimitTests {
    /// Four people joined by three invisible characters: one character, seven code points.
    private let family = "👨‍👩‍👧‍👦"

    @Test func codePointsAreCountedAfterTrimming() {
        let limit = TextLimit(count: 7)

        #expect(limit.allows("  \n1234567 "))
        #expect(!limit.allows("12345678"))
        #expect(limit.allows(family))
        #expect(!limit.allows(family + "1"))
        // One character to a reader, two code points to the server.
        #expect(!limit.allows(String(repeating: "e\u{301}", count: 4)))
    }

    @Test func theCharacterTheServerCannotStoreIsLeftOut() {
        #expect(TextLimit.cleaned(" Ta\0xi\0 ") == "Taxi")
        #expect(TextLimit.cleaned("\0 \0").isEmpty)
    }

    /// Not cut: SwiftUI goes on showing the letters a model drops, so the member would save a
    /// name other than the one on screen.
    @Test func aProfileNameTooLongIsSaidAndNotSaved() {
        let viewModel = ProfileViewModel(user: TestExpense.user(1))
        viewModel.name = String(repeating: "a", count: 53) + family + " "
        #expect(viewModel.nameLength == 60)
        #expect(viewModel.canSave)

        viewModel.name = String(repeating: "a", count: 54) + family
        #expect(viewModel.nameMessage == "Use 60 characters or fewer.")
        #expect(!viewModel.canSave)

        viewModel.name = "[removed]"
        #expect(!viewModel.canSave)
    }

    @Test func aGroupFormSaysWhatIsTooLong() {
        let viewModel = GroupFormViewModel(name: String(repeating: "a", count: 100) + " ", description: String(repeating: "b", count: 500))
        #expect(viewModel.canSave)

        viewModel.name = String(repeating: "a", count: 101)
        #expect(viewModel.nameMessage == "Use 100 characters or fewer.")
        #expect(!viewModel.canSave)

        viewModel.name = "Trip"
        viewModel.description = String(repeating: "b", count: 501)
        #expect(viewModel.descriptionMessage == "Use 500 characters or fewer.")
        #expect(!viewModel.canSave)
    }

    @Test func anExpenseDescriptionTooLongOrBlankCannotBeSaved() async {
        var sent: [String] = []
        let viewModel = ExpenseFormViewModel(
            groupId: 1, members: TestExpense.members, currentUserId: 1,
            dataSource: ExpenseFormDataSource(
                create: { sent.append($0.description); throw APIError.noAuthToken },
                update: { _ in throw APIError.noAuthToken }
            )
        )
        viewModel.amount.type(digit: 9)

        viewModel.description = String(repeating: "a", count: 501)
        #expect(viewModel.descriptionMessage == "Use 500 characters or fewer.")
        #expect(!viewModel.canSave)

        viewModel.description = "\0 "
        #expect(!viewModel.canSave)

        viewModel.description = " Ta\0xi "
        _ = await viewModel.save()
        #expect(sent == ["Taxi"])
    }
}
