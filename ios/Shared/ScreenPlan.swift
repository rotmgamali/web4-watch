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
    static func turn(orientation: UInt32) -> Int { [3: 2, 8: 1, 6: 3][orientation] ?? 0 }

    /// The part worth sending: upright, without the clock bar and the home line; sideways, all of it.
    static func crop(width: Int, height: Int, turn: Int) -> CGRect {
        let w = Double(width), h = Double(height)
        guard turn % 2 == 0, h > w else { return CGRect(x: 0, y: 0, width: w, height: h) }
        // 59 and 34 of 852 points on a phone with no home button; 20 of 667 and no line on one that has it
        let (top, bottom) = h / w > 2 ? (59.0 / 852, 34.0 / 852) : (20.0 / 667, 0.0)
        let (y, cut) = turn == 2 ? (bottom, top) : (top, bottom)
        return CGRect(x: 0, y: (h * y).rounded(), width: w, height: (h * (1 - y - cut)).rounded())
    }

    /// The size to press, even both ways, never larger than the screen's own picture. Sideways the long side fills the lens.
    /// `shrink` presses it smaller for a thin road: the lens still draws it at the size he asked for.
    static func target(_ crop: CGRect, size: ScreenSize, turn: Int, shrink: Double = 1) -> (width: Int, height: Int) {
        let w = crop.width, h = crop.height
        guard w > 0, h > 0 else { return (2, 2) }
        let scale: Double
        if turn % 2 == 1 || w > h { scale = lens / max(w, h) } else {
            switch size {
            case .whole: scale = lens / h
            case .middle: scale = 420 / w
            case .wide: scale = lens / w
            }
        }
        let even = { (n: Double) in max(2, Int((n * min(scale, 1) * shrink / 2).rounded()) * 2) }
        return (even(w), even(h))
    }

    /// Lily's wire (lily/film.js): 8 bytes of the picture's own time in ms (big-endian Float64), then one byte.
    /// Bit 0 of that byte is film.js's key mark; bits 1 and 2 are new, the quarter turns: turning on the lens costs the phone nothing.
    static func head(time: Double, key: Bool, turn: Int) -> Data {
        var d = withUnsafeBytes(of: time.bitPattern.bigEndian) { Data($0) }
        d.append((key ? 1 : 0) | UInt8(turn & 3) << 1)
        return d
    }

    /// VideoToolbox's length-prefixed units as Annex B; nil when the lengths do not add up.
    static func annexB(_ avcc: Data, parameterSets: [Data] = []) -> Data? {
        let mark = Data([0, 0, 0, 1])
        var out = Data(capacity: avcc.count + 64)
        for p in parameterSets { out += mark; out += p }
        var i = avcc.startIndex
        while i < avcc.endIndex {
            guard avcc.endIndex - i > 4 else { return nil }
            let n = avcc[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }
            guard n > 0, n <= avcc.endIndex - i - 4 else { return nil }
            out += mark
            out += avcc[i + 4..<i + 4 + n]
            i += 4 + n
        }
        return out
    }
}

/// What the lens says down the channel.
enum LensWord: Equatable {
    case key, size(ScreenSize), got(Double), ping(String)

    init?(_ s: String) {
        let p = s.split(separator: " ")
        if s == "key" { self = .key }
        else if p.count == 2, p[0] == "size", let z = ScreenSize(rawValue: String(p[1])) { self = .size(z) }
        else if p.count == 2, p[0] == "a", let t = Double(p[1]), t.isFinite { self = .got(t) }
        else if s.count < 32, let t = Double(s), t.isFinite { self = .ping(s) }
        else { return nil }
    }
}

/// Is the road free for one more picture, how many bits may it have, and how large may it be. The library counts a byte as gone
/// once it is in its own megabyte of buffer (20 s at 400 kbps), so its count cannot keep pictures from queueing: the lens says
/// "a <time>" for each picture it gets, and one is made only while the oldest unanswered one is no more than 100 ms over the best trip
/// (on a far road up to 250, by how uneven it was lately).
/// Frame rate before sharpness: on a thin road first fewer bits, then smaller pictures, which the lens draws as large as before.
struct RoadMeter {
    static let slack = 100.0, least = 100, most = 600, shrinks = [1, 0.75, 0.5]
    /// Bits a point that scrolling words need: under about this, Apple's presser overshoots whatever it is asked (measured on the hosted Mac).
    static let perPoint = 0.027
    private(set) var out: [(time: Double, sent: Double, bytes: Int, key: Bool)] = []
    private(set) var best = 150.0   // ms, the first guess; never taken from the first answer, which is one large key picture's
    private(set) var kbps = 200
    private(set) var step = 0
    var shrink: Double { RoadMeter.shrinks[step] }
    private var points = 0
    private var made = 0, held = 0, lastHold = -Double.infinity, answered = 0
    private var wall: Double?, bad = 0, good = 0                        // the rate that last failed; seconds in a row
    private var wait = 2, grew = false                                  // a larger size that failed is tried again later each time, until one has held
    private var lastGot = -Double.infinity, quiet = 0.0, pardons = 2    // the longest silence of this second; how many such seconds are forgiven
    private var keyCame = false
    private let far: Bool                                               // through Lily's address: a longer trip, and an uneven one
    private var trips: [(at: Double, ms: Double)] = []                  // far: the ones of ten seconds that a later one has not beaten
    private var first = Double.infinity                                 // far: when the first answer came
    private var guessing: Bool { far && (trips.first?.at ?? -.infinity) < first }   // best is still the guess: what is over it is no queue
    private var lately: [Double] = [], eased = 0                       // far: this second's trips; seconds until a standing queue is eased again
    private var spreads: [Double] = [], uneven = 0.0                    // far: how far apart the trips of each of the last ten seconds lay; the slack that needs beyond `slack`

    init(far: Bool = false) {
        self.far = far
        if far { best = 300 }
    }

    private func need(_ step: Int) -> Double { Double(points) * RoadMeter.shrinks[step] * RoadMeter.shrinks[step] * 30 * RoadMeter.perPoint / 1000 }
    private var fit: Int { RoadMeter.shrinks.indices.first { need($0) <= Double(kbps) } ?? RoadMeter.shrinks.count - 1 }
    private var top: Int { max(RoadMeter.most, Int(1.25 * need(0))) }   // the wide size needs more than the others

    /// A smaller size only when the rate is well under what this one needs, so that one size is held on a road at its edge.
    private mutating func shrinkToFit() { if need(step) * 0.85 > Double(kbps) { step = max(step, fit) } }

    /// The size was just made smaller: if that size had just been grown to, the next try waits longer, also when its own key picture was what failed.
    private mutating func failed() { if grew { wait = min(wait * 3, 60); grew = false } }

    /// The size he asked for, in points. Call before each picture.
    mutating func asked(points: Int) {
        guard points != self.points else { return }
        self.points = points
        kbps = min(kbps, top)
        step = fit; good = 0; bad = 0
    }

    func clear(at now: Double) -> Bool {
        guard let first = out.first else { return true }
        return now - first.sent < best + uneven + RoadMeter.slack
    }

    mutating func sent(_ time: Double, bytes: Int, key: Bool, at now: Double) { out.append((time, now, bytes, key)); made += 1 }

    /// A picture was due and the road was not free. One due picture is asked for several times; it counts once (true).
    /// Waiting behind a key picture is that picture's size, not the rate: it does not weigh in `second`.
    mutating func hold(at now: Double) -> Bool {
        guard now - lastHold >= ScreenBeat.gap else { return false }
        lastHold = now
        if out.first?.key != true { held += 1 }
        if let first = out.first, !first.key { quiet = max(quiet, now - max(lastGot, first.sent)) }
        return true
    }

    /// The channel keeps order, so an answer settles every picture before it too.
    mutating func got(_ time: Double, at now: Double) {
        guard let i = out.lastIndex(where: { $0.time == time }) else { return }
        let trip = now - out[i].sent
        lastGot = now
        if out[i].key {   // one large picture alone on the road measures it at once
            keyCame = true
            let bits = Double(out[i].bytes) * 8
            kbps = max(kbps, min(top, Int(bits / max(trip, 1) * 0.8)))   // at least this fast
            let base = best + uneven
            if trip > base + RoadMeter.slack {                           // and no faster than this
                wall = guessing ? nil : bits / (trip - base)
                kbps = max(RoadMeter.least, min(kbps, Int(bits / (trip - base) * 0.8)))
                let was = step
                shrinkToFit()
                if step > was { failed() }
            }
        }
        if far { learn(trip, key: out[i].key, at: now) } else { best = min(trip, best + 0.1) }   // creeps up, so a road that became longer is learned
        answered += out[...i].reduce(0) { $0 + $1.bytes }
        out.removeSubrange(...i)
    }

    /// The far road's best is the shortest trip of ten seconds; the first guess gives way two seconds after the first answer.
    private mutating func learn(_ trip: Double, key: Bool, at now: Double) {
        let guessed = guessing
        lately.append(trip)
        if trips.isEmpty { trips = [(now - 8000, best)]; first = now }
        if !key || trip < best {
            while let last = trips.last, last.ms >= trip { trips.removeLast() }
            trips.append((now, trip))
        }
        while trips.count > 1, trips[0].at < now - 10_000 { trips.removeFirst() }
        best = trips[0].ms
        if guessed, !guessing { held = 0 }   // the guess held those, not the road
    }

    /// Once a second. Pictures held: ask for a little less than what the lens really got, and a size that rate can carry; two such
    /// seconds under 24 pictures: a smaller size whatever the sum says. None held: a little more, by a hair near the rate that last failed.
    /// A silence means the road was shut, not thin, and changes nothing; but only two such seconds in a row in which something did
    /// arrive, for on a very thin road every picture is a silence. Nor does the second in which a key picture arrived: that was its size.
    /// On a far road a picture is also held because its road is uneven, so there only a second with a queue in it is thin, and one without may
    /// grow. A queue: the shortest trip or the middle one well over the best, or a third held once the unevenness is known. Few held: it asks
    /// for less every third second at most, for a road that became longer looks the same.
    mutating func second() -> Int {
        let due = made + held
        let sorted = lately.sorted(), slack = RoadMeter.slack + uneven
        var queued = far && spreads.count > 2 && held * 3 > due
        if let shortest = sorted.first, shortest > best + slack / 2 || sorted[sorted.count / 2] > best + slack { queued = true }   // none on the direct road
        if due >= 15, held * 10 > due ? !far || queued : queued && eased == 0 {   // fewer is a screen that hardly moved: it says nothing about the road
            if answered == 0 || guessing { bad = 0 } else if pardons > 0, quiet > best + uneven + 150 { pardons -= 1; bad = 0 } else if !keyCame {
                wall = bad > 0 ? max(wall ?? 0, Double(kbps)) : Double(kbps)
                kbps = max(RoadMeter.least, min(kbps, answered * 8 / 1250))
                good = 0; eased = 3
                bad = held * 5 > due ? bad + 1 : 0
                let was = step
                shrinkToFit()
                if bad >= 2, step < RoadMeter.shrinks.count - 1 { step += 1; bad = 0 }
                if step > was { failed() }
            }
        } else if far ? !queued : held == 0, made > 10 {
            let near = wall.map { ($0 * 0.85..<$0 * 1.15).contains(Double(kbps)) } ?? false
            kbps = min(top, kbps + (near ? 4 : max(10, kbps / (wall == nil ? 8 : 16))))
            good += 1
            bad = 0
            pardons = 2
            if grew, good >= 10 { grew = false; wait = 5 }   // the larger size held
            if step > 0, good >= wait, Double(kbps) >= 1.2 * need(step - 1) { step -= 1; good = 0; grew = true }
        }
        if made > 10, sorted.count > 1 {   // the slack follows the worse of the last ten seconds, not the worst; up to 250 ms in all
            spreads = spreads.suffix(9) + [sorted.last! - sorted[0]]
            if spreads.count > 2 { uneven = min(150, max(0, spreads.sorted()[spreads.count * 7 / 10] * 1.25 - RoadMeter.slack)) }
        }
        made = 0; held = 0; answered = 0; quiet = 0; keyCame = false; lately = []; eased = max(0, eased - 1)
        return kbps
    }
}

/// When to press a picture: 30 a second at most while it changes; when it rests, three more to sharpen it, then one every 2 s.
struct ScreenBeat {
    static let gap = 1000.0 / 30 - 4   // 4 ms of slack: a 60-a-second screen gives every second picture, not every third
    private(set) var last = -Double.infinity
    private var rests = 0

    func mayTry(at now: Double) -> Bool { now - last >= ScreenBeat.gap }
    func due(changed: Bool, at now: Double) -> Bool {
        changed ? mayTry(at: now) : now - last >= (rests < 3 ? 150 : 2000)
    }
    mutating func pressed(changed: Bool, at now: Double) { last = now; rests = changed ? 0 : rests + 1 }
}
