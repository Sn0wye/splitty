import Testing
@testable import Splitty

struct ReviewLaunchTests {
    @Test func withoutTheArgumentTheAppLaunchesNormally() {
        #expect(ReviewLaunch.parse(["Splitty"]) == nil)
        #expect(ReviewLaunch.parse(["Splitty", "-SplittyPerformanceScenario"]) == nil)
    }
}
