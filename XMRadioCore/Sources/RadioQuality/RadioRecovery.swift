/// A stream retry budget is independent of background credential renewal.
/// Only decoded progress or a new user request resets it.
public struct RadioRecovery: Sendable {
    public static let maxAttempts = 20
    public static func delay(attempt: Int) -> Int {
        min(30, 1 << min(max(attempt, 1), 5))
    }

    public private(set) var attempts = 0
    public init() {}

    public mutating func nextDelay() -> Int? {
        guard attempts < Self.maxAttempts else { return nil }
        attempts += 1
        return Self.delay(attempt: attempts)
    }

    public mutating func reset() { attempts = 0 }
}
