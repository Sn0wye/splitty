import Foundation

/// The longest text the API stores in a field. The forms hold to it, so a change kept to send
/// later is not refused hours after it was made.
struct TextLimit {
    /// In Unicode code points, which is what the server counts: a family emoji is seven.
    let count: Int

    static let profileName = TextLimit(count: 60)
    static let groupName = TextLimit(count: 100)
    static let groupDescription = TextLimit(count: 500)
    static let expenseDescription = TextLimit(count: 500)

    /// `text` as it is sent: without the space around it, and without U+0000, which the server
    /// cannot store and nobody can see to remove.
    static func cleaned(_ text: String) -> String {
        text.replacing("\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func allows(_ text: String) -> Bool { Self.cleaned(text).unicodeScalars.count <= count }

    /// Why `text` cannot be saved, or nil when it fits.
    func message(for text: String) -> String? {
        allows(text) ? nil : L10n.Common.tooLong(count)
    }

    /// The start of `text` that fits, cut between characters rather than inside one.
    func fitting(_ text: String) -> String {
        guard text.unicodeScalars.count > count else { return text }
        var left = count
        return String(text.prefix { character in
            left -= character.unicodeScalars.count
            return left >= 0
        })
    }
}
