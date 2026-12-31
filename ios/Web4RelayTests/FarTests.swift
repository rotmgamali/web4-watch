import CryptoKit
import Network
import XCTest

// The far road: his screen to his glasses through Lily's own address, sealed end to end. The glasses here are made up, at the far end
// of a real WebSocket on loopback, and seal with the phone's own `FarWay`; that it is the page's too is what the vector proves.

final class FarSealTests: XCTestCase {
    private struct Vector: Decodable {
        struct Key: Decodable { var d: String, pub: String }
        struct Message: Decodable { var way: String, n: Int, plain: String, sealed: String }
        var glasses: Key, phone: Key, toPhone: String, toGlasses: String, messages: [Message]
    }
    private func hex(_ s: String) -> Data {
        let h = Array(s.utf8)
        return Data(stride(from: 0, to: h.count, by: 2).map { UInt8(String(decoding: h[$0..<$0 + 2], as: UTF8.self), radix: 16)! })
    }

    func testTheVectorBothWays() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("far-vector.json")
        let v = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: file))
        let glasses = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex(v.glasses.d)), phone = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex(v.phone.d))
        let g = glasses.publicKey.x963Representation, p = phone.publicKey.x963Representation
        XCTAssertEqual(g, hex(v.glasses.pub)); XCTAssertEqual(p, hex(v.phone.pub))
        for (mine, theirs) in [(phone, g), (glasses, p)] {   // both ends make the same two keys
            var seal = try FarWay.both(mine: mine, theirs: theirs, glasses: g, phone: p), open = seal
            XCTAssertEqual(seal.toPhone.key, SymmetricKey(data: hex(v.toPhone))); XCTAssertEqual(seal.toGlasses.key, SymmetricKey(data: hex(v.toGlasses)))
            XCTAssertEqual(v.messages.count, 6)
            for m in v.messages {
                XCTAssertEqual(m.way == "toPhone" ? seal.toPhone.seal(hex(m.plain)) : seal.toGlasses.seal(hex(m.plain)), hex(m.sealed), "\(m.way) \(m.n)")
                XCTAssertEqual(m.way == "toPhone" ? open.toPhone.open(hex(m.sealed)) : open.toGlasses.open(hex(m.sealed)), hex(m.plain), "\(m.way) \(m.n)")
            }
            let last = hex(v.messages[2].sealed)
            XCTAssertNil(open.toPhone.open(last), "the same message twice")
            var again = try FarWay.both(mine: mine, theirs: theirs, glasses: g, phone: p)
            XCTAssertNil(again.toPhone.open(last), "a message out of its place")
            for short in [Data(), Data([1]), Data(count: 15)] { XCTAssertNil(again.toPhone.open(short)) }
        }
    }

    func testAnOfferIsDirectFarOrNothing() {
        let pub = P256.KeyAgreement.PrivateKey().publicKey.x963Representation, b = pub.base64EncodedString()
        XCTAssertEqual(LilyLine.heard(200, ["id": "x", "sdp": "far", "pub": b]), .offer(.init(id: "x", sdp: "far", pub: b)))
        XCTAssertEqual(LilyLine.heard(200, ["id": "x", "sdp": "v=0\r\n"]), .offer(.init(id: "x", sdp: "v=0\r\n")))
        for no: [String: Any] in [["id": "x", "sdp": "far"], ["sdp": "far", "pub": b], ["id": "x", "sdp": "far", "pub": ""], ["id": "x", "sdp": "far", "pub": "junk"], ["id": "x", "sdp": "far", "pub": 5],
                                  ["id": "x", "sdp": "far", "pub": pub.dropLast().base64EncodedString()], ["id": "x", "sdp": "far", "pub": (Data([4]) + Data(count: 64)).base64EncodedString()],
                                  ["id": "x", "sdp": "junk", "pub": b], ["id": "x", "pub": b]] {
            XCTAssertEqual(LilyLine.heard(200, no), .nothing, "\(no)")
        }
        XCTAssertEqual(LilyLine.heard(401, ["id": "x", "sdp": "far", "pub": b]), .forgotten)
    }

    func testTheRoadIsAtLilysOwnAddressWithTheKey() throws {
        let line = LilyLine(address: "https://lily.invalid:8443", key: "k"), t = try XCTUnwrap(line.road("a-b_c"))
        defer { line.close() }
        XCTAssertEqual(t.originalRequest?.url?.absoluteString, "wss://lily.invalid:8443/phone/road?id=a-b_c")
        XCTAssertEqual(t.originalRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer k")
        for no in ["http://lily.invalid", "ws://lily.invalid", "wss://lily.invalid", "https:lily.invalid", "lily.invalid", ""] {
            let bare = LilyLine(address: no, key: "k"); defer { bare.close() }
            XCTAssertNil(bare.road("1"), "the key goes nowhere but by https: \(no)")
        }
    }
}

/// What the meter makes of roads as long as the phone's own signal is. The direct road's numbers are in ScreenTests, and stay.
final class FarMeterTests: XCTestCase {
    /// ScreenTests' Drive on a far road: the trip may change too, and `late` is how much later than half the trip a picture came.
    private struct Drive {
        var late: [(at: Double, ms: Double)] = [], sizes: [Double] = [], keys = 0, asked: [Int] = [], best: [Double] = []
        init(_ points: Double, seconds: Int, wobble: Double, dice first: UInt32 = 7, trip: (Double) -> Double, road: (Double) -> Double) {
            var meter = RoadMeter(far: true), beat = ScreenBeat(), free = 0.0, dice = first, size = 0.0, lastAnswer = 0.0
            var answers: [(at: Double, time: Double)] = []
            func roll() -> Double { dice = dice &* 1_664_525 &+ 1_013_904_223; return Double(dice >> 8) / Double(1 << 24) }
            for i in 0..<seconds * 60 {
                let now = Double(i) * 1000 / 60
                while let a = answers.first, a.at <= now { meter.got(a.time, at: a.at); answers.removeFirst() }
                if i > 0, i % 60 == 0 { _ = meter.second(); sizes.append(meter.shrink); asked.append(meter.kbps); best.append(meter.best) }
                guard beat.mayTry(at: now) else { continue }
                guard meter.clear(at: now) else { _ = meter.hold(at: now); continue }
                meter.asked(points: Int(points))
                let key = meter.shrink != size, pressed = points * meter.shrink * meter.shrink
                size = meter.shrink
                let miss = 0.6 + 0.8 * roll()
                let bytes: Double = 60 + (key ? 27.4 * pressed.squareRoot() * max(1, 1 + 0.45 * Double(meter.kbps - 200) / 400) : max(Double(meter.kbps) * 125 / 30, 0.0028 * pressed) * miss)
                if key { keys += 1 }
                free = max(free, now)
                var left = bytes * 8
                while left > 0 { let can = road(free) * 5; if can >= left { free += left / can * 5; left = 0 } else { left -= can; free += 5 } }
                lastAnswer = max(lastAnswer, free + trip(now) + wobble * roll())   // the line keeps order
                answers.append((lastAnswer, now)); beat.pressed(changed: true, at: now)
                meter.sent(now, bytes: Int(bytes), key: key, at: now)
                late.append((now, lastAnswer - trip(now) - now))
            }
        }
        func pace(_ from: Double, _ to: Double) -> (fps: Double, mid: Double, worst: Double) {
            let l = late.filter { $0.at >= from * 1000 && $0.at < to * 1000 }.map(\.ms).sorted()
            return l.isEmpty ? (0, .infinity, .infinity) : (Double(l.count) / (to - from), l[l.count / 2], l[l.count * 95 / 100])
        }
        func say(_ what: String, _ from: Double, _ to: Double) -> (fps: Double, mid: Double, worst: Double) {
            let p = pace(from, to), n = min(Int(to), asked.count) - 1
            print(String(format: "FAR: %@, second %.0f to %.0f: %.1f pictures a second, %.0f ms later than the trip, 95th %.0f, asked %d kbps, pressed at %.2f, best trip %.0f, keys so far %d", what, from, to, p.fps, p.mid, p.worst, asked[n], sizes[n], best[n], keys))
            return p
        }
    }
    private let sizes = [("whole", 186_000.0), ("middle", 341_040), ("wide", 694_800)]

    func testSmoothOnALongUnevenRoad() {
        for (name, points) in sizes {
            for (kbps, trip, wobble) in [(700.0, 300.0, 60.0), (700, 150, 60), (700, 400, 60), (1500, 300, 60), (400, 300, 60), (250, 300, 60), (700, 300, 0)] {
                let what = "\(name), \(Int(kbps)) kbps, trip \(Int(trip)) and up to \(Int(wobble)) more"
                let p = Drive(points, seconds: 60, wobble: wobble, trip: { _ in trip }) { _ in kbps }.say(what, 5, 60)
                XCTAssertGreaterThanOrEqual(p.fps, 24, what); XCTAssertLessThanOrEqual(p.mid, 150, what)
            }
            let start = Drive(points, seconds: 15, wobble: 60, trip: { _ in 400 }) { _ in 700 }
            _ = start.say("\(name), a start on a trip longer than the guess", 0, 15)
            XCTAssertGreaterThan(start.asked.last!, 300, "\(name): the guess was taken for a thin road")
            _ = Drive(points, seconds: 60, wobble: 120, trip: { _ in 300 }) { _ in 700 }.say("\(name), 700 kbps, trip 300 and up to 120 more (no bar)", 5, 60)
        }
    }

    /// A road that carries just what is asked holds a queue without ever holding many pictures back: that queue may not become the road.
    func testAQueueThatStandsIsNotTakenForTheRoad() {
        for (name, points) in sizes {
            for kbps in [300.0, 500, 580] {
                let what = "\(name), \(Int(kbps)) kbps for five minutes", d = Drive(points, seconds: 300, wobble: 60, trip: { _ in 300 }) { _ in kbps }
                let p = d.say(what, 240, 300)
                XCTAssertGreaterThanOrEqual(p.fps, 24, what); XCTAssertLessThanOrEqual(p.mid, 150, what)
                XCTAssertLessThan(d.best.last!, 380, what)
            }
        }
    }

    func testARoadThatHalvesOrGrowsLongerIsLearned() {
        for (name, points) in sizes {
            let half = Drive(points, seconds: 60, wobble: 60, trip: { _ in 300 }) { (20_000..<30_000).contains($0) ? 350 : 700 }
            let long = Drive(points, seconds: 80, wobble: 60, trip: { (20_000..<50_000).contains($0) ? 350 : 150 }) { _ in 700 }
            for (what, d, turns) in [("\(name), 700 to 350 kbps and back", half, [20.0, 30]), ("\(name), trip 150 to 350 and back", long, [20, 50])] {
                for t in turns {
                    for s in 0..<10 { XCTAssertGreaterThanOrEqual(d.pace(t + Double(s), t + Double(s) + 1).fps, 5, "\(what): second \(s) after \(t) stood still") }
                    _ = d.say(what, t, t + 10)
                    let end = t == turns[0] ? turns[1] : t + 30
                    if t + 10 < end { let p = d.say(what, t + 10, end); XCTAssertGreaterThanOrEqual(p.fps, 24, what); XCTAssertLessThanOrEqual(p.mid, 150, what) }
                }
            }
        }
    }

    /// Late is not thin: on roads that carry 1500 kbps, answers that come late only because the road is uneven, or stands still for a
    /// moment, cost neither the rate nor the size. Five minutes each, from second 10 on, on three throws of the dice.
    func testAnUnevenRoadKeepsItsPicture() {
        let still = { (every: Double) in { (t: Double) in t.truncatingRemainder(dividingBy: every) < 300 ? 0.0 : 1500 } }
        let roads: [(what: String, trip: Double, wobble: Double, road: (Double) -> Double, fps: Double, asked: Int, full: Double)] = [
            ("trip 200 and up to 150 more", 200, 150, { _ in 1500 }, 24, 400, 0.9),
            ("trip 200 and up to 40 more, still for 300 ms every second", 200, 40, still(1000), 18, 350, 0.8),
            ("trip 200 and up to 40 more, still for 300 ms every 2 s", 200, 40, still(2000), 18, 350, 0.8),
            ("trip 150 and up to 250 more", 150, 250, { _ in 1500 }, 20, 250, 0.8),
        ]
        for r in roads {
            for (name, points) in sizes {
                for dice: UInt32 in [7, 11, 99] {
                    let what = "\(name), \(r.what), dice \(dice)", d = Drive(points, seconds: 300, wobble: r.wobble, dice: dice, trip: { _ in r.trip }, road: r.road)
                    let p = d.say(what, 10, 300), full = Double(d.sizes[10...].filter { $0 == 1 }.count) / Double(d.sizes.count - 10)
                    print(String(format: "FAR: full size %.0f%% of the time", full * 100))
                    XCTAssertGreaterThanOrEqual(p.fps, r.fps, what); XCTAssertGreaterThanOrEqual(d.asked.last!, r.asked, what); XCTAssertGreaterThanOrEqual(full, r.full, what)
                    XCTAssertLessThanOrEqual(p.mid, 250, what)
                    XCTAssertLessThanOrEqual(d.pace(240, 300).mid, d.pace(10, 70).mid + 30, "\(what): a queue that grows")
                }
            }
        }
    }

    /// The same patience may not hide a road that really thins: 700 to 300 kbps after a minute, followed within three seconds.
    func testAnUnevenRoadThatThinsIsFollowed() {
        let still = { (t: Double) in t.truncatingRemainder(dividingBy: 2000) < 300 }
        for (what, trip, wobble, stills) in [("trip 300 and up to 60 more", 300.0, 60.0, false), ("trip 200 and up to 150 more", 200, 150, false), ("trip 150 and up to 250 more", 150, 250, false), ("trip 200 and up to 40 more, still for 300 ms every 2 s", 200, 40, true)] {
            for (name, points) in sizes {
                for dice: UInt32 in [7, 11] {
                    let d = Drive(points, seconds: 120, wobble: wobble, dice: dice, trip: { _ in trip }) { stills && still($0) ? 0 : $0 < 60_000 ? 700 : 300 }
                    let all = "\(name), \(what), 700 to 300 kbps, dice \(dice)", p = d.say(all, 63, 120)
                    print("FAR: asked before and in the five seconds after: \(d.asked[59...64])")
                    XCTAssertLessThanOrEqual(d.asked[60...62].min()!, 330, all)   // what was asked after the first, second and third second
                    XCTAssertGreaterThanOrEqual(p.fps, 20, all); XCTAssertLessThanOrEqual(p.mid, 250, all)
                    for s in 60..<70 { XCTAssertGreaterThan(d.pace(Double(s), Double(s) + 1).fps, 0, "\(all): second \(s) stood still") }
                }
            }
        }
    }

    /// How late an answer may be follows the unevenness of the last ten seconds, up to 250 ms, and only on a far road.
    func testTheSlackFollowsTheUnevenness() {
        for (far, wobble, slack) in [(true, 40.0, 100.0), (true, 160, 200), (true, 900, 250), (false, 160, 100)] {
            var r = RoadMeter(far: far), t = 0.0
            func drive(_ wobble: Double, _ seconds: Int) {
                for _ in 0..<seconds {
                    for i in 0..<20 { t += 50; r.sent(t, bytes: 500, key: false, at: t); r.got(t, at: t + (i % 10 == 0 ? 200 + wobble : 200)) }
                    _ = r.second()
                }
            }
            drive(wobble, 12)
            t += 2000; r.sent(t, bytes: 500, key: false, at: t)
            XCTAssertTrue(r.clear(at: t + r.best + slack - 1), "\(far) \(wobble)"); XCTAssertFalse(r.clear(at: t + r.best + slack + 1), "\(far) \(wobble)")
            r.got(t, at: t + 200); drive(0, 11)
            r.sent(t + 50, bytes: 500, key: false, at: t + 50)
            XCTAssertFalse(r.clear(at: t + 50 + r.best + 101), "an even road takes it back")
        }
    }

    func testTheGuessGivesWayAndTheShortestOfTenSecondsHolds() {
        XCTAssertEqual(RoadMeter().best, 150); XCTAssertEqual(RoadMeter(far: true).best, 300)
        var r = RoadMeter(far: true)
        func trip(_ ms: Double, at: Double, key: Bool = false) { r.sent(at, bytes: 500, key: key, at: at - ms); r.got(at, at: at) }
        trip(900, at: 1000, key: true); XCTAssertEqual(r.best, 300, "never the first large picture's")
        trip(420, at: 1500); XCTAssertEqual(r.best, 300)
        trip(400, at: 3500); XCTAssertEqual(r.best, 400, "a guess counts for two seconds")
        trip(200, at: 4000); XCTAssertEqual(r.best, 200, "a shorter one at once")
        trip(350, at: 13_900); XCTAssertEqual(r.best, 200)
        trip(360, at: 14_100); XCTAssertEqual(r.best, 350, "a longer one after ten seconds")
    }
}

final class FarRoadTests: XCTestCase {
    private func until(_ s: Double, _ ok: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(s)
        while !ok() { if Date() > end { return false }; RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return true
    }

    /// Words that scroll, as in ScreenTests, but smaller: nothing here measures the presser.
    private func screen(_ step: Int) -> CVPixelBuffer {
        var b: CVPixelBuffer?
        let w = 860, h = 1864
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &b)
        CVPixelBufferLockBaseAddress(b!, []); defer { CVPixelBufferUnlockBaseAddress(b!, []) }
        let y = CVPixelBufferGetBaseAddressOfPlane(b!, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(b!, 0)
        for r in 0..<h { memset(y + r * row, ((r + step * 12) / 60) % 3 == 0 ? 200 : 40, w) }
        memset(CVPixelBufferGetBaseAddressOfPlane(b!, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(b!, 1) * h / 2)
        return b!
    }
    private lazy var screens = (0..<4).map { screen($0) }
    private func move(_ share: ScreenShare, _ seconds: Double) {
        let t0 = CACurrentMediaTime()
        for i in 0..<Int(seconds * 60) {
            share.take(screens[i / 2 % 4], turn: 0, at: ScreenShare.now())
            let left = t0 + Double(i + 1) / 60 - CACurrentMediaTime(); if left > 0 { usleep(UInt32(left * 1e6)) }
        }
    }

    /// The whole meeting: Lily's offer, both keys, the socket, his pictures and his hand; then a faulty message ends it and the next offer works.
    func testHisScreenAndHandGoByTheFarRoad() throws {
        let glasses = try FarGlasses(), lily = FarLily(glasses), share = ScreenShare(line: lily)
        defer { share.stop(); glasses.close() }
        share.ceiling = .infinity; share.roadPass = { nil }
        lily.give(glasses.offer())
        share.start()
        XCTAssertTrue(until(10) { glasses.met }, "no road: \(glasses.fault)")
        XCTAssertEqual(lily.asked.first, ["far": "1"])
        move(share, 1.5)
        XCTAssertGreaterThan(glasses.got.count, 10)
        XCTAssertEqual(glasses.got.first?.key, true)
        XCTAssertTrue(glasses.words.contains { $0.hasPrefix("s {\"hand\":1,") })
        XCTAssertTrue(glasses.words.contains { $0.split(separator: " ").count == 2 && Double($0.split(separator: " ")[0]) != nil }, "the clock's question is answered")
        XCTAssertEqual(glasses.hands, [], "the hand's channel is not open before the glasses use it")
        for i in 0..<15 { glasses.say(2, #"{"v":1,"k":"echo","e":\#(i)}"#); glasses.say(2, #"{"v":1,"k":"ptr"}"#); usleep(100_000) }
        XCTAssertTrue(until(3) { glasses.hands.filter { $0.contains("echo") }.count == 15 && glasses.hands.contains { $0.contains(#""why":"app""#) } })

        glasses.broken()
        XCTAssertTrue(until(3) { glasses.gone }, "a message that does not open ends the road")
        let from = glasses.got.count   // now: the new road's first picture is there as soon as the road is
        lily.give(glasses.offer())
        XCTAssertTrue(until(10) { glasses.met }, "the next offer")
        move(share, 1)
        XCTAssertGreaterThan(glasses.got.count - from, 5); XCTAssertEqual(glasses.got[from].key, true, "a new road starts with a whole picture")

        lily.give(glasses.offer())   // the glasses ask anew while the old road still stands
        XCTAssertTrue(until(10) { glasses.met && glasses.ended == 2 }, "the old road goes when a new offer comes")
        XCTAssertEqual(glasses.fault, "")
    }

    private final class Heard {
        var opened = 0, closed = 0, words: [String] = [], hands: [String] = [], handOpen: [Bool] = []
        var all: Int { opened + closed + words.count + hands.count + handOpen.count }
    }

    /// One meeting of `FarPeer` with the glasses, on the main queue.
    private func meet(_ glasses: FarGlasses, _ lily: FarLily) -> (FarPeer, Heard) {
        let o = glasses.offer(), h = Heard(), p = FarPeer(queue: .main) { lily.road("1") }
        p.answer = { glasses.take($0) }
        p.opened = { h.opened += 1 }; p.closed = { h.closed += 1 }; p.word = { h.words.append($0) }; p.hand = { h.hands.append($0) }; p.handOpen = { h.handOpen.append($0) }
        XCTAssertTrue(p.take(offer: o["pub"]!))
        return (p, h)
    }

    func testEachFaultEndsTheRoadOnceAndTheNextWorks() throws {
        let glasses = try FarGlasses(), lily = FarLily(glasses)
        defer { lily.close(); glasses.close() }
        let faults: [(String, (FarGlasses) -> Void)] = [
            ("a changed byte", { $0.broken() }), ("a text frame", { $0.text("size whole") }), ("an unknown channel", { $0.say(3, "size whole") }),
            ("an empty message", { $0.empty() }), ("too short for its seal", { $0.raw(Data([1, 2, 3])) }), ("no bytes at all", { $0.raw(Data()) }), ("a closed line", { $0.hangUp() }),
        ]
        for (name, fault) in faults {
            let (p, h) = meet(glasses, lily)
            XCTAssertTrue(until(10) { h.opened == 1 }, "\(name): no road: \(glasses.fault)")
            XCTAssertTrue(p.open)
            glasses.say(2, "one"); glasses.say(2, "two")
            XCTAssertTrue(until(3) { h.hands == ["one", "two"] }); XCTAssertEqual(h.handOpen, [true]); XCTAssertEqual(h.closed, 0)
            fault(glasses)
            XCTAssertTrue(until(3) { h.closed == 1 }, name)
            let all = h.all
            glasses.say(1, "key"); RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            XCTAssertEqual(h.all, all, "\(name): nothing comes after the end"); XCTAssertEqual(h.closed, 1, name)
            XCTAssertFalse(p.open); XCTAssertFalse(p.send(Data([1])))
            XCTAssertTrue(until(3) { glasses.gone }, "\(name): the line is closed too")
            p.close()
        }
        let (p, h) = meet(glasses, lily)
        XCTAssertTrue(until(10) { h.words.count > 3 })
        p.close(); let all = h.all   // closed from here: nothing more is said, not even that
        RunLoop.main.run(until: Date().addingTimeInterval(0.6)); XCTAssertEqual(h.all, all); XCTAssertEqual(h.closed, 0)
    }

    func testAWrongKeyOpensNothing() throws {
        let glasses = try FarGlasses(), lily = FarLily(glasses)
        defer { lily.close(); glasses.close() }
        glasses.stranger = true   // someone else at the far end, who has seen all that Lily's address saw
        let (p, h) = meet(glasses, lily)
        XCTAssertTrue(until(10) { h.closed == 1 })
        XCTAssertEqual(h.all, 1, "it never opened"); XCTAssertFalse(p.open)
        let q = FarPeer(queue: .main) { lily.road("1") }
        for bad in ["", "junk", Data(count: 65).base64EncodedString()] { XCTAssertFalse(q.take(offer: bad)) }
    }

    func testSixSecondsOfSilenceEndIt() throws {
        let glasses = try FarGlasses(), lily = FarLily(glasses)
        defer { lily.close(); glasses.close() }
        let (p, h) = meet(glasses, lily)
        XCTAssertTrue(until(10) { h.opened == 1 })
        RunLoop.main.run(until: Date().addingTimeInterval(1)); XCTAssertEqual(h.closed, 0)
        glasses.quiet = true; let from = Date()
        XCTAssertTrue(until(9) { h.closed == 1 })
        XCTAssertEqual(Date().timeIntervalSince(from), 6, accuracy: 1.2); XCTAssertFalse(p.open)
        glasses.quiet = false; glasses.silent = true   // the line opens and nobody ever speaks
        let (r, never) = meet(glasses, lily), start = Date()   // the first word has longer: both lines and the answer come before it
        XCTAssertTrue(until(18) { never.closed == 1 }); XCTAssertEqual(Date().timeIntervalSince(start), 15, accuracy: 1.2); XCTAssertEqual(never.opened, 0); XCTAssertFalse(r.open)
    }

    /// The glasses' first word comes later than six seconds: the road opens all the same, and from then on six seconds count.
    func testALateFirstWordStillOpensIt() throws {
        let glasses = try FarGlasses(), lily = FarLily(glasses)
        defer { lily.close(); glasses.close() }
        glasses.silent = true
        let (p, h) = meet(glasses, lily)
        RunLoop.main.run(until: Date().addingTimeInterval(8)); XCTAssertEqual(h.all, 0)
        glasses.silent = false
        XCTAssertTrue(until(2) { h.opened == 1 }); XCTAssertTrue(p.open)
        glasses.quiet = true; let from = Date()
        XCTAssertTrue(until(9) { h.closed == 1 }); XCTAssertEqual(Date().timeIntervalSince(from), 6, accuracy: 1.2)
    }

    /// Lily asked for a far road once in this broadcast: when she is gone, it waits the longer time. (Without that, ScreenTests.)
    func testAfterAFarMeetingItWaitsLongerForLily() throws {
        let glasses = try FarGlasses(), lily = FarLily(glasses), share = ScreenShare(line: lily), said = expectation(description: "Lily gone")
        defer { share.stop(); glasses.close() }
        share.ceiling = .infinity; share.patience = 500; share.farPatience = 5000   // it asks again every 3 s
        XCTAssertEqual(ScreenShare(line: lily).farPatience, 600_000)
        var ended: Date?
        share.ended = { XCTAssertTrue($0.contains("could not be reached for ten minutes"), $0); ended = Date(); said.fulfill() }
        lily.give(glasses.offer()); share.start()
        XCTAssertTrue(until(10) { glasses.met }, "no road: \(glasses.fault)")
        let from = Date()
        lily.vanish(); glasses.hangUp()
        wait(for: [said], timeout: 15)
        XCTAssertGreaterThan(try XCTUnwrap(ended).timeIntervalSince(from), 4.5)
    }

    /// Lily's address sends the app elsewhere: the key stays, and the road ends.
    func testTheKeyFollowsNoRedirect() throws {
        let other = try Door { _ in "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n" }
        let first = try Door { _ in "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(other.port)/phone/road?id=1\r\nContent-Length: 0\r\n\r\n" }
        let line = BareLily(first.port), h = Heard()
        defer { line.close(); first.close(); other.close() }
        let p = FarPeer(queue: .main) { line.road("1") }
        p.closed = { h.closed += 1 }
        XCTAssertTrue(p.take(offer: P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64EncodedString()))
        XCTAssertTrue(until(5) { h.closed == 1 })
        let said = first.heard.first ?? ""
        XCTAssertTrue(said.hasPrefix("GET /phone/road?id=1 HTTP/1.1\r\n"), said); XCTAssertTrue(said.contains("Authorization: Bearer k\r\n"))
        RunLoop.main.run(until: Date().addingTimeInterval(1)); XCTAssertEqual(other.heard, [])
    }

    /// The real presser and the real sealed line, and glasses that take and answer each picture as late as such a road would.
    func testSmoothOnHisFarRoad() throws {
        var runner = 0.0
        for (kbps, trip, wobble) in [(20_000.0, 30.0, 0.0), (700, 300, 60), (700, 150, 60), (700, 400, 60)] {
            let glasses = try FarGlasses(), lily = FarLily(glasses), share = ScreenShare(line: lily)
            defer { share.stop(); glasses.close() }
            share.ceiling = .infinity
            glasses.road = (kbps, trip, wobble)
            lily.give(glasses.offer()); share.start()
            XCTAssertTrue(until(10) { glasses.met }, "no road: \(glasses.fault)")
            let t0 = CACurrentMediaTime()
            move(share, 12)
            let end = CACurrentMediaTime(), all = glasses.got, got = all.filter { $0.at >= (t0 + 5) * 1000 && $0.at < end * 1000 }
            guard !got.isEmpty else { XCTFail("no picture on a road of \(kbps)"); continue }
            let fps = Double(got.count) / (end - t0 - 5), late = got.map { $0.at - $0.time - trip / 2 }.sorted()
            print(String(format: "FAR ROAD: %.0f kbps, trip %.0f and up to %.0f more: %.1f pictures a second, %.0f ms later than the trip, 95th %.0f, %.0f kbps used, keys %d, last word %@", kbps, trip, wobble, fps, late[late.count / 2],
                         late[late.count * 95 / 100], Double(got.map(\.bytes).reduce(0, +)) * 8 / 1000 / (end - t0 - 5), all.filter(\.key).count, glasses.words.last { $0.hasPrefix("s {") } ?? ""))
            if kbps > 1000 { runner = fps } else {
                XCTAssertGreaterThan(fps, min(24, runner * 0.9), "trip \(trip)"); XCTAssertLessThan(late[late.count / 2], 150, "trip \(trip)")
            }
        }
    }

    /// Beside `the data channel, both ends,` in ScreenTests' testWhatItCostsInMemory, counted the same way.
    func testWhatAFarRoadCostsInMemory() throws {
        let glasses = try FarGlasses(), lily = FarLily(glasses), h = Heard()
        defer { lily.close(); glasses.close() }
        let from = Footprint.now().mb
        let p = FarPeer(queue: .main) { lily.road("1") }
        let o = glasses.offer()
        p.answer = { glasses.take($0) }; p.opened = { h.opened += 1 }; p.closed = { h.closed += 1 }
        XCTAssertTrue(p.take(offer: o["pub"]!))
        XCTAssertTrue(until(10) { h.opened == 1 })
        let up = Footprint.now().mb; var top = up
        for i in 0..<1800 {   // a minute of pictures at 600 kbps, each answered before the next few go
            XCTAssertTrue(p.send(ScreenPlan.head(time: Double(i), key: false, turn: 0) + Data(count: 2500)))
            if i % 5 == 0 { XCTAssertTrue(until(5) { glasses.got.count > i - 5 }); top = max(top, Footprint.now().mb) }
        }
        print(String(format: "MEMORY: the far road, both ends, +%.1f MB when open, +%.1f at its highest over 1800 pictures, +%.1f after", up - from, top - from, Footprint.now().mb - from))
        XCTAssertLessThan(top - from, 15); XCTAssertEqual(h.closed, 0)
        p.close()
    }
}

/// Lily on loopback, where no door has a lock: `road` itself takes only https. The socket, its key and the redirects are the app's own.
private class BareLily: LilyLine {
    private let port: UInt16
    init(_ port: UInt16) { self.port = port; super.init(address: "http://127.0.0.1:\(port)", key: "k") }
    override func road(_ id: String) -> URLSessionWebSocketTask? { socket("ws://127.0.0.1:\(port)", id) }
}

/// Lily's doors: the app's own line with the introduction made up.
private final class FarLily: BareLily {
    private let glasses: FarGlasses, lock = NSLock()
    private var offer: [String: String]?, waiting: ((Int?, [String: Any]) -> Void)?, bodies: [[String: String]] = [], away = false
    var asked: [[String: String]] { lock.withLock { bodies } }
    init(_ g: FarGlasses) { glasses = g; super.init(g.port) }
    /// She cannot be reached from now on.
    func vanish() {
        let ask: ((Int?, [String: Any]) -> Void)? = lock.withLock { away = true; let w = waiting; waiting = nil; return w }
        ask?(nil, [:])
    }
    func give(_ o: [String: String]) {
        let ask: ((Int?, [String: Any]) -> Void)? = lock.withLock { let w = waiting; waiting = nil; if w == nil { offer = o }; return w }
        ask?(200, o)
    }
    override func post(_ path: String, _ body: [String: String], done: @escaping (Int?, [String: Any]) -> Void) {
        if path == "/phone/answer" { XCTAssertEqual(body["sdp"], "far"); XCTAssertEqual(body["id"], "1"); glasses.take(body["pub"] ?? "") }
        guard path == "/phone/wait" else { return }
        if lock.withLock({ away }) { return done(nil, [:]) }
        let o: [String: String]? = lock.withLock { bodies.append(body); let o = offer; offer = nil; if o == nil { waiting = done }; return o }
        if let o { done(200, o) }
    }
}

/// The glasses, and Lily's server in front of them, as one WebSocket listener on loopback. They speak first, then four times a second, and answer every picture.
private final class FarGlasses {
    struct Got { var time: Double, key: Bool, bytes: Int, at: Double }
    var road: (kbps: Double, trip: Double, wobble: Double)?   // each picture waits for the one before it, then half the trip
    var stranger = false, silent = false
    private let queue = DispatchQueue(label: "far glasses", qos: .userInteractive), lock = NSLock(), listener: NWListener, timer: DispatchSourceTimer
    private var mine = P256.KeyAgreement.PrivateKey(), phone: Data?, line: NWConnection?, up: FarWay?, down: FarWay?   // on `queue`
    private var free = 0.0, last = 0.0
    private var pictures: [Got] = [], said: [String] = [], handSaid: [String] = [], isMet = false, isGone = false, ends = 0, wrong = "", hush = false
    var got: [Got] { lock.withLock { pictures } }
    var words: [String] { lock.withLock { said } }
    var hands: [String] { lock.withLock { handSaid } }
    var met: Bool { lock.withLock { isMet } }          // a first word of the phone's opened, on the newest line
    var gone: Bool { lock.withLock { isGone } }        // and that line has ended
    var ended: Int { lock.withLock { ends } }          // lines that ended, of all
    var fault: String { lock.withLock { wrong } }
    var quiet: Bool { get { lock.withLock { hush } } set { lock.withLock { hush = newValue } } }
    var port: UInt16 { listener.port!.rawValue }

    init() throws {
        let p = NWParameters.tcp, ws = NWProtocolWebSocket.Options()
        p.requiredInterfaceType = .loopback
        p.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        listener = try NWListener(using: p)
        timer = DispatchSource.makeTimerSource(queue: queue)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            self.line = c
            c.stateUpdateHandler = { [weak self, weak c] s in
                guard let self, let c else { return }
                switch s {
                case .ready: self.begin()
                case .failed, .cancelled: self.end(c)
                default: break
                }
            }
            c.start(queue: self.queue)
            self.read(c)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw NWError.posix(.ETIMEDOUT) }
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in if let self, !self.quiet, !self.silent { self.send(1, "\(ScreenShare.now())") } }
        timer.resume()
    }

    /// A new meeting: a new key, and nothing left of the last one.
    func offer() -> [String: String] {
        queue.sync {
            mine = .init(); phone = nil; up = nil; down = nil; line = nil; free = 0; last = 0
            lock.withLock { isMet = false; isGone = false }
            return ["id": "1", "sdp": "far", "pub": mine.publicKey.x963Representation.base64EncodedString()]
        }
    }

    func take(_ pub: String) { queue.async { self.phone = Data(base64Encoded: pub); self.begin() } }

    /// Both the answer and the line are here, in whichever order they came.
    private func begin() {
        guard down == nil, let phone, let line, line.state == .ready else { return }
        guard phone.count == 65, let k = try? FarWay.both(mine: stranger ? .init() : mine, theirs: phone, glasses: mine.publicKey.x963Representation, phone: phone) else { return lock.withLock { wrong += "no key from the answer; " } }
        up = k.toGlasses; down = k.toPhone
        if !silent { send(1, "size middle"); send(1, "\(ScreenShare.now())") }
    }

    private func end(_ c: NWConnection) {
        c.stateUpdateHandler = nil; c.cancel()
        lock.withLock { ends += 1; if c === line { isGone = true } }
        if c === line { line = nil; down = nil }
    }

    private func read(_ c: NWConnection) {
        c.receiveMessage { [weak self] d, context, _, error in
            guard let self, c.stateUpdateHandler != nil else { return }
            let kind = (context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata)?.opcode
            guard error == nil, let kind, kind != .close else { return self.end(c) }
            if kind == .binary || kind == .text, c === self.line { self.hear(kind == .binary ? d ?? Data() : Data()) }
            self.read(c)
        }
    }

    private func hear(_ sealed: Data) {
        guard let plain = up?.open(sealed), let channel = plain.first, channel < 3 else { return lock.withLock { wrong += "a message that does not open; " } }
        let body = Data(plain.dropFirst()), now = ScreenShare.now()
        lock.withLock { isMet = true }
        if channel > 0 { let s = String(decoding: body, as: UTF8.self); return lock.withLock { channel == 1 ? said.append(s) : handSaid.append(s) } }
        guard body.count > 9 else { return lock.withLock { wrong += "no picture; " } }
        let time = Double(bitPattern: body.prefix(8).reduce(0) { $0 << 8 | UInt64($1) })
        var g = Got(time: time, key: body[8] & 1 == 1, bytes: body.count, at: now)
        guard let road else { lock.withLock { pictures.append(g) }; return send(1, "a \(time)") }
        free = max(free, now) + Double(body.count) * 8 / road.kbps
        last = max(last, free + road.trip + Double.random(in: 0...max(road.wobble, 0.001)))
        g.at = last - road.trip / 2
        lock.withLock { pictures.append(g) }
        queue.asyncAfter(deadline: .now() + .microseconds(Int((last - now) * 1000)), flags: []) { [weak self] in self?.send(1, "a \(time)") }
    }

    private func send(_ channel: UInt8, _ s: String) { if let d = down?.seal(Data([channel]) + Data(s.utf8)) { put(d) } }
    private func put(_ d: Data, _ kind: NWProtocolWebSocket.Opcode = .binary) {
        line?.send(content: d, contentContext: .init(identifier: "m", metadata: [NWProtocolWebSocket.Metadata(opcode: kind)]), isComplete: true, completion: .idempotent)
    }
    func say(_ channel: UInt8, _ s: String) { queue.async { self.send(channel, s) } }
    func broken() { queue.async { if var d = self.down?.seal(Data([1]) + Data("key".utf8)) { d[d.startIndex] ^= 1; self.put(d) } } }
    func empty() { queue.async { if let d = self.down?.seal(Data()) { self.put(d) } } }
    func raw(_ d: Data) { queue.async { self.put(d) } }
    func text(_ s: String) { queue.async { self.put(Data(s.utf8), .text) } }
    func hangUp() { queue.async { self.line.map(self.end) } }
    func close() { timer.cancel(); listener.cancel(); queue.sync { line?.cancel(); line = nil } }
}

/// A bare door on loopback that says one thing to whoever knocks, and keeps what it heard.
private final class Door {
    private let listener: NWListener, lock = NSLock(), queue = DispatchQueue(label: "door")
    private var all: [String] = []
    var heard: [String] { lock.withLock { all } }
    var port: UInt16 { listener.port!.rawValue }
    init(_ answer: @escaping (String) -> String) throws {
        let p = NWParameters.tcp, ready = DispatchSemaphore(value: 0)
        p.requiredInterfaceType = .loopback
        listener = try NWListener(using: p)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            c.start(queue: self.queue)
            c.receive(minimumIncompleteLength: 1, maximumLength: 8000) { d, _, _, _ in
                let s = String(decoding: d ?? Data(), as: UTF8.self)
                self.lock.withLock { self.all.append(s) }
                c.send(content: Data(answer(s).utf8), completion: .contentProcessed { _ in c.cancel() })
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw NWError.posix(.ETIMEDOUT) }
    }
    func close() { listener.cancel() }
}
