import Foundation

/// C25 (#306): how long `--wait` waits between polls of an operation. A
/// finished operation is seen at most `short` late during the first
/// `shortFor` seconds, where most waits end (it was up to 2 s), and at most
/// `long` late after, for the long ones (image pulls), so a long wait asks
/// the manager twice a second, not ten times.
public enum OperationWait {
    public static let first: TimeInterval = 0.05
    public static let short: TimeInterval = 0.1
    public static let shortFor: TimeInterval = 10
    public static let long: TimeInterval = 0.5

    /// The gap after one of `previous` seconds, `elapsed` seconds into the wait.
    public static func delay(after previous: TimeInterval, elapsed: TimeInterval) -> TimeInterval {
        min(previous * 2, elapsed < shortFor ? short : long)
    }
}
