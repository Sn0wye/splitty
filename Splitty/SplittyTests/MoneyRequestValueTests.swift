//
//  MoneyRequestValueTests.swift
//  SplittyTests
//

import Foundation
import Testing

@testable import Splitty

@Suite("Money request values")
struct MoneyRequestValueTests {
    /// The bug this exists for: `JSONSerialization` prints a `Double` to 17 significant
    /// digits, so a third of 25 went out as 8.3300000000000001 and the API — which parses
    /// into `decimal`, keeping all of it — rejected three of them for not summing to 25.
    @Test("serialises to the decimal it holds, not to a double's expansion")
    func serialisesExactly() throws {
        let body = [833, 1250, 2500].map { Money.requestValue(cents: $0) }
        let json = String(
            data: try JSONSerialization.data(withJSONObject: body),
            encoding: .utf8
        )

        #expect(json == "[8.33,12.5,25]")
    }
}
