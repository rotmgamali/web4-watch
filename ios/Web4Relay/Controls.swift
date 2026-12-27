import Foundation

// Phone control (piece 8): band gestures and short phrases in, the watch's HID commands (frame 14) out.
// Pure: no UI, no Bluetooth, no clock of its own; every time is the phone's monotonic ms, passed in.
// The approved map is wearable/PHONE-CONTROLS-AND-ROAD.md §2.2, the guard §2.6, the frame PIPE.md "Update 21".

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

enum DragPhase: Equatable { case down, move, up }

/// What the toolkit's Inputs can give (§1.1): swipes, a pinch, the relative drag stream, Back (not delivered by real
/// glasses yet), and the toolkit's Speech. Flick, hold, clutch and double pinch are made here from timing.
enum ControlInput: Equatable {
    case swipe(Dir)
    case pinch
    case drag(DragPhase, dx: Double, dy: Double)
    case back
    case say(String, confidence: Double, isFinal: Bool)
    case aim(x: Double, y: Double)   // absolute, 0...1 across the phone's screen (Lily's page reads the wrist's direction)
}

struct ControlEvent: Equatable {
    var input: ControlInput
    var at: Int64                  // when the gesture was made, on the phone's clock (ms)
    var from: String               // the road and its session ("dat:1", "lily:k3f9"); numbers rise within one
    var n: Int64                   // the event's number on that road
    var mode: ControlMode? = nil   // the mode the sender believed it was in; a mismatch is dropped
    var timed = true               // false: its age cannot be known yet (the first event of a road's clock), so it never acts
    var taps = true                // false: the road sends its own presses, so a pinch's down and up without travel is none
}

/// One command of frame 14 (PIPE.md "Update 21" item 2). Glide is left out: no part of the map needs it.
enum HidCommand: Equatable {
    case key(page: UInt8, mods: UInt8, usage: UInt16)
    case type(String)
    case point(buttons: UInt8, dx: Int16, dy: Int16, wheel: Int8)

    /// Could press, pay, approve or send (§2.6: every press is treated as one): Space, Return, a typed Return, a button down.
    var presses: Bool {
        switch self {
        case .key(let page, _, let usage): return page == 7 && (usage == 0x2C || usage == 0x28 || usage == 0x58)
        case .type(let s): return s.contains("\n")
        case .point(let b, _, _, _): return b != 0
        }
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
        }
    }
}

struct HidOut: Equatable {
    var cmd: HidCommand
    var at: Int64   // the gesture's time: the sink writes now minus this as the frame's age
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

/// Every threshold in one place, to tune on his wrist. Distances are the band's drag units (Meta gives no scale).
struct Tuning {
    var pressMaxAgeMs: Int64 = 1000   // nothing older reaches the watch (§2.6 rule 4)
    var moveMaxAgeMs: Int64 = 250     // stale motion is worse than none
    var pressSendMs: Int64 = 300      // a press not sent within this is cancelled, never sent late (rule 3)
    var mergeMs: Int64 = 400          // one pinch seen as select and as drag; also the double-pinch window
    var flickMs: Int64 = 250          // a flick crosses flickDist within this of the pinch
    var flickDist = 40.0
    var stillMs: Int64 = 400          // flick up, then still this long: the app switcher
    var stillDist = 8.0
    var tapDist = 6.0                 // a pinch that travels less is a pinch, not a drag
    var tapMaxMs: Int64 = 500
    var flipY = false                 // Meta guarantees no axis direction: up is dy < 0 unless flipped
    var gain = 2.0                    // pointer units per drag unit (Lily's page uses 2)
    var moveEveryMs: Int64 = 33       // at most 30 moves a second
    var holdRepeatMs: Int64 = 500     // a held button is reported again this often: one lost report is survivable
    var holdGoneMs: Int64 = 1400      // no report this long: the watch lets go at 1.5 s, so another would be a new press
    var holdLostMs: Int64 = 3000      // no drag event this long while a pinch is held: it is over
    var returnWaitMs: Int64 = 5000    // typed words wait this long for the pinch that sends Return
    var findKey = false               // Keys.find reaches Full Keyboard Access's Find on his phone: step 1 confirms (†)
    var addressKey = false            // Keys.address reaches Safari's address bar on his phone: step 1 confirms (†)
    var armMs: Int64 = 360_000        // "battle" arms Play's presses for one match
    var idleOffMs: Int64 = 180_000    // hands down 3 minutes: phone control off
    var minConfidence = 0.5
    var corner: Int16 = -4000         // every jump to a spot first runs the pointer into the top-left corner
    var screenW = 390.0, screenH = 844.0   // the screen in pointer units, for aim (a guess: points, no acceleration)
}

/// A saved pointer spot, measured from the top-left corner. Unproven: the iPhone's pointer is relative (§2.8).
struct Pt: Codable, Equatable { var x: Int; var y: Int }

struct ControlEngine {
    var tuning = Tuning()
    var appModes: [String: ControlMode] = ["clash royale": .play, "safari": .web]
    var spots: [String: [String: Pt]] = [:]   // per app (the app's name, lowercased), then the spot's name

    private(set) var on = false
    private(set) var mode = ControlMode.navigate
    private(set) var note = ""                // the strip's line: what was just heard or done (dictated text only as a count)
    private(set) var app: String?             // the app we last opened
    private(set) var held: UInt8 = 0          // buttons down on the phone
    private(set) var pointerLast = false      // rule 2: the last thing moved decides what a pinch presses
    private(set) var armedUntil: Int64?
    private(set) var lily: [String] = []      // "Lily, ..." asks, for the full mind
    private(set) var pos = Pt(x: 0, y: 0)

    private var now: Int64 = 0
    private var lastN: [String: Int64] = [:]
    private var lastInput: Int64 = 0
    private var lastDragAt: Int64 = 0
    private var heldReport: Int64 = 0
    private var gesture: Gesture?
    private var lastPinch: (at: Int64, drag: Bool, select: Bool)?
    private var mutedUp: Int64?               // when a muted pinch was let go: the same pinch as a select presses nothing either
    private var returnFrom: Int64?            // words were typed then and wait for his pinch to send Return
    private var undo: [Undo] = []
    private var card = 1
    private var spotIndex = -1
    private var calibrating: [String]?
    private var aimed = false                 // the pointer was run into the corner since phone mode began

    private struct Gesture {
        enum Kind { case open, flick(Dir), clutch, grab }
        var start: Int64
        var sx = 0.0, sy = 0.0
        var kind = Kind.open
        var second = false                 // a second pinch within mergeMs: a grab if it moves
        var mute = false                   // he spoke while it was held, or part of its travel was lost: no press
        var ax = 0.0, ay = 0.0, stillFrom: Int64 = 0
        var px = 0.0, py = 0.0, emitted: Int64 = 0
    }

    private enum Undo { case keys([HidCommand]), typed(Int), opened(String?) }
    private enum Sys { case home, apps, back, search }

    private var armed: Bool { armedUntil.map { now < $0 } ?? false }
    private var appKey: String { app ?? "" }

    mutating func start(now: Int64) {
        self.now = now
        guard !on else { return }
        on = true
        aimed = false
        lastInput = now
        note = "Phone control on"
    }

    /// Ends phone mode, visibly, and lets go of anything held.
    mutating func stop(_ why: String, now: Int64) -> [HidOut] {
        self.now = now
        let res = letGo(now)
        on = false
        returnFrom = nil
        armedUntil = nil
        calibrating = nil
        note = why
        return res
    }

    mutating func take(_ e: ControlEvent, now: Int64) -> [HidOut] {
        self.now = now
        guard on else { return [] }
        let gone = letGoIfUnreported()
        return gone + act(e)
    }

    private mutating func act(_ e: ControlEvent) -> [HidOut] {
        // The guard (§2.6): a repeat, a replay, an old number, a late event or a wrong mode never acts.
        if let last = lastN[e.from], e.n <= last { return dropped(e) }
        lastN[e.from] = e.n
        let age = now - e.at
        if age > tuning.pressMaxAgeMs { note = "Late: dropped" }
        if !e.timed || age > tuning.pressMaxAgeMs || (e.mode != nil && e.mode != mode) { return dropped(e) }
        lastInput = now
        switch e.input {
        case .pinch, .drag, .say: break   // a drag that moves clears it below, words once they are taken
        case .swipe, .back, .aim: returnFrom = nil
        }
        switch e.input {
        case .swipe(let d): return swipe(d, at: e.at)
        case .pinch: return pinch(at: e.at)
        case .back: return system(.back, e.at)
        case .aim(let x, let y):
            guard age <= tuning.moveMaxAgeMs, x.isFinite, y.isFinite else { return [] }
            return aim(x, y, at: e.at)
        case .say(let text, let conf, let isFinal):
            guard isFinal, conf >= tuning.minConfidence else { return [] }
            returnFrom = nil
            gesture?.mute = true   // the pinch held while he spoke is not a fresh one: its let-go presses nothing
            return say(text, at: e.at)
        case .drag(let phase, let rx, let ry):
            lastDragAt = now
            let dx = rx.isFinite ? rx : 0, dy0 = ry.isFinite ? ry : 0
            let dy = tuning.flipY ? -dy0 : dy0
            switch phase {
            case .down: return dragDown(at: e.at)
            case .move: return age > tuning.moveMaxAgeMs ? dropped(e) : dragMove(dx, dy, at: e.at)
            case .up: return dragUp(at: e.at, taps: e.taps)
            }
        }
    }

    /// An event that does not act: a let-go still lets go, and a pinch that lost part of its travel is no longer a press.
    private mutating func dropped(_ e: ControlEvent) -> [HidOut] {
        guard case .drag(let phase, _, _) = e.input else { return [] }
        switch phase {
        case .down: gesture = nil
        case .move: gesture?.mute = true
        case .up: return letGo(now)
        }
        return []
    }

    mutating func tick(now: Int64) -> [HidOut] {
        self.now = now
        guard on else { return [] }
        if now - lastInput >= tuning.idleOffMs { return stop("Phone control off: no input for 3 minutes", now: now) }
        if let a = armedUntil, now >= a { armedUntil = nil; note = "Match over: disarmed" }
        if let from = returnFrom, now - from > tuning.returnWaitMs { returnFrom = nil; note = "Not entered: no pinch" }
        let gone = letGoIfUnreported()
        if gesture != nil || held != 0, now - lastDragAt >= tuning.holdLostMs {
            if held != 0 { note = "Let go: the band went quiet" }
            return gone + letGo(now)
        }
        guard held != 0, now - heldReport >= tuning.holdRepeatMs else { return gone }
        heldReport = now
        return [HidOut(cmd: .point(buttons: held, dx: 0, dy: 0, wheel: 0), at: now)]
    }

    // MARK: gestures

    private mutating func swipe(_ d: Dir, at: Int64) -> [HidOut] {
        guard calibrating == nil else { return [] }
        if mode == .play {
            switch d {
            case .left, .right:
                return pick(min(4, max(1, card + (d == .right ? 1 : -1))), at: at)
            case .up, .down:
                let names = playSpots()
                guard !names.isEmpty else { note = "No saved spots: say name this, then a word"; return [] }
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

    private mutating func pinch(at: Int64) -> [HidOut] {
        if gesture != nil, now - lastDragAt < tuning.holdLostMs { return [] }   // a pinch held as a drag decides for itself
        gesture = nil
        if let m = mutedUp, at - m <= tuning.mergeMs { mutedUp = nil; return [] }
        // one pinch delivered as select and as drag is pressed once (§2.6 rule 7)
        if let p = lastPinch, p.drag, !p.select, at - p.at <= tuning.mergeMs { lastPinch?.select = true; return [] }
        lastPinch = (at, false, true)
        return press(at: at)
    }

    private mutating func dragDown(at: Int64) -> [HidOut] {
        let res = letGo(now)   // a down while something is held: the old let-go was lost
        var g = Gesture(start: at)
        g.stillFrom = at
        if let p = lastPinch, at - p.at <= tuning.mergeMs { g.second = true }
        gesture = g
        return res
    }

    private mutating func dragMove(_ dx: Double, _ dy: Double, at: Int64) -> [HidOut] {
        guard var g = gesture else { return [] }
        g.sx += dx
        g.sy += dy
        var res: [HidOut] = []
        switch g.kind {
        case .open:
            let far = max(abs(g.sx), abs(g.sy))
            if at - g.start <= tuning.flickMs {
                if far >= tuning.flickDist {
                    let across: Dir = g.sx > 0 ? .right : .left
                    let along: Dir = g.sy > 0 ? .down : .up
                    g.kind = .flick(abs(g.sx) > abs(g.sy) ? across : along)
                    g.ax = g.sx; g.ay = g.sy; g.stillFrom = at
                    returnFrom = nil
                }
            } else if far >= tuning.tapDist {
                returnFrom = nil
                pointerLast = true
                if g.second {
                    // pinch twice, hold the second, move: grab and drag (a page scrolls under it like a finger)
                    g.kind = .grab
                    held = 1
                    heldReport = now
                    res += out([.point(buttons: 1, dx: 0, dy: 0, wheel: 0)], at)
                } else {
                    g.kind = .clutch   // pinch, hold, move: the pointer follows, finger up
                }
                g.px = g.sx * tuning.gain
                g.py = g.sy * tuning.gain
                res += flushMove(&g, at: at, force: true)
            }
        case .flick:
            if hypot(g.sx - g.ax, g.sy - g.ay) > tuning.stillDist { g.ax = g.sx; g.ay = g.sy; g.stillFrom = at }
        case .clutch, .grab:
            g.px += dx * tuning.gain
            g.py += dy * tuning.gain
            res += flushMove(&g, at: at, force: false)
        }
        gesture = g
        return res
    }

    private mutating func dragUp(at: Int64, taps: Bool) -> [HidOut] {
        guard var g = gesture else { return letGo(now) }
        gesture = nil
        switch g.kind {
        case .flick(let d):
            if d == .up, at - g.stillFrom >= tuning.stillMs { return system(.apps, at) }
            switch d {
            case .up: return system(.home, at)
            case .right: return system(.back, at)
            case .down: return system(.search, at)
            case .left: return undoLast(at)
            }
        case .clutch:
            return flushMove(&g, at: at, force: true)
        case .grab:
            return flushMove(&g, at: at, force: true) + letGo(at)
        case .open:
            guard !g.mute else { mutedUp = at; return [] }
            guard taps, max(abs(g.sx), abs(g.sy)) < tuning.tapDist, at - g.start <= tuning.tapMaxMs else { return [] }
            if let p = lastPinch, p.select, !p.drag, at - p.at <= tuning.mergeMs { lastPinch?.drag = true; return [] }
            lastPinch = (at, true, false)
            return press(at: at)
        }
    }

    private mutating func flushMove(_ g: inout Gesture, at: Int64, force: Bool) -> [HidOut] {
        guard force || at - g.emitted >= tuning.moveEveryMs else { return [] }
        let dx = Int16(clamping: Int(g.px.rounded())), dy = Int16(clamping: Int(g.py.rounded()))
        guard dx != 0 || dy != 0 else { return [] }
        g.px -= Double(dx)
        g.py -= Double(dy)
        g.emitted = at
        pos.x += Int(dx)
        pos.y += Int(dy)
        if held != 0 { heldReport = now }
        return out([.point(buttons: held, dx: dx, dy: dy, wheel: 0)], at)
    }

    /// The pinch: his own fresh press, the only press that needs no arming (§2.6 rule 1).
    private mutating func press(at: Int64) -> [HidOut] {
        if let from = returnFrom {
            guard at >= from else { return [] }   // made before the words were typed: he had not seen them
            returnFrom = nil
            if now - from <= tuning.returnWaitMs { note = "Entered"; return out([Keys.enter], at) }
        }
        if let names = calibrating, !names.isEmpty {
            spots[appKey, default: [:]][names[0]] = pos
            let rest = Array(names.dropFirst())
            if rest.isEmpty { calibrating = nil; note = "Calibrated"; return [] }
            calibrating = rest
            note = "Nudge, then pinch to keep \(rest[0])"
            return jump(spots[appKey]![rest[0]]!, at: at)
        }
        note = "Pressed"
        return mode == .play || pointerLast ? tap(at) : out([Keys.press], at)
    }

    /// The watch lets go by itself 1.5 s after the last report, and a report after that is a press nobody made: so after a
    /// gap (the app was asleep) the button is let go here too, and only a fresh pinch presses again.
    private mutating func letGoIfUnreported() -> [HidOut] {
        guard held != 0, now - heldReport > tuning.holdGoneMs else { return [] }
        note = "Let go: the hold was interrupted"
        return letGo(now)
    }

    private mutating func letGo(_ at: Int64) -> [HidOut] {
        gesture = nil
        guard held != 0 else { return [] }
        held = 0
        return out([.point(buttons: 0, dx: 0, dy: 0, wheel: 0)], at)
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
        guard let u = undo.popLast() else { note = "Nothing to undo"; return [] }
        note = "Undone"
        switch u {
        case .keys(let k): return out(k, at)
        case .typed(let n): return out(Array(repeating: Keys.backspace, count: n), at)
        case .opened(let prev):
            app = prev
            armedUntil = nil
            mode = prev.flatMap { appModes[$0] } ?? .navigate
            guard let prev else { return out([Keys.home], at) }
            return typeThenWait(Keys.search, prev, "Back to", at: at)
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
        aimed = true
        pos = p
        return out([.point(buttons: 0, dx: tuning.corner, dy: tuning.corner, wheel: 0),
                    .point(buttons: 0, dx: Int16(clamping: p.x), dy: Int16(clamping: p.y), wheel: 0)], at)
    }

    /// An absolute aim on a relative pointer: one run into the corner, then only the difference from where it should be.
    private mutating func aim(_ x: Double, _ y: Double, at: Int64) -> [HidOut] {
        let cx: Double = min(1.0, max(0.0, x)), cy: Double = min(1.0, max(0.0, y))
        let to = Pt(x: Int((cx * tuning.screenW).rounded()), y: Int((cy * tuning.screenH).rounded()))
        guard aimed else { aimed = true; return jump(to, at: at) }
        let dx = Int16(clamping: to.x - pos.x), dy = Int16(clamping: to.y - pos.y)
        pointerLast = true
        guard dx != 0 || dy != 0 else { return [] }
        pos = to
        return out([.point(buttons: held, dx: dx, dy: dy, wheel: 0)], at)
    }

    private func tap(_ at: Int64) -> [HidOut] {
        out([.point(buttons: 1, dx: 0, dy: 0, wheel: 0), .point(buttons: 0, dx: 0, dy: 0, wheel: 0)], at)
    }

    /// A card: tapped only in an armed match, otherwise the pointer only goes there (§2.6 rule 2).
    private mutating func pick(_ c: Int, at: Int64) -> [HidOut] {
        card = c
        guard let p = spot("\(c)") else { note = "Card \(c) has no saved spot: say name this \(c)"; return [] }
        note = armed ? "Card \(c)" : "Card \(c): say battle to play"
        return jump(p, at: at) + (armed ? tap(at) : [])
    }

    // MARK: voice (§2.4): a closed list; anything else only while the clutch is held, or for Lily

    private mutating func say(_ text: String, at: Int64) -> [HidOut] {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let w = Self.words(raw)
        guard !w.isEmpty else { return [] }
        let all = w.joined(separator: " ")
        func rest(_ n: Int) -> String { raw.split(whereSeparator: \.isWhitespace).dropFirst(n).joined(separator: " ") }
        let navOrWeb = mode != .play

        if w[0] == "lily", w.count > 1 {
            lily = Array((lily + [rest(1)]).suffix(10))   // shortcut: kept here until Lily's road carries them back
            note = "Asked Lily"
            return []
        }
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
                  case .typed(let n) = undo.remove(at: i) else { note = "Nothing typed to scratch"; return [] }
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
            guard let first = names.first else { note = "No saved spots: say name this, then a word"; return [] }
            calibrating = names
            note = "Nudge, then pinch to keep \(first)"
            return jump(spots[appKey]![first]!, at: at)
        default: break
        }

        if w[0] == "open", w.count > 1 {
            let name = rest(1).trimmingCharacters(in: .punctuationCharacters)
            let prev = app
            app = name.lowercased()
            armedUntil = nil
            setMode(appModes[name.lowercased()] ?? .navigate)
            record(.opened(prev))
            return typeThenWait(Keys.search, name, "Open", at: at)
        }
        if w[0] == "type", w.count > 1 { return typeWords(rest(1), at: at) }
        if w.starts(with: ["search", "for"]), w.count > 2 {
            if mode == .web { return typeThenWait(Keys.address, rest(2), "Search for", at: at) }
            armedUntil = nil
            note = "Search"
            return out([Keys.search] + Self.typing(rest(2)), at)
        }
        if w[0] == "find", w.count > 1, mode == .web { note = "Find"; return out([Keys.findInPage] + Self.typing(rest(1)), at) }
        if w.starts(with: ["go", "to"]), w.count > 2, mode == .web, rest(2).contains(".") || w.contains("dot") {
            let address = rest(2).replacingOccurrences(of: " dot ", with: ".").replacingOccurrences(of: " ", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: ",!?"))
            return typeThenWait(Keys.address, address, "Go to", at: at)
        }
        if navOrWeb, (w[0] == "tap" && w.count > 1) || (w.starts(with: ["go", "to"]) && w.count > 2) {
            guard tuning.findKey else { note = Self.unconfirmed; return [] }
            let label = rest(w[0] == "tap" ? 1 : 2)
            pointerLast = false
            note = "\(label): pinch to press"   // the highlight only moves there, whatever the label: his pinch presses it
            return out([Keys.find] + Self.typing(label), at)
        }
        if w.starts(with: ["name", "this"]), w.count > 2 {
            let name = w.dropFirst(2).joined(separator: " ")
            spots[appKey, default: [:]][name] = pos
            note = "Saved \(name) for this app"
            return []
        }
        if mode == .play, let c = Int(w[0]), (1...4).contains(c) {
            if w.count == 1 { return pick(c, at: at) }
            let name = w.dropFirst().joined(separator: " ")
            guard let to = spot(name) else { note = "No spot named \(name)"; return [] }
            guard let from = spot("\(c)") else { note = "Card \(c) has no saved spot: say name this \(c)"; return [] }
            card = c
            guard armed else { note = "Say battle to play"; return jump(to, at: at) }
            // tap the card, then tap the arena: the game takes that, so no drag is needed (§2.8)
            note = "Card \(c), \(name)"
            return jump(from, at: at) + tap(at) + jump(to, at: at) + tap(at)
        }
        // the clutch held (pinched, not a flick or a grab): his words are typed
        if let g = gesture, now - lastDragAt < tuning.holdLostMs {
            switch g.kind {
            case .open, .clutch: return typeWords(raw, at: at)
            default: break
            }
        }
        return []
    }

    private static let unconfirmed = "Not yet: that key is not confirmed on this phone"

    /// No spoken word presses Return (§2.6 rule 1): if the key before them did not land, the words are in the wrong place.
    /// They are typed and shown, and his next fresh pinch sends the Return.
    private mutating func typeThenWait(_ key: HidCommand, _ words: String, _ said: String, at: Int64) -> [HidOut] {
        guard key != Keys.address || tuning.addressKey else { note = Self.unconfirmed; return [] }
        let typed = Self.typing(words)
        guard !typed.isEmpty else { note = "Nothing in that can be typed"; return [] }
        returnFrom = now
        note = "\(said) \(words): pinch to go"
        return out([key] + typed, at)
    }

    /// Typing never ends with Return (§2.5): the send is his own pinch. Words are counted, never shown or logged.
    private mutating func typeWords(_ s: String, at: Int64) -> [HidOut] {
        let cmds = Self.typing(s)
        let n = cmds.reduce(0) { if case .type(let t) = $1 { return $0 + t.utf8.count }; return $0 }
        guard n > 0 else { return [] }
        record(.typed(n))
        note = "Typed \(s.split(whereSeparator: \.isWhitespace).count) words"
        return out(cmds, at)
    }

    private func out(_ cmds: [HidCommand], _ at: Int64) -> [HidOut] { cmds.map { HidOut(cmd: $0, at: at) } }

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

/// The watch's side of frame 14: numbering, age, the time limits, and its answers (PIPE.md "Update 21" items 3, 4, 7).
struct HidSink {
    struct Pending { var out: HidOut; var since: Int64; var tries: Int }
    static let room = 8   // the watch holds 8 behind the one playing
    static let answerMs: Int64 = 10_000   // how long a frame's number is remembered as ours

    var tuning = Tuning()
    private(set) var waiting: [Pending] = []
    private(set) var flying: [UInt16: Pending] = [:]
    private(set) var note = ""
    private var downAt: Int64?   // when a frame with a button down was last written; nil after a release
    private var gone = false     // the watch has let go by itself: no button down until the next release

    mutating func push(_ outs: [HidOut], now: Int64) { waiting += outs.map { Pending(out: $0, since: now, tries: 0) } }

    /// Call it at the write itself, for as many frames as the radio takes now: the ages and limits are of that moment.
    mutating func pump(now: Int64, linkUp: Bool, nextSeq: () -> UInt16, max: Int = .max) -> [Frame] {
        flying = flying.filter { now - $0.value.since < Self.answerMs }
        guard linkUp else {
            if !waiting.isEmpty { note = "Not sent: the watch is not connected" }
            waiting = []
            return []
        }
        // a press is sent within 300 ms or never (§2.6 rule 3)
        let cancelled = waiting.filter { $0.out.cmd.presses && now - $0.since > tuning.pressSendMs }
        if !cancelled.isEmpty { note = "Not sent: pinch again" }
        // a grab whose first report was cancelled: its later moves would be that press, late
        if downAt == nil, cancelled.contains(where: { if case .point = $0.out.cmd { return true } else { return false } }) { gone = true }
        waiting.removeAll { $0.out.cmd.presses && now - $0.since > tuning.pressSendMs }
        var frames: [Frame] = []
        var busy = flying.values.filter { now - $0.since < tuning.pressMaxAgeMs }.count   // no answer in a second: not counted
        // a release is never dropped for its age or kept behind a full watch: the watch keeps a place for it
        while frames.count < max, let w = waiting.first, busy < Self.room || w.out.cmd == .release {
            waiting.removeFirst()
            let age = now - w.out.at
            if w.out.cmd != .release, age > tuning.pressMaxAgeMs || (w.out.cmd.moves && age > tuning.moveMaxAgeMs) { continue }
            guard let p = w.out.cmd.payload(age: age) else { note = "Not a valid command"; continue }
            if case .point(let buttons, _, _, _) = w.out.cmd {
                if let d = downAt, now - d > tuning.holdGoneMs { gone = true }
                if buttons == 0 { downAt = nil; gone = false } else if gone { continue } else { downAt = now }
            }
            busy += 1
            let seq = nextSeq()
            flying[seq] = Pending(out: w.out, since: now, tries: w.tries)
            frames.append(Frame(stream: Frame.linkStream, type: .hid, seq: seq, payload: p))
        }
        return frames
    }

    /// The watch's ACK; false when the seq is not one of ours (a SYNC's ACK).
    mutating func answer(seq: UInt16, code: UInt8, now: Int64) -> Bool {
        guard let f = flying.removeValue(forKey: seq) else { return false }
        // a refused pointer command is played by the watch as a release only
        if code != 0, downAt != nil, case .point = f.out.cmd { gone = true }
        switch code {
        case 0:
            break
        case 1:
            // refused until the app has a key of its own (fix round 1, item 7); never sent again
            note = "Phone control is not available on the watch yet"
        case 4 where f.out.cmd.moves && !f.out.cmd.presses && f.tries < 2:   // a key or words would land out of order
            waiting.insert(Pending(out: f.out, since: now, tries: f.tries + 1), at: 0)   // a new seq at the next pump
        case 4:
            note = "Not sent: the watch was busy, pinch again"
        case 2:
            note = "The watch dropped a late command"
        default:
            note = "The watch could not read a command"
        }
        return true
    }

    mutating func linkDropped() {
        waiting = []
        flying = [:]
        downAt = nil
        gone = false
    }
}

/// A road into the engine: one message in, at most one event out. Lily's socket today; the WebRTC data channel of the
/// screen-on-the-lens piece carries the same JSON, so it implements this the same way. What the engine needs of a road:
/// while a pinch is held, a move at least once a second (0, 0 if still), or after 3 s it counts as let go; and a road
/// that sends its own presses sends one after the pinch's up, never between its down and up.
protocol ControlRoad {
    mutating func event(_ message: Data, now: Int64) -> ControlEvent?
}

/// The internet road's entry (§2.7 events from Lily), the main road since 27 Dec. It turns her JSON into the
/// engine's events and nothing more; the guard is the engine's. Kinds `ptr`, `spot`, `type` and `mode` wait for the road.
struct LilyRoad: ControlRoad {
    private var sid: String?
    private var seen: Set<String> = []
    /// Her clock, learned from the smallest gap seen (arrival minus gesture time): one per road of the session (`dat` and
    /// `page` have different clocks), never reset inside it. A sender whose clock restarts comes with a new `sid`.
    /// shortcut: an age is "above the fastest event", not absolute; a steady delay needs an echo on the road to be seen.
    private var floors: [String: Int64] = [:]

    mutating func event(_ json: Data, now: Int64) -> ControlEvent? {
        guard let o = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any], o["v"] as? Int == 1,
              let sid = o["sid"] as? String, let s = (o["s"] as? NSNumber)?.int64Value,
              let t = (o["t"] as? NSNumber)?.int64Value, (0...1_000_000_000_000_000).contains(t), let k = o["k"] as? String else { return nil }
        let mode = (o["m"] as? String).flatMap(ControlMode.init(rawValue:))
        // required, but a let-go counts without it
        guard mode != nil || (k == "grab" && o["ph"] as? String == "up") else { return nil }
        if sid != self.sid {
            guard !seen.contains(sid) else { return nil }   // a number from an old session is refused
            seen.insert(sid)
            self.sid = sid
            floors = [:]
        }
        let input: ControlInput
        switch k {
        case "nav":
            guard let d = (o["d"] as? String).flatMap(Dir.init(word:)) else { return nil }
            input = .swipe(d)
        case "press":
            input = .pinch
        case "grab":
            let ph: [String: DragPhase] = ["down": .down, "move": .move, "up": .up]
            guard let p = (o["ph"] as? String).flatMap({ ph[$0] }) else { return nil }
            input = .drag(p, dx: (o["dx"] as? NSNumber)?.doubleValue ?? 0, dy: (o["dy"] as? NSNumber)?.doubleValue ?? 0)
        case "say":
            guard let text = o["text"] as? String else { return nil }
            input = .say(text, confidence: (o["conf"] as? NSNumber)?.doubleValue ?? 0, isFinal: o["final"] as? Bool ?? false)
        case "sys":
            let words = ["home": "home", "back": "back", "apps": "switch apps", "search": "search"]
            guard let w = (o["a"] as? String).flatMap({ words[$0] }) else { return nil }
            input = .say(w, confidence: 1, isFinal: true)
        case "undo":
            input = .say("undo", confidence: 1, isFinal: true)
        case "aim":
            guard let x = (o["x"] as? NSNumber)?.doubleValue, let y = (o["y"] as? NSNumber)?.doubleValue else { return nil }
            input = .aim(x: x, y: y)
        default:
            return nil
        }
        // her t is on her own clock: its age is measured against the smallest gap seen (§2.6 rule 5); the first event only
        // sets that gap, so it cannot be told from an old one and does not act
        let road = o["road"] as? String ?? "", gap = now - t, known = floors[road], floor = min(gap, known ?? gap)
        floors[road] = floor
        return ControlEvent(input: input, at: now - (gap - floor), from: "lily:\(sid)", n: s, mode: mode,
                            timed: known != nil, taps: false)
    }
}

/// The phone's clock that keeps counting while the phone sleeps.
func phoneMonoMs() -> Int64 { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000) }
