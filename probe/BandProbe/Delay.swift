import Foundation

/// The clock-offset step. The glasses stamp each event with their own monotonic uptime
/// (Meta, docs/develop/dat/inputs: "from the uptime clock on the glasses ... not as a wall-clock time
/// or a phone timestamp"), and the toolkit offers no ping or clock sync (MWDATCore.swiftinterface, 1.2.0).
/// So raw = phone receive (ms, phone monotonic clock) - glasses timestampMs is the true delay plus an
/// unknown constant offset. The smallest raw seen estimates that offset; delay = raw - smallest.
/// shortcut: delay is "above the fastest event", not absolute; the fastest event's own Bluetooth time
/// (tens of ms, guess) is hidden in the floor. Upgrade only if Meta ships a clock sync.
struct DelayFloor {
    private(set) var floor: Int64?
    /// A jump this large means a clock restarted (glasses rebooted), so the floor starts again.
    static let resetMs: Int64 = 60_000

    mutating func delay(raw: Int64) -> Int64 {
        if let f = floor, abs(raw - f) > Self.resetMs { floor = nil }
        if floor == nil || raw < floor! { floor = raw }
        return raw - floor!
    }
}

/// Phone clock that keeps counting while the phone sleeps (Darwin CLOCK_MONOTONIC includes sleep).
func phoneMonoMs() -> Int64 {
    Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000)
}
