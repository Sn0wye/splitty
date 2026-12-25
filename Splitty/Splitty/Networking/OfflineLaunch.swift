#if DEBUG
import Foundation

/// `-SplittyOffline` runs the app as if the device had no network: no request leaves it, and
/// the outbox says it is offline. For trying offline screens without a flight.
enum OfflineLaunch {
    static let isEnabled = ProcessInfo.processInfo.arguments.contains("-SplittyOffline")
}
#endif
