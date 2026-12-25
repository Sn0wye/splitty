import Foundation
import Testing

/// Waits for work the test started but holds no task for, such as a balance watcher.
/// The time limit only stops a broken build from hanging; a slow machine never reaches it.
@MainActor
func waitUntil(
    _ condition: @MainActor () -> Bool,
    timeout: Duration = .seconds(30),
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("The condition was still false after \(timeout)", sourceLocation: sourceLocation)
            return
        }
        try? await Task.sleep(for: .milliseconds(2))
    }
}
