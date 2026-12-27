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
    var timed = true               // red-first stub: not read yet
    var taps = true                // red-first stub: not read yet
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
            let keyboard = page == 7 && usage <= 0x65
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
    static let enter = k(0x28)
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
    var holdRepeatMs: Int64 = 700     // a held button is reported again within each second (the watch lets go at 1.5 s)
    var holdLostMs: Int64 = 3000      // no drag event this long while held: let go
    var findKey = false, addressKey = false   // red-first stub: not read yet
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
    private(set) var note = ""                // the strip's line: what was just heard or done (never typed text)
    private(set) var app: String?             // the app we last opened
    private(set) var held: UInt8 = 0          // buttons down on the phone
    private(set) var pointerLast = false      // rule 2: the last thing moved decides what a pinch presses
    private(set) var armedUntil: Int64?
    private(set) var lily: [String] = []      // "Lily, ..." asks, for the full mind
    private(set) var pos = Pt(x: 0, y: 0)

    static let neverSpoken = ["send", "pay", "buy", "confirm", "approv", "delet", "submit", "post", "order", "transfer",
                              "purchase", "checkout"]

    private var now: Int64 = 0
    private var lastN: [String: Int64] = [:]
    private var lastInput: Int64 = 0
    private var lastDragAt: Int64 = 0
    private var heldReport: Int64 = 0
    private var gesture: Gesture?
    private var lastPinch: (at: Int64, drag: Bool, select: Bool)?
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
        var spoke = false                  // words were typed while it was held: its let-go presses nothing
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
        armedUntil = nil
        calibrating = nil
        note = why
        return res
    }

    mutating func take(_ e: ControlEvent, now: Int64) -> [HidOut] {
        self.now = now
        guard on else { return [] }
        var isUp = false
        if case .drag(.up, _, _) = e.input { isUp = true }
        // The guard (§2.6): a repeat, a replay, an old number, a late event or a wrong mode never acts. A let-go still lets go.
        if let last = lastN[e.from], e.n <= last { return isUp ? letGo(now) : [] }
        lastN[e.from] = e.n
        let age = now - e.at
        if age > tuning.pressMaxAgeMs || (e.mode != nil && e.mode != mode) {
            if case .drag(.down, _, _) = e.input { gesture = nil }
            return isUp ? letGo(now) : []
        }
        lastInput = now
        switch e.input {
        case .swipe(let d): return swipe(d, at: e.at)
        case .pinch: return pinch(at: e.at)
        case .back: return system(.back, e.at)
        case .aim(let x, let y):
            guard age <= tuning.moveMaxAgeMs, x.isFinite, y.isFinite else { return [] }
            return aim(x, y, at: e.at)
        case .say(let text, let conf, let isFinal):
            guard isFinal, conf >= tuning.minConfidence else { return [] }
            return say(text, at: e.at)
        case .drag(let phase, let rx, let ry):
            lastDragAt = now
            let dx = rx.isFinite ? rx : 0, dy0 = ry.isFinite ? ry : 0
            let dy = tuning.flipY ? -dy0 : dy0
            switch phase {
            case .down: return dragDown(at: e.at)
            case .move: return age > tuning.moveMaxAgeMs ? [] : dragMove(dx, dy, at: e.at)
            case .up: return dragUp(at: e.at)
            }
        }
    }

    mutating func tick(now: Int64) -> [HidOut] {
        self.now = now
        guard on else { return [] }
        if now - lastInput >= tuning.idleOffMs { return stop("Phone control off: no input for 3 minutes", now: now) }
        if let a = armedUntil, now >= a { armedUntil = nil; note = "Match over: disarmed" }
        guard held != 0 else { return [] }
        if now - lastDragAt >= tuning.holdLostMs { note = "Let go: the band went quiet"; return letGo(now) }
        guard now - heldReport >= tuning.holdRepeatMs else { return [] }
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
                }
            } else if far >= tuning.tapDist {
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

    private mutating func dragUp(at: Int64) -> [HidOut] {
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
            guard !g.spoke, max(abs(g.sx), abs(g.sy)) < tuning.tapDist, at - g.start <= tuning.tapMaxMs else { return [] }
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
            return out([Keys.search] + Self.typing(prev + "\n"), at)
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
            note = "Open \(name)"
            return out([Keys.search] + Self.typing(name + "\n"), at)
        }
        if w[0] == "type", w.count > 1 { return typeWords(rest(1), at: at) }
        if w.starts(with: ["search", "for"]), w.count > 2 {
            note = "Search"
            let cmds: [HidCommand] = mode == .web ? [Keys.address] + Self.typing(rest(2) + "\n") : [Keys.search] + Self.typing(rest(2))
            return out(cmds, at)
        }
        if w[0] == "find", w.count > 1, mode == .web { note = "Find"; return out([Keys.findInPage] + Self.typing(rest(1)), at) }
        if w.starts(with: ["go", "to"]), w.count > 2, mode == .web, rest(2).contains(".") || w.contains("dot") {
            let address = rest(2).replacingOccurrences(of: " dot ", with: ".").replacingOccurrences(of: " ", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: ",!?"))
            note = "Go to \(address)"
            return out([Keys.address] + Self.typing(address + "\n"), at)
        }
        if navOrWeb, (w[0] == "tap" && w.count > 1) || (w.starts(with: ["go", "to"]) && w.count > 2) {
            let label = rest(w[0] == "tap" ? 1 : 2)
            pointerLast = false
            // "tap Send" only highlights it: no spoken word sends, pays, buys, confirms, approves, deletes, submits,
            // posts, orders or transfers (§2.4 stop 3); his pinch presses it
            if Self.words(label).contains(where: { word in Self.neverSpoken.contains { word.hasPrefix($0) } }) {
                note = "\(label): pinch to press"
                return out([Keys.find] + Self.typing(label), at)
            }
            note = "Tapped \(label)"
            return out([Keys.find] + Self.typing(label) + [Keys.press], at)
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
        if var g = gesture, now - lastDragAt < tuning.holdLostMs {
            switch g.kind {
            case .open, .clutch:
                g.spoke = true
                gesture = g
                return typeWords(raw, at: at)
            default:
                break
            }
        }
        return []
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

    /// ASCII the watch can type (US layout), in pieces of 200; anything else is left out.
    static func typing(_ s: String) -> [HidCommand] {
        let ascii = s.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{201D}", with: "\"")
        let b = Array(ascii.utf8).filter(HidCommand.typable)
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

    var tuning = Tuning()
    private(set) var waiting: [Pending] = []
    private(set) var flying: [UInt16: Pending] = [:]
    private(set) var note = ""
    private(set) var unavailable = false   // the watch answered 1: phone control is not on for this app

    mutating func push(_ outs: [HidOut], now: Int64) { waiting += outs.map { Pending(out: $0, since: now, tries: 0) } }

    mutating func pump(now: Int64, linkUp: Bool, nextSeq: () -> UInt16, max: Int = .max) -> [Frame] {
        flying = flying.filter { now - $0.value.since < tuning.pressMaxAgeMs }   // an answer never came: forget it
        guard linkUp else {
            if !waiting.isEmpty { note = "Not sent: the watch is not connected" }
            waiting = []
            return []
        }
        // a press is sent within 300 ms or never (§2.6 rule 3)
        if waiting.contains(where: { $0.out.cmd.presses && now - $0.since > tuning.pressSendMs }) { note = "Not sent: pinch again" }
        waiting.removeAll { $0.out.cmd.presses && now - $0.since > tuning.pressSendMs }
        var frames: [Frame] = []
        while !waiting.isEmpty, flying.count < Self.room {
            let w = waiting.removeFirst()
            let age = now - w.out.at
            if age > tuning.pressMaxAgeMs || (w.out.cmd.moves && age > tuning.moveMaxAgeMs) { continue }
            guard let p = w.out.cmd.payload(age: age) else { note = "Not a valid command"; continue }
            let seq = nextSeq()
            flying[seq] = Pending(out: w.out, since: now, tries: w.tries)
            frames.append(Frame(stream: Frame.linkStream, type: .hid, seq: seq, payload: p))
        }
        return frames
    }

    /// The watch's ACK; false when the seq is not one of ours (a SYNC's ACK).
    mutating func answer(seq: UInt16, code: UInt8, now: Int64) -> Bool {
        guard let f = flying.removeValue(forKey: seq) else { return false }
        switch code {
        case 0:
            unavailable = false
        case 1:
            // refused until the app has a key of its own (fix round 1, item 7); never sent again, and a refused pointer
            // command is played by the watch as a release only
            unavailable = true
            note = "Phone control is not available on the watch yet"
        case 4 where !f.out.cmd.presses && f.tries < 2:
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
    }
}

/// A road into the engine: one message in, at most one event out. Lily's socket today; the WebRTC data channel of the
/// screen-on-the-lens piece carries the same JSON, so it implements this the same way.
protocol ControlRoad {
    mutating func event(_ message: Data, now: Int64) -> ControlEvent?
}

/// The internet road's entry (§2.7 events from Lily), the main road since 27 Dec. It turns her JSON into the
/// engine's events and nothing more; the guard is the engine's. Kinds `ptr`, `spot`, `type` and `mode` wait for the road.
struct LilyRoad: ControlRoad {
    private var sid: String?
    private var seen: Set<String> = []
    private var floor = DelayFloor()

    mutating func event(_ json: Data, now: Int64) -> ControlEvent? {
        guard let o = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any], o["v"] as? Int == 1,
              let sid = o["sid"] as? String, let s = (o["s"] as? NSNumber)?.int64Value,
              let t = (o["t"] as? NSNumber)?.int64Value, let k = o["k"] as? String else { return nil }
        if sid != self.sid {
            guard !seen.contains(sid) else { return nil }   // a number from an old session is refused
            seen.insert(sid)
            self.sid = sid
            floor = DelayFloor()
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
        // her t is on her own clock: its age is measured against the smallest gap seen (§2.6 rule 5)
        let at = now - floor.delay(raw: now - t)
        return ControlEvent(input: input, at: at, from: "lily:\(sid)", n: s,
                            mode: (o["m"] as? String).flatMap(ControlMode.init(rawValue:)))
    }
}

/// The clock step (from Band Probe): a sender's clock is learned from the smallest gap seen, arrival minus gesture time.
/// shortcut: the age is "above the fastest event", not absolute; the fastest event's own hop is hidden in the floor.
struct DelayFloor {
    private(set) var floor: Int64?
    static let resetMs: Int64 = 60_000   // a jump this large means the sender's clock restarted

    mutating func delay(raw: Int64) -> Int64 {
        if let f = floor, abs(raw - f) > Self.resetMs { floor = nil }
        if floor == nil || raw < floor! { floor = raw }
        return raw - floor!
    }
}

/// The phone's clock that keeps counting while the phone sleeps.
func phoneMonoMs() -> Int64 { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000) }
