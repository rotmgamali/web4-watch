import Foundation

// Phone control: what his hand did and what he said on the glasses' page in, the watch's HID commands (frame 14) out.
// Pure: no UI, no Bluetooth, no clock of its own; every time is the phone's monotonic ms, passed in.
// The page decides which gesture it was; what the phone gets for it, and whether, is decided here.
// The frame is PIPE.md "Update 21", its seal and the beat "Update 25".

enum ControlMode: String, Codable { case navigate = "nav", web, play }

enum Dir: Hashable {
    case up, down, left, right
    init?(word: String) {
        switch word {
        case "up": self = .up
        case "down": self = .down
        case "left": self = .left
        case "right": self = .right
        default: return nil
        }
    }
}

enum GrabPhase: String { case down, move, up }
enum Sys: String { case home, back, search, undo, apps }

/// What a pinch will do now; the lens shows it.
enum NextPinch: String { case select, tap, enter = "return" }

/// The page's answer to one event. `done` is only ever the watch's own 0 to every frame of it.
enum Got: String { case done, late, mode, off, busy, refused }

enum ControlInput: Equatable {
    case swipe(Dir)
    /// His pinch: when it began, where his hand's totals then were, and what the strip promised when his fingers closed.
    case press(began: Int64, x: Double, y: Double, saw: NextPinch)
    case system(Sys)
    case say(String)
    case point(x: Double, y: Double)                  // running totals since the session began, so a lost one loses nothing
    case grab(GrabPhase, id: Int64, x: Double, y: Double)
    case roll(Double)                                 // a running total too: how far the page would have scrolled

    /// A step on the way: 30 a second, never answered, and numbered apart from what he does, so one that overtakes a pinch does not kill it.
    var moving: Bool {
        switch self {
        case .point, .roll, .grab(.move, _, _, _): return true
        default: return false
        }
    }
}

struct ControlEvent: Equatable {
    var input: ControlInput
    var at: Int64                  // when he made it, on the phone's clock (ms)
    var n: Int64                   // one line of numbers per session
    var mode: ControlMode? = nil   // the mode the page believed in; a mismatch is dropped, not guessed
}

/// One command of frame 14 (PIPE.md "Update 21" item 2). Glide is left out: no part of the map needs it.
enum HidCommand: Equatable {
    case key(page: UInt8, mods: UInt8, usage: UInt16)
    case type(String)
    case point(buttons: UInt8, dx: Int16, dy: Int16, wheel: Int8)
    case beat   // plays nothing: its answer keeps the link quick and this app awake (update 25)

    /// Could press, pay, approve or send (§2.6: every press is treated as one): Space, Return, a typed Return, a button down.
    var presses: Bool {
        switch self {
        case .key(let page, _, let usage): return page == 7 && (usage == 0x2C || usage == 0x28 || usage == 0x58)
        case .type(let s): return s.contains("\n")
        case .point(let b, _, _, _): return b != 0
        case .beat: return false
        }
    }

    /// A finger down on the glass (or kept there), as against a key that presses.
    var touches: Bool {
        if case .point(let b, _, _, _) = self { return b != 0 }
        return false
    }

    static let release = HidCommand.point(buttons: 0, dx: 0, dy: 0, wheel: 0)

    var moves: Bool {
        if case .point(_, let dx, let dy, let w) = self { return dx != 0 || dy != 0 || w != 0 }
        return false
    }

    /// Printable ASCII, Enter and Tab: what the watch types on its US layout.
    static func typable(_ c: UInt8) -> Bool { (c >= 0x20 && c <= 0x7E) || c == 0x0A || c == 0x09 }

    /// `kind(1) age(2)` then the kind's fields, big-endian; nil for anything the watch would answer 3.
    func payload(age: Int64) -> Data? {
        func be(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
        let a = be(UInt16(clamping: max(0, age)))   // stops at 0xFFFF, never wraps
        switch self {
        case .key(let page, let mods, let usage):
            let keyboard = page == 7 && usage <= 0x65 && (usage != 0 || mods != 0)
            let consumer = page == 0x0C && mods == 0 && usage >= 1 && usage <= 0x3FF
            guard keyboard || consumer else { return nil }
            let bytes: [UInt8] = [1] + a + [page, mods]
            return Data(bytes + be(usage))
        case .type(let s):
            let b = Array(s.utf8)
            guard (1...200).contains(b.count), b.allSatisfy(Self.typable) else { return nil }
            let head: [UInt8] = [2] + a
            return Data(head + b)
        case .point(let buttons, let dx, let dy, let w):
            guard dx > .min, dy > .min, w > .min else { return nil }
            var bytes: [UInt8] = [3] + a
            bytes.append(buttons)
            bytes += be(UInt16(bitPattern: dx))
            bytes += be(UInt16(bitPattern: dy))
            bytes.append(UInt8(bitPattern: w))
            return Data(bytes)
        case .beat:
            return Data([0] + a)
        }
    }
}

struct HidOut: Equatable {
    var cmd: HidCommand
    var at: Int64        // the gesture's time: the sink writes now minus this as the frame's age
    var n: Int64 = 0     // the event it belongs to; 0 for what the engine does by itself, which nobody waits for
    var carry = false    // movement out of his totals: if it is lost it goes with the next
}

/// The keys behind the map. † = for step 1 to confirm or rebind on his phone (§2.2); frame 14 sends one key and its
/// modifiers, so nothing needs Globe held (Fn-Up, Fn-H are not sendable and are rebound).
enum Keys {
    static let ctrl: UInt8 = 0x01, shift: UInt8 = 0x02, opt: UInt8 = 0x04, cmd: UInt8 = 0x08
    static func k(_ usage: UInt16, _ mods: UInt8 = 0) -> HidCommand { .key(page: 7, mods: mods, usage: usage) }
    static func c(_ usage: UInt16) -> HidCommand { .key(page: 0x0C, mods: 0, usage: usage) }
    static let next = k(0x2B), previous = k(0x2B, shift), up = k(0x52), down = k(0x51)
    static let press = k(0x2C)                      // Space: Full Keyboard Access's Activate
    static let enter = k(0x28)                      // Return: only ever his own pinch, after words that wait for it
    static let backspace = k(0x2A)
    static let home = c(0x40), search = c(0x221), keyboard = c(0x1AE)
    static let back = k(0x29)                       // Escape †
    static let forward = k(0x30, cmd)               // Command-] †, Back's reverse
    static let apps = k(0x52, ctrl | opt)           // App Switcher rebound to Control-Option-Up †
    static let find = k(0x09, ctrl | opt)           // Full Keyboard Access Find, rebound to Control-Option-F †
    static let top = k(0x52, cmd), bottom = k(0x51, cmd)   // †
    static let pageDown = k(0x4E), pageUp = k(0x4B) // not Space and Shift-Space: Space is Activate under Full Keyboard Access
    static let address = k(0x0F, cmd), newTab = k(0x17, cmd), closeTab = k(0x1A, cmd), reload = k(0x15, cmd)
    static let findInPage = k(0x09, cmd)
}


/// Every threshold in one place, to tune on his wrist.
struct Tuning {
    var typing = false                // nothing is typed until his phone has shown that a typed space never presses anything
    var findKey = false               // Keys.find reaches Full Keyboard Access's Find on his phone: step 1 confirms (†)
    var addressKey = false            // Keys.address reaches Safari's address bar on his phone: step 1 confirms (†)
    var pressMaxAgeMs: Int64 = 1000   // nothing older reaches the watch (§2.6 rule 4)
    var moveMaxAgeMs: Int64 = 250     // stale motion is worse than none
    var aheadMs: Int64 = 50           // an event from further in the future than this has a clock nobody can trust
    var pressSendMs: Int64 = 300      // a press not sent within this is cancelled, never sent late (rule 3)
    var gain = 2.0                    // pointer units for one of the page's: the lens draws its ring with the same number
    var rollStep = 40.0               // pixels of the page's scroll for one step of the wheel (a guess, for the sitting)
    var holdRepeatMs: Int64 = 500     // a held button is reported to the watch again this often: one lost report is survivable
    var holdGoneMs: Int64 = 1200      // no report this long: the watch lets go at 1.5 s, so another would be a new press
    var grabLostMs: Int64 = 1000      // the page tells of a held grab four times a second; this long without: it is over
    var returnWaitMs: Int64 = 3000    // typed words wait this long for the pinch that sends Return
    var returnMinMs: Int64 = 250      // and a pinch begun sooner after them was not an answer to what he saw
    var armMs: Int64 = 360_000        // "battle" arms Play's presses for one match
    var idleOffMs: Int64 = 180_000    // hands down 3 minutes: phone control off
    var corner: Int16 = -4000         // every jump to a spot first runs the pointer into the top-left corner
}

/// A saved pointer spot, measured from the top-left corner. Unproven: the iPhone's pointer is relative (§2.8).
struct Pt: Codable, Equatable { var x: Int; var y: Int }

/// One session's engine. An event goes in with `take`; what comes out goes to the watch through `HidSink`, whose answers come
/// back in `finished`, `lost` and `dropHold`.
struct ControlEngine {
    var tuning = Tuning()
    var appModes: [String: ControlMode] = ["clash royale": .play, "safari": .web]
    var spots: [String: [String: Pt]] = [:]   // per app (the app's name, lowercased), then the spot's name

    private(set) var on = false
    private(set) var mode = ControlMode.navigate
    private(set) var note = "" { didSet { notes += 1; noteOf = n } }   // the strip's line. What he typed or searched for is only ever a count here
    private(set) var notes = 0                // rises each time a note is set, even to the same words, so his lens says it again
    private(set) var refusal: Got?            // why the last event did nothing; nil when it acted
    private(set) var app: String?             // the app we last opened
    private(set) var held: UInt8 = 0          // buttons down on the phone
    private(set) var pointerLast = false      // the last thing he moved decides what a pinch presses
    private(set) var armedUntil: Int64?
    private(set) var pos = Pt(x: 0, y: 0)

    private var now: Int64 = 0
    private var n: Int64 = 0                  // the event being taken; 0 when nobody waits for its answer
    private var noteOf: Int64 = 0             // the event whose doing `note` tells
    private var lastN: Int64 = 0, lastMove: Int64 = 0      // two lines of numbers: what he does, and the steps on the way
    private var lastInput: Int64 = 0
    private var pinchOver: Int64 = 0          // his last pinch ended then: one that began before is the same pinch
    private var grab: Int64?                  // the held grab's id
    private var grabOver: Int64 = 0           // the last one that had its let-go: it never goes down again
    private var grabHeard: Int64 = 0, heldReport: Int64 = 0
    private var x = 0.0, y = 0.0, rolled = 0.0            // the totals taken so far
    private var px = 0.0, py = 0.0, wheel = 0.0           // movement not yet sent, or lost on the way
    private var words: Words?                 // typed, waiting for his pinch
    private var entered: Int64?               // the event whose pinch sent the Return
    private var undo: [Undo] = []
    private var card = 1
    private var spotIndex = -1
    private var calibrating: [String]?

    /// `from`: when the watch had taken all of them; nil until then.
    private struct Words { var n: Int64, note: String, typed: Int64, from: Int64? }
    private enum Undo { case keys([HidCommand]), typed(Int), opened(String?) }

    private var armed: Bool { armedUntil.map { now < $0 } ?? false }
    private var appKey: String { app ?? "" }
    var next: NextPinch { words != nil ? .enter : mode == .play || pointerLast ? .tap : .select }

    /// A new session: its own totals, and numbers from its `begin` on. The mode, the app and the spots are his phone's, so they stay.
    mutating func start(now: Int64, after: Int64 = 0) {
        self.now = now
        n = 0
        on = true
        (lastN, lastMove, grabOver) = (after, after, 0)
        pointerLast = false
        lastInput = now
        pinchOver = now
        (x, y, rolled, px, py, wheel) = (0, 0, 0, 0, 0, 0)
        words = nil
        undo = []
        note = "Phone control on"
    }

    /// Ends the session, visibly, and lets go of anything held.
    mutating func stop(_ why: String, now: Int64) -> [HidOut] {
        self.now = now
        n = 0
        let res = letGo(now)
        on = false
        words = nil
        armedUntil = nil
        calibrating = nil
        note = why
        return res
    }

    mutating func take(_ e: ControlEvent, now: Int64) -> [HidOut] {
        self.now = now
        refusal = nil
        guard on else { refusal = .off; return [] }
        n = 0
        let gone = letGoIfUnreported()
        return gone + act(e)
    }

    private mutating func act(_ e: ControlEvent) -> [HidOut] {
        let age = now - e.at, stale = age > tuning.moveMaxAgeMs || age < -tuning.aheadMs
        // a let-go always lets go of its own grab, however late, repeated or overtaken; its last travel only counts fresh
        if case .grab(.up, let id, let x, let y) = e.input {
            grabOver = max(grabOver, id)
            guard id == grab else { return [] }   // already let go
            n = e.n
            let last = e.n > lastMove && !stale && x.isFinite && y.isFinite ? travel(x, y, e.at) : []
            (lastN, lastMove) = (max(lastN, e.n), max(lastMove, e.n))
            pinchOver = max(pinchOver, min(e.at, now))
            return last + letGo(e.at)
        }
        // The guard (§2.6): a repeat, a replay, an overtaken or late event, a clock from the future or a wrong mode never acts.
        let moving = e.input.moving
        guard e.n > (moving ? lastMove : lastN) else { return drop(.late, e) }
        let news = e.n > lastN   // a step he made before the last thing he did changes where the pointer is, and nothing else
        if moving { lastMove = e.n } else { lastN = e.n }
        guard age >= -tuning.aheadMs else { return drop(.refused, e) }
        guard age <= tuning.pressMaxAgeMs else { note = "Late: dropped"; return drop(.late, e) }
        guard e.mode == nil || e.mode == mode else { return drop(.mode, e) }
        switch e.input {
        case .point(let x, let y):
            guard !stale else { return drop(.late, e) }
            return travel(x, y, e.at, news: news)
        case .roll(let total):
            guard !stale, held == 0 else { return drop(.late, e) }
            wheel += (rolled - total) / tuning.rollStep   // the page scrolls down with more; the wheel does with less
            rolled = total
            let steps = Int8(clamping: Int(max(-127, min(127, wheel.rounded(.towardZero)))))
            guard steps != 0 else { return [] }
            wheel -= Double(steps)
            lastInput = now
            if news { endWait("Not entered: you scrolled") }
            return [HidOut(cmd: .point(buttons: 0, dx: 0, dy: 0, wheel: steps), at: e.at, carry: true)]
        case .grab(let phase, let id, let x, let y):
            guard !stale else { return drop(.late, e) }
            if phase == .move {
                guard id == grab else { return [] }   // its finger never went down, or is up again: a move alone never presses
                grabHeard = now
                return travel(x, y, e.at)
            }
            guard id > grabOver else { return no() }   // its let-go was faster
            // his finger on the glass where the pointer was when he closed his fingers: never a press first
            let old = letGo(e.at)
            n = e.n
            let there = travel(x, y, e.at)
            lastMove = max(lastMove, e.n)
            lastInput = now
            endWait("Not entered: you moved the pointer")
            pointerLast = true
            grab = id
            pinchOver = max(pinchOver, min(e.at, now))   // these closed fingers are the grab's, never a press too
            held = 1
            (grabHeard, heldReport) = (now, now)
            note = "Holding"
            return old + there + out([.point(buttons: 1, dx: 0, dy: 0, wheel: 0)], e.at)
        case .press(let from, let x, let y, let saw):
            lastInput = now
            return press(from, x, y, saw, e)
        case .swipe, .system, .say:
            lastInput = now
            let old = letGo(e.at)   // these are not made with a finger on the glass: the let-go was lost
            n = e.n
            endWait("Not entered")
            switch e.input {
            case .swipe(let d): return old + swipe(d, at: e.at)
            case .system(let s): return old + system(s, e.at)
            case .say(let text): return old + say(text, at: e.at)
            default: return old
            }
        }
    }

    /// An event that does nothing. Words that wait for his pinch stop waiting too, unless it was made before them.
    private mutating func drop(_ why: Got, _ e: ControlEvent) -> [HidOut] {
        refusal = why
        if let w = words, e.n > w.n { endWait(why == .late ? "That came late. Not entered" : "Not entered: say it again") }
        return []
    }

    private mutating func no(_ why: String? = nil) -> [HidOut] {
        refusal = .refused
        if let why { note = why }
        return []
    }

    mutating func tick(now: Int64) -> [HidOut] {
        self.now = now
        n = 0
        guard on else { return [] }
        if now - lastInput >= tuning.idleOffMs { return stop("Phone control off: no input for 3 minutes", now: now) }
        if let a = armedUntil, now >= a { armedUntil = nil; note = "Match over: disarmed" }
        if let w = words, now - (w.from ?? w.typed) > tuning.returnWaitMs { endWait("Not entered: no pinch") }
        let gone = letGoIfUnreported()
        guard held != 0 else { return gone }
        if now - grabHeard >= tuning.grabLostMs {
            note = "Let go: your hand went quiet"
            return letGo(now)
        }
        guard now - heldReport >= tuning.holdRepeatMs else { return [] }
        heldReport = now
        return out([.point(buttons: held, dx: 0, dy: 0, wheel: 0)], now)
    }

    // MARK: what the watch did with it

    /// The strip's line instead of what the event had said it did. `late` is also one the watch never answered: nobody knows.
    private static let notTaken: [Got: String] = [.busy: "Your watch was busy. Not done", .refused: "Your watch could not do that",
                                                  .late: "Your watch did not say yes in time. Look before you pinch", .off: "Not sent: your watch is not linked"]

    /// Every frame of event `n` has its answer.
    mutating func finished(_ n: Int64, _ got: Got, now: Int64) {
        self.now = now
        if noteOf == n, let s = Self.notTaken[got] { note = s }
        if n == entered {
            entered = nil
            if got != .done { note = "Return was not sent. Say it again" }
        }
        guard let w = words, w.n == n else { return }
        guard got == .done else { return endWait("Not typed: say it again") }
        words?.from = now
        note = w.note
    }

    /// Movement that never reached the phone: it goes with his next.
    mutating func lost(_ c: HidCommand) {
        guard case .point(_, let dx, let dy, let w) = c else { return }
        px += Double(dx); py += Double(dy); wheel += Double(w)
        pos.x -= Int(dx); pos.y -= Int(dy)
    }

    /// The button is not down on the phone (its press was refused or cancelled, or the watch let go): nothing is held any more.
    mutating func dropHold(now: Int64) -> [HidOut] {
        self.now = now
        n = 0
        guard held != 0 else { return [] }
        if !Self.notTaken.values.contains(note) { note = "Your phone let go" }   // a finger the watch never took down was not let go
        return letGo(now)
    }

    // MARK: his hand

    private mutating func endWait(_ why: String) {
        guard words != nil else { return }
        words = nil
        note = why
    }

    /// The pointer goes to where his hand's totals say, with whatever was lost before.
    private mutating func travel(_ tx: Double, _ ty: Double, _ at: Int64, news: Bool = true) -> [HidOut] {
        px += (tx - x) * tuning.gain
        py += (ty - y) * tuning.gain
        if news, tx != x || ty != y {
            lastInput = now
            pointerLast = true
            endWait("Not entered: you moved the pointer")
        }
        (x, y) = (tx, ty)
        let most = Double(Int16.max)
        let dx = Int16(max(-most, min(most, px.rounded()))), dy = Int16(max(-most, min(most, py.rounded())))
        guard dx != 0 || dy != 0 else { return [] }
        px -= Double(dx)
        py -= Double(dy)
        pos.x += Int(dx)
        pos.y += Int(dy)
        if held != 0 { heldReport = now }
        return [HidOut(cmd: .point(buttons: held, dx: dx, dy: dy, wheel: 0), at: at, n: n, carry: true)]
    }

    /// The pinch: his own fresh press, the only press that needs no arming (§2.6 rule 1). The pointer goes first to where he aimed,
    /// then it does exactly what the strip promised him, or nothing.
    private mutating func press(_ from: Int64, _ tx: Double, _ ty: Double, _ saw: NextPinch, _ e: ControlEvent) -> [HidOut] {
        // the pinch that holds the grab, or began before the session, the last pinch's end or its own let-go, is not a new one
        guard held == 0, from > pinchOver, from <= e.at else { return no() }
        pinchOver = min(e.at, now)
        var there = tx != x || ty != y || next == .tap ? travel(tx, ty, e.at) : []
        lastMove = max(lastMove, e.n)
        guard saw == next else { refusal = .mode; return there }
        n = e.n
        for i in there.indices { there[i].n = n }   // the tap leans on it
        if let w = words {
            guard let landed = w.from, from >= landed + tuning.returnMinMs else { return no() }   // he had not seen them yet: they go on waiting
            words = nil
            entered = n
            note = "Entered"
            return out([Keys.enter], e.at)
        }
        if let names = calibrating, !names.isEmpty {
            spots[appKey, default: [:]][names[0]] = pos
            let rest = Array(names.dropFirst())
            if rest.isEmpty { calibrating = nil; note = "Calibrated"; return there }
            calibrating = rest
            note = "Nudge, then pinch to keep \(rest[0])"
            return there + jump(spots[appKey]![rest[0]]!, at: e.at)
        }
        note = next == .tap ? "Tapped" : "Pressed"
        return next == .tap ? there + tap(e.at) : out([Keys.press], e.at)
    }

    private mutating func swipe(_ d: Dir, at: Int64) -> [HidOut] {
        guard calibrating == nil else { return no() }
        if mode == .play {
            switch d {
            case .left, .right:
                return pick(min(4, max(1, card + (d == .right ? 1 : -1))), at: at)
            case .up, .down:
                let names = playSpots()
                guard !names.isEmpty else { return no("No saved spots: say name this, then a word") }
                spotIndex = (spotIndex + (d == .down ? 1 : names.count - 1)) % names.count
                note = names[spotIndex]
                return jump(spots[appKey]![names[spotIndex]]!, at: at)
            }
        }
        pointerLast = false
        let pairs: [Dir: (HidCommand, HidCommand, String)] = [.left: (Keys.previous, Keys.next, "Previous"),
                                                               .right: (Keys.next, Keys.previous, "Next"),
                                                               .up: (Keys.up, Keys.down, "Up"), .down: (Keys.down, Keys.up, "Down")]
        let (k, reverse, word) = pairs[d]!
        record(.keys([reverse]))
        note = word
        return out([k], at)
    }

    /// The watch lets go by itself 1.5 s after the last report, and a report after that is a press nobody made: so after a
    /// gap (the app was asleep) the button is let go here too, and only a fresh pinch presses again.
    private mutating func letGoIfUnreported() -> [HidOut] {
        guard held != 0, now - heldReport > tuning.holdGoneMs else { return [] }
        note = "Let go: the hold was interrupted"
        return letGo(now)
    }

    private mutating func letGo(_ at: Int64) -> [HidOut] {
        grab = nil
        guard held != 0 else { return [] }
        held = 0
        if note == "Holding" { note = "Let go"; noteOf = 0 }   // true whatever became of the last move: the watch lets go by itself too
        return out([.release], at)
    }

    private mutating func system(_ s: Sys, _ at: Int64) -> [HidOut] {
        switch s {
        case .home:
            leaveApp()
            note = "Home"
            return out([Keys.home], at)
        case .apps:
            leaveApp()
            note = "App switcher"
            return out([Keys.apps], at)
        case .back:
            record(.keys([Keys.forward]))
            note = "Back"
            return out([Keys.back], at)
        case .search:
            armedUntil = nil   // Spotlight is over the game (§2.6 rule 2)
            note = "Search"
            return out([Keys.search], at)
        case .undo:
            return undoLast(at)
        }
    }

    private mutating func leaveApp() {
        app = nil
        mode = .navigate
        armedUntil = nil
    }

    private mutating func setMode(_ m: ControlMode) {
        if m != .play { armedUntil = nil }
        mode = m
        note = m.rawValue.uppercased()
    }

    private mutating func record(_ u: Undo) {
        undo.append(u)
        if undo.count > 10 { undo.removeFirst() }
    }

    private mutating func undoLast(_ at: Int64) -> [HidOut] {
        guard let u = undo.popLast() else { return no("Nothing to undo") }
        note = "Undone"
        switch u {
        case .keys(let k): return out(k, at)
        case .typed(let n): return out(Array(repeating: Keys.backspace, count: n), at)
        case .opened(let prev):
            app = prev
            armedUntil = nil
            mode = prev.flatMap { appModes[$0] } ?? .navigate
            guard let prev else { return out([Keys.home], at) }
            return typeThenWait(Keys.search, prev, "Back", at: at)
        }
    }

    // MARK: Play

    private func spot(_ name: String) -> Pt? { spots[appKey]?[name] }

    /// Saved spots that are not cards, bridges first (§2.2).
    private func playSpots() -> [String] {
        let names = (spots[appKey] ?? [:]).keys.filter { !["1", "2", "3", "4"].contains($0) }
        let bridges = names.filter { $0.contains("bridge") }.sorted()
        return bridges + names.filter { !$0.contains("bridge") }.sorted()
    }

    private mutating func jump(_ p: Pt, at: Int64) -> [HidOut] {
        pointerLast = true
        pos = p
        (px, py) = (0, 0)
        return out([.point(buttons: 0, dx: tuning.corner, dy: tuning.corner, wheel: 0),
                    .point(buttons: 0, dx: Int16(clamping: p.x), dy: Int16(clamping: p.y), wheel: 0)], at)
    }

    private func tap(_ at: Int64) -> [HidOut] { out([.point(buttons: 1, dx: 0, dy: 0, wheel: 0), .release], at) }

    /// A card: tapped only in an armed match, otherwise the pointer only goes there (§2.6 rule 2).
    private mutating func pick(_ c: Int, at: Int64) -> [HidOut] {
        card = c
        guard let p = spot("\(c)") else { return no("Card \(c) has no saved spot: say name this \(c)") }
        note = armed ? "Card \(c)" : "Card \(c): say battle to play"
        return jump(p, at: at) + (armed ? tap(at) : [])
    }

    // MARK: his voice (§2.4): a closed list. Anything else he says does nothing here

    private mutating func say(_ text: String, at: Int64) -> [HidOut] {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let w = Self.words(raw)
        guard !w.isEmpty else { return no() }
        let all = w.joined(separator: " ")
        func rest(_ n: Int) -> String { raw.split(whereSeparator: \.isWhitespace).dropFirst(n).joined(separator: " ") }
        let navOrWeb = mode != .play

        switch all {
        case "phone off": return stop("Phone off", now: now)
        case "home": return system(.home, at)
        case "back": return system(.back, at)
        case "switch apps", "app switcher": return system(.apps, at)
        case "search": return system(.search, at)
        case "undo": return undoLast(at)
        case "next": return swipe(.right, at: at)
        case "previous": return swipe(.left, at: at)
        case "up": return swipe(.up, at: at)
        case "down": return swipe(.down, at: at)
        case "navigate": setMode(.navigate); return []
        case "web": setMode(.web); return []
        case "play": setMode(.play); return []
        case "this app is a game":
            if let a = app { appModes[a] = .play }
            setMode(.play)
            return []
        case "keyboard": note = "Keyboard"; return out([Keys.keyboard], at)
        case "scratch that":
            guard let i = undo.lastIndex(where: { if case .typed = $0 { return true }; return false }),
                  case .typed(let n) = undo.remove(at: i) else { return no("Nothing typed to scratch") }
            note = "Scratched"
            return out(Array(repeating: Keys.backspace, count: n), at)
        case "top" where navOrWeb: note = "Top"; return out([Keys.top], at)
        case "bottom" where navOrWeb: note = "Bottom"; return out([Keys.bottom], at)
        case "page down" where navOrWeb: record(.keys([Keys.pageUp])); note = "Page down"; return out([Keys.pageDown], at)
        case "page up" where navOrWeb: record(.keys([Keys.pageDown])); note = "Page up"; return out([Keys.pageUp], at)
        case "new tab" where mode == .web: note = "New tab"; return out([Keys.newTab], at)
        case "close tab" where mode == .web: note = "Close tab"; return out([Keys.closeTab], at)
        case "reload" where mode == .web: note = "Reload"; return out([Keys.reload], at)
        case "battle" where mode == .play: armedUntil = now + tuning.armMs; note = "Armed for one match"; return []
        case "stop" where mode == .play: armedUntil = nil; note = "Disarmed"; return []
        case "calibrate" where mode == .play:
            let names = (spots[appKey] ?? [:]).keys.sorted()
            guard let first = names.first else { return no("No saved spots: say name this, then a word") }
            calibrating = names
            note = "Nudge, then pinch to keep \(first)"
            return jump(spots[appKey]![first]!, at: at)
        default: break
        }
        if w.starts(with: ["name", "this"]), w.count > 2 {
            let name = w.dropFirst(2).joined(separator: " ")
            spots[appKey, default: [:]][name] = pos
            note = "Saved \(name) for this app"
            return []
        }
        if mode == .play, let c = Int(w[0]), (1...4).contains(c) {
            if w.count == 1 { return pick(c, at: at) }
            guard let to = spot(w.dropFirst().joined(separator: " ")) else { return no("No spot with that name") }
            guard let from = spot("\(c)") else { return no("Card \(c) has no saved spot: say name this \(c)") }
            card = c
            guard armed else { note = "Say battle to play"; return jump(to, at: at) }
            // tap the card, then tap the arena: the game takes that, so no drag is needed (§2.8)
            note = "Card \(c), \(w.dropFirst().joined(separator: " "))"
            return jump(from, at: at) + tap(at) + jump(to, at: at) + tap(at)
        }

        // from here on each one types what he said
        let search = w.starts(with: ["search", "for"]) && w.count > 2, go = w.starts(with: ["go", "to"]) && w.count > 2
        guard search || go || (["open", "type", "find", "tap"].contains(w[0]) && w.count > 1) else { return no() }
        guard tuning.typing else { return no("Typing is off for now") }
        if w[0] == "open" {
            let name = rest(1).trimmingCharacters(in: .punctuationCharacters)
            guard !Self.typing(name).isEmpty else { return no("Nothing in that can be typed") }
            let prev = app
            app = name.lowercased()
            armedUntil = nil
            setMode(appModes[name.lowercased()] ?? .navigate)
            record(.opened(prev))
            return typeThenWait(Keys.search, name, "Open", at: at)
        }
        if w[0] == "type" { return typeWords(rest(1), at: at) }
        if search {
            if mode == .web { return typeThenWait(Keys.address, rest(2), "Search", at: at) }
            armedUntil = nil
            note = "Search"
            return out([Keys.search] + Self.typing(rest(2)), at)
        }
        if w[0] == "find" {
            guard mode == .web else { return no() }
            note = "Find"
            return out([Keys.findInPage] + Self.typing(rest(1)), at)
        }
        if go, mode == .web, rest(2).contains(".") || w.contains("dot") {
            let address = rest(2).replacingOccurrences(of: " dot ", with: ".").replacingOccurrences(of: " ", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: ",!?"))
            return typeThenWait(Keys.address, address, "Go to", at: at)
        }
        guard navOrWeb else { return no() }
        guard tuning.findKey else { return no(Self.unconfirmed) }
        pointerLast = false
        note = "Found: pinch to press"   // the highlight only moves there, whatever the label: his pinch presses it
        return out([Keys.find] + Self.typing(rest(go ? 2 : 1)), at)
    }

    private static let unconfirmed = "Not yet: that key is not confirmed on this phone"

    /// No spoken word presses Return (§2.6 rule 1): if the key before them did not land, the words are in the wrong place.
    /// They are typed, the watch says it took them all, the strip says so, and his next fresh pinch sends the Return.
    private mutating func typeThenWait(_ key: HidCommand, _ text: String, _ said: String, at: Int64) -> [HidOut] {
        guard key != Keys.address || tuning.addressKey else { return no(Self.unconfirmed) }
        let typed = Self.typing(text)
        guard !typed.isEmpty else { return no("Nothing in that can be typed") }
        note = "\(said): typing"
        words = Words(n: n, note: "\(said): \(Self.count(text)) typed. Pinch to enter", typed: now, from: nil)
        return out([key] + typed, at)
    }

    /// Typing never ends with Return (§2.5): the send is his own pinch. Words are counted, never shown or logged.
    private mutating func typeWords(_ s: String, at: Int64) -> [HidOut] {
        let cmds = Self.typing(s)
        let letters = cmds.reduce(0) { if case .type(let t) = $1 { return $0 + t.utf8.count }; return $0 }
        guard letters > 0 else { return no("Nothing in that can be typed") }
        record(.typed(letters))
        note = "Typed \(Self.count(s))"
        return out(cmds, at)
    }

    private static func count(_ s: String) -> String {
        let n = s.split(whereSeparator: \.isWhitespace).count
        return n == 1 ? "1 word" : "\(n) words"
    }

    private func out(_ cmds: [HidCommand], _ at: Int64) -> [HidOut] { cmds.map { HidOut(cmd: $0, at: at, n: n) } }

    /// ASCII the watch can type (US layout), in pieces of 200; anything else is left out. Never a Return or a Tab: a line
    /// break in what was heard is a space.
    static func typing(_ s: String) -> [HidCommand] {
        let ascii = s.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{201D}", with: "\"")
        let line = ascii.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let b = Array(line.utf8).filter(HidCommand.typable)
        return stride(from: 0, to: b.count, by: 200).map { i -> HidCommand in
            HidCommand.type(String(decoding: b[i..<min(i + 200, b.count)], as: UTF8.self))
        }
    }

    /// Lowercased words without their outer punctuation; "one" to "four" as digits.
    static func words(_ s: String) -> [String] {
        let digits = ["one": "1", "two": "2", "three": "3", "four": "4"]
        return s.lowercased().split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }.filter { !$0.isEmpty }
            .map { digits[$0] ?? $0 }
    }
}

/// The watch's side of frame 14: numbering, age, the time limits, and its answers (PIPE.md "Update 21" items 3 and 4). Nothing is
/// ever sent twice. What fails takes the rest of its event with it, and any tap that waited for that move.
struct HidSink {
    struct Pending { var out: HidOut; var since: Int64; var down: UInt16? = nil }   // down: the finger-down this frame holds or lets go
    static let room = 8   // the watch holds 8 behind the one playing
    static let answerMs: Int64 = 10_000   // how long a frame's number is remembered as ours

    var tuning = Tuning()
    private(set) var waiting: [Pending] = []
    private(set) var flying: [UInt16: Pending] = [:]   // `since` is the write
    private(set) var note = ""
    /// The watch has the button up although we said down: nothing presses until the next release or finger-up move.
    private(set) var gone = false
    /// For the engine, taken by the host: events whose every frame is settled, and movement that never reached the phone.
    var finished: [(n: Int64, got: Got)] = [], lost: [HidCommand] = []
    private var owed: [Int64: (left: Int, got: Got)] = [:]
    private var downAt: Int64?     // when a frame with a button down was last written; nil after a release
    private var downSeq: UInt16?   // the one that pressed it
    private var taken: UInt16?     // the last finger-down the watch answered 0

    mutating func push(_ outs: [HidOut], now: Int64) {
        for o in outs {
            if o.n > 0 { owed[o.n, default: (0, .done)].left += 1 }
            if !joined(o, now) { waiting.append(Pending(out: o, since: now)) }
        }
    }

    /// Moves of one hold that wait together are one, to the newest place. His let-go takes the one before it into its own event: if
    /// that move never goes, the drag fell short and is not done. True: `o` needs no frame of its own.
    private mutating func joined(_ o: HidOut, _ now: Int64) -> Bool {
        let up = o.cmd == .release && o.n > 0
        guard up || (o.carry && o.cmd.touches), let i = waiting.lastIndex(where: { $0.out.cmd != .beat }),
              waiting[i].out.carry, waiting[i].out.n == 0, case .point(let b, let x, let y, 0) = waiting[i].out.cmd, b != 0,
              case .point(_, let dx, let dy, 0) = o.cmd else { return false }
        let far = Int(Int16.max), nx = Int(x) + Int(dx), ny = Int(y) + Int(dy)
        guard abs(nx) <= far, abs(ny) <= far else { return false }
        waiting[i] = Pending(out: HidOut(cmd: .point(buttons: b, dx: Int16(nx), dy: Int16(ny), wheel: 0), at: o.at, n: o.n, carry: true), since: now)
        if up { owed[o.n]?.left += 1 }
        return !up
    }

    private mutating func settle(_ o: HidOut, _ got: Got) {
        if got != .done, o.carry { lost.append(o.cmd) }
        guard o.n > 0, var w = owed[o.n] else { return }
        w.left -= 1
        if w.got == .done { w.got = got }
        owed[o.n] = w.left > 0 ? w : nil
        if w.left <= 0 { finished.append((o.n, w.got)) }
    }

    /// `o` did not reach the phone: neither does what leaned on it. A release always goes.
    private mutating func fail(_ o: HidOut, _ got: Got, written: Bool = false) {
        settle(o, got)
        let up = downAt == nil, aimed = up && o.cmd.moves
        func leans(_ w: Pending) -> Bool { w.out.cmd != .release && ((o.n > 0 && w.out.n == o.n) || (aimed && w.out.cmd.touches)) }
        let with = waiting.filter(leans)
        waiting.removeAll(where: leans)
        // a grab's later moves would be that press, late. Written, and the button up: its let-go went after it, so the next press is a new one
        if up, (!written && o.cmd.touches) || with.contains(where: { $0.out.cmd.touches }) { gone = true }
        with.forEach { settle($0.out, got) }
    }

    /// Words go only behind a key that landed, a finger goes down only when every move before it has, and a held one moves only once
    /// the watch has taken it: the watch plays any frame with the button down as a press. After 1,200 ms `pump` lets go instead.
    private func mustWait(_ o: HidOut, _ now: Int64) -> Bool {
        func flies(_ which: (HidOut) -> Bool) -> Bool { flying.values.contains { now - $0.since < tuning.pressMaxAgeMs && which($0.out) } }
        if case .type = o.cmd { return flies { $0.n == o.n } }
        if o.cmd.touches, let d = downSeq, let f = flying[d] { return now - f.since <= tuning.holdGoneMs }
        return o.cmd.touches && downAt == nil && flies { $0.cmd.moves }
    }

    /// Call it at the write itself, for as many frames as the radio takes now: the ages and limits are of that moment.
    mutating func pump(now: Int64, linkUp: Bool, nextSeq: () -> UInt16, max: Int = .max) -> [Frame] {
        for (seq, f) in flying where now - f.since >= Self.answerMs { flying[seq] = nil; settle(f.out, .late) }
        guard linkUp else {
            if !waiting.isEmpty { note = "Not sent: the watch is not connected" }
            let all = waiting
            waiting = []
            all.forEach { settle($0.out, .off) }
            return []
        }
        // a press is sent within 300 ms or never (§2.6 rule 3)
        while let old = waiting.firstIndex(where: { $0.out.cmd.presses && now - $0.since > tuning.pressSendMs }) {
            note = "Not sent: the watch was slow"
            let o = waiting.remove(at: old).out
            fail(o, .late)
        }
        var frames: [Frame] = []
        var busy = flying.values.filter { now - $0.since < tuning.pressMaxAgeMs }.count   // no answer in a second: not counted
        // a release is never dropped for its age or kept behind a full watch: the watch keeps a place for it
        while frames.count < max, let w = waiting.first, busy < Self.room || w.out.cmd == .release {
            if mustWait(w.out, now) {
                // a let-go he did not make himself (the session ended, his hand went quiet) waits for no move
                guard w.out.cmd.touches, downAt != nil, let up = waiting.first(where: { $0.out.cmd == .release }), up.out.n == 0 else { break }
                waiting.removeFirst()
                settle(w.out, .late)
                continue
            }
            waiting.removeFirst()
            let age = now - w.out.at
            if w.out.cmd != .release, age > tuning.pressMaxAgeMs || (w.out.cmd.moves && age > tuning.moveMaxAgeMs) { fail(w.out, .late); continue }
            guard let p = w.out.cmd.payload(age: age) else { note = "Not a valid command"; fail(w.out, .refused); continue }
            let down = downSeq
            if case .point(let buttons, _, _, _) = w.out.cmd {
                if let d = downAt, now - d > tuning.holdGoneMs { gone = true }
                if buttons == 0 { downAt = nil; downSeq = nil; gone = false } else if gone { settle(w.out, .late); continue }
            }
            busy += 1
            let seq = nextSeq()
            if w.out.cmd.touches { if downAt == nil { downSeq = seq }; downAt = now }
            flying[seq] = Pending(out: w.out, since: now, down: down)
            frames.append(Frame(stream: Frame.linkStream, type: .hid, seq: seq, payload: p))
        }
        return frames
    }

    /// The watch's ACK; nil when the seq is not one of ours (a SYNC's ACK), else the frame it answers and when that was written.
    mutating func answer(seq: UInt16, code: UInt8) -> Pending? {
        guard let f = flying.removeValue(forKey: seq) else { return nil }
        guard code != 0 else {
            if f.out.cmd.touches, f.down == nil { taken = seq }
            settle(f.out, .done)
            return f
        }
        // the watch plays a let-go also when it answers it 4 or 2 (web4_pipe.h, web4HidAdmit): with its finger-down taken all is done, else nobody knows
        let letGo = f.out.cmd == .release && (code == 4 || code == 2)
        if letGo, let d = f.down, d == taken { settle(f.out, .done); return f }
        // refused while pressing: the watch plays it as a release, so what follows with the button down would be the press, late.
        // Refused in the middle of a hold it changes nothing but the movement, which goes with the next (PIPE.md "Update 21" item 2).
        if seq == downSeq { gone = true }
        switch code {
        case 1:
            note = "The watch does not take phone control now"
            fail(f.out, .refused, written: true)
        case 4: fail(f.out, letGo ? .late : .busy, written: true)
        case 2: fail(f.out, .late, written: true)
        default:
            note = "The watch could not read a command"
            fail(f.out, .refused, written: true)
        }
        return f
    }

    /// Its numbers start again: nothing of the last session answers for one of them, and only its let-go still goes.
    mutating func newSession() {
        waiting.removeAll { $0.out.cmd != .release }
        for seq in flying.keys { flying[seq]!.out.n = 0; flying[seq]!.out.carry = false }
        (owed, finished, lost) = ([:], [], [])
    }

    mutating func linkDropped() { self = HidSink(tuning: tuning, note: note) }
    init(tuning: Tuning = Tuning(), note: String = "") { self.tuning = tuning; self.note = note }
}

/// One line of the page's hand (section 2 of the control road's contract). Its times are on the phone's clock already.
struct LensMessage: Equatable {
    enum What: Equatable { case begin, end, event(ControlInput), unknown }
    var sid: String, n: Int64, at: Int64, mode: ControlMode?, what: What

    /// Everything but where the pointer goes and how far a page scrolls has an answer.
    var answered: Bool {
        if case .event(let i) = what { return !i.moving }
        return true
    }

    init?(_ s: String) {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any], o["v"] as? Int == 1 else { return nil }
        func num(_ k: String, _ most: Double) -> Double? { (o[k] as? NSNumber)?.doubleValue.nilUnless { abs($0) <= most } }
        func ms(_ k: String) -> Int64? { num(k, 1e15).flatMap { $0 >= 0 ? Int64($0) : nil } }
        guard let sid = o["sid"] as? String, (1...40).contains(sid.utf8.count), let n = ms("s"), n > 0, let t = ms("t"), let k = o["k"] as? String else { return nil }
        self.sid = sid
        self.n = n
        at = t
        mode = (o["m"] as? String).flatMap(ControlMode.init(rawValue:))
        let x = num("x", 1e6), y = num("y", 1e6)
        var input: ControlInput?
        switch k {
        case "begin": what = .begin; return
        case "end": what = .end; return
        case "nav": input = (o["d"] as? String).flatMap(Dir.init(word:)).map { .swipe($0) }
        case "press":
            if let b = ms("b"), let x, let y, let saw = (o["as"] as? String).flatMap(NextPinch.init(rawValue:)) { input = .press(began: b, x: x, y: y, saw: saw) }
        case "sys": input = (o["a"] as? String).flatMap(Sys.init(rawValue:)).map { .system($0) }
        case "say": input = (o["text"] as? String).map { .say($0) }
        case "ptr": if let x, let y { input = .point(x: x, y: y) }
        case "grab":
            // a let-go counts without a place, so nothing can keep it from letting go
            if let ph = (o["ph"] as? String).flatMap(GrabPhase.init(rawValue:)), let g = ms("g"), ph == .up || (x != nil && y != nil) {
                input = .grab(ph, id: g, x: x ?? .nan, y: y ?? .nan)
            }
        case "roll": input = y.map { .roll($0) }
        default: break
        }
        guard mode != nil || k == "grab" else { what = .unknown; return }   // the page must say which mode it believes in
        what = input.map { .event($0) } ?? .unknown
    }
}

private extension Double {
    func nilUnless(_ ok: (Double) -> Bool) -> Double? { ok(self) ? self : nil }
}
