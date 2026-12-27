import XCTest
@testable import Web4Relay

// Piece 8: the controls engine (PHONE-CONTROLS-AND-ROAD.md §2.2 the map, §2.4 voice, §2.5 typing and undo, §2.6 the
// guard), the frame 14 sink (PIPE.md "Update 21") and Lily's road (§2.7).

final class ControlEngineTests: XCTestCase {
    private var e = ControlEngine()
    private var n: Int64 = 0
    private let space = Keys.press
    private let corner = HidCommand.point(buttons: 0, dx: -4000, dy: -4000, wheel: 0)

    override func setUp() {
        e = ControlEngine()
        n = 0
        e.start(now: 0)
    }

    @discardableResult
    private func take(_ i: ControlInput, at: Int64, age: Int64 = 20, mode: ControlMode? = nil) -> [HidCommand] {
        n += 1
        return e.take(ControlEvent(input: i, at: at, from: "lily:a", n: n, mode: mode), now: at + age).map(\.cmd)
    }

    @discardableResult
    private func say(_ s: String, at: Int64 = 1000) -> [HidCommand] { take(.say(s, confidence: 0.9, isFinal: true), at: at) }

    private func down(_ at: Int64) -> [HidCommand] { take(.drag(.down, dx: 0, dy: 0), at: at) }
    private func move(_ dx: Double, _ dy: Double, _ at: Int64, age: Int64 = 20) -> [HidCommand] { take(.drag(.move, dx: dx, dy: dy), at: at, age: age) }
    private func up(_ at: Int64, age: Int64 = 20) -> [HidCommand] { take(.drag(.up, dx: 0, dy: 0), at: at, age: age) }

    private func flick(_ dx: Double, _ dy: Double, at t: Int64, holdMs: Int64 = 50) -> [HidCommand] {
        down(t) + move(dx, dy, t + 100) + up(t + 100 + holdMs)
    }

    private func pt(_ b: UInt8, _ x: Int16 = 0, _ y: Int16 = 0) -> HidCommand { .point(buttons: b, dx: x, dy: y, wheel: 0) }

    /// pinch, then pinch again and hold and move: the button is down at the end
    private func grab() {
        take(.pinch, at: 1000)
        down(1200)
        move(10, 0, 1500)
    }

    // MARK: the map

    func testSwipesMoveTheHighlightAndAPinchPressesIt() {
        XCTAssertEqual(take(.swipe(.right), at: 1000), [Keys.next])
        XCTAssertEqual(take(.swipe(.left), at: 1100), [Keys.previous])
        XCTAssertEqual(take(.swipe(.up), at: 1200), [Keys.up])
        XCTAssertEqual(take(.swipe(.down), at: 1300), [Keys.down])
        XCTAssertEqual(take(.pinch, at: 1400), [space])
    }

    func testTheLastThingMovedDecidesWhatAPinchPresses() {
        // pinch, hold, move: the pointer follows with the finger up
        XCTAssertEqual(down(1000) + move(3, 0, 1100) + move(10, 5, 1300) + up(1400), [pt(0, 26, 10)])
        XCTAssertEqual(take(.pinch, at: 2000), [pt(1), pt(0)])   // dragged last: a tap under the pointer
        take(.swipe(.right), at: 2500)
        XCTAssertEqual(take(.pinch, at: 3000), [space])          // swiped last: the highlighted item
    }

    func testPinchFlicksAreHomeBackSearchAndUndo() {
        XCTAssertEqual(flick(0, -50, at: 1000), [Keys.home])
        XCTAssertEqual(flick(50, 0, at: 2000), [Keys.back])
        XCTAssertEqual(flick(0, 50, at: 3000), [Keys.search])
        take(.swipe(.right), at: 4000)
        XCTAssertEqual(flick(-50, 0, at: 5000), [Keys.previous])   // the highlight move, reversed
    }

    func testFlickUpThenHoldStillIsTheAppSwitcher() {
        XCTAssertEqual(flick(0, -50, at: 1000, holdMs: 399), [Keys.home])
        XCTAssertEqual(flick(0, -50, at: 2000, holdMs: 400), [Keys.apps])
    }

    func testPinchTwiceHoldTheSecondAndMoveGrabsThenLetsGo() {
        XCTAssertEqual(take(.pinch, at: 1000), [space])   // the first pinch presses at once: no wait is added
        XCTAssertEqual(down(1200), [])
        XCTAssertEqual(move(10, 0, 1500), [pt(1), pt(1, 20, 0)])
        XCTAssertEqual(e.held, 1)
        XCTAssertEqual(move(5, 0, 1540), [pt(1, 10, 0)])
        XCTAssertEqual(up(1600), [pt(0)])
        XCTAssertEqual(e.held, 0)
    }

    func testOnePinchSeenAsSelectAndAsDragIsOnePress() {
        XCTAssertEqual(down(1000) + up(1080), [space])
        XCTAssertEqual(take(.pinch, at: 1100), [])
        XCTAssertEqual(take(.pinch, at: 2000), [space])
        XCTAssertEqual(down(2010) + up(2090), [])
        XCTAssertEqual(take(.pinch, at: 3000), [space])   // a later pinch is his next press
    }

    func testAHeldButtonIsReportedWithinEachSecondAndLetGoWhenTheBandGoesQuiet() {
        grab()   // the last report at 1520
        XCTAssertEqual(e.tick(now: 1600).map(\.cmd), [])
        XCTAssertEqual(e.tick(now: 2220).map(\.cmd), [pt(1)])
        XCTAssertEqual(e.tick(now: 2900).map(\.cmd), [])
        XCTAssertEqual(e.tick(now: 4520).map(\.cmd), [pt(0)])   // 3 s with no drag event
        XCTAssertEqual(e.held, 0)
        XCTAssertEqual(e.tick(now: 5300).map(\.cmd), [])
    }

    func testASessionDropLetsGoAndEndsPhoneModeVisibly() {
        grab()
        XCTAssertEqual(e.stop("The glasses' session ended", now: 1600).map(\.cmd), [pt(0)])
        XCTAssertFalse(e.on)
        XCTAssertEqual(e.note, "The glasses' session ended")
        XCTAssertEqual(take(.pinch, at: 2000), [])
    }

    // MARK: the guard

    func testNothingOlderThanASecondActsAndStaleMotionIsDropped() {
        XCTAssertEqual(take(.pinch, at: 1000, age: 1001), [])
        XCTAssertEqual(take(.pinch, at: 3000, age: 1000), [space])
        down(5000)
        XCTAssertEqual(move(10, 0, 5300, age: 251), [])
        XCTAssertEqual(move(10, 0, 5400, age: 250), [pt(0, 20, 0)])
        XCTAssertEqual(take(.say("home", confidence: 0.9, isFinal: true), at: 6000, age: 1001), [])
    }

    func testARepeatedReplayedOrOldNumberNeverActs() {
        let ev = ControlEvent(input: .pinch, at: 1000, from: "lily:a", n: 7)
        XCTAssertEqual(e.take(ev, now: 1010).map(\.cmd), [space])
        XCTAssertEqual(e.take(ev, now: 1020).map(\.cmd), [])          // the same event again
        var old = ev
        old.n = 6
        old.at = 1500
        XCTAssertEqual(e.take(old, now: 1510).map(\.cmd), [])         // overtaken
        var other = ev
        other.from = "lily:b"
        other.n = 1
        other.at = 2000
        XCTAssertEqual(e.take(other, now: 2010).map(\.cmd), [space])  // another session counts afresh
    }

    func testALateOrRepeatedLetGoStillLetsGo() {
        grab()
        XCTAssertEqual(up(1600, age: 2000), [pt(0)])
        XCTAssertEqual(e.held, 0)
    }

    func testAWrongModeIsDroppedNotGuessed() {
        XCTAssertEqual(take(.pinch, at: 1000, mode: .web), [])
        XCTAssertEqual(take(.pinch, at: 2000, mode: .navigate), [space])
    }

    func testTapSendOnlyHighlightsItAndNoSpokenWordSends() {
        XCTAssertEqual(say("tap Send"), [Keys.find, .type("Send")])
        XCTAssertTrue(e.note.contains("pinch"))
        XCTAssertEqual(say("tap Inbox", at: 2000), [Keys.find, .type("Inbox"), space])
        for w in ["send", "pay", "buy", "confirm", "approve", "delete", "submit", "post", "order", "transfer"] {
            XCTAssertEqual(say(w, at: 3000), [], w)
            XCTAssertFalse(say("tap \(w.capitalized) now", at: 3000).contains { $0.presses }, w)
            XCTAssertFalse(say("go to \(w)", at: 3000).contains { $0.presses }, w)
        }
        XCTAssertFalse(say("tap Place Order", at: 3000).contains { $0.presses })
        XCTAssertFalse(say("tap Payment", at: 3000).contains { $0.presses })
    }

    // MARK: voice, typing and undo

    func testOpenSetsTheModeAndUndoGoesBackToTheAppBefore() {
        XCTAssertEqual(say("open Safari"), [Keys.search, .type("Safari\n")])
        XCTAssertEqual(e.mode, .web)
        XCTAssertEqual(say("open Clash Royale", at: 1100), [Keys.search, .type("Clash Royale\n")])
        XCTAssertEqual(e.mode, .play)
        say("open Notes", at: 1200)
        XCTAssertEqual(e.mode, .navigate)
        XCTAssertEqual(flick(-50, 0, at: 2000), [Keys.search, .type("clash royale\n")])
        XCTAssertEqual(e.mode, .play)
        say("open Notes", at: 3000)
        say("this app is a game", at: 3100)
        XCTAssertEqual(e.mode, .play)
        XCTAssertEqual(e.appModes["notes"], .play)
    }

    func testTypeNeverEndsWithReturnAndScratchThatRemovesExactlyIt() {
        XCTAssertEqual(say("type Hello there."), [.type("Hello there.")])
        XCTAssertEqual(e.note, "Typed 2 words")
        XCTAssertEqual(say("scratch that", at: 1100), Array(repeating: Keys.backspace, count: 12))
        XCTAssertEqual(say("scratch that", at: 1200), [])
        XCTAssertEqual(ControlEngine.typing(String(repeating: "a", count: 250)).count, 2)
        XCTAssertEqual(ControlEngine.typing("it\u{2019}s caf\u{E9}"), [.type("it's caf")])
    }

    func testEveryGestureHasASpokenTwin() {
        XCTAssertEqual(say("home"), [Keys.home])
        XCTAssertEqual(say("back", at: 1010), [Keys.back])
        XCTAssertEqual(say("Switch apps.", at: 1020), [Keys.apps])
        XCTAssertEqual(say("search", at: 1030), [Keys.search])
        XCTAssertEqual(say("next", at: 1040), [Keys.next])
        XCTAssertEqual(say("previous", at: 1050), [Keys.previous])
        XCTAssertEqual(say("Up.", at: 1060), [Keys.up])
        XCTAssertEqual(say("down", at: 1070), [Keys.down])
        XCTAssertEqual(say("undo", at: 1080), [Keys.up])
        XCTAssertEqual(say("keyboard", at: 1090), [Keys.keyboard])
    }

    func testWebWords() {
        say("open Safari")
        XCTAssertEqual(say("go to apple dot com", at: 1100), [Keys.address, .type("apple.com\n")])
        XCTAssertEqual(say("search for red shoes", at: 1200), [Keys.address, .type("red shoes\n")])
        XCTAssertEqual(say("new tab", at: 1300), [Keys.newTab])
        XCTAssertEqual(say("close tab", at: 1400), [Keys.closeTab])
        XCTAssertEqual(say("reload", at: 1500), [Keys.reload])
        XCTAssertEqual(say("find price", at: 1600), [Keys.findInPage, .type("price")])
        XCTAssertEqual(say("page down", at: 1700), [Keys.pageDown])
        XCTAssertEqual(say("page up", at: 1800), [Keys.pageUp])
        XCTAssertEqual(say("top", at: 1900), [Keys.top])
        XCTAssertEqual(say("bottom", at: 2000), [Keys.bottom])
        XCTAssertEqual(say("go to Settings", at: 2100), [Keys.find, .type("Settings"), space])
        XCTAssertFalse([Keys.pageDown, Keys.pageUp].contains(space))   // never Space: it is Activate
    }

    func testOnlyTheClosedListActsUnlessTheClutchIsHeld() {
        XCTAssertEqual(take(.say("home", confidence: 0.3, isFinal: true), at: 1000), [])
        XCTAssertEqual(take(.say("home", confidence: 0.9, isFinal: false), at: 1000), [])
        XCTAssertEqual(say("I think we should go home now", at: 1100), [])
        down(2000)
        XCTAssertEqual(say("See you at six", at: 2100), [.type("See you at six")])
        XCTAssertEqual(up(2200), [])   // letting go after speaking presses nothing
    }

    func testLilyGetsAnythingAfterHerName() {
        XCTAssertEqual(say("Lily, what's on today?"), [])
        XCTAssertEqual(e.lily, ["what's on today?"])
    }

    // MARK: Play

    private func clashWithTwoSpots() {
        say("open Clash Royale")
        XCTAssertEqual(take(.aim(x: 0.5, y: 0.9), at: 1100), [corner, pt(0, 195, 760)])
        say("name this two", at: 1200)
        XCTAssertEqual(take(.aim(x: 0.25, y: 0.5), at: 1300), [pt(0, -97, -338)])
        say("name this left bridge", at: 1400)
    }

    func testPlayPressesOnlyInAnArmedMatchAndEveryPlayStartsInTheCorner() {
        clashWithTwoSpots()
        XCTAssertEqual(say("two left bridge", at: 1500), [corner, pt(0, 98, 422)])   // not armed: the pointer only goes there
        XCTAssertTrue(e.note.contains("battle"))
        say("battle", at: 1600)
        XCTAssertEqual(say("two left bridge", at: 1700),
                       [corner, pt(0, 195, 760), pt(1), pt(0), corner, pt(0, 98, 422), pt(1), pt(0)])
        XCTAssertEqual(say("two", at: 1800), [corner, pt(0, 195, 760), pt(1), pt(0)])
        say("home", at: 1900)   // leaving the app disarms
        say("open Clash Royale", at: 2000)
        XCTAssertEqual(say("two", at: 2100), [corner, pt(0, 195, 760)])
        XCTAssertNil(e.spots["notes"])
        XCTAssertEqual(e.spots["clash royale"]?["2"], Pt(x: 195, y: 760))
    }

    func testAMatchDisarmsAfterSixMinutesAndOnStop() {
        e.tuning.idleOffMs = .max
        say("open Clash Royale")
        say("battle", at: 1100)
        XCTAssertNotNil(e.armedUntil)
        _ = e.tick(now: 361_119)
        XCTAssertNotNil(e.armedUntil)
        _ = e.tick(now: 361_120)
        XCTAssertNil(e.armedUntil)
        say("battle", at: 362_000)
        say("stop", at: 362_100)
        XCTAssertNil(e.armedUntil)
    }

    func testPlaySwipesStepCardsAndSpotsBridgesFirst() {
        clashWithTwoSpots()
        take(.aim(x: 0.9, y: 0.1), at: 1450)
        say("name this king", at: 1460)
        XCTAssertEqual(take(.swipe(.right), at: 1500), [corner, pt(0, 195, 760)])   // card 2, not armed: no tap
        XCTAssertEqual(take(.swipe(.down), at: 1600), [corner, pt(0, 98, 422)])     // the bridge first
        XCTAssertEqual(take(.swipe(.down), at: 1700), [corner, pt(0, 351, 84)])
        XCTAssertEqual(take(.pinch, at: 1800), [pt(1), pt(0)])                        // his own pinch drops the card
    }

    func testCalibrateWalksTheSpotsAndAPinchKeepsTheNudgedOne() {
        clashWithTwoSpots()
        XCTAssertEqual(say("calibrate", at: 1500), [corner, pt(0, 195, 760)])
        down(1600)
        XCTAssertEqual(move(6, 0, 1900), [pt(0, 12, 0)])
        up(2000)
        XCTAssertEqual(take(.pinch, at: 2100), [corner, pt(0, 98, 422)])   // kept, and on to the next
        XCTAssertEqual(e.spots["clash royale"]?["2"], Pt(x: 207, y: 760))
        XCTAssertEqual(take(.pinch, at: 2200), [])
        XCTAssertEqual(e.note, "Calibrated")
    }

    func testPhoneOffAndHandsDownThreeMinutesEndIt() {
        XCTAssertEqual(say("phone off"), [])
        XCTAssertFalse(e.on)
        e.start(now: 5000)
        XCTAssertTrue(e.on)
        _ = e.tick(now: 184_999)
        XCTAssertTrue(e.on)
        _ = e.tick(now: 185_000)
        XCTAssertFalse(e.on)
    }
}

final class HidSinkTests: XCTestCase {
    private var seq: UInt16 = 0
    private func next() -> UInt16 { seq &+= 1; return seq }
    private func out(_ c: HidCommand, _ at: Int64) -> HidOut { HidOut(cmd: c, at: at) }

    func testFrameFourteenIsTheHeaderKindAgeThenTheFieldsBigEndian() {
        var s = HidSink()
        s.push([out(Keys.home, 1000)], now: 1000)
        XCTAssertEqual(s.pump(now: 1005, linkUp: true, nextSeq: next).map { [UInt8]($0.bytes) },
                       [[0xFF, 14, 0, 1, 1, 0, 5, 0x0C, 0, 0x00, 0x40]])
        XCTAssertEqual(HidCommand.point(buttons: 1, dx: -2, dy: 300, wheel: -1).payload(age: 70).map { [UInt8]($0) },
                       [3, 0, 70, 1, 0xFF, 0xFE, 0x01, 0x2C, 0xFF])
        XCTAssertEqual(HidCommand.type("Hi\n").payload(age: 0).map { [UInt8]($0) }, [2, 0, 0, 0x48, 0x69, 0x0A])
        XCTAssertEqual(Keys.previous.payload(age: 0).map { [UInt8]($0) }, [1, 0, 0, 7, 0x02, 0, 0x2B])
        XCTAssertEqual(Keys.home.payload(age: 70_000).map { [UInt8]($0.prefix(3)) }, [1, 0xFF, 0xFF])   // stops, never wraps
        XCTAssertNil(HidCommand.type("").payload(age: 0))
        XCTAssertNil(HidCommand.type(String(repeating: "a", count: 201)).payload(age: 0))
        XCTAssertNil(HidCommand.type("\u{E9}").payload(age: 0))
        XCTAssertNil(HidCommand.key(page: 7, mods: 0, usage: 0x66).payload(age: 0))
        XCTAssertNil(HidCommand.key(page: 0x0C, mods: 2, usage: 0x40).payload(age: 0))
        XCTAssertTrue(Keys.press.presses && HidCommand.type("x\n").presses && HidCommand.point(buttons: 1, dx: 0, dy: 0, wheel: 0).presses)
        XCTAssertFalse(Keys.next.presses || Keys.home.presses || HidCommand.type("x").presses)
    }

    func testNothingOverASecondNoStaleMotionAndAPressGoesWithin300msOrNever() {
        var s = HidSink()
        s.push([out(Keys.home, 0)], now: 0)
        XCTAssertTrue(s.pump(now: 1001, linkUp: true, nextSeq: next).isEmpty)
        s.push([out(.point(buttons: 0, dx: 5, dy: 0, wheel: 0), 1000)], now: 1000)
        XCTAssertTrue(s.pump(now: 1251, linkUp: true, nextSeq: next).isEmpty)
        s.push(Array(repeating: out(Keys.next, 2000), count: 8), now: 2000)
        XCTAssertEqual(s.pump(now: 2000, linkUp: true, nextSeq: next).count, 8)
        s.push([out(Keys.press, 2000)], now: 2000)
        XCTAssertTrue(s.pump(now: 2100, linkUp: true, nextSeq: next).isEmpty)   // the watch is full
        XCTAssertTrue(s.answer(seq: seq, code: 0, now: 2350))
        XCTAssertTrue(s.pump(now: 2350, linkUp: true, nextSeq: next).isEmpty)   // 350 ms: cancelled, never late
        XCTAssertEqual(s.note, "Not sent: pinch again")
        XCTAssertTrue(s.waiting.isEmpty)
    }

    func testAPressIsNeverSentTwiceAndARefusalMeansNotAvailable() {
        var s = HidSink()
        s.push([out(Keys.press, 1000)], now: 1000)
        XCTAssertEqual(s.pump(now: 1000, linkUp: true, nextSeq: next).count, 1)
        XCTAssertTrue(s.answer(seq: 1, code: 4, now: 1010))
        XCTAssertTrue(s.pump(now: 1010, linkUp: true, nextSeq: next).isEmpty)
        s.push([out(Keys.next, 1100)], now: 1100)
        XCTAssertEqual(s.pump(now: 1100, linkUp: true, nextSeq: next).map(\.seq), [2])
        XCTAssertTrue(s.answer(seq: 2, code: 4, now: 1110))
        let again = s.pump(now: 1110, linkUp: true, nextSeq: next)   // a full watch: sent again under a new seq
        XCTAssertEqual(again.map(\.seq), [3])
        XCTAssertEqual(again.first?.payload.first, 1)
        XCTAssertTrue(s.answer(seq: 3, code: 1, now: 1120))
        XCTAssertTrue(s.unavailable)
        XCTAssertTrue(s.pump(now: 1120, linkUp: true, nextSeq: next).isEmpty)   // a refusal is never sent again
        XCTAssertFalse(s.answer(seq: 99, code: 0, now: 1130))   // a SYNC's ACK is not ours
    }

    func testNothingIsWrittenWithoutTheLink() {
        var s = HidSink()
        s.push([out(Keys.home, 1000)], now: 1000)
        XCTAssertTrue(s.pump(now: 1000, linkUp: false, nextSeq: next).isEmpty)
        XCTAssertTrue(s.waiting.isEmpty)
        XCTAssertTrue(s.pump(now: 1001, linkUp: true, nextSeq: next).isEmpty)   // and not later either
    }

    func testTheWatchSendsNoHidAndTheRouterIgnoresIt() {
        XCTAssertEqual(PipeRouter().receive(Frame(stream: 0xFF, type: .hid, seq: 1, payload: Data([1, 0, 0])).bytes), [])
    }
}

final class LilyRoadTests: XCTestCase {
    private func j(_ s: String) -> Data { Data(s.utf8) }

    func testHerEventsBecomeTheEnginesAndAnOldSessionIsRefused() {
        var r = LilyRoad()
        XCTAssertEqual(r.event(j(#"{"v":1,"sid":"k3f9","s":4182,"t":83341123,"k":"press","m":"nav","road":"page"}"#), now: 5000),
                       ControlEvent(input: .pinch, at: 5000, from: "lily:k3f9", n: 4182, mode: .navigate))
        let b = r.event(j(#"{"v":1,"sid":"k3f9","s":4183,"t":83341223,"k":"nav","d":"right","m":"nav"}"#), now: 5150)
        XCTAssertEqual(b?.input, .swipe(.right))
        XCTAssertEqual(b?.at, 5100)   // 50 ms above the fastest gap seen
        XCTAssertEqual(r.event(j(#"{"v":1,"sid":"k3f9","s":4184,"t":83341300,"k":"aim","x":0.5,"y":0.25}"#), now: 5200)?.input,
                       .aim(x: 0.5, y: 0.25))
        XCTAssertEqual(r.event(j(#"{"v":1,"sid":"k3f9","s":4185,"t":83341400,"k":"grab","ph":"move","dx":3,"dy":-2}"#), now: 5300)?.input,
                       .drag(.move, dx: 3, dy: -2))
        XCTAssertEqual(r.event(j(#"{"v":1,"sid":"k3f9","s":4186,"t":83341500,"k":"sys","a":"apps"}"#), now: 5400)?.input,
                       .say("switch apps", confidence: 1, isFinal: true))
        XCTAssertEqual(r.event(j(#"{"v":1,"sid":"z1","s":1,"t":9,"k":"press"}"#), now: 6000)?.from, "lily:z1")
        XCTAssertNil(r.event(j(#"{"v":1,"sid":"k3f9","s":4187,"t":83341600,"k":"press"}"#), now: 6100))   // an old session
        XCTAssertNil(r.event(j("{}"), now: 6200))
        XCTAssertNil(r.event(j(#"{"v":2,"sid":"z1","s":2,"t":10,"k":"press"}"#), now: 6200))
        XCTAssertNil(r.event(j(#"{"v":1,"sid":"z1","s":3,"t":11,"k":"type","text":"x"}"#), now: 6200))
        XCTAssertNil(r.event(j("not json"), now: 6200))
    }
}
