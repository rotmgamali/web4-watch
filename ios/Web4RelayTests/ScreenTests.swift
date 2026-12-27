import CRtc
import CoreVideo
import UIKit
import XCTest

// The extension's own files are compiled into this target. No frame here is a real screen, and none is saved.

final class ScreenPlanTests: XCTestCase {
    func testTrimsTheClockBarAndTheHomeLine() {
        let c = ScreenPlan.crop(width: 1179, height: 2556, turn: 0)
        XCTAssertEqual(c.minY, 177); XCTAssertEqual(c.height, 2277); XCTAssertEqual(c.width, 1179)
        let down = ScreenPlan.crop(width: 1179, height: 2556, turn: 2)   // upside down: the home line is on top
        XCTAssertEqual(down.minY, 102); XCTAssertEqual(down.height, 2277)
        XCTAssertEqual(ScreenPlan.crop(width: 1179, height: 2556, turn: 1), CGRect(x: 0, y: 0, width: 1179, height: 2556))
        XCTAssertEqual(ScreenPlan.crop(width: 750, height: 1334, turn: 0), CGRect(x: 0, y: 40, width: 750, height: 1294))   // a home button
    }

    func testSizesAreTheLensesOwnAndNeverLarger() {
        let c = ScreenPlan.crop(width: 1179, height: 2556, turn: 0)
        func at(_ s: ScreenSize, _ turn: Int = 0) -> [Int] { let t = ScreenPlan.target(c, size: s, turn: turn); return [t.width, t.height] }
        XCTAssertEqual(at(.whole), [310, 600])
        XCTAssertEqual(at(.middle), [420, 812])
        XCTAssertEqual(at(.wide), [600, 1158])
        let side = ScreenPlan.target(ScreenPlan.crop(width: 1179, height: 2556, turn: 3), size: .wide, turn: 3)
        XCTAssertEqual([side.width, side.height], [276, 600])
        let small = ScreenPlan.target(CGRect(x: 0, y: 0, width: 300, height: 500), size: .wide, turn: 0)
        XCTAssertEqual([small.width, small.height], [300, 500])
        let thin = ScreenPlan.target(c, size: .middle, turn: 0, shrink: 0.5)   // a thin road: half as large, and the lens draws it at 420
        XCTAssertEqual([thin.width, thin.height], [210, 406])
    }

    func testTheHeadIsLilysWithTheTurnBesideTheKeyMark() {
        let h = ScreenPlan.head(time: 1234.5, key: true, turn: 3)
        XCTAssertEqual(h.count, 9)
        XCTAssertEqual(Double(bitPattern: h.prefix(8).reduce(0) { $0 << 8 | UInt64($1) }), 1234.5)
        XCTAssertEqual(h.last, 0b111)
        XCTAssertEqual(ScreenPlan.head(time: 0, key: false, turn: 0).last, 0)
        XCTAssertEqual([1, 8, 3, 6, 99].map { ScreenPlan.turn(orientation: $0) }, [0, 1, 2, 3, 0])
    }

    func testAnnexBWithItsSetsInFront_AndBadLengthsRefused() {
        let one = Data([0, 0, 0, 2, 0x65, 1]), two = Data([0, 0, 0, 1, 0x41])
        XCTAssertEqual(ScreenPlan.annexB(one + two, parameterSets: [Data([0x67]), Data([0x68])]),
                       Data([0, 0, 0, 1, 0x67, 0, 0, 0, 1, 0x68, 0, 0, 0, 1, 0x65, 1, 0, 0, 0, 1, 0x41]))
        for bad in [Data([0, 0, 0, 9, 0x65]), Data([0, 0, 0, 0, 1]), Data([0, 0, 1]), Data([255, 255, 255, 255, 1])] { XCTAssertNil(ScreenPlan.annexB(bad)) }
    }

    func testTheLensesWords() {
        XCTAssertEqual(LensWord("key"), .key)
        XCTAssertEqual(LensWord("size whole"), .size(.whole))
        XCTAssertEqual(LensWord("a 1234.5"), .got(1234.5))
        XCTAssertEqual(LensWord("99.25"), .ping("99.25"))
        for bad in ["size huge", "a x", "a nan", "", "hello", "1 2 3"] { XCTAssertNil(LensWord(bad), bad) }
    }

    func testAPictureIsHeldNotQueued() {
        var r = RoadMeter()
        XCTAssertTrue(r.clear(at: 0))
        r.sent(1, bytes: 9, key: false, at: 0); r.got(1, at: 40)   // the best trip: 40 ms
        for t in 0..<4 { r.sent(Double(10 + t), bytes: 9, key: false, at: Double(100 + t * 33)) }
        XCTAssertTrue(r.clear(at: 230))             // 130 ms out: under 40 + 100
        XCTAssertFalse(r.clear(at: 245))            // nothing more until the lens answers
        r.got(12, at: 250)                          // an answer settles the ones before it
        XCTAssertEqual(r.out.map(\.time), [13])
        XCTAssertTrue(r.clear(at: 260))
        r.got(555, at: 261); XCTAssertEqual(r.out.count, 1)   // an unknown one changes nothing
    }

    func testBitsAndSizeFollowWhatTheLensReallyGot() {
        var r = RoadMeter(), now = 0.0
        r.asked(points: 420 * 812)
        XCTAssertEqual(r.shrink, 0.75, "a thin road is expected until it proves better")
        /// One second: `made` pictures of `bytes`, answered or not, and `held` that had to wait.
        func second(_ made: Int, _ held: Int, bytes: Int, answered: Bool = true) -> Int {
            for _ in 0..<made { now += 1; r.sent(now, bytes: bytes, key: false, at: now); if answered { r.got(now, at: now + 1) } }
            for _ in 0..<held { now += 40; _ = r.hold(at: now) }
            return r.second()
        }
        XCTAssertEqual(second(20, 10, bytes: 1250), 160, "0.8 of the 200 kbps that came through")
        XCTAssertEqual(r.shrink, 0.75)
        XCTAssertEqual(second(15, 15, bytes: 1250), 120)
        XCTAssertEqual(r.shrink, 0.5, "too few bits for the size: smaller pictures")
        XCTAssertEqual(second(10, 20, bytes: 100), 100, "never under the floor")
        XCTAssertEqual(second(2, 1, bytes: 100), 100, "a screen that hardly moved says nothing")
        for want in [110, 120, 130, 140, 150, 160, 170, 174, 178] { XCTAssertEqual(second(30, 0, bytes: 400), want, "by a hair near the rate that failed") }
        var top = 0
        for _ in 0..<200 { top = second(30, 0, bytes: 400) }
        XCTAssertEqual(top, 600); XCTAssertEqual(r.shrink, 1, "full size again")
        for _ in 0..<5 { XCTAssertEqual(second(20, 10, bytes: 1250, answered: false), 600, "nothing answered: the road was shut, not thin") }
        XCTAssertEqual(r.shrink, 1)
    }

    func testTheFirstLargePictureMeasuresTheRoadAndIsNotTakenForItsTrip() {
        var r = RoadMeter()
        r.asked(points: 420 * 812)
        r.sent(1, bytes: 12_000, key: true, at: 0)
        XCTAssertTrue(r.hold(at: 300))
        r.got(1, at: 770)   // 130 kbps and a trip of 30
        XCTAssertEqual(r.kbps, 123); XCTAssertEqual(r.shrink, 0.5)
        r.sent(2, bytes: 500, key: false, at: 800)
        XCTAssertTrue(r.clear(at: 1000)); XCTAssertFalse(r.clear(at: 1060), "a slow first picture may not let later ones pile up")
    }

    func testAHeldPictureCountsOnce() {
        var r = RoadMeter()
        XCTAssertEqual([0.0, 8, 16, 33, 41, 66].map { r.hold(at: $0) }, [true, false, false, true, false, true])
    }

    /// Every picture and every second of a made-up road, in made-up time: `kbps` at each moment (0 is shut), trips up to `wobble` ms longer.
    /// The made-up presser's pictures are as large as Apple's were on the hosted Mac; its key pictures grow with the rate (middle: 12 kB at 200, 23 at 600).
    private struct Drive {
        var late: [(at: Double, ms: Double)] = [], sizes: [Double] = [], keys: [Double] = [], kbps = 0   // a size for each second; bytes
        init(_ points: Double, seconds: Int, trip: Double, wobble: Double = 0, road: (Double) -> Double) {
            var meter = RoadMeter(), beat = ScreenBeat(), free = 0.0, dice: UInt32 = 7, size = 0.0, lastAnswer = 0.0
            var answers: [(at: Double, time: Double)] = []
            func roll() -> Double { dice = dice &* 1_664_525 &+ 1_013_904_223; return Double(dice >> 8) / Double(1 << 24) }
            for i in 0..<seconds * 60 {
                let now = Double(i) * 1000 / 60
                while let a = answers.first, a.at <= now { meter.got(a.time, at: a.at); answers.removeFirst() }
                if i > 0, i % 60 == 0 { _ = meter.second(); sizes.append(meter.shrink) }
                guard beat.mayTry(at: now) else { continue }
                guard meter.clear(at: now) else { _ = meter.hold(at: now); continue }
                meter.asked(points: Int(points))
                let key = meter.shrink != size, pressed = points * meter.shrink * meter.shrink
                size = meter.shrink
                let miss = 0.6 + 0.8 * roll()
                let bytes: Double = 60 + (key ? 27.4 * pressed.squareRoot() * max(1, 1 + 0.45 * Double(meter.kbps - 200) / 400) : max(Double(meter.kbps) * 125 / 30, 0.0028 * pressed) * miss)
                if key { keys.append(bytes) }
                free = max(free, now)
                var left = bytes * 8
                while left > 0 { let can = road(free) * 5; if can >= left { free += left / can * 5; left = 0 } else { left -= can; free += 5 } }
                lastAnswer = max(lastAnswer, free + trip + (wobble > 0 ? wobble * roll() : 0))   // the channel keeps order
                answers.append((lastAnswer, now)); beat.pressed(changed: true, at: now)
                meter.sent(now, bytes: Int(bytes), key: key, at: now)
                late.append((now, lastAnswer - trip / 2 - now))
            }
            kbps = meter.kbps
        }
        /// Pictures a second, how late in the middle and the 95th, from one second to another.
        func pace(_ from: Double, _ to: Double) -> (fps: Double, mid: Double, worst: Double) {
            let l = late.filter { $0.at >= from * 1000 && $0.at < to * 1000 }.map(\.ms).sorted()
            return l.isEmpty ? (0, .infinity, .infinity) : (Double(l.count) / (to - from), l[l.count / 2], l[l.count * 95 / 100])
        }
        /// The part of the seconds after `from` spent under this size.
        func under(_ size: Double, from: Int) -> Double { Double(sizes[from...].filter { $0 < size }.count) / Double(sizes.count - from) }
    }
    private let whole = 186_000.0, middle = 341_040.0, wide = 694_800.0

    func testSmoothOnMadeUpRoads() {
        for (name, points) in [("whole", whole), ("middle", middle), ("wide", wide)] {
            for (kbps, trip) in [(130.0, 30.0), (130, 120), (200, 30), (200, 120), (300, 30), (300, 120), (800, 30), (800, 120)] {
                let d = Drive(points, seconds: 30, trip: trip) { _ in kbps }, p = d.pace(3, 30)
                print(String(format: "PACE: %@, road %.0f kbps, trip %.0f ms: %.1f pictures a second, %.0f ms late, 95th %.0f, asked %d kbps, pressed at %.2f, keys %d", name, kbps, trip, p.fps, p.mid, p.worst, d.kbps, d.sizes.last!, d.keys.count))
                XCTAssertGreaterThan(p.fps, 28, "\(name), road \(kbps), trip \(trip)")
                XCTAssertLessThan(p.mid, trip / 2 + (kbps < 200 ? 100 : 75), "\(name), road \(kbps), trip \(trip)")
            }
        }
    }

    /// Roads that change, long enough to grow back: the size comes back to what the road carries, and quickly.
    func testThePictureGetsItsSizeBack() {
        func say(_ what: String, _ d: Drive, _ from: Int) -> (fps: Double, mid: Double, worst: Double) {
            let p = d.pace(Double(from), Double(d.sizes.count + 1))
            print(String(format: "BACK: %@: %.1f pictures a second, %.0f ms late, 95th %.0f, asked %d kbps, ends at %.2f, under full %.0f%%, keys %d, largest %.0f bytes", what, p.fps, p.mid, p.worst, d.kbps, d.sizes.last!, d.under(1, from: from) * 100, d.keys.count, d.keys.max() ?? 0))
            XCTAssertLessThan(d.keys.max() ?? 0, what.hasPrefix("whole") ? 13_000 : what.hasPrefix("middle") ? 24_000 : 37_000, what)
            return p
        }
        for (name, points) in [("whole", whole), ("middle", middle), ("wide", wide)] {
            for (fast, slow) in [(1500.0, 300.0), (800, 350)] {
                let d = Drive(points, seconds: 300, trip: 60) { $0 < 60_000 ? fast : slow }, steady = Drive(points, seconds: 300, trip: 60) { _ in slow }
                let what = "\(name), \(Int(fast)) then \(Int(slow))", p = say(what, d, 70)
                XCTAssertEqual(d.sizes.last, steady.sizes.last, what)
                XCTAssertLessThan(d.under(steady.sizes.last!, from: 70), 0.1, what)
                XCTAssertGreaterThan(p.fps, 29, what); XCTAssertLessThan(p.worst, 200, what); XCTAssertLessThan(d.keys.count, 9, what)
            }
            let gaps = [60.4, 90.4, 120.4, 150.4]
            let shut = Drive(points, seconds: 180, trip: 60) { t in gaps.contains { t >= $0 * 1000 && t < $0 * 1000 + 2000 } ? 0 : 1500 }
            _ = say("\(name), four gaps of 2 s", shut, 10)
            for g in gaps {
                XCTAssertEqual(shut.sizes[Int(g) + 6], 1, "\(name): full size within 5 s of the gap at \(g)")
                let p = shut.pace(g + 2, g + 25)
                XCTAssertGreaterThan(p.fps, 29, "\(name), gap at \(g)"); XCTAssertLessThan(p.worst, 80, "\(name), gap at \(g)")
            }
            XCTAssertLessThan(shut.under(1, from: 10), 0.12, name); XCTAssertLessThan(shut.keys.count, 6, name)
            for (kbps, size) in [(1500.0, 1.0), (300, points == whole ? 1 : points == middle ? 0.75 : 0.5)] {
                let d = Drive(points, seconds: 180, trip: 30, wobble: 90) { _ in kbps }, what = "\(name), \(Int(kbps)), trips of 30 to 120 ms", p = say(what, d, 10)
                XCTAssertLessThan(d.under(size, from: 10), 0.1, what)
                XCTAssertGreaterThan(p.fps, 29, what); XCTAssertLessThan(p.worst, 200, what)
            }
            let swing = Drive(points, seconds: 200, trip: 60) { Int($0 / 10_000) % 2 == 0 ? 500 : 150 }, p = say("\(name), 150 to 500 and back", swing, 5)
            XCTAssertGreaterThan(p.fps, 28, name); XCTAssertLessThan(p.worst, 200, name); XCTAssertLessThan(swing.keys.count, 12, name)
        }
        for (name, points) in [("whole", whole), ("middle", middle), ("wide", wide)] {   // a dip every 8 s fails each larger size on its own key picture: tried ever more seldom
            let d = Drive(points, seconds: 300, trip: 60) { Int($0) % 8000 < 1000 ? 100 : 500 }, p = d.pace(60, 300)
            print("DIPS: \(name): \(d.keys.count) key pictures in 300 s, \(p.fps) pictures a second")
            XCTAssertLessThan(d.keys.count, 12, name); XCTAssertGreaterThan(p.fps, 28, name)
        }
        for kbps in [700.0, 900] {
            let d = Drive(wide, seconds: 300, trip: 60) { _ in kbps }, p = say("wide, \(Int(kbps))", d, 10)
            XCTAssertLessThan(d.under(1, from: 10), 0.1, "wide at \(kbps)")
            XCTAssertGreaterThan(p.fps, 29); XCTAssertLessThan(p.worst, 200); XCTAssertLessThan(d.keys.count, 6)
        }
        for (name, points, seconds) in [("middle", middle, 3), ("wide", wide, 5)] {   // a start, and each time the glasses wake
            XCTAssertEqual(Drive(points, seconds: 30, trip: 60) { _ in 1500 }.under(1, from: seconds - 1), 0, "\(name): full size after \(seconds) s")
        }
    }

    func testThirtyASecondThenSharpenThenOneEveryTwoSeconds() {
        var b = ScreenBeat(), pressed = 0
        for i in 0..<60 { let t = Double(i) * 1000 / 60; if b.due(changed: true, at: t) { b.pressed(changed: true, at: t); pressed += 1 } }
        XCTAssertEqual(pressed, 30)
        let end = b.last; var rest: [Int] = []
        for ms in stride(from: 5.0, through: 6000, by: 10) where b.due(changed: false, at: end + ms) { b.pressed(changed: false, at: end + ms); rest.append(Int(ms)) }
        XCTAssertEqual(rest, [155, 305, 455, 2455, 4455])
    }

    func testLilysAddressAndAnswers() {
        XCTAssertEqual(LilyStore.address(" Lily.Example.com/ "), "https://lily.example.com")
        XCTAssertEqual(LilyStore.address("https://a.b:8443/x?y"), "https://a.b:8443")
        for bad in ["http://a.b", "", "lily", "https://me@a.b", "ftp://a.b"] { XCTAssertNil(LilyStore.address(bad), bad) }
        XCTAssertEqual(LilyLine.heard(200, ["id": "x", "sdp": "v=0\r\n"]), .offer(.init(id: "x", sdp: "v=0\r\n")))
        XCTAssertEqual(LilyLine.heard(200, [:]), .nothing)
        XCTAssertEqual(LilyLine.heard(200, ["id": "x", "sdp": "junk"]), .nothing)
        XCTAssertEqual(LilyLine.heard(401, [:]), .forgotten)
        XCTAssertEqual(LilyLine.heard(502, [:]), .unreached); XCTAssertEqual(LilyLine.heard(nil, [:]), .unreached)
    }

    func testTheKeyIsKeptAndForgotten() {
        let s = LilyStore(group: nil), p = LilyStore.Pass(address: "https://a.b", key: "k")
        XCTAssertTrue(s.save(p)); XCTAssertEqual(s.load(), p); s.delete(); XCTAssertNil(s.load())
    }
}

/// The whole road on one machine: made-up screens as large as his largest iPhone's, the real presser, the real data channel.
final class ScreenRoadTests: XCTestCase {
    private func screen(_ step: Int, edge: UInt8 = 16) -> CVPixelBuffer {
        var b: CVPixelBuffer?
        let w = 1290, h = 2796
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &b)
        CVPixelBufferLockBaseAddress(b!, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(b!, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(b!, 0)
        let top = h * 59 / 852, bottom = h - h * 34 / 852
        for r in 0..<h {   // rows of "text" that scroll
            let bar = r < top || r >= bottom ? edge : ((r + step * 12) / 60) % 3 == 0 ? 200 : 40
            memset(y + r * row, Int32(bar), w)
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(b!, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(b!, 1) * h / 2)
        CVPixelBufferUnlockBaseAddress(b!, [])
        return b!
    }

    /// A made-up phone: a still strip (red over green), words that scroll, a blue block that jumps, and seven squares that spell `step`.
    private func madeUp(_ step: Int, turn: Int = 0, width w: Int = 1290, height h: Int = 2796) -> CVPixelBuffer {
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &b)
        CVPixelBufferLockBaseAddress(b!, []); defer { CVPixelBufferUnlockBaseAddress(b!, []) }
        let g = CGContext(data: CVPixelBufferGetBaseAddress(b!), width: w, height: h, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b!),
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        g.translateBy(x: 0, y: CGFloat(h)); g.scaleBy(x: 1, y: -1)
        let c = ScreenPlan.crop(width: w, height: h, turn: turn)
        func box(_ x: Double, _ y: Double, _ bw: Double, _ bh: Double, _ color: UIColor) {   // in parts of what is sent
            g.setFillColor(color.cgColor); g.fill(CGRect(x: c.minX + x * c.width, y: c.minY + y * c.height, width: bw * c.width, height: bh * c.height))
        }
        box(0, 0, 1, 1, UIColor(white: 0.07, alpha: 1))
        UIGraphicsPushContext(g)
        let words: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: c.width * 0.04, weight: .semibold), .foregroundColor: UIColor.white]
        for i in 0..<16 {
            let y = 0.1 + (Double(i) + 1 - Double(step % 12) / 12) * 0.06
            box(0.33, y, 0.64, 0.045, UIColor(white: 0.16, alpha: 1))
            ("Words that scroll as on a phone" as NSString).draw(at: CGPoint(x: c.minX + 0.35 * c.width, y: c.minY + (y + 0.01) * c.height), withAttributes: words)
        }
        UIGraphicsPopContext()
        box(0.45 + 0.35 * abs(sin(Double(step % 12) * .pi / 12)), 0.55, 0.15, 0.06, .blue)
        box(0.3, 0, 0.7, 0.1, .black)
        for i in 0..<7 where step >> i & 1 == 1 { box(0.35 + 0.085 * Double(i), 0.03, 0.07, 0.04, .white) }
        box(0, 0, 0.3, 0.5, .red); box(0, 0.5, 0.3, 0.5, .green)
        return b!
    }

    func testTheBarsAreReallyCutOff() throws {
        let p = ScreenPress(queue: .main)
        let small = try XCTUnwrap(p.scale(screen(0, edge: 255), size: .middle, turn: 0))
        XCTAssertEqual(CVPixelBufferGetWidth(small), 420)
        XCTAssertGreaterThan(CVPixelBufferGetHeight(small), 700)
        CVPixelBufferLockBaseAddress(small, .readOnly); defer { CVPixelBufferUnlockBaseAddress(small, .readOnly) }
        let y = CVPixelBufferGetBaseAddressOfPlane(small, 0)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRowOfPlane(small, 0)
        for r in [2, CVPixelBufferGetHeight(small) - 3] { XCTAssertLessThan(y[r * row + 200], 220, "row \(r) still shows a bar") }   // the bars are white (235)
        XCTAssertFalse(p.same(small))
    }

    func testHisScreenReachesTheLens_RestsWhenStill_NeverQueues_AndTellsItsNumbers() throws {
        let lily = FakeLily(), lens = FakeLens(), share = ScreenShare(line: lily)
        defer { share.stop(); lens.close() }
        share.ceiling = .infinity; share.patience = 500
        var ended: String?; share.ended = { why in DispatchQueue.main.async { ended = why } }
        lily.dead = true   // Lily goes away once the two have met: a picture he is watching goes on
        lily.offer = lens.offer(); XCTAssertNotNil(lily.offer)
        let answered = expectation(description: "answered"); lily.answered = { lens.take($0); answered.fulfill() }
        share.start()
        wait(for: [answered], timeout: 5)
        XCTAssertTrue(until(5) { lens.open }, "no road")
        lens.say("size whole"); usleep(200_000)   // full size from the start, so no larger size is tried while key pictures are counted
        let screens = (0..<4).map { screen($0) }
        func move(_ seconds: Double, each: (Int) -> Void = { _ in }) {
            let t0 = CACurrentMediaTime()
            for i in 0..<Int(seconds * 60) {   // as a 60-a-second phone hands them over
                share.take(screens[i % 4], turn: 0, at: ScreenShare.now()); each(i)
                let left = t0 + Double(i + 1) / 60 - CACurrentMediaTime(); if left > 0 { usleep(UInt32(left * 1e6)) }
            }
        }
        move(3)
        let got = lens.got
        print("SCREEN: \(got.count) pictures in 3 s, \(got.map(\.bytes).reduce(0, +) / 375) kbps, first \(got.first?.bytes ?? 0) bytes")
        XCTAssertGreaterThan(got.count, 30)
        XCTAssertLessThan(got.count, 100)
        let first = try XCTUnwrap(got.first)
        XCTAssertTrue(first.key); XCTAssertEqual(first.units.prefix(2), [7, 8]); XCTAssertTrue(first.units.contains(5))
        XCTAssertEqual(got.filter(\.key).count, 1, "key pictures come only when asked for")
        XCTAssertEqual(got.map(\.time), got.map(\.time).sorted())

        lens.say("key"); move(0.5)
        XCTAssertEqual(lens.got.filter(\.key).count, 2)
        lens.say("size middle"); move(0.5)
        XCTAssertEqual(lens.got.filter(\.key).count, 3, "a new size starts with a key picture")

        for i in 0..<12 { lens.say(i % 2 == 0 ? "size wide" : "size whole"); move(0.05) }   // sizes changed with pictures inside the presser
        let before = lens.got.count; move(1)
        XCTAssertGreaterThan(lens.got.count - before, 10, "the picture froze")

        usleep(1_000_000); let still = lens.got.count; usleep(3_000_000)   // the same screen: only the slow keep-alive
        let rested = lens.got.count - still
        XCTAssertTrue((1...2).contains(rested), "\(rested) pictures in 3 s of rest")

        lens.answers = false; let held = lens.got.count; move(2)   // a road that stops answering
        XCTAssertLessThan(lens.got.count - held, 20, "pictures were queued")

        print("SCREEN: the lens was told:", lens.words.filter { $0.hasPrefix("s {") }.joined(separator: " "))
        XCTAssertTrue(lens.words.contains { $0.hasPrefix("s {") && $0.contains("memPeakMb") })
        RunLoop.main.run(until: Date().addingTimeInterval(0.1)); XCTAssertNil(ended)
    }

    /// The second channel, `hand`: the clock's question comes back at once, everything else is the app's, and without the app the glasses are told so.
    func testHisHandHasItsOwnChannelBesideThePictures() throws {
        let lily = FakeLily(), lens = FakeLens(), share = ScreenShare(line: lily)
        defer { share.stop(); lens.close() }
        share.ceiling = .infinity; share.roadPass = { nil }
        lens.wantsHand = true
        lily.offer = lens.offer()
        let answered = expectation(description: "answered"); lily.answered = { lens.take($0); answered.fulfill() }
        share.start()
        wait(for: [answered], timeout: 5)
        XCTAssertTrue(until(5) { lens.open }, "no road")
        for i in 0..<20 { lens.sayHand(#"{"v":1,"k":"echo","e":\#(i)}"#); lens.sayHand(#"{"v":1,"k":"ptr"}"#); usleep(100_000) }
        let echoes = lens.hands.filter { $0.contains("echo") }, states = lens.hands.filter { $0.contains(#""why":"app""#) }
        XCTAssertGreaterThan(echoes.count, 15); XCTAssertGreaterThanOrEqual(states.count, 1)
        XCTAssertEqual(echoes.count + states.count, lens.hands.count)
        XCTAssertTrue(until(2) { lens.words.contains { $0.hasPrefix("s {\"hand\":1,") } }, "the page opens the channel only when it is told of it")
        XCTAssertFalse(lens.words.contains { $0.contains("echo") })
        lens.say("1"); XCTAssertTrue(until(1) { lens.words.contains { $0.hasPrefix("1 ") } }, "the pictures' own channel still answers")
        let quiet = lens.hands.count; usleep(5_000_000)   // the page says nothing more: after three seconds neither does the phone
        let after = lens.hands.count; XCTAssertLessThan(after - quiet, 5); usleep(1_500_000); XCTAssertEqual(lens.hands.count, after)
    }

    /// The whole road at his own speeds: the real presser and channel, and a lens that takes and answers each picture as late as a road of that size would.
    func testSmoothOnHisRoads() throws {
        let screens = (0..<12).map { madeUp($0, width: 860, height: 1864) }
        var runner = 0.0
        for (kbps, trip) in [(20_000.0, 30.0), (130, 30), (130, 120), (200, 30), (200, 120), (300, 30), (300, 120), (800, 30), (800, 120)] {
            let lily = FakeLily(), lens = FakeLens(), share = ScreenShare(line: lily)
            defer { share.stop(); lens.close() }
            share.ceiling = .infinity
            lens.road = (kbps, trip)
            lily.offer = lens.offer(); lily.answered = { lens.take($0) }
            share.start()
            for _ in 0..<50 where !lens.open { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            XCTAssertTrue(lens.open)
            let t0 = CACurrentMediaTime()
            for i in 0..<540 {   // nine seconds, the first three to settle
                share.take(screens[i / 2 % 12], turn: 0, at: ScreenShare.now())
                let left = t0 + Double(i + 1) / 60 - CACurrentMediaTime(); if left > 0 { usleep(UInt32(left * 1e6)) }
            }
            let end = CACurrentMediaTime(), all = lens.got, got = all.filter { $0.at >= (t0 + 3) * 1000 && $0.at < end * 1000 }
            let fps = Double(got.count) / (end - t0 - 3), late = got.map { $0.at - $0.time }.sorted()
            guard let mid = late.isEmpty ? nil : late[late.count / 2] else { XCTFail("no picture on a road of \(kbps)"); continue }
            print(String(format: "ROAD: %.0f kbps, trip %.0f ms: %.1f pictures a second, %.0f ms late, 95th %.0f, %.0f kbps used, keys %d, largest %d bytes, last word %@", kbps, trip, fps, mid,
                         late[late.count * 95 / 100], Double(got.map(\.bytes).reduce(0, +)) * 8 / 1000 / (end - t0 - 3), all.filter(\.key).count, all.map(\.bytes).max() ?? 0, lens.words.last { $0.hasPrefix("s {") } ?? ""))
            if kbps > 1000 { runner = fps } else {   // against what this machine can do at all, with no road in the way
                XCTAssertGreaterThan(fps, min(24, runner) * (kbps < 200 ? 0.8 : 0.9), "road \(kbps), trip \(trip)")
                XCTAssertLessThan(mid, trip / 2 + 150, "road \(kbps), trip \(trip)")
                // the first picture comes before the road is known; a later key picture may not hold the road for 0.3 s
                XCTAssertLessThan(Double(all.map(\.bytes).max() ?? 0), max(12_500, kbps * 125 * 0.3), "road \(kbps), trip \(trip)")
                if kbps >= 800 { XCTAssertEqual(lens.words.last { $0.hasPrefix("s {") }?.contains("\"pressedPct\":100"), true, "full size on a road of \(kbps), trip \(trip)") }
            }
        }
    }

    func testNothingStaysInsideAPresserThatIsGone() throws {
        let q = DispatchQueue(label: "press"), p = ScreenPress(queue: q), s = screen(0)
        var back = 0, asked = 0
        p.pressed = { _, needsKey in back += 1; if needsKey { asked += 1 } }
        q.suspend()   // nothing it calls back is heard for now
        for _ in 0..<2 { XCTAssertTrue(p.press(try XCTUnwrap(p.scale(s, size: .middle, turn: 0)), time: ScreenShare.now(), key: false, turn: 0)); usleep(20_000) }
        XCTAssertEqual(p.inside, 2)
        let small = try XCTUnwrap(p.scale(s, size: .whole, turn: 0))
        XCTAssertEqual(p.inside, 0, "a new size starts clean")
        XCTAssertTrue(p.press(small, time: ScreenShare.now(), key: true, turn: 0))
        q.resume()
        XCTAssertTrue(until(3) { q.sync { p.inside == 0 } })
        usleep(200_000)
        XCTAssertEqual(q.sync { [back, p.inside] }, [1, 0], "the old presser's pictures count for nothing")
        q.sync {
            XCTAssertTrue(p.press(small, time: ScreenShare.now(), key: false, turn: 0))
            p.back(nil, broken: true, needsKey: false, run: p.run)   // the presser failed on it
            XCTAssertEqual([p.inside, asked], [0, 1], "a presser that failed is dropped and a key picture asked for")
            XCTAssertFalse(p.press(small, time: ScreenShare.now(), key: false, turn: 0))
        }
    }

    func testItStopsWithWordsWhenLilyIsGoneOrMemoryRunsOut() {
        let lost = FakeLily(), away = ScreenShare(line: lost), said = expectation(description: "Lily gone")
        lost.dead = true; away.patience = 500
        away.ended = { XCTAssertTrue($0.contains("could not be reached")); said.fulfill() }
        away.start()
        let lily = FakeLily(), lens = FakeLens(), share = ScreenShare(line: lily), full = expectation(description: "memory")
        defer { away.stop(); share.stop(); lens.close() }
        share.ceiling = 1
        share.ended = { XCTAssertTrue($0.contains("memory")); full.fulfill() }
        lily.offer = lens.offer(); lily.answered = { lens.take($0) }
        share.start()
        wait(for: [said, full], timeout: 15)
    }

    /// The real presser's own bytes, for a real decoder: made-up screens only, never his. With REPLAY_DIR set each run is kept as
    /// <name>.bin, a 4-byte big-endian length and then exactly what goes down the channel, which holds the picture's time.
    func testThePressersPicturesAreKeptForTheReplay() throws {
        let q = DispatchQueue(label: "replay")
        for (name, size, turn, kbps) in [("whole", ScreenSize.whole, 0, 200), ("middle", .middle, 0, 200), ("wide", .wide, 0, 200), ("side", .wide, 1, 200), ("small", .middle, 0, 120)] {
            let p = ScreenPress(queue: q)
            var kept: [ScreenPress.Out] = [], passed = 0
            p.kbps = kbps
            p.pressed = { out, _ in if let out { kept.append(out) } else { passed += 1 } }
            for i in 0..<200 where q.sync(execute: { kept.count }) < 100 {
                let n = q.sync { kept.count }, seen = madeUp(n, turn: turn)
                try q.sync {
                    let small = try XCTUnwrap(p.scale(seen, size: size, turn: turn, shrink: name != "small" ? 1 : n < 50 ? 0.75 : 0.5))   // and one change of size on the way
                    XCTAssertTrue(p.press(small, time: 1000 + Double(i) * 1000 / 30, key: false, turn: turn))
                }
                XCTAssertTrue(until(2) { q.sync { p.inside == 0 } })
            }
            let sizes = kept.map(\.bytes.count), keys = kept.filter(\.key).map(\.bytes.count)
            print("REPLAY: \(name): \(kept.count) pictures, \(sizes.reduce(0, +)) bytes, keys \(keys), largest other \(kept.filter { !$0.key }.map(\.bytes.count).max() ?? 0), passed over \(passed)")
            XCTAssertEqual(kept.count, 100); XCTAssertEqual(kept.first?.key, true); XCTAssertEqual(keys.count, name == "small" ? 2 : 1)
            XCTAssertLessThan(keys.max() ?? 0, 30_000, name)
            guard let dir = ProcessInfo.processInfo.environment["REPLAY_DIR"] else { continue }
            var file = Data()
            for o in kept {
                let d = ScreenPlan.head(time: o.time, key: o.key, turn: o.turn) + o.bytes
                file += withUnsafeBytes(of: UInt32(d.count).bigEndian) { Data($0) } + d
            }
            try file.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".bin"))
        }
    }

    /// iOS ends the extension at about 50 MB. Here Apple's presser is software inside this process; a phone has a chip and a
    /// system process for it, so the two are counted apart. The phone's own peak is told to the lens every second.
    func testWhatItCostsInMemory() throws {
        let screens = (0..<4).map { screen($0) }   // a phone's own screen process holds these
        var top = 0.0
        func step(_ name: String, _ go: () throws -> Void) rethrows -> Double {
            let from = Footprint.now().mb
            top = from
            try go()
            top = max(top, Footprint.now().mb)
            print(String(format: "MEMORY: %@ +%.1f MB at its highest, +%.1f after", name, top - from, Footprint.now().mb - from))
            return top - from
        }
        let lily = FakeLily(), lens = FakeLens(), share = ScreenShare(line: lily), press = ScreenPress(queue: DispatchQueue(label: "press"))
        defer { share.stop(); lens.close() }
        share.ceiling = .infinity
        let road = step("the data channel, both ends,") {
            lily.offer = lens.offer(); lily.answered = { lens.take($0) }
            share.start()
            for _ in 0..<50 where !lens.open { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        }
        XCTAssertTrue(lens.open)
        let scale = try step("cutting and scaling 150 pictures") {
            for i in 0..<150 { autoreleasepool { _ = press.scale(screens[i % 4], size: .wide, turn: 0) }; top = max(top, Footprint.now().mb) }
            XCTAssertNotNil(press.scale(screens[0], size: .wide, turn: 0))
        }
        func pressed(_ n: Int) throws {
            for i in 0..<n {
                let small = try XCTUnwrap(press.scale(screens[i % 4], size: .wide, turn: 0))
                XCTAssertTrue(press.press(small, time: ScreenShare.now(), key: i == 0, turn: 0)); usleep(15_000); top = max(top, Footprint.now().mb)
            }
        }
        _ = try step("the first 150 pressed (Apple's software presser)") { try pressed(150) }
        let later = try step("the next 300 pressed") { try pressed(300) }
        XCTAssertLessThan(road + scale, 40, "ours alone is over the limit")
        XCTAssertLessThan(later, 15, "it grows as it runs")
    }

    private func until(_ s: Double, _ ok: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(s)
        while !ok() { if Date() > end { return false }; usleep(20_000) }
        return true
    }
}

/// Lily's door: hands over one offer, then lets the phone wait.
private final class FakeLily: LilyLine {
    var offer: String?
    var answered: ((String) -> Void)?
    var dead = false   // nobody answers but for the offer
    init() { super.init(address: "https://lily.invalid", key: "k") }
    override func post(_ path: String, _ body: [String: String], done: @escaping (Int?, [String: Any]) -> Void) {
        if path == "/phone/answer", let s = body["sdp"] { DispatchQueue.main.async { self.answered?(s) } }
        if path == "/phone/wait", let o = offer { offer = nil; done(200, ["id": "1", "sdp": o]) } else if path == "/phone/wait", dead { done(nil, [:]) }
    }
}

/// The glasses' end: makes the offer and the channel, answers every picture, as Lily's page does.
private final class FakeLens {
    struct Got { var time: Double; var key: Bool; var bytes: Int; var units: [UInt8]; var at: Double }
    var road: (kbps: Double, trip: Double)?   // a made-up road: each picture waits for the one before it, then half the trip
    private var free = 0.0
    private let clock = DispatchQueue(label: "lens", qos: .userInteractive)
    private let lock = NSLock()
    private var pc: Int32 = -1, dc: Int32 = -1
    private var pictures: [Got] = [], said: [String] = [], isOpen = false, replies = true
    var wantsHand = false
    private var handDc: Int32 = -1, handSaid: [String] = []
    var hands: [String] { locked { handSaid } }
    func sayHand(_ s: String) { rtcSendMessage(handDc, s, -1) }
    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    var got: [Got] { locked { pictures } }
    var words: [String] { locked { said } }
    var open: Bool { locked { isOpen } }
    var answers: Bool { get { locked { replies } } set { locked { replies = newValue } } }

    func offer() -> String? {
        var c = rtcConfiguration()
        pc = rtcCreatePeerConnection(&c)
        rtcSetUserPointer(pc, Unmanaged.passUnretained(self).toOpaque())
        dc = rtcCreateDataChannel(pc, "pictures")
        rtcSetUserPointer(dc, Unmanaged.passUnretained(self).toOpaque())
        rtcSetOpenCallback(dc) { _, p in let me = Unmanaged<FakeLens>.fromOpaque(p!).takeUnretainedValue(); me.locked { me.isOpen = true } }
        rtcSetMessageCallback(dc) { dc, bytes, size, p in
            let me = Unmanaged<FakeLens>.fromOpaque(p!).takeUnretainedValue()
            guard let bytes else { return }
            if size < 0 { let s = String(cString: bytes); return me.locked { me.said.append(s) } }
            let d = Data(bytes: bytes, count: Int(size))
            guard d.count > 14 else { return }
            let time = Double(bitPattern: d.prefix(8).reduce(0) { $0 << 8 | UInt64($1) })
            var units: [UInt8] = []
            for i in 9..<min(d.count - 4, 200) where d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 0 && d[i + 3] == 1 { units.append(d[i + 4] & 31) }
            let now = ScreenShare.now()
            guard let road = me.road else {
                me.locked { me.pictures.append(Got(time: time, key: d[8] & 1 == 1, bytes: d.count, units: units, at: now)) }
                if me.answers { rtcSendMessage(dc, "a \(time)", -1) }
                return
            }
            me.free = max(me.free, now) + Double(d.count) * 8 / road.kbps
            let at = me.free + road.trip / 2
            me.locked { me.pictures.append(Got(time: time, key: d[8] & 1 == 1, bytes: d.count, units: units, at: at)) }
            me.clock.asyncAfter(deadline: .now() + .microseconds(Int((at + road.trip / 2 - now) * 1000)), flags: []) { [weak me] in if let me, me.dc >= 0 { rtcSendMessage(me.dc, "a \(time)", -1) } }
        }
        if wantsHand {   // as the page makes it: nothing waits, nothing older than 200 ms comes
            var i = rtcDataChannelInit()
            i.reliability.unordered = true; i.reliability.unreliable = true; i.reliability.maxPacketLifeTime = 200
            handDc = rtcCreateDataChannelEx(pc, "hand", &i)
            rtcSetUserPointer(handDc, Unmanaged.passUnretained(self).toOpaque())
            rtcSetMessageCallback(handDc) { _, bytes, size, p in
                let me = Unmanaged<FakeLens>.fromOpaque(p!).takeUnretainedValue()
                if let bytes, size < 0 { let s = String(cString: bytes); me.locked { me.handSaid.append(s) } }
            }
        }
        for _ in 0..<100 {   // every address in it, as the page waits for
            var b = [CChar](repeating: 0, count: 16_384)
            if rtcGetLocalDescription(pc, &b, 16_384) > 0, case let s = String(cString: b), s.contains("a=candidate") { usleep(200_000); rtcGetLocalDescription(pc, &b, 16_384); return String(cString: b) }
            usleep(20_000)
        }
        return nil
    }
    func take(_ answer: String) { rtcSetRemoteDescription(pc, answer, "answer") }
    func say(_ s: String) { rtcSendMessage(dc, s, -1) }
    func close() { clock.sync {}; if handDc >= 0 { rtcDeleteDataChannel(handDc) }; if dc >= 0 { rtcDeleteDataChannel(dc) }; if pc >= 0 { rtcDeletePeerConnection(pc) }; dc = -1; pc = -1 }
}
