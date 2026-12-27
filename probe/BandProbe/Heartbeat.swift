import Foundation

/// The heartbeat: a line every 5 s while iOS lets the app run, never counted as an event. The gap since the
/// last beat (phone clock, counts through sleep) is how long iOS froze the app in between, which tells
/// "iOS did not wake us" apart from "awake, and the toolkit sent nothing".
struct Heartbeat {
    static let everyMs: Int64 = 5_000
    /// A timer slips by milliseconds, not seconds: a beat this late means the app did not run in between.
    static let frozenMs: Int64 = 8_000
    private(set) var last: Int64?

    mutating func beat(at now: Int64) -> (gapMs: Int64, frozen: Bool) {
        defer { last = now }
        guard let l = last else { return (0, false) }
        let gap = now - l
        return (gap, gap >= Self.frozenMs)
    }
}
