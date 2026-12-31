import CoreVideo
import Foundation
import QuartzCore

/// From his screen to his lens. ReplayKit's pictures come in on its own thread; everything else happens on one queue.
/// Nothing is queued: a picture that cannot go now is passed over, and the newest one goes when the road is free.
final class ScreenShare {
    var ended: ((String) -> Void)?   // the broadcast must stop, and why, in words for him
    var patience = 60_000.0          // ms without Lily, while no glasses watch, before it stops
    var farPatience = 600_000.0      // the same once Lily has asked for a far road: a lift or a walk without signal is ordinary, and only the phone in his hand starts it again
    var ceiling = 40.0               // MB; iOS ends the extension at about 50 without a word
    var roadPass: () -> RoadPass? = { RoadPass.store.read(RoadPass.self) }   // where the app listens for his hand
    private let queue = DispatchQueue(label: "web4.screen", qos: .userInteractive)
    private let line: LilyLine
    private var appRoad: AppRoad?, handAt: Int64 = 0   // his hand's road on to the app, only while the glasses use `hand`
    private lazy var press = ScreenPress(queue: queue)
    private var peer: Peer?, timer: DispatchSourceTimer?, over = false
    private var screen: (picture: CVPixelBuffer, turn: Int, time: Double)?   // ReplayKit's newest, held until its next
    private var fresh = false                                               // the newest has not been looked at yet
    private var size = ScreenSize.middle, wantKey = true, eased = false, reached = 0.0   // when Lily last answered
    private var road = RoadMeter(), beat = ScreenBeat(), lastSecond = 0.0, lastTime = 0.0
    private var made = 0, skipped = 0, bytes = 0
    private var wentFar = false   // Lily asked for a far road in this broadcast

    init(line: LilyLine) {
        self.line = line
        press.pressed = { [weak self] out, needsKey in self?.send(out, needsKey) }
    }

    static func now() -> Double { CACurrentMediaTime() * 1000 }   // the clock ReplayKit stamps pictures with

    func start() { queue.async { self.reached = ScreenShare.now(); self.listen() } }

    func stop() { queue.async { self.over = true; self.leave(); self.press.drop(); self.screen = nil; self.line.close() } }

    private func finish(_ why: String) { over = true; leave(); press.drop(); screen = nil; ended?(why) }

    // the introduction: always one question open at Lily's door, also while the glasses are watching, so they can come back
    private func listen() {
        guard !over else { return }
        line.post("/phone/wait", ["far": "1"]) { [weak self] status, json in
            self?.queue.async {
                guard let self, !self.over else { return }
                let heard = LilyLine.heard(status, json)
                if heard != .unreached { self.reached = ScreenShare.now() }
                switch heard {
                case .offer(let o): self.meet(o); self.listen()
                case .nothing: self.listen()
                case .unreached where self.peer?.open != true && ScreenShare.now() - self.reached >= (self.wentFar ? self.farPatience : self.patience):
                    self.finish("Lily could not be reached for \(self.wentFar ? "ten minutes" : "a minute"), so your screen is no longer shared. If her web address changed, open Web4 Relay, press Disconnect from Lily and connect again.")
                case .unreached: self.queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.listen() }
                case .forgotten: self.finish("Lily no longer knows this phone. Open Web4 Relay, press Disconnect from Lily and connect again.")
                }
            }
        }
    }

    private func meet(_ o: LilyLine.Offer) {
        leave()
        if o.pub != nil { wentFar = true }
        let p: Peer = o.pub == nil ? LensPeer(queue: queue) : FarPeer(queue: queue) { [line] in line.road(o.id) }
        p.answer = { [weak self] said in self?.line.post("/phone/answer", o.pub == nil ? ["id": o.id, "sdp": said] : ["id": o.id, "sdp": "far", "pub": said]) { _, _ in } }
        p.opened = { [weak self] in self?.begin() }
        p.closed = { [weak self, weak p] in if let self, let p, self.peer === p { self.leave() } }
        p.word = { [weak self] s in self?.hear(s) }
        p.handOpen = { [weak self, weak p] on in if let self, let p, self.peer === p { on ? self.hand() : self.handGone() } }
        p.hand = { [weak self, weak p] s in
            guard let self, let p, self.peer === p else { return }
            let now = phoneMonoMs()
            guard let back = handEcho(s, now: now) else { self.appRoad?.send(s); return }
            p.sendHand(back)
            self.handAt = now
            if self.appRoad == nil { self.hand() }   // it had gone quiet and is back
        }
        peer = p
        if !p.take(offer: o.pub ?? o.sdp) { leave() }
    }

    private func hand() {
        handAt = phoneMonoMs()
        handGone()
        appRoad = AppRoad(queue: queue, pass: roadPass) { [weak self] s in self?.peer?.sendHand(s) }
        appRoad?.tick(handAt)
    }

    private func handGone() { appRoad?.close(); appRoad = nil }

    private func leave() {
        handGone()
        timer?.cancel(); timer = nil
        peer?.close(); peer = nil
    }

    private func begin() {
        guard timer == nil else { return }
        press.drop()
        road = RoadMeter(far: peer is FarPeer); beat = ScreenBeat(); wantKey = true; fresh = true; lastSecond = ScreenShare.now()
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
            fresh = true
            go(now)
        }
    }

    private func tick() {
        let mono = phoneMonoMs()
        if mono - handAt > 3000 { handGone() } else { appRoad?.tick(mono) }   // three seconds without the page's echo: the road to the glasses broke
        let now = ScreenShare.now()
        if now - lastSecond >= 1000 {
            lastSecond = now
            _ = road.second()
            let m = Footprint.now()
            if m.mb >= ceiling {
                if eased { return finish("Your phone ran short of memory for sharing its screen. Press the round button in Web4 Relay to start again.") }
                eased = true; wantKey = true; press.drop()   // the presser and its pictures are nearly all of it
            }
            peer?.send("s {\"hand\":1,\"made\":\(made),\"skipped\":\(skipped),\"sentKb\":\(bytes / 1000),\"askKbps\":\(road.kbps),\"pressedPct\":\(Int(road.shrink * 100)),\"memMb\":\(Int(m.mb)),\"memPeakMb\":\(Int(m.peak)),\"heat\":\(ProcessInfo.processInfo.thermalState.rawValue)}")
        }
        go(now)
    }

    private func go(_ now: Double) {
        guard peer?.open == true, let screen, wantKey || beat.due(changed: fresh, at: now), beat.mayTry(at: now) else { return }
        guard press.inside < 2, road.clear(at: now) else { if road.hold(at: now) { skipped += 1 }; return }
        let crop = ScreenPlan.crop(width: CVPixelBufferGetWidth(screen.picture), height: CVPixelBufferGetHeight(screen.picture), turn: screen.turn)
        let full = ScreenPlan.target(crop, size: size, turn: screen.turn)
        road.asked(points: full.width * full.height)
        press.kbps = road.kbps   // also what the last key picture taught, without waiting for the second to end
        guard let small = press.scale(screen.picture, size: size, turn: screen.turn, shrink: road.shrink) else { fresh = false; return }
        let changed = !press.same(small)
        fresh = false
        guard changed || wantKey || beat.due(changed: false, at: now) else { return }
        let gap = changed ? 1000 / 30 : min(now - beat.last, 2000)   // at rest the time that passed is there to sharpen with
        beat.pressed(changed: changed, at: now)
        // a picture sent again to sharpen it carries the present time: its age on the lens is the road's, not the screen's
        lastTime = max(lastTime + 1, changed ? screen.time : now)   // never backwards: each picture's time is its name
        wantKey = !press.press(small, time: lastTime, key: wantKey, turn: screen.turn, gap: gap)
    }

    private func send(_ out: ScreenPress.Out?, _ needsKey: Bool) {
        if needsKey { wantKey = true }
        guard let out else { return }
        let d = ScreenPlan.head(time: out.time, key: out.key, turn: out.turn) + out.bytes
        guard peer?.send(d) == true else { wantKey = true; return }   // later pictures lean on this one
        made += 1
        bytes += d.count
        road.sent(out.time, bytes: d.count, key: out.key, at: ScreenShare.now())
    }
}

/// This process's memory as iOS counts it against the limit, now and at its highest.
enum Footprint {
    static func now() -> (mb: Double, peak: Double) {
        var i = task_vm_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &i) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) }
        }
        guard r == KERN_SUCCESS else { return (0, 0) }
        return (Double(i.phys_footprint) / 1_048_576, Double(i.ledger_phys_footprint_peak) / 1_048_576)
    }
}
