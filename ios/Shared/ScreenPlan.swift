import CoreGraphics
import Foundation

/// How big he wants the phone on the lens: Lily's `phone-size`, sent down the channel as "size whole|middle|wide".
enum ScreenSize: String { case whole, middle, wide }

/// The sums: what to cut off, how large to draw, what goes in front of each picture. No ReplayKit, no clock, no network.
enum ScreenPlan {
    static let lens = 600.0
    static let headBytes = 9

    /// Quarter turns clockwise the lens must make, from ReplayKit's orientation tag. "left" (8) is one turn: the reading
    /// shipped screen-sharing apps use (Ant Media, Voximplant), the opposite of a photograph's. Not tried on his phone.
    static func turn(orientation: UInt32) -> Int { 0 }

    /// The part worth sending: upright, without the clock bar and the home line; sideways, all of it.
    static func crop(width: Int, height: Int, turn: Int) -> CGRect { CGRect(x: 0, y: 0, width: width, height: height) }

    /// The size to press, even both ways, never larger than the screen's own picture. Sideways the long side fills the lens.
    static func target(_ crop: CGRect, size: ScreenSize, turn: Int) -> (width: Int, height: Int) { (64, 64) }

    /// Lily's wire (lily/film.js): 8 bytes of the picture's own time in ms (big-endian Float64), then one byte.
    /// Bit 0 of that byte is film.js's key mark; bits 1 and 2 are new, the quarter turns: turning on the lens costs the phone nothing.
    static func head(time: Double, key: Bool, turn: Int) -> Data { Data() }

    /// VideoToolbox's length-prefixed units as Annex B; nil when the lengths do not add up.
    static func annexB(_ avcc: Data, parameterSets: [Data] = []) -> Data? { nil }
}

/// What the lens says down the channel.
enum LensWord: Equatable {
    case key, size(ScreenSize), got(Double), ping(String)

    init?(_ s: String) { return nil }
}

/// Is the road free for one more picture, and how many bits may it have. The library counts a byte as gone once it is in
/// its own megabyte of buffer (20 s at 400 kbps), so its count cannot keep pictures from queueing: the lens says "a <time>"
/// for each picture it gets, and one is made only while the oldest unanswered one is no more than 100 ms over the best trip.
struct RoadMeter {
    static let slack = 100.0, least = 300, most = 600
    private(set) var out: [(time: Double, sent: Double)] = []
    private(set) var best = 150.0   // ms, a first guess that the first answer replaces
    private(set) var kbps = 450
    private var known = false
    private var made = 0, held = 0

    func clear(at now: Double) -> Bool { true }

    mutating func sent(_ time: Double, at now: Double) {  }
    /// A picture was due and the road was not free.
    mutating func hold() {  }

    /// The channel keeps order, so an answer settles every picture before it too.
    mutating func got(_ time: Double, at now: Double) {  }

    /// Once a second: fewer bits when pictures were held back, a few more when none was. Frame rate before sharpness.
    mutating func second() -> Int { kbps }
}

/// When to press a picture: 30 a second at most while it changes; when it rests, three more to sharpen it, then one every 2 s.
struct ScreenBeat {
    static let gap = 1000.0 / 30 - 4   // 4 ms of slack: a 60-a-second screen gives every second picture, not every third
    private(set) var last = -Double.infinity
    private var rests = 0

    func mayTry(at now: Double) -> Bool { true }
    func due(changed: Bool, at now: Double) -> Bool { true }
    mutating func pressed(changed: Bool, at now: Double) { last = now }
}
