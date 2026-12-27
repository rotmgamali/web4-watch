import Combine
import Foundation

/// Piece 8 in the app: a road (Lily's, the main one) feeds the engine, and its commands go to the watch as frame 14
/// through the relay's own wall: the bonded, encrypted link, written only while `Relay.link == .paired`.
/// The engine and the sink (Controls.swift) need nothing from here, so they can move into a broadcast extension.
final class ControlHost: ObservableObject {
    static let savedLily = "controls.lily", savedSpots = "controls.spots", savedModes = "controls.modes"

    /// Lily's road: off by default; nothing is taken while it is off.
    @Published var lilyOn = UserDefaults.standard.bool(forKey: ControlHost.savedLily) {
        didSet {
            UserDefaults.standard.set(lilyOn, forKey: ControlHost.savedLily)
            if !lilyOn { end("Phone control off") }
        }
    }
    @Published private(set) var on = false
    @Published private(set) var mode = ControlMode.navigate
    @Published private(set) var note = ""        // the strip's line (never typed words)
    @Published private(set) var watchNote = ""   // the watch's last answer worth saying

    var wake: () -> Void = {}   // something waits: Relay takes it with nextFrame() when the radio has room
    var linkUp: () -> Bool = { false }
    var nextSeq: () -> UInt16 = { 0 }

    private var engine = ControlEngine()
    private var sink = HidSink()
    private var lily = LilyRoad()
    private var lilyFrom: String?
    private var timer: Timer?
    private var savedSpots: [String: [String: Pt]] = [:]
    private var savedAppModes: [String: ControlMode] = [:]

    init() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: Self.savedSpots), let s = try? JSONDecoder().decode([String: [String: Pt]].self, from: data) {
            engine.spots = s
        }
        if let data = d.data(forKey: Self.savedModes), let m = try? JSONDecoder().decode([String: ControlMode].self, from: data) {
            engine.appModes = m
        }
        savedSpots = engine.spots
        savedAppModes = engine.appModes
    }

    /// The internet road's entry: not called yet. Lily's socket, or the lens page's data channel, hands each message here,
    /// on the main thread. A session's first event only starts phone mode (it sets the clock, and acts on nothing).
    func lilyEvent(_ message: Data) {
        guard lilyOn else { return }
        let now = phoneMonoMs()
        guard let e = lily.event(message, now: now) else { return }
        if !engine.on, e.from != lilyFrom { engine.start(now: now) }   // a new session starts phone mode; "phone off" holds
        lilyFrom = e.from
        send(engine.take(e, now: now), now)
    }

    /// The watch's ACK; false when it answers something else (a SYNC), which Relay handles as before.
    func answer(seq: UInt16, code: UInt8) -> Bool {
        let now = phoneMonoMs()
        guard sink.answer(seq: seq, code: code, now: now) else { return false }
        if code == 1 { end(sink.note) }   // he never swipes at a dead link (§2.3)
        send([], now)
        return true
    }

    /// The next frame 14 for the radio, made at the write itself so its age and the limits are of that moment.
    func nextFrame() -> Data? {
        sink.pump(now: phoneMonoMs(), linkUp: linkUp(), nextSeq: nextSeq, max: 1).first?.bytes
    }

    /// Any failure of the road ends phone mode, visibly (§2.3); the watch lets go of anything held by itself.
    func linkDropped() {
        sink.linkDropped()
        end("The watch link dropped: phone control off")
    }

    func end(_ why: String) {
        let now = phoneMonoMs()
        if engine.on { send(engine.stop(why, now: now), now) }
        publish()
    }

    private func send(_ outs: [HidOut], _ now: Int64) {
        sink.push(outs, now: now)
        _ = sink.pump(now: now, linkUp: linkUp(), nextSeq: nextSeq, max: 0)   // cancels what waited too long
        wake()
        publish()
    }

    private func publish() {
        if engine.on, timer == nil {
            // the held button's report, the let-go, the match's end and the idle stop run on this tick
            timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                guard let self else { return }
                let now = phoneMonoMs()
                self.send(self.engine.tick(now: now), now)
            }
        } else if !engine.on, let t = timer {
            t.invalidate()
            timer = nil
        }
        if on != engine.on { on = engine.on }
        if mode != engine.mode { mode = engine.mode }
        if note != engine.note { note = engine.note }
        if watchNote != sink.note { watchNote = sink.note }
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
