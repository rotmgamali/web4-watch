import CoreVideo
import Foundation
import QuartzCore

/// From his screen to his lens. ReplayKit's pictures come in on its own thread; everything else happens on one queue.
/// Nothing is queued: a picture that cannot go now is passed over, and the newest one goes when the road is free.
final class ScreenShare {
    var ended: ((String) -> Void)?   // the broadcast must stop, and why, in words for him
    private let queue = DispatchQueue(label: "web4.screen", qos: .userInteractive)
    private let line: LilyLine
    private let press = ScreenPress()
    private var peer: LensPeer?, timer: DispatchSourceTimer?, over = false
    private var screen: (picture: CVPixelBuffer, turn: Int, time: Double)?   // ReplayKit's newest, held until its next
    private var fresh = false                                               // the newest has not been looked at yet
    private var size = ScreenSize.middle, wantKey = true, pressing = 0
    private var road = RoadMeter(), beat = ScreenBeat(), lastSecond = 0.0, lastTime = 0.0
    private var made = 0, skipped = 0, bytes = 0

    init(line: LilyLine) {
        self.line = line
        press.pressed = { [weak self] out in self?.queue.async { self?.send(out) } }
    }

    static func now() -> Double { CACurrentMediaTime() * 1000 }   // the clock ReplayKit stamps pictures with

    func start() { queue.async { self.listen() } }

    func stop() { queue.async { self.over = true; self.leave(); self.press.drop(); self.screen = nil; self.line.close() } }

    // the introduction: always one question open at Lily's door, also while the glasses are watching, so they can come back
    private func listen() {
        guard !over else { return }
        line.post("/phone/wait", [:]) { [weak self] status, json in
            self?.queue.async {
                guard let self, !self.over else { return }
                switch LilyLine.heard(status, json) {
                case .offer(let o): self.meet(o); self.listen()
                case .nothing: self.listen()
                case .unreached: self.queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.listen() }
                case .forgotten:
                    self.over = true; self.leave()
                    self.ended?("Lily no longer knows this phone. Connect it again in Web4 Relay.")
                }
            }
        }
    }

    private func meet(_ o: LilyLine.Offer) {
        leave()
        let p = LensPeer(queue: queue)
        p.answer = { [weak self] sdp in self?.line.post("/phone/answer", ["id": o.id, "sdp": sdp]) { _, _ in } }
        p.opened = { [weak self] in self?.begin() }
        p.closed = { [weak self, weak p] in if let self, let p, self.peer === p { self.leave() } }
        p.word = { [weak self] s in self?.hear(s) }
        peer = p
        if !p.take(offer: o.sdp) { leave() }
    }

    private func leave() {
        timer?.cancel(); timer = nil
        peer?.close(); peer = nil
    }

    private func begin() {
        guard timer == nil else { return }
        road = RoadMeter(); beat = ScreenBeat(); wantKey = true; fresh = true; lastSecond = ScreenShare.now()
        made = 0; skipped = 0; bytes = 0
        let t = DispatchSource.makeTimerSource(queue: queue)   // for what was passed over, and for a screen at rest, which ReplayKit is silent about
        t.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func hear(_ s: String) {
        guard let word = LensWord(s) else { return }
        switch word {
        case .key: wantKey = true
        case .size(let z): if z != size { size = z; wantKey = true }
        case .got(let t): road.got(t, at: ScreenShare.now())
        case .ping(let t): peer?.send("\(t) \(ScreenShare.now())")
        }
    }

    /// From ReplayKit's thread, which waits here: a held-up picture is held at its source, never piled up.
    func take(_ picture: CVPixelBuffer, turn: Int, at time: Double) {
        queue.sync {
            guard !over else { return }
            let now = ScreenShare.now()
            screen = (picture, turn, abs(now - time) < 1000 ? time : now)
            if peer?.open == true, fresh { skipped += 1 }   // the one before was never looked at
            fresh = true
            go(now)
        }
    }

    private func tick() {
        let now = ScreenShare.now()
        if now - lastSecond >= 1000 {
            lastSecond = now
            press.kbps = road.second()
            let m = Footprint.now()
            peer?.send("s {\"made\":\(made),\"skipped\":\(skipped),\"sentKb\":\(bytes / 1000),\"askKbps\":\(press.kbps),\"memMb\":\(m.mb),\"memPeakMb\":\(m.peak),\"heat\":\(ProcessInfo.processInfo.thermalState.rawValue)}")
        }
        go(now)
    }

    private func go(_ now: Double) {
        guard peer?.open == true, let screen, wantKey || beat.due(changed: fresh, at: now), beat.mayTry(at: now) else { return }
        guard pressing < 2, road.clear(at: now) else { road.hold(); return }
        guard let small = press.scale(screen.picture, size: size, turn: screen.turn) else { fresh = false; return }
        let changed = !press.same(small)
        fresh = false
        guard changed || wantKey || beat.due(changed: false, at: now) else { return }
        beat.pressed(changed: changed, at: now)
        // a picture sent again to sharpen it carries the present time: its age on the lens is the road's, not the screen's
        lastTime = max(lastTime + 1, changed ? screen.time : now)   // never backwards: each picture's time is its name
        let ok = press.press(small, time: lastTime, key: wantKey, turn: screen.turn)
        wantKey = !ok
        if ok { pressing += 1; made += 1 }
    }

    private func send(_ out: ScreenPress.Out?) {
        pressing = max(0, pressing - 1)
        guard let out else { return }
        let d = ScreenPlan.head(time: out.time, key: out.key, turn: out.turn) + out.bytes
        guard peer?.send(d) == true else { wantKey = true; return }   // later pictures lean on this one
        bytes += d.count
        road.sent(out.time, at: ScreenShare.now())
    }
}

/// This process's memory as iOS counts it against the limit, now and at its highest.
enum Footprint {
    static func now() -> (mb: Int, peak: Int) {
        var i = task_vm_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &i) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) }
        }
        guard r == KERN_SUCCESS else { return (0, 0) }
        return (Int(i.phys_footprint >> 20), Int(i.ledger_phys_footprint_peak >> 20))
    }
}
