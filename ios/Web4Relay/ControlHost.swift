import Combine
import Foundation
import Network

/// The app's end of the hand's road (AppRoad.swift): listens on loopback, on a new port with a new secret each time, and has one
/// broadcast extension at a time: the newest that proved it knows the secret.
final class LensDoor {
    var heard: (String) -> Void = { _ in }
    var changed: (Bool) -> Void = { _ in }   // the glasses use `hand`, or no longer
    var keep: (RoadPass) -> Void = { _ = RoadPass.store.save($0) }
    private(set) var knocking: [RoadLink] = []
    private var listener: NWListener?, link: RoadLink?, heardAt: Int64 = 0

    func open() {
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        let secret = Data((0..<32).map { _ in UInt8.random(in: 0...255) }), p = RoadLink.parameters()
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let l = try? NWListener(using: p) else { listener = nil; return again(nil) }
        l.newConnectionHandler = { [weak self] c in self?.knock(RoadLink(c, side: .app, secret: secret)) ?? c.cancel() }
        l.stateUpdateHandler = { [weak self, weak l] s in
            guard let self, let l, self.listener === l else { return }
            switch s {
            case .ready: if let port = l.port { self.keep(RoadPass(port: port.rawValue, secret: secret)) }
            case .failed, .cancelled: self.again(l)   // iOS may take a sleeping app's port away
            default: break
            }
        }
        listener = l
        l.start(queue: .main)
    }

    private func again(_ l: NWListener?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in if let self, self.listener === l { self.open() } }
    }

    /// He opened the app: a port iOS took away without a word is replaced now.
    func wake() { if link == nil { open() } }

    private func knock(_ l: RoadLink) {
        if knocking.count >= 8 { knocking[0].close() }   // any app may knock, and has ten seconds to prove itself: the oldest makes room, so his own is never the one turned away
        knocking.append(l)
        l.gone = { [weak self, weak l] in
            guard let self, let l else { return }
            self.knocking.removeAll { $0 === l }
            if self.link === l { self.link = nil; self.changed(false) }
        }
        l.heard = { [weak self, weak l] s in
            guard let self, let l else { return }
            if self.link !== l {
                self.link?.close()
                self.knocking.removeAll { $0 === l }
                self.link = l
                self.changed(true)
            }
            self.heardAt = phoneMonoMs()
            if s != "." { self.heard(s) }
        }
        l.start(on: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(AppRoad.longest) / 1000) { [weak self, weak l] in   // as long as the extension gives its slowest knock
            if let self, let l, self.knocking.contains(where: { $0 === l }) { l.close() }
        }
    }

    func send(_ s: String) { link?.send(s) }

    /// The extension speaks every second while the glasses are there.
    func tick(_ now: Int64) { if let link, now - heardAt > 3000 { link.close() } }

    func close() { listener?.stateUpdateHandler = nil; listener?.cancel(); listener = nil; link?.close() }
}

/// Phone control in the app: his hand and words come from the glasses' page through the broadcast extension, the engine
/// (Controls.swift) says what they do, and its commands go to the watch as sealed frame 14, only while the link is paired,
/// only with the key he gave on the watch, and only with the switch on.
final class ControlHost: ObservableObject {
    static let savedLily = "controls.lily", savedSpots = "controls.spots", savedModes = "controls.modes", savedTaken = "controls.taken"
    static let beatMs: Int64 = 4000        // the watch keeps the link quick for 10 s after one, and its answer keeps iOS from putting this app to sleep
    static let quickMs: Int64 = 250        // a session is on once a beat was answered this fast
    static let startMs: Int64 = 2500       // and not at all if none was in this time (the page waits 3 s)
    static let goneMs: Int64 = 9000        // no answer from the watch this long: the road is broken

    /// Why there is no control now, in the page's words; nil when a pinch can start it.
    enum Why: String { case off = "switch", app, watch, old, key, other }

    /// Off by default; nothing is taken while it is off.
    @Published var lilyOn = UserDefaults.standard.bool(forKey: ControlHost.savedLily) {
        didSet {
            UserDefaults.standard.set(lilyOn, forKey: ControlHost.savedLily)
            if !lilyOn { end("Phone control off") }
            publish()
        }
    }
    @Published private(set) var on = false
    @Published private(set) var mode = ControlMode.navigate
    @Published private(set) var note = ""          // the strip's line (never typed words)
    @Published private(set) var why: Why? = .off
    @Published private(set) var number: String?    // the six digits to compare with the watch's
    @Published private(set) var keyNote: String?
    @Published private(set) var asking = false     // an exchange with the watch is open: a second Allow would only be told "busy"

    var wake: () -> Void = {}   // something waits: Relay takes it with nextFrame() when the radio has room
    var linkUp: () -> Bool = { false }
    var nextSeq: () -> UInt16 = { 0 }
    var post: (Frame) -> Void = { _ in }   // a frame for the watch that is not frame 14
    let door = LensDoor()
    lazy var tell: (String) -> Void = { [weak self] s in self?.door.send(s) }   // one line to the page

    private let clock: () -> Int64, keys: CredentialStore
    private var engine = ControlEngine()
    private var sink = HidSink()
    private var key: WatchKey?
    private var hello: WatchHello?
    private var shortPing: Int64?, old = false    // the first PING without a key's fields on this link; a second one says it is an older watch
    private var giving: KeyExchange?
    private var lens = false                      // the glasses use `hand`
    private var sid: String?, past: [String] = []
    private var starting: (n: Int64, since: Int64)?
    private var answers: [Int64: Got?] = [:]      // this session's events; nil while the watch has not answered
    private var beatAt = Int64.min / 2, answeredAt: Int64 = 0, refused = false   // refused: the watch answered a beat with 1
    private var spoken = (note: "", f: 0)         // the engine's last note that waits for no answer of the watch's
    private var said = "", saidAt: Int64 = 0, saidN: Int64 = 0
    private var timer: Timer?
    private var savedSpots: [String: [String: Pt]] = [:]
    private var savedAppModes: [String: ControlMode] = [:]

    init(clock: @escaping () -> Int64 = phoneMonoMs, keys: CredentialStore = WatchKey.store) {
        self.clock = clock
        self.keys = keys
        key = WatchKey.load(keys)
        let d = UserDefaults.standard
        if let data = d.data(forKey: Self.savedSpots), let s = try? JSONDecoder().decode([String: [String: Pt]].self, from: data) {
            engine.spots = s
        }
        if let data = d.data(forKey: Self.savedModes), let m = try? JSONDecoder().decode([String: ControlMode].self, from: data) {
            engine.appModes = m
        }
        savedSpots = engine.spots
        savedAppModes = engine.appModes
        door.heard = { [weak self] s in self?.hear(s) }
        door.changed = { [weak self] on in self?.lens(on) }
    }

    // MARK: the glasses

    func lens(_ on: Bool) {
        lens = on
        if on {
            said = ""
            beatAt = Int64.min / 2   // the watch's link is asked awake now, before he pinches
        } else {
            end("The road to your glasses broke")
        }
        publish()
        tick()
    }

    /// One line from the page.
    func hear(_ s: String) {
        let now = clock()
        guard let m = LensMessage(s) else { return }
        switch m.what {
        case .begin:
            if m.sid == sid { return }   // the same one twice
            guard current(now) == nil, abs(now - m.at) <= 1000, !past.contains(m.sid) else { return got(m.n, .off) }
            end("Phone control started again")
            sink.newSession()
            sid = m.sid
            past = Array((past + [m.sid]).suffix(20))
            starting = (m.n, now)
            answers = [m.n: nil]
            beat(now)
            publish()
        case .end:
            if m.sid == sid { end("Phone control ended") }
            got(m.n, .done)
        case .event, .unknown:
            guard m.sid == sid, engine.on else { if m.answered { got(m.n, .off) }; return }
            if let known = answers[m.n] {   // a let-go sent three times: it acted once, and its answer may have been lost
                if let known { got(m.n, known) }
                return
            }
            guard case .event(let input) = m.what else { return got(m.n, .refused) }
            let outs = engine.take(ControlEvent(input: input, at: m.at, n: m.n, mode: m.mode), now: now)
            if m.answered {
                answers = answers.filter { $0.key > m.n - 100 }
                answers[m.n] = .some(nil)
                if engine.refusal != nil || !outs.contains(where: { $0.n == m.n }) { settled(m.n, engine.refusal ?? .done) }
            }
            send(outs, now)
            if !engine.on { end(engine.note) }   // "phone off"
        }
    }

    private func settled(_ n: Int64, _ r: Got) {
        guard answers[n] != nil else { return }
        answers[n] = r
        got(n, r)
    }

    private func got(_ n: Int64, _ r: Got) { tell(#"{"k":"got","s":\#(n),"r":"\#(r.rawValue)"}"#) }

    private func note(_ s: String) { if note != s { note = s } }

    // MARK: the watch

    /// The watch's PING: what it says about its key, and this connection's nonce (nil from an update before 25).
    func ping(_ payload: Data) {
        hello = WatchHello(payload)
        let now = clock()
        if hello != nil { (shortPing, old) = (nil, false) } else if let s = shortPing { old = old || now - s >= 3000 } else { shortPing = now }   // a new watch sends short ones too, until the link takes longer frames
        publish()
    }

    /// The watch's ACK; false when it answers something else (a SYNC), which Relay handles as before. Under one of our numbers only
    /// the watch's sealed word counts: another app can have it answer a frame of its own under that number, but never sealed.
    func answer(_ ack: Frame) -> Bool {
        guard sink.flying[ack.seq] != nil else { return false }
        guard let key, let hello, key.vouches(for: ack, nonce: hello.nonce), let code = ack.payload.first else { return true }
        let now = clock()
        guard let f = sink.answer(seq: ack.seq, code: code) else { return false }
        answeredAt = now
        if f.out.cmd == .beat {
            refused = code == 1
            if code == 0, let s = starting, now - f.since <= Self.quickMs {
                starting = nil
                engine.start(now: now, after: s.n)
                settled(s.n, .done)
            }
        } else if code == 1 {
            end("The watch does not take phone control now")   // he never swipes at a dead link (§2.3)
        }
        send([], now)
        return true
    }

    /// The next frame 14 for the radio, made and sealed at the write itself, so its age and the limits are of that moment.
    func nextFrame() -> Data? {
        guard let key, let hello else { return nil }
        let f = sink.pump(now: clock(), linkUp: linkUp(), nextSeq: nextSeq, max: 1).first
        settle(clock())
        return f.map { key.seal($0, nonce: hello.nonce).bytes }
    }

    /// Any failure of the road ends the session, visibly (§2.3); the watch lets go of anything held by itself.
    func linkDropped() {
        sink.linkDropped()
        hello = nil
        (shortPing, old) = (nil, false)
        refused = false
        if giving != nil { over("The watch link dropped. Try again.") }
        end("The watch link dropped: phone control off")
    }

    func end(_ why: String) {
        let now = clock()
        if let s = starting { starting = nil; settled(s.n, .off) }
        if engine.on { send(engine.stop(why, now: now), now) }
        if sid != nil { sid = nil; answers = [:]; note(why) }
        publish()
    }

    // MARK: giving the key

    var hasKey: Bool { key != nil && key?.id == hello?.keyid }

    /// "Allow phone control": the watch then asks him, with the same six digits.
    func allow() {
        guard linkUp(), hello != nil, !asking else { return }
        let e = KeyExchange(seq: nextSeq())
        giving = e
        asking = true
        number = nil
        keyNote = "Asking your watch..."
        post(e.ask)
        for (s, always) in [(10.0, false), (75, true)] {   // its half comes at once or not at all; his own answer has a minute
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { [weak self] in
                guard let self, self.giving?.seq == e.seq, always || self.number == nil else { return }
                self.over(self.asking ? "The watch did not answer. Try again. If your watch shows no question, wait a minute first." : KeyExchange.watchSays[1]!)
            }
        }
    }

    func keyFrame(_ f: Frame) {
        guard var g = giving else { return }
        let step = g.take(f)
        giving = g
        switch step {
        case .ignored: break
        case .show(let frame, let n):
            number = n
            keyNote = "Your watch asks you too. Press Allow there only if it shows this same number. Any other number: press No."
            post(frame)
        case .over(let s) where number != nil && s == KeyExchange.watchSays[1]:
            // his own No, or an answer to another app: he may ask again at once, and until he does his Allow still counts
            asking = false
            keyNote = "The watch said no. If you did not press No and it still shows this same number, press Allow there. To ask again, wait ten seconds and press Allow phone control."
        case .over(let s): over(s)
        case .kept(let k):
            guard k.save(keys) else { return over("This phone could not keep the key. Try again.") }
            end("Phone control ended")
            key = k
            hello?.keyid = k.id   // its next PING says so too
            over("Allowed. Your watch now takes this phone's control.")
        }
        publish()
    }

    private func over(_ s: String) { giving = nil; asking = false; number = nil; keyNote = s }

    /// Without the phone's half the watch's is worth nothing; the next Allow replaces it. A held finger is let go while there is
    /// still a key to seal it with. shortcut: only if the radio has room at this moment, else the watch lets go by itself in 1.5 s.
    func forget() {
        end("Phone control ended")
        UserDefaults.standard.set(key?.id, forKey: Self.savedTaken)
        keys.delete()
        key = nil
        keyNote = nil
        publish()
    }

    // MARK: the clockwork

    private func current(_ now: Int64) -> Why? {
        if !lilyOn { return .off }
        if !linkUp() { return .watch }
        guard let hello else { return old ? .old : .watch }
        if key == nil || key?.id != hello.keyid {
            let none = hello.keyid == Data(count: 4) || hello.keyid == UserDefaults.standard.data(forKey: Self.savedTaken)   // or his own, taken back here
            return none ? .key : .other
        }
        return refused ? .watch : nil
    }

    private func beat(_ now: Int64) {
        beatAt = now
        send([HidOut(cmd: .beat, at: now)], now)
    }

    /// 20 times a second while the glasses are there: held button, limits, beats, and the page's second line.
    func tick() {
        let now = clock()
        door.tick(now)
        let w = current(now)
        if sid != nil, let w { end(ControlHost.words(w)) }
        if lens, w == nil || (w == .watch && refused) {
            if let s = starting, now - s.since > Self.startMs {
                end("Your watch did not answer. Pinch again")
            } else if now - beatAt >= (starting != nil ? 400 : Self.beatMs) {
                beat(now)
            }
        }
        if engine.on {
            if now - answeredAt > Self.goneMs { end("Your watch stopped answering") } else { send(engine.tick(now: now), now) }
            if !engine.on { end(engine.note) }   // no input for three minutes
        }
        if !sink.waiting.isEmpty { wake() }
        publish()
    }

    private func send(_ outs: [HidOut], _ now: Int64) {
        sink.push(outs, now: now)
        _ = sink.pump(now: now, linkUp: linkUp() && key != nil && hello != nil, nextSeq: nextSeq, max: 0)   // cancels what waited too long
        settle(now)
        wake()
        publish()
    }

    /// What the sink learned goes to the engine and the page. It never wakes the radio: Relay may be writing right now.
    private func settle(_ now: Int64) {
        sink.lost.forEach { engine.lost($0) }
        sink.lost = []
        let done = sink.finished
        sink.finished = []
        for (n, r) in done {
            engine.finished(n, r, now: now)
            settled(n, r)
        }
        if sink.gone, engine.held != 0 { sink.push(engine.dropHold(now: now), now: now) }
    }

    static func words(_ w: Why) -> String {
        switch w {
        case .off: return "Phone control is off"
        case .app: return "Open Web4 Relay on your phone"
        case .watch: return "The watch is not ready for phone control. Is it linked, and is Phone control on there?"
        case .old: return "This watch needs its next update before it can control the phone"
        case .key: return "Open Web4 Relay and press Allow phone control"
        case .other: return "Your watch has allowed something that is not this app. Open Web4 Relay and press Allow phone control: this app then takes its place"
        }
    }

    private func publish() {
        let now = clock(), w = current(now)
        if on != engine.on { on = engine.on }
        if mode != engine.mode { mode = engine.mode }
        if engine.on { note(engine.note) }
        if why != w { why = w }
        if lens, timer == nil {
            let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(t, forMode: .common)   // also while he scrolls in this very app
            timer = t
        } else if !lens, let t = timer {
            t.invalidate()
            timer = nil
        }
        // "Pressed" before the watch took it would be the app's word, and the page puts its own over whatever comes before `got`
        if !answers.contains(where: { $0.value == nil }) { spoken = (engine.note, engine.notes) }
        if lens {
            // the key is the app's to settle, so the page says what it says for `app`: open Web4 Relay
            var line: [String: Any] = ["k": "state", "on": engine.on, "why": engine.on ? "" : (w == .key || w == .other ? Why.app : w)?.rawValue ?? "", "f": spoken.f,
                                       "m": engine.mode.rawValue, "next": engine.next.rawValue, "held": engine.held != 0,
                                       "note": engine.on ? spoken.note : w.map(ControlHost.words) ?? note]
            func text() -> String? { (try? JSONSerialization.data(withJSONObject: line, options: .sortedKeys)).flatMap { String(data: $0, encoding: .utf8) } }
            if let s = text(), s.utf8.count > RoadLink.most - 30 { line["note"] = "" }   // a long name in the note may cost him the note, never the line (30: its number)
            if let s = text(), s != said || now - saidAt >= 1000 {
                said = s
                saidAt = now
                saidN = max(now, saidN + 1)
                tell("{\"n\":\(saidN)," + s.dropFirst())   // n rises, so an older line that comes late is known
            }
        }
        if engine.spots != savedSpots, let data = try? JSONEncoder().encode(engine.spots) {
            UserDefaults.standard.set(data, forKey: Self.savedSpots)
            savedSpots = engine.spots
        }
        if engine.appModes != savedAppModes, let data = try? JSONEncoder().encode(engine.appModes) {
            UserDefaults.standard.set(data, forKey: Self.savedModes)
            savedAppModes = engine.appModes
        }
    }
}
