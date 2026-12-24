import Testing
@testable import Splitty

@Suite(.appLanguage(.english))
struct InviteShareTextTests {

    @Test func preservesQuotesAndPunctuationInTheGroupName() {
        let text = InviteShareText.make(groupName: #"Sam's "Cabin", 2026!"#, code: "Z9Y8X7")

        #expect(text == #"Join "Sam's "Cabin", 2026!" on Splitty with invite code Z9Y8X7"#)
    }

    @Test func copyUsesTheBareCode() {
        #expect(InviteShareText.copyText(code: "A1B2C3") == "A1B2C3")
    }
}
