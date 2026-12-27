import CRtc
import CoreVideo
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
        r.sent(1, at: 0); r.got(1, at: 40)          // the best trip: 40 ms
        for t in 0..<4 { r.sent(Double(10 + t), at: Double(100 + t * 33)) }
        XCTAssertTrue(r.clear(at: 230))             // 130 ms out: under 40 + 100
        XCTAssertFalse(r.clear(at: 245))            // nothing more until the lens answers
        r.got(12, at: 250)                          // an answer settles the ones before it
        XCTAssertEqual(r.out.map(\.time), [13])
        XCTAssertTrue(r.clear(at: 260))
        r.got(555, at: 261); XCTAssertEqual(r.out.count, 1)   // an unknown one changes nothing
    }

    func testBitsFallWhenPicturesAreHeldAndComeBack() {
        var r = RoadMeter()
        for _ in 0..<10 { for i in 0..<10 { r.sent(Double(i), at: 0) }; for _ in 0..<10 { r.hold() }; _ = r.second() }
        XCTAssertEqual(r.kbps, 300)
        for _ in 0..<30 { for i in 0..<20 { r.sent(Double(i), at: 0) }; _ = r.second() }
        XCTAssertEqual(r.kbps, 600)
        XCTAssertEqual(r.second(), 600)   // a quiet second proves nothing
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

    func testTheBarsAreReallyCutOff() throws {
        let p = ScreenPress()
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
        lily.offer = lens.offer(); XCTAssertNotNil(lily.offer)
        let answered = expectation(description: "answered"); lily.answered = { lens.take($0); answered.fulfill() }
        share.start()
        wait(for: [answered], timeout: 5)
        XCTAssertTrue(until(5) { lens.open }, "no road")
        let screens = (0..<4).map { screen($0) }
        func move(_ seconds: Double, each: (Int) -> Void = { _ in }) {
            let t0 = CACurrentMediaTime()
            for i in 0..<Int(seconds * 60) {   // as a 60-a-second phone hands them over
                share.take(screens[i % 4], turn: 0, at: ScreenShare.now()); each(i)
                let left = t0 + Double(i + 1) / 60 - CACurrentMediaTime(); if left > 0 { usleep(UInt32(left * 1e6)) }
            }
        }
        move(4)
        let got = lens.got
        print("SCREEN: \(got.count) pictures in 4 s, \(got.map(\.bytes).reduce(0, +) / 500) kbps, first \(got.first?.bytes ?? 0) bytes")
        XCTAssertGreaterThan(got.count, 40)
        XCTAssertLessThan(got.count, 130)
        let first = try XCTUnwrap(got.first)
        XCTAssertTrue(first.key); XCTAssertEqual(first.units.prefix(2), [7, 8]); XCTAssertTrue(first.units.contains(5))
        XCTAssertEqual(got.filter(\.key).count, 1, "key pictures come only when asked for")
        XCTAssertEqual(got.map(\.time), got.map(\.time).sorted())

        lens.say("key"); move(0.5)
        XCTAssertEqual(lens.got.filter(\.key).count, 2)
        lens.say("size whole"); move(0.5)
        XCTAssertEqual(lens.got.filter(\.key).count, 3, "a new size starts with a key picture")

        usleep(1_000_000); let still = lens.got.count; usleep(3_000_000)   // the same screen: only the slow keep-alive
        let rested = lens.got.count - still
        XCTAssertTrue((1...2).contains(rested), "\(rested) pictures in 3 s of rest")

        lens.answers = false; let held = lens.got.count; move(2)   // a road that stops answering
        XCTAssertLessThan(lens.got.count - held, 20, "pictures were queued")

        print("SCREEN: the lens was told:", lens.words.filter { $0.hasPrefix("s {") }.joined(separator: " "))
        XCTAssertTrue(lens.words.contains { $0.hasPrefix("s {") && $0.contains("memPeakMb") })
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
        let lily = FakeLily(), lens = FakeLens(), share = ScreenShare(line: lily), press = ScreenPress()
        defer { share.stop(); lens.close() }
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
    init() { super.init(address: "https://lily.invalid", key: "k") }
    override func post(_ path: String, _ body: [String: String], done: @escaping (Int?, [String: Any]) -> Void) {
        if path == "/phone/answer", let s = body["sdp"] { DispatchQueue.main.async { self.answered?(s) } }
        if path == "/phone/wait", let o = offer { offer = nil; done(200, ["id": "1", "sdp": o]) }
    }
}

/// The glasses' end: makes the offer and the channel, answers every picture, as Lily's page does.
private final class FakeLens {
    struct Got { var time: Double; var key: Bool; var bytes: Int; var units: [UInt8] }
    private let lock = NSLock()
    private var pc: Int32 = -1, dc: Int32 = -1
    private var pictures: [Got] = [], said: [String] = [], isOpen = false, replies = true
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
            me.locked { me.pictures.append(Got(time: time, key: d[8] & 1 == 1, bytes: d.count, units: units)) }
            if me.answers { rtcSendMessage(dc, "a \(time)", -1) }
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
    func close() { if dc >= 0 { rtcDeleteDataChannel(dc) }; if pc >= 0 { rtcDeletePeerConnection(pc) }; dc = -1; pc = -1 }
}
