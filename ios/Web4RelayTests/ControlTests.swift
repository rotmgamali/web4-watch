import CryptoKit
import XCTest
@testable import Web4Relay

// Phone control: the engine (what his hand and words do), the frame 14 sink (PIPE.md "Update 21"), the page's lines and the
// host that joins them. "Must" and "should" number the findings of the second read of piece 8.

private func pt(_ b: UInt8, _ x: Int16 = 0, _ y: Int16 = 0, _ w: Int8 = 0) -> HidCommand { .point(buttons: b, dx: x, dy: y, wheel: w) }
private let corner = pt(0, -4000, -4000)

final class ControlEngineTests: XCTestCase {
    private var e = ControlEngine()
    private var n: Int64 = 0
    private var hand = (x: 0.0, y: 0.0)   // his hand's totals, as the page keeps them

    override func setUp() {
        e = ControlEngine()
        n = 0
        hand = (0, 0)
        e.start(now: 0)
    }

    @discardableResult
    private func take(_ i: ControlInput, at: Int64, age: Int64 = 20, mode: ControlMode? = nil) -> [HidCommand] {
        n += 1
        switch i {
        case .point(let x, let y), .press(_, let x, let y, _), .grab(_, _, let x, let y): hand = (x, y)
        default: break
        }
        return e.take(ControlEvent(input: i, at: at, n: n, mode: mode), now: at + age).map(\.cmd)
    }

    /// His pinch, 80 ms long, let go at `at`.
    @discardableResult
    private func pinch(_ at: Int64, from: Int64? = nil, _ x: Double? = nil, _ y: Double? = nil, saw: NextPinch? = nil, age: Int64 = 20) -> [HidCommand] {
        take(.press(began: from ?? at - 80, x: x ?? hand.x, y: y ?? hand.y, saw: saw ?? e.next), at: at, age: age)
    }

    @discardableResult
    private func say(_ s: String, at: Int64 = 1000) -> [HidCommand] { take(.say(s), at: at) }

    @discardableResult
    private func grab(_ p: GrabPhase, _ x: Double, _ y: Double, _ at: Int64, id: Int64 = 1, age: Int64 = 20) -> [HidCommand] {
        take(.grab(p, id: id, x: x, y: y), at: at, age: age)
    }

    /// The watch took every frame of the last event.
    private func landed(_ got: Got = .done, at: Int64) { e.finished(n, got, now: at) }

    private func typing() { e.tuning.typing = true }

    // MARK: the map

    func testSwipesMoveTheHighlightAndAPinchPressesIt() {
        XCTAssertEqual(take(.swipe(.right), at: 1000), [Keys.next])
        XCTAssertEqual(take(.swipe(.left), at: 1100), [Keys.previous])
        XCTAssertEqual(take(.swipe(.up), at: 1200), [Keys.up])
        XCTAssertEqual(take(.swipe(.down), at: 1300), [Keys.down])
        XCTAssertEqual(e.next, .select)
        XCTAssertEqual(pinch(1400), [Keys.press])
        XCTAssertNil(e.refusal)
    }

    func testTheThrowsAreHomeBackSearchAndUndo() {
        XCTAssertEqual(take(.system(.home), at: 1000), [Keys.home])
        XCTAssertEqual(take(.system(.back), at: 2000), [Keys.back])
        XCTAssertEqual(take(.system(.search), at: 3000), [Keys.search])
        take(.swipe(.right), at: 4000)
        XCTAssertEqual(take(.system(.undo), at: 5000), [Keys.previous])   // the highlight move, reversed
    }

    func testThePointerFollowsHisTotalsAndALostOneLosesNothing() {
        XCTAssertEqual(take(.point(x: 5, y: 2), at: 1000), [pt(0, 10, 4)])
        XCTAssertEqual(e.next, .tap)
        n += 1   // one that never came
        XCTAssertEqual(take(.point(x: 12, y: 2.4), at: 1100), [pt(0, 14, 1)])
        XCTAssertEqual(take(.point(x: 12, y: 2.5), at: 1130), [])          // under a unit: kept for the next
        XCTAssertEqual(take(.point(x: 12, y: 3), at: 1160), [pt(0, 0, 1)])
        XCTAssertEqual(take(.point(x: 50, y: 3), at: 1200, age: 251), [])  // stale: dropped, and the next one carries it
        XCTAssertEqual(take(.point(x: 60, y: 3), at: 1500), [pt(0, 96, 0)])
        e.lost(pt(0, 96, 0))                                               // the watch did not take it
        XCTAssertEqual(pinch(1600), [pt(0, 96, 0), pt(1), pt(0)])          // so the tap goes there first
    }

    func testTurningTheWristScrollsAndKeepsTheRest() {
        XCTAssertEqual(take(.roll(90), at: 1000), [pt(0, 0, 0, -2)])
        XCTAssertEqual(take(.roll(110), at: 1100), [])
        XCTAssertEqual(take(.roll(120), at: 1200), [pt(0, 0, 0, -1)])
        XCTAssertEqual(take(.roll(40), at: 1300), [pt(0, 0, 0, 2)])
        XCTAssertEqual(e.next, .select)
    }

    // MARK: must 4 and the grab

    func testMust4AGrabIsAFingerDownWhereThePointerWasAndNeverAPressFirst() {
        take(.swipe(.right), at: 900)
        take(.point(x: 5, y: 0), at: 1000)
        XCTAssertEqual(grab(.down, 6, 0, 1100), [pt(0, 2, 0), pt(1)])   // there first, then down
        XCTAssertEqual(e.held, 1)
        XCTAssertEqual(grab(.move, 6, 10, 1140), [pt(1, 0, 20)])
        XCTAssertEqual(grab(.up, 6, 12, 1180), [pt(1, 0, 4), pt(0)])
        XCTAssertEqual(e.held, 0)
        XCTAssertEqual(pinch(1190, from: 1000), [])                     // the same pinch as a press: nothing
        XCTAssertEqual(e.refusal, .refused)
        XCTAssertEqual(pinch(1400), [pt(1), pt(0)])
    }

    func testMust2AGrabWhoseFingerNeverWentDownNeverPresses() {
        XCTAssertEqual(grab(.down, 0, 0, 1000, age: 251), [])
        XCTAssertEqual(e.refusal, .late)
        XCTAssertEqual(grab(.move, 5, 0, 1300), [])
        XCTAssertEqual(grab(.move, 9, 0, 1340), [])
        XCTAssertEqual(grab(.up, 9, 0, 1380), [])
        XCTAssertEqual(e.held, 0)
        XCTAssertEqual(take(.point(x: 9, y: 0), at: 1500), [pt(0, 18, 0)])
    }

    func testShould3ALateOrRepeatedDownLeavesTheLiveGrabAlone() {
        grab(.down, 0, 0, 1000)
        let again = ControlEvent(input: .grab(.down, id: 1, x: 0, y: 0), at: 1000, n: n)
        XCTAssertEqual(e.take(again, now: 1100).map(\.cmd), [])
        XCTAssertEqual(grab(.move, 5, 0, 1140), [pt(1, 10, 0)])
        XCTAssertEqual(grab(.down, 5, 0, 1150, id: 2, age: 300), [])   // late: it changes nothing
        XCTAssertEqual(grab(.move, 6, 0, 1460), [pt(1, 2, 0)])
        XCTAssertEqual(grab(.down, 6, 0, 1500, id: 3), [pt(0), pt(1)])  // a fresh one: the old let-go was lost
        XCTAssertEqual(grab(.up, 6, 0, 1510, id: 1), [])                // which now comes, and is not this grab's
        XCTAssertEqual(e.held, 1)
    }

    func testALetGoAlwaysLetsGoHoweverLateRepeatedOrOvertaken() {
        grab(.down, 0, 0, 1000)
        let up = ControlEvent(input: .grab(.up, id: 1, x: 50, y: 0), at: 1100, n: 2, mode: .web)
        n = 5
        grab(.move, 3, 0, 1140)
        XCTAssertEqual(e.take(up, now: 9000).map(\.cmd), [pt(0)])
        XCTAssertEqual(e.take(up, now: 9040).map(\.cmd), [])
        grab(.down, 0, 0, 10_000, id: 2)
        XCTAssertEqual(take(.grab(.up, id: 2, x: .nan, y: .nan), at: 10_100), [pt(0)])
    }

    func testAHeldGrabIsReportedAndLetGoWhenHisHandGoesQuiet() {
        grab(.down, 0, 0, 980)
        XCTAssertEqual(e.tick(now: 1499).map(\.cmd), [])
        grab(.move, 0, 0, 1480)   // at rest: still there
        XCTAssertEqual(e.tick(now: 1500).map(\.cmd), [pt(1)])
        XCTAssertEqual(e.tick(now: 2000).map(\.cmd), [pt(1)])
        XCTAssertEqual(e.tick(now: 2499).map(\.cmd), [])
        XCTAssertEqual(e.tick(now: 2500).map(\.cmd), [pt(0)])
        XCTAssertEqual(e.held, 0)
        XCTAssertTrue(e.note.contains("quiet"))
        XCTAssertEqual(grab(.move, 9, 0, 2600), [])
    }

    func testMust3AndShould1AHoldNotReportedFor1200msIsLetGoAndNeverPressedAgain() {
        XCTAssertEqual(e.tuning.holdGoneMs, 1200)
        let ends: [() -> [HidCommand]] = [{ self.grab(.move, 5, 0, 2300) }, { self.grab(.up, 0, 0, 2300) }, { self.e.tick(now: 2301).map(\.cmd) },
                                          { self.pinch(2300, from: 1000) }]   // the grab's own pinch
        for last in ends {
            setUp()
            grab(.down, 0, 0, 1080)   // reported at 1,100, then the app was asleep
            let out = last()
            XCTAssertEqual(out, [pt(0)])
            XCTAssertEqual(e.held, 0)
            XCTAssertEqual(grab(.move, 6, 0, 2400), [])
        }
    }

    func testWhenTheWatchHasLetGoSoHasTheEngine() {
        grab(.down, 0, 0, 1000)
        XCTAssertEqual(e.dropHold(now: 1100).map(\.cmd), [pt(0)])
        XCTAssertEqual(e.dropHold(now: 1110).map(\.cmd), [])
        XCTAssertEqual(grab(.move, 5, 0, 1140), [])
    }

    func testASessionEndLetsGoVisibly() {
        grab(.down, 0, 0, 1000)
        XCTAssertEqual(e.stop("The road broke", now: 1100).map(\.cmd), [pt(0)])
        XCTAssertFalse(e.on)
        XCTAssertEqual(e.note, "The road broke")
        XCTAssertEqual(pinch(2000), [])
        XCTAssertEqual(e.refusal, .off)
    }

    // MARK: the guard

    func testMust6And7TheGuardOfEveryEvent() {
        XCTAssertEqual(pinch(1000, age: 1001), []); XCTAssertEqual(e.refusal, .late)
        XCTAssertEqual(e.note, "Late: dropped")
        XCTAssertEqual(pinch(3000, age: 1000), [Keys.press])
        XCTAssertEqual(take(.swipe(.right), at: 5000, age: -51), []); XCTAssertEqual(e.refusal, .refused)   // from the future: no clock to trust
        XCTAssertEqual(take(.swipe(.right), at: 5000, age: -50), [Keys.next])
        XCTAssertEqual(take(.swipe(.right), at: 6000, mode: .web), []); XCTAssertEqual(e.refusal, .mode)
        XCTAssertEqual(take(.swipe(.right), at: 6100, mode: .navigate), [Keys.next])
        let again = ControlEvent(input: .swipe(.right), at: 6200, n: n)
        XCTAssertEqual(e.take(again, now: 6210).map(\.cmd), []); XCTAssertEqual(e.refusal, .late)
        n += 5
        take(.swipe(.left), at: 6300)
        XCTAssertEqual(e.take(ControlEvent(input: .swipe(.right), at: 6290, n: n - 1), now: 6330).map(\.cmd), [])   // overtaken
    }

    func testMust7OnePinchIsOnePressAndItMustBeginAfterTheLast() {
        XCTAssertEqual(pinch(1000), [Keys.press])
        XCTAssertEqual(pinch(1010, from: 990), []); XCTAssertEqual(e.refusal, .refused)
        XCTAssertEqual(pinch(1300, from: 1200), [Keys.press])
        XCTAssertEqual(pinch(2000, from: 2100), [])   // begun after it ended: nonsense
        setUp()
        e.start(now: 5000)
        XCTAssertEqual(pinch(5100, from: 4990), [])   // the pinch that started the session
    }

    func testAPinchDoesOnlyWhatTheStripSaid() {
        take(.point(x: 5, y: 0), at: 1000)
        XCTAssertEqual(pinch(1200, 5, 0, saw: .select), []); XCTAssertEqual(e.refusal, .mode)   // his swipe was lost
        XCTAssertEqual(pinch(1400, 5, 0, saw: .tap), [pt(1), pt(0)])
        take(.swipe(.right), at: 1500)
        XCTAssertEqual(pinch(1700, 5, 0, saw: .select), [Keys.press])
        XCTAssertEqual(pinch(1900, 9, 0, saw: .tap), [pt(0, 8, 0), pt(1), pt(0)])   // his move was lost: it comes with the pinch, first
        take(.swipe(.right), at: 2000)
        XCTAssertEqual(pinch(2200, 12, 0, saw: .select), [pt(0, 6, 0)]); XCTAssertEqual(e.refusal, .mode)   // the pointer goes there, and nothing is pressed
        XCTAssertEqual(e.next, .tap)
        XCTAssertEqual(pinch(2400, 12, 0, saw: .enter), []); XCTAssertEqual(e.refusal, .mode)
    }

    func testTwoNumberLinesAStepThatOvertakesAPinchDoesNotKillItNorTheOtherWayRound() {
        func ev(_ i: ControlInput, _ at: Int64, _ n: Int64) -> [HidCommand] { e.take(ControlEvent(input: i, at: at, n: n), now: 1100).map(\.cmd) }
        XCTAssertEqual(ev(.point(x: 5, y: 0), 1000, 1), [pt(0, 10, 0)])
        XCTAssertEqual(ev(.point(x: 9, y: 0), 1060, 3), [pt(0, 8, 0)])
        XCTAssertEqual(ev(.press(began: 1000, x: 5, y: 0, saw: .tap), 1040, 2), [pt(0, -8, 0), pt(1), pt(0)])   // back to where he aimed, then the tap
        XCTAssertEqual(ev(.point(x: 7, y: 0), 1050, 2), [])                // a step older than the last one
        XCTAssertEqual(ev(.swipe(.right), 1090, 6), [Keys.next])
        XCTAssertEqual(ev(.point(x: 11, y: 0), 1080, 5), [pt(0, 12, 0)])   // made before the swipe: the pointer goes there, the swipe stays the last thing he did
        XCTAssertEqual(e.next, .select)
        XCTAssertEqual(ev(.swipe(.left), 1085, 4), [])
        XCTAssertEqual(ev(.grab(.up, id: 1, x: 11, y: 0), 1095, 8), [])    // the let-go was faster than its own down
        XCTAssertEqual(ev(.grab(.down, id: 1, x: 11, y: 0), 1092, 9), [])
        XCTAssertEqual(e.held, 0); XCTAssertEqual(e.refusal, .refused)
        XCTAssertEqual(ev(.grab(.down, id: 2, x: 11, y: 0), 1096, 10), [pt(1)])
    }

    /// Any stream: an event that is late, repeated, overtaken, from the future or the wrong mode never presses, and after an
    /// end nothing is held.
    func testAnyStreamOfBadEventsNeverPressesAndAnEndLetsGo() {
        var x: UInt64 = 42
        func roll(_ below: Int) -> Int { x = x &* 6364136223846793005 &+ 1442695040888963407; return Int((x >> 33) % UInt64(below)) }
        for _ in 0..<300 {
            setUp()
            e.tuning.typing = true
            var now: Int64 = 1000, acts: Int64 = 0, steps: Int64 = 0
            for _ in 0..<40 {
                now += Int64(roll(400))
                let d = { Double(roll(100) - 50) }, id = Int64(1 + roll(2))
                let inputs: [ControlInput] = [.press(began: now - 220, x: d(), y: d(), saw: .tap), .grab(.down, id: id, x: d(), y: d()),
                                              .grab(.move, id: id, x: d(), y: d()), .grab(.up, id: id, x: d(), y: d()), .point(x: d(), y: d()),
                                              .swipe(.right), .say("open Notes"), .roll(d() * 9), .system(.back)]
                n += 1
                var ev = ControlEvent(input: inputs[roll(inputs.count)], at: now - Int64(roll(200)), n: n)
                let bad = roll(9)
                switch bad {
                case 0: ev.at = now - 1001 - Int64(roll(5000))
                case 1: ev.n = max(0, (ev.input.moving ? steps : acts) - Int64(roll(3))); n -= 1   // each has its own line
                case 2: ev.at = now + 51 + Int64(roll(5000))
                case 3: ev.mode = .web
                default: break
                }
                if bad != 1 { if ev.input.moving { steps = n } else if case .grab = ev.input {} else { acts = n } }   // a let-go of another grab does not count
                let was = e.held, out = e.take(ev, now: now).map(\.cmd)
                if bad < 4 { XCTAssertFalse(out.contains { $0.presses && was == 0 }, "\(ev)") }
                if roll(3) == 0 { e.finished(ev.n, roll(4) == 0 ? .busy : .done, now: now) }
                if roll(3) == 0 { _ = e.tick(now: now) }
            }
            _ = e.stop("end", now: now + 10)
            XCTAssertEqual(e.held, 0)
        }
    }

    // MARK: must 5: nothing types until his phone has shown a typed space presses nothing

    func testMust5TypingIsOffAndEveryWordThatWouldTypeSaysSo() {
        XCTAssertFalse(Tuning().typing)
        e.tuning.findKey = true
        e.tuning.addressKey = true
        var t: Int64 = 1000
        for mode in ["navigate", "web", "play"] {
            say(mode, at: t)
            for w in ["open Notes", "open Clash Royale", "type hello there", "search for red shoes", "find price", "go to apple dot com", "tap Inbox"] {
                t += 100
                XCTAssertEqual(say(w, at: t), [], w)
                XCTAssertEqual(e.note, "Typing is off for now", w)
                XCTAssertEqual(e.refusal, .refused)
                XCTAssertNotEqual(e.next, .enter)
                XCTAssertNil(e.app)
            }
            t += 100
        }
    }

    // MARK: must 1: the wait for Return

    func testMust1ReturnWaitsForTheWatchAndThenForHisNextFreshPinch() {
        typing()
        XCTAssertEqual(say("open Notes"), [Keys.search, .type("Notes")])
        XCTAssertEqual(e.note, "Open: typing")
        XCTAssertEqual(pinch(1100, from: 1050), [])                  // the watch has not taken them yet
        XCTAssertEqual(e.next, .enter)
        landed(at: 1200)
        n += 1   // `landed` names the last event: here it was the pinch
        e.finished(1, .done, now: 1200)
        XCTAssertEqual(e.note, "Open: 1 word typed. Pinch to enter")
        XCTAssertEqual(pinch(1500, from: 1449), [])                  // should 5: 249 ms after them: he had not seen it
        XCTAssertEqual(pinch(1600, from: 1520, saw: .enter), [Keys.enter])
        XCTAssertEqual(e.note, "Entered")
        XCTAssertEqual(pinch(2500), [Keys.press])                    // one Return, once
        say("open Notes", at: 3000); landed(at: 3050)
        _ = e.tick(now: 6050); XCTAssertEqual(e.next, .enter)
        _ = e.tick(now: 6051); XCTAssertEqual(e.next, .select)       // should 5: three seconds
        XCTAssertEqual(e.note, "Not entered: no pinch")
        say("open Notes", at: 7000)                                  // the watch never answers
        _ = e.tick(now: 10_021); XCTAssertEqual(e.next, .select)
    }

    func testMust1EverythingButHisFreshPinchEndsTheWaitAndTheStripSaysSo() {
        let others: [(String, (ControlEngineTests) -> Void)] = [
            ("swipe", { $0.take(.swipe(.right), at: 1600) }), ("back", { $0.take(.system(.back), at: 1600) }),
            ("words", { $0.say("page down", at: 1600) }), ("a grab", { $0.grab(.down, 0, 0, 1600); $0.grab(.up, 0, 0, 1700) }),
            ("the pointer", { $0.take(.point(x: 9, y: 0), at: 1600) }), ("a scroll", { $0.take(.roll(80), at: 1600) }),
            ("a move of a grab held since before", { $0.take(.point(x: 4, y: 0), at: 1600) }),
            ("a late swipe", { $0.take(.swipe(.right), at: 1600, age: 1001) }), ("a stale move", { $0.take(.point(x: 9, y: 0), at: 1600, age: 300) }),
            ("the wrong mode", { $0.take(.swipe(.right), at: 1600, mode: .play) }),
            ("from the future", { $0.take(.swipe(.right), at: 1700, age: -90) }),
            ("a new session", { $0.e.start(now: 1600); $0.n = 0 })]
        for (name, act) in others {
            setUp()
            typing()
            say("open Notes"); landed(at: 1100)
            XCTAssertEqual(e.next, .enter, name)
            let was = e.note
            act(self)
            XCTAssertNotEqual(e.next, .enter, name)
            XCTAssertNotEqual(e.note, was, name)
            XCTAssertFalse(pinch(2900).contains(Keys.enter), name)
        }
        setUp()
        typing()
        let before = ControlEvent(input: .point(x: 1, y: 0), at: 980, n: 1)   // made before the words, and overtaken by them
        n = 1
        say("open Notes"); landed(at: 1100)
        _ = e.take(before, now: 1110)
        XCTAssertEqual(e.next, .enter)
    }

    func testMust1WordsTheWatchDidNotTakeWaitForNothing() {
        for bad in [Got.busy, .late, .refused, .off] {
            setUp()
            typing()
            say("open Notes"); landed(bad, at: 1100)
            XCTAssertEqual(e.next, .select)
            XCTAssertEqual(e.note, "Not typed: say it again")
        }
        say("open Notes", at: 2000); landed(at: 2050)
        XCTAssertEqual(pinch(2500), [Keys.enter])
        landed(.late, at: 2900)
        XCTAssertEqual(e.note, "Return was not sent. Say it again")   // the next pinch is an ordinary press, so not "pinch again"
        XCTAssertEqual(e.next, .select)
    }

    func testNoSpokenWordsPressAnythingOutsideAMatch() {
        typing()
        e.tuning.findKey = true
        e.tuning.addressKey = true
        var t: Int64 = 1000
        for mode in ["navigate", "web", "play"] {
            for w in ["open Safari", "undo", "open Clash Royale", "undo", "search for red shoes", "go to apple dot com", "go to Settings",
                      "tap Inbox", "tap Send", "find price", "type hello there", "scratch that", "home", "back", "switch apps", "search",
                      "next", "previous", "up", "down", "two", "two left bridge", "keyboard", "new tab", "close tab", "reload", "stop",
                      "send", "pay", "buy", "confirm", "approve", "delete", "submit", "post", "order", "transfer", "Lily, send it"] {
                say(mode, at: t)
                XCTAssertFalse(say(w, at: t + 10).contains { $0.presses }, "\(mode): \(w)")
                t += 100
            }
        }
        say("web", at: t)
        XCTAssertEqual(say("open \u{5FAE}\u{4FE1}", at: t + 10), [])   // nothing in it can be typed: nothing waits
        XCTAssertEqual(e.next, .select)
    }

    // MARK: voice, typing and undo

    func testWhatHeTypedIsNeverOnTheStrip() {
        typing()
        e.tuning.findKey = true
        e.tuning.addressKey = true
        say("web", at: 900)
        for (i, w) in ["open zebra", "type zebra crossing", "search for zebra", "find zebra", "go to zebra dot com", "tap zebra", "zebra", "undo"].enumerated() {
            let t = 1000 + Int64(i) * 100
            say(w, at: t)
            XCTAssertFalse(e.note.lowercased().contains("zebra"), "\(w): \(e.note)")
            landed(at: t + 30)
            XCTAssertFalse(e.note.lowercased().contains("zebra"), "\(w): \(e.note)")
            say("web", at: t + 50)
        }
    }

    func testOpenSetsTheModeAndUndoGoesBackToTheAppBefore() {
        typing()
        XCTAssertEqual(say("open Safari"), [Keys.search, .type("Safari")])
        XCTAssertEqual(e.mode, .web)
        XCTAssertEqual(say("open Clash Royale", at: 1100), [Keys.search, .type("Clash Royale")])
        XCTAssertEqual(e.mode, .play)
        say("open Notes", at: 1200)
        XCTAssertEqual(e.mode, .navigate)
        XCTAssertEqual(take(.system(.undo), at: 2000), [Keys.search, .type("clash royale")])
        XCTAssertEqual(e.mode, .play)
        say("open Notes", at: 3000)
        say("this app is a game", at: 3100)
        XCTAssertEqual(e.mode, .play)
        XCTAssertEqual(e.appModes["notes"], .play)
    }

    func testTypeNeverEndsWithReturnAndScratchThatRemovesExactlyIt() {
        typing()
        XCTAssertEqual(say("type Hello there."), [.type("Hello there.")])
        XCTAssertEqual(e.note, "Typed 2 words")
        XCTAssertEqual(say("scratch that", at: 1100), Array(repeating: Keys.backspace, count: 12))
        XCTAssertEqual(say("scratch that", at: 1200), [])
        XCTAssertEqual(ControlEngine.typing(String(repeating: "a", count: 250)).count, 2)
        XCTAssertEqual(ControlEngine.typing("it\u{2019}s caf\u{E9}"), [.type("it's caf")])
        XCTAssertEqual(say("type See you\nat\t six\r\n", at: 1300), [.type("See you at six")])
        XCTAssertEqual(ControlEngine.typing("a\n\nb\u{2028}c"), [.type("a b c")])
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
        typing()
        say("web")
        XCTAssertEqual(say("go to apple dot com", at: 1100) + say("search for red shoes", at: 1110), [])   // Command-L: not confirmed
        XCTAssertTrue(e.note.contains("not confirmed"))
        e.tuning.addressKey = true
        e.tuning.findKey = true
        XCTAssertEqual(say("go to apple dot com", at: 1120), [Keys.address, .type("apple.com")])
        XCTAssertEqual(say("search for red shoes", at: 1200), [Keys.address, .type("red shoes")])
        XCTAssertEqual(say("new tab", at: 1300), [Keys.newTab])
        XCTAssertEqual(say("close tab", at: 1400), [Keys.closeTab])
        XCTAssertEqual(say("reload", at: 1500), [Keys.reload])
        XCTAssertEqual(say("find price", at: 1600), [Keys.findInPage, .type("price")])
        XCTAssertEqual(say("page down", at: 1700), [Keys.pageDown])
        XCTAssertEqual(say("page up", at: 1800), [Keys.pageUp])
        XCTAssertEqual(say("top", at: 1900), [Keys.top])
        XCTAssertEqual(say("bottom", at: 2000), [Keys.bottom])
        XCTAssertEqual(say("go to Settings", at: 2100), [Keys.find, .type("Settings")])
        XCTAssertEqual(pinch(2400), [Keys.press])   // his own pinch presses what it found
        XCTAssertFalse([Keys.pageDown, Keys.pageUp].contains(Keys.press))   // never Space: it is Activate
    }

    func testOnlyTheClosedListActsEvenWithTheGrabHeld() {
        XCTAssertEqual(say("I think we should go home now"), [])
        XCTAssertEqual(e.refusal, .refused)
        XCTAssertEqual(say("Lily, what's on today?", at: 1100), [])
        grab(.down, 0, 0, 2000)
        XCTAssertEqual(say("See you at six", at: 2100), [pt(0)])   // should 4: nothing is typed for being held; the finger lets go
    }

    // MARK: Play

    private func clashWithTwoSpots() {
        typing()
        say("open Clash Royale")
        XCTAssertEqual(take(.point(x: 97.5, y: 380), at: 1100), [pt(0, 195, 760)])
        say("name this two", at: 1200)
        XCTAssertEqual(take(.point(x: 49, y: 211), at: 1300), [pt(0, -97, -338)])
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

    func testAMatchDisarmsAfterSixMinutesOnStopAndOnEverySearch() {
        e.tuning.idleOffMs = .max
        say("play")
        say("battle", at: 1100)
        XCTAssertNotNil(e.armedUntil)
        _ = e.tick(now: 361_119)
        XCTAssertNotNil(e.armedUntil)
        _ = e.tick(now: 361_120)
        XCTAssertNil(e.armedUntil)
        typing()
        let ways: [(Int64) -> [HidCommand]] = [{ self.say("stop", at: $0) }, { self.take(.system(.search), at: $0) }, { self.say("search", at: $0) },
                                               { self.say("search for red shoes", at: $0) }, { self.say("home", at: $0) }]
        for (i, leave) in ways.enumerated() {
            let t = 362_000 + Int64(i) * 1000
            say("play", at: t)
            say("battle", at: t + 10)
            XCTAssertNotNil(e.armedUntil)
            _ = leave(t + 100)
            XCTAssertNil(e.armedUntil)
        }
    }

    func testPlaySwipesStepCardsAndSpotsBridgesFirst() {
        clashWithTwoSpots()
        take(.point(x: 175.5, y: 42), at: 1450)
        say("name this king", at: 1460)
        XCTAssertEqual(take(.swipe(.right), at: 1500), [corner, pt(0, 195, 760)])   // card 2, not armed: no tap
        XCTAssertEqual(take(.swipe(.down), at: 1600), [corner, pt(0, 98, 422)])     // the bridge first
        XCTAssertEqual(take(.swipe(.down), at: 1700), [corner, pt(0, 351, 84)])
        XCTAssertEqual(pinch(1800), [pt(1), pt(0)])                                 // his own pinch drops the card
    }

    func testCalibrateWalksTheSpotsAndAPinchKeepsTheNudgedOne() {
        clashWithTwoSpots()
        XCTAssertEqual(say("calibrate", at: 1500), [corner, pt(0, 195, 760)])
        XCTAssertEqual(take(.point(x: 55, y: 211), at: 1600), [pt(0, 12, 0)])
        XCTAssertEqual(pinch(1800), [corner, pt(0, 98, 422)])   // kept, and on to the next
        XCTAssertEqual(e.spots["clash royale"]?["2"], Pt(x: 207, y: 760))
        XCTAssertEqual(pinch(2000), [])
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
    private func out(_ c: HidCommand, _ at: Int64, _ n: Int64 = 0, carry: Bool = false) -> HidOut { HidOut(cmd: c, at: at, n: n, carry: carry) }
    private func pump(_ s: inout HidSink, _ t: Int64) -> [UInt8] { s.pump(now: t, linkUp: true, nextSeq: next).map { $0.payload[$0.payload.startIndex] } }
    private func done(_ s: HidSink) -> [String] { s.finished.map { "\($0.n) \($0.got.rawValue)" } }

    override func setUp() { seq = 0 }

    func testFrameFourteenIsTheHeaderKindAgeThenTheFieldsBigEndian() {
        var s = HidSink()
        s.push([out(Keys.home, 1000)], now: 1000)
        XCTAssertEqual(s.pump(now: 1005, linkUp: true, nextSeq: next).map { [UInt8]($0.bytes) },
                       [[0xFF, 14, 0, 1, 1, 0, 5, 0x0C, 0, 0x00, 0x40]])
        XCTAssertEqual(pt(1, -2, 300, -1).payload(age: 70).map { [UInt8]($0) }, [3, 0, 70, 1, 0xFF, 0xFE, 0x01, 0x2C, 0xFF])
        XCTAssertEqual(HidCommand.type("Hi\n").payload(age: 0).map { [UInt8]($0) }, [2, 0, 0, 0x48, 0x69, 0x0A])
        XCTAssertEqual(HidCommand.beat.payload(age: 5).map { [UInt8]($0) }, [0, 0, 5])
        XCTAssertEqual(Keys.previous.payload(age: 0).map { [UInt8]($0) }, [1, 0, 0, 7, 0x02, 0, 0x2B])
        XCTAssertEqual(Keys.home.payload(age: 70_000).map { [UInt8]($0.prefix(3)) }, [1, 0xFF, 0xFF])   // stops, never wraps
        XCTAssertNil(HidCommand.type("").payload(age: 0))
        XCTAssertNil(HidCommand.type(String(repeating: "a", count: 201)).payload(age: 0))
        XCTAssertNil(HidCommand.type("\u{E9}").payload(age: 0))
        XCTAssertNil(HidCommand.key(page: 7, mods: 0, usage: 0x66).payload(age: 0))
        XCTAssertNil(HidCommand.key(page: 0x0C, mods: 2, usage: 0x40).payload(age: 0))
        XCTAssertNil(HidCommand.key(page: 7, mods: 0, usage: 0).payload(age: 0))
        XCTAssertNil(pt(0, .min).payload(age: 0))
        XCTAssertTrue(Keys.press.presses && Keys.enter.presses && HidCommand.type("x\n").presses && pt(1).presses)
        XCTAssertFalse(Keys.next.presses || Keys.home.presses || HidCommand.type("x").presses || HidCommand.beat.presses)
    }

    func testNothingOverASecondNoStaleMotionAndAPressGoesWithin300msOrNever() {
        var s = HidSink()
        s.push([out(Keys.home, 0, 1)], now: 0)
        XCTAssertEqual(pump(&s, 1001), [])
        s.push([out(pt(0, 5), 1000, 2, carry: true)], now: 1000)
        XCTAssertEqual(pump(&s, 1251), [])
        XCTAssertEqual(done(s), ["1 late", "2 late"])
        XCTAssertEqual(s.lost, [pt(0, 5)])   // not lost: the engine sends it with the next
        s.push(Array(repeating: out(Keys.next, 2000), count: 8), now: 2000)
        XCTAssertEqual(pump(&s, 2000).count, 8)
        s.push([out(Keys.press, 2000, 3)], now: 2000)
        XCTAssertEqual(pump(&s, 2100), [])   // the watch is full
        XCTAssertNotNil(s.answer(seq: seq, code: 0))
        XCTAssertEqual(pump(&s, 2350), [])   // 350 ms: cancelled, never late
        XCTAssertEqual(done(s).last, "3 late")
        XCTAssertFalse(s.note.contains("again"))   // must 1: it cannot know what the next pinch would do
        XCTAssertTrue(s.waiting.isEmpty)
    }

    func testDoneIsTheWatchesOwnZeroToEveryFrame() {
        var s = HidSink()
        s.push([out(Keys.search, 1000, 7), out(.type("Notes"), 1000, 7), out(Keys.next, 1000, 8)], now: 1000)
        XCTAssertEqual(pump(&s, 1000), [1])          // the words wait for the key they lean on
        XCTAssertNotNil(s.answer(seq: 1, code: 0))
        XCTAssertEqual(done(s), [])
        XCTAssertEqual(pump(&s, 1010), [2, 1])
        XCTAssertNotNil(s.answer(seq: 3, code: 0))
        XCTAssertNotNil(s.answer(seq: 2, code: 0))
        XCTAssertEqual(done(s), ["8 done", "7 done"])
        XCTAssertNil(s.answer(seq: 99, code: 0))     // a SYNC's ACK is not ours
    }

    func testShould2NothingIsSentTwiceAndWhatLeanedOnItGoesToo() {
        for (code, got) in [(UInt8(1), "refused"), (2, "late"), (3, "refused"), (4, "busy")] {
            setUp()
            var s = HidSink()
            s.push([out(Keys.search, 1000, 7), out(.type("Notes"), 1000, 7)], now: 1000)
            XCTAssertEqual(pump(&s, 1000), [1])
            XCTAssertNotNil(s.answer(seq: 1, code: code))
            XCTAssertEqual(done(s), ["7 \(got)"])    // the words never go into the wrong app
            XCTAssertEqual(pump(&s, 1010), [])
        }
    }

    func testMust3ATapIsNeverSentWhenItsAimingMoveWasNot() {
        // "two left bridge": corner, card, tap, corner, bridge, tap
        let play = [corner, pt(0, 195, 760), pt(1), pt(0), corner, pt(0, 98, 422), pt(1), pt(0)]
        var s = HidSink()
        s.push(play.map { out($0, 1000, 5) }, now: 1300)   // his words came 300 ms late: every move is too old
        let ups = s.pump(now: 1300, linkUp: true, nextSeq: next)
        XCTAssertFalse(ups.contains { $0.payload[3] != 0 })
        XCTAssertTrue(s.pump(now: 1400, linkUp: true, nextSeq: next).isEmpty)
        ups.forEach { XCTAssertNotNil(s.answer(seq: $0.seq, code: 0)) }
        XCTAssertEqual(done(s), ["5 late"])

        setUp()
        s = HidSink()
        s.push(play.map { out($0, 1000, 5) }, now: 1000)
        XCTAssertEqual(pump(&s, 1000), [3, 3])              // the finger waits until both moves are taken
        XCTAssertNotNil(s.answer(seq: 1, code: 0))
        XCTAssertEqual(pump(&s, 1030), [])
        XCTAssertNotNil(s.answer(seq: 2, code: 4))          // the second is refused: no finger, here or at the bridge
        let rest = s.pump(now: 1040, linkUp: true, nextSeq: next)
        XCTAssertFalse(rest.contains { $0.payload[3] != 0 })
        rest.forEach { XCTAssertNotNil(s.answer(seq: $0.seq, code: 0)) }
        XCTAssertEqual(done(s), ["5 busy"])

        setUp()
        s = HidSink()
        s.push(play.map { out($0, 1000, 5) }, now: 1000)
        var kinds: [UInt8] = [], t: Int64 = 1000
        while !s.waiting.isEmpty, t < 1300 {                // an ordinary link: each answer 30 ms later
            let f = s.pump(now: t, linkUp: true, nextSeq: next)
            kinds += f.map { $0.payload[3] }
            t += 30
            f.forEach { XCTAssertNotNil(s.answer(seq: $0.seq, code: 0)) }
        }
        XCTAssertEqual(kinds, [0, 0, 1, 0, 0, 0, 1, 0])
        XCTAssertEqual(done(s), ["5 done"])

        // his own tap after a move of an earlier event, which the watch then refuses
        setUp()
        s = HidSink()
        s.push([out(pt(0, 9), 1000, 0, carry: true)], now: 1000)
        XCTAssertEqual(pump(&s, 1000), [3])
        s.push([out(pt(1), 1010, 6), out(.release, 1010, 6)], now: 1010)
        XCTAssertEqual(pump(&s, 1010), [])
        XCTAssertNotNil(s.answer(seq: 1, code: 2))
        XCTAssertFalse(s.pump(now: 1020, linkUp: true, nextSeq: next).contains { $0.payload[3] != 0 })
        XCTAssertEqual(s.lost, [pt(0, 9)])
        s.push([out(pt(0, 9), 1100, 7), out(pt(1), 1100, 7), out(.release, 1100, 7)], now: 1100)
        XCTAssertEqual(pump(&s, 1100), [3])
        XCTAssertNotNil(s.answer(seq: seq, code: 0))
        XCTAssertEqual(pump(&s, 1110), [3, 3])              // and the next one is whole
    }

    private func send(_ s: inout HidSink, _ c: HidCommand, _ t: Int64) -> Int {
        s.push([out(c, t)], now: t)
        return s.pump(now: t, linkUp: true, nextSeq: next).count
    }

    func testShould1And2AHoldTheWatchLetGoOfIsNeverPressedAgainAndOneItRefusedAMoveOfGoesOn() {
        let press = pt(1), drag = pt(1, 5)
        var s = HidSink()
        XCTAssertEqual(send(&s, press, 1000), 1)
        XCTAssertNotNil(s.answer(seq: seq, code: 0))
        XCTAssertEqual(send(&s, press, 2200), 1)            // 1,200 ms: still held
        XCTAssertEqual(send(&s, press, 3401), 0)            // 1,201 ms: it would be a new press
        XCTAssertTrue(s.gone)
        XCTAssertEqual(send(&s, drag, 3450), 0)
        XCTAssertEqual(send(&s, .release, 3500), 1)
        XCTAssertFalse(s.gone)
        XCTAssertEqual(send(&s, press, 3600), 1)            // his next press
        XCTAssertNotNil(s.answer(seq: seq, code: 0))
        XCTAssertEqual(send(&s, drag, 3610), 1)
        XCTAssertNotNil(s.answer(seq: seq, code: 4))        // a move in the middle of it: the button stays, PIPE.md "Update 21"
        XCTAssertFalse(s.gone)
        XCTAssertEqual(send(&s, drag, 3620), 1)
        XCTAssertNotNil(s.answer(seq: seq, code: 0))
        XCTAssertEqual(send(&s, .release, 3622), 1)
        XCTAssertEqual(send(&s, press, 3625), 1)
        XCTAssertNotNil(s.answer(seq: seq, code: 2))        // the press itself: played as a release
        XCTAssertTrue(s.gone)
        XCTAssertEqual(send(&s, drag, 3630), 0)
        XCTAssertEqual(send(&s, .release, 3640), 1)
        s.push([out(press, 5000)], now: 5000)
        XCTAssertTrue(s.pump(now: 5301, linkUp: true, nextSeq: next).isEmpty)   // a grab's press, cancelled
        XCTAssertEqual(send(&s, drag, 5310), 0)             // its moves would press late
        XCTAssertEqual(send(&s, .release, 5400), 1)
        XCTAssertEqual(send(&s, press, 5500), 1)
        XCTAssertEqual(send(&s, pt(0, 5), 5600), 1)         // a finger-up move refused before a press never touches it
        XCTAssertEqual(send(&s, press, 7000), 1)
        XCTAssertNotNil(s.answer(seq: seq, code: 0))
        XCTAssertEqual(send(&s, press, 7500), 1)            // the hold's report
        let report = seq
        XCTAssertEqual(send(&s, .release, 7510), 1)
        XCTAssertNotNil(s.answer(seq: report, code: 4))     // refused after its let-go went: the button is up, and nothing is owed
        XCTAssertFalse(s.gone)
        XCTAssertEqual(send(&s, press, 7600), 1)            // so his next press goes
    }

    func testMovesTooFarForOneFrameWaitAsTwoAndLoseNothing() {
        var s = HidSink()
        s.push([out(pt(1), 1000, 1), out(pt(1, 30_000), 1000, carry: true)], now: 1000)
        s.push([out(pt(1, 30_000), 1010, carry: true)], now: 1010)
        s.push([out(pt(1, -9, 4), 1020, 2, carry: true), out(.release, 1020, 2)], now: 1020)
        XCTAssertEqual(pump(&s, 1020), [3])                 // the finger-down alone
        XCTAssertNotNil(s.answer(seq: seq, code: 0))
        XCTAssertEqual(s.pump(now: 1030, linkUp: true, nextSeq: next).map { [UInt8]($0.payload.dropFirst(3)) },
                       [pt(1, 30_000), pt(1, 29_991, 4), .release].map { [UInt8]($0.payload(age: 0)!.dropFirst(3)) })
    }

    func testTheAgeAndTheLimitsAreOfTheWriteItself() {
        var s = HidSink()
        s.push([out(Keys.next, 1000), out(Keys.press, 1000), out(Keys.next, 1000)], now: 1000)
        XCTAssertTrue(s.pump(now: 1000, linkUp: true, nextSeq: next, max: 0).isEmpty)    // the radio is full
        XCTAssertEqual(s.pump(now: 1100, linkUp: true, nextSeq: next, max: 1).map { [UInt8]($0.payload.prefix(3)) }, [[1, 0, 100]])
        XCTAssertEqual(s.pump(now: 1301, linkUp: true, nextSeq: next, max: 8).map { [UInt8]($0.payload) }, [[1, 1, 45, 7, 0, 0, 0x2B]])
    }

    func testPhoneControlIsWrittenBeforeTheOutbox() {
        var outbox = [Data([1]), Data([2])], hid = [Data([14])], room = 2, wrote: [Data] = []
        Relay.drain(&outbox, hid: { hid.isEmpty ? nil : hid.removeFirst() }, canWrite: { room > 0 }, write: { wrote.append($0); room -= 1 })
        XCTAssertEqual(wrote, [Data([14]), Data([1])])
        XCTAssertEqual(outbox, [Data([2])])
    }

    func testAReleaseIsNeverDroppedForItsAgeNorKeptBehindAFullWatch() {
        var s = HidSink()
        s.push(Array(repeating: out(Keys.next, 1000), count: 8), now: 1000)
        XCTAssertEqual(pump(&s, 1000).count, 8)
        s.push([out(.release, 1000)], now: 1000)
        XCTAssertEqual(pump(&s, 1001).count, 1)
        s.push([out(.release, 1000)], now: 1000)
        XCTAssertEqual(pump(&s, 9000).count, 1)
    }

    func testNothingIsWrittenWithoutTheLinkAndANewSessionIsNotAnsweredForTheOld() {
        var s = HidSink()
        s.push([out(Keys.home, 1000, 1)], now: 1000)
        XCTAssertTrue(s.pump(now: 1000, linkUp: false, nextSeq: next).isEmpty)
        XCTAssertEqual(done(s), ["1 off"])
        XCTAssertEqual(pump(&s, 1001), [])   // and not later either
        s = HidSink()
        s.push([out(Keys.home, 2000, 1), out(.release, 2000, 1)], now: 2000)
        _ = s.pump(now: 2000, linkUp: true, nextSeq: next, max: 1)
        s.newSession()
        s.push([out(Keys.next, 2010, 1)], now: 2010)
        XCTAssertNotNil(s.answer(seq: 1, code: 4))
        XCTAssertEqual(done(s), [])
        XCTAssertEqual(pump(&s, 2020), [3, 1])   // the old let-go still goes
    }
}

final class LensMessageTests: XCTestCase {
    private func m(_ rest: String, s: String = "7", t: String = "1234", mode: String? = "nav") -> LensMessage? {
        LensMessage(#"{"v":1,"sid":"k3f9","s":\#(s),"t":\#(t),\#(mode.map { "\"m\":\"\($0)\"," } ?? "")\#(rest)}"#)
    }
    private func input(_ rest: String) -> ControlInput? { if case .event(let i)? = m(rest)?.what { return i }; return nil }

    func testThePagesLines() {
        let a = m(#""k":"nav","d":"right""#)
        XCTAssertEqual(a, LensMessage(#"{"v":1,"sid":"k3f9","s":7,"t":1234,"m":"nav","k":"nav","d":"right"}"#))
        XCTAssertEqual([a?.sid, a?.mode?.rawValue], ["k3f9", "nav"]); XCTAssertEqual([a?.n, a?.at], [7, 1234])
        XCTAssertEqual(input(#""k":"nav","d":"right""#), .swipe(.right))
        XCTAssertEqual(input(#""k":"press","b":1100,"as":"return","x":3.5,"y":-2"#), .press(began: 1100, x: 3.5, y: -2, saw: .enter))
        for a in ["home", "back", "search", "undo"] { XCTAssertEqual(input("\"k\":\"sys\",\"a\":\"\(a)\""), .system(Sys(rawValue: a)!)) }
        XCTAssertEqual(input(#""k":"say","text":"page down""#), .say("page down"))
        XCTAssertEqual(input(#""k":"ptr","x":0.5,"y":-0.25"#), .point(x: 0.5, y: -0.25))
        XCTAssertEqual(input(#""k":"grab","ph":"down","g":2,"x":1,"y":2"#), .grab(.down, id: 2, x: 1, y: 2))
        XCTAssertEqual(input(#""k":"roll","y":120"#), .roll(120))
        XCTAssertEqual(m(#""k":"begin""#, mode: nil)?.what, .begin)
        XCTAssertEqual(m(#""k":"end""#, mode: nil)?.what, .end)
        XCTAssertNotEqual(m(#""k":"grab","ph":"up","g":2"#, mode: nil)?.what, .unknown)   // a let-go counts without a mode or a place
        for quiet in [#""k":"ptr","x":1,"y":1"#, #""k":"grab","ph":"move","g":1,"x":1,"y":1"#, #""k":"roll","y":1"#] { XCTAssertEqual(m(quiet)?.answered, false) }
        for loud in [#""k":"grab","ph":"down","g":1,"x":1,"y":1"#, #""k":"nav","d":"up""#, #""k":"begin""#, #""k":"what""#] { XCTAssertEqual(m(loud)?.answered, true) }
    }

    func testWhatIsNotOneOfThemIsNothing() {
        for bad in [#""k":"nav","d":"in""#, #""k":"press","x":1,"y":1,"as":"tap""#, #""k":"press","b":-5,"x":1,"y":1,"as":"tap""#, #""k":"press","b":5,"x":1,"y":1"#,
                    #""k":"press","b":5,"as":"tap""#, #""k":"press","b":5,"x":1,"y":1,"as":"pay""#, #""k":"ptr","x":1"#, #""k":"ptr","x":1e9,"y":0"#, #""k":"grab","ph":"down","g":1"#,
                    #""k":"sys","a":"power""#, #""k":"say""#, #""k":"type","text":"x""#] { XCTAssertEqual(m(bad)?.what, .unknown, bad) }
        XCTAssertEqual(m(#""k":"nav","d":"up""#, mode: nil)?.what, .unknown)
        XCTAssertEqual(m(#""k":"nav","d":"up""#, mode: "x")?.what, .unknown)
        for t in ["-1", "1e16", "9223372036854775808", "\"5\"", "null"] { XCTAssertNil(m(#""k":"begin""#, t: t), t) }
        for s in ["0", "-3", "1e99"] { XCTAssertNil(m(#""k":"begin""#, s: s), s) }
        for bad in ["", "{}", "not json", "[1]", #"{"v":2,"sid":"a","s":1,"t":1,"k":"begin"}"#, #"{"v":1,"sid":"","s":1,"t":1,"k":"begin"}"#] { XCTAssertNil(LensMessage(bad), bad) }
    }
}

/// One line of page-lines.jsonl: what the page's own code sent in a made-up sitting (its test, `--record`), when it was there on
/// the phone's clock, and the answer it was given.
private struct PageLine: Decodable { var at: Int64, want: String?, line: String }

/// The host with a made-up watch that has the key, checks every seal and answers, and a page that keeps what it is told.
final class ControlHostTests: XCTestCase {
    private let keys = CredentialStore(service: "web4.test.control-key"), key = WatchKey(bytes: Data(repeating: 7, count: 32)), nonce = Data(repeating: 9, count: 16)
    private var h: ControlHost!
    private var now: Int64 = 1_000_000, up = true, seq: UInt16 = 0, s = 0, answersAfter: Int64 = 20
    private var told: [[String: Any]] = [], played: [[UInt8]] = [], owing: [(at: Int64, seq: UInt16)] = [], posted: [Frame] = []
    private var slow: (at: Int64, seq: UInt16, code: UInt8)?
    private var code: UInt8 = 0, mute = false, lines: [(at: Int64, line: String)] = []
    private var kept: [String: Any?] = [:]

    override func setUp() {
        for k in [ControlHost.savedLily, ControlHost.savedModes, ControlHost.savedSpots, ControlHost.savedTaken] { kept[k] = UserDefaults.standard.object(forKey: k); UserDefaults.standard.removeObject(forKey: k) }
        XCTAssertTrue(key.save(keys))
        make()
        h.lilyOn = true
        h.ping(hello(key))
        h.lens(true)
        run(100)
    }

    override func tearDown() {
        h.lens(false)
        keys.delete()
        for (k, v) in kept { UserDefaults.standard.set(v, forKey: k) }
    }

    private func make() {
        h = ControlHost(clock: { [unowned self] in self.now }, keys: keys)
        h.linkUp = { [unowned self] in self.up }
        h.nextSeq = { [unowned self] in self.seq += 1; return self.seq }
        h.post = { [unowned self] in self.posted.append($0) }
        h.tell = { [unowned self] in self.lines.append((self.now, $0)); self.told.append((try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] ?? ["bad": $0]) }
        h.wake = { [unowned self] in self.radio() }
    }

    private func hello(_ k: WatchKey?) -> Data { Data([0x77, 0x34, 1]) + (k?.id ?? Data(count: 4)) + nonce }

    /// The watch's answer to a frame whose seal was right.
    private func ack(_ seq: UInt16, _ code: UInt8) -> Frame {
        let f = Frame.ack(seq, code), seal = Data(HMAC<SHA256>.authenticationCode(for: Data([2]) + nonce + f.bytes, using: SymmetricKey(data: key.bytes))).prefix(8)
        return Frame(stream: f.stream, type: f.type, seq: seq, payload: f.payload + seal)
    }

    private func radio() {
        while let d = h.nextFrame() {
            guard let f = Frame(d) else { return XCTFail("not a frame") }
            let open = Frame(stream: f.stream, type: f.type, seq: f.seq, payload: f.payload.dropLast(8))
            XCTAssertEqual(key.seal(open, nonce: nonce).bytes, d)
            if open.payload.first != 0 { played.append([UInt8](open.payload)) }
            if !mute { owing.append((now + answersAfter, f.seq)) }
        }
    }

    private func run(_ ms: Int64) {
        for _ in 0..<(ms / 10) {
            now += 10
            for o in owing where o.at <= now { XCTAssertTrue(h.answer(ack(o.seq, code))) }
            owing.removeAll { $0.at <= now }
            if now % 50 == 0 { h.tick() }
        }
    }

    private func page(_ rest: String, sid: String = "a", n: Int? = nil, t: Int64? = nil) {
        s = n ?? s + 1
        h.hear(#"{"v":1,"sid":"\#(sid)","s":\#(s),"t":\#(t ?? now),"m":"\#(h.mode.rawValue)",\#(rest)}"#)
    }

    private func press(_ began: Int64, x: Double = 0, as what: String = "select", sid: String = "a", n: Int? = nil, t: Int64? = nil) {
        page("\"k\":\"press\",\"b\":\(began),\"x\":\(x),\"y\":0,\"as\":\"\(what)\"", sid: sid, n: n, t: t)
    }

    private func got(_ n: Int) -> [String] { told.filter { $0["k"] as? String == "got" && $0["s"] as? Int == n }.compactMap { $0["r"] as? String } }
    private var state: [String: Any] { told.last { $0["k"] as? String == "state" } ?? [:] }
    private func begin(_ sid: String = "a") { s = 0; page(#""k":"begin""#, sid: sid); run(100) }

    func testTheSwitchIsOffByDefaultAndEachReasonIsTold() {
        XCTAssertEqual(state["why"] as? String, ""); XCTAssertEqual(state["on"] as? Bool, false)
        h.lilyOn = false
        XCTAssertEqual(state["why"] as? String, "switch")
        begin(); XCTAssertEqual(got(1), ["off"]); XCTAssertFalse(h.on)
        UserDefaults.standard.removeObject(forKey: ControlHost.savedLily)
        XCTAssertFalse(ControlHost(keys: keys).lilyOn)
        h.lilyOn = true
        h.ping(Data([0x77, 0x34])); XCTAssertEqual(state["why"] as? String, "watch", "a new watch sends a short one too, until the link takes more")
        now += 200; h.ping(Data([0x77, 0x34])); XCTAssertEqual(state["why"] as? String, "watch")
        now += 15_000; h.ping(Data([0x77, 0x34])); XCTAssertEqual(state["why"] as? String, "old")      // a watch before update 25
        let before = seq
        told = []; begin("b"); run(5000)
        XCTAssertEqual(got(1), ["off"]); XCTAssertEqual(seq, before, "an old watch was sent a frame 14")
        h.ping(hello(WatchKey(bytes: Data(count: 32)))); XCTAssertEqual(state["why"] as? String, "app")   // another app's key
        XCTAssertEqual(h.why, .other); XCTAssertTrue((state["note"] as? String ?? "").contains("not this app"))
        h.ping(hello(nil)); XCTAssertEqual(state["why"] as? String, "app"); XCTAssertEqual(h.why, .key)                        // none
        XCTAssertTrue((state["note"] as? String ?? "").contains("Allow")); XCTAssertFalse((state["note"] as? String ?? "").contains("not this app"))
        h.ping(hello(key)); XCTAssertEqual(state["why"] as? String, "")
        up = false; h.linkDropped(); XCTAssertEqual(state["why"] as? String, "watch")
        h.lens(false); told = []; h.tick(); XCTAssertTrue(told.isEmpty)
    }

    func testASessionIsOnAfterAQuickAnswerAndAPressIsSealedPlayedOnceAndAnswered() {
        s = 0
        page(#""k":"begin""#)
        XCTAssertFalse(h.on)
        run(50)
        XCTAssertTrue(h.on); XCTAssertEqual(got(1), ["done"]); XCTAssertEqual(state["on"] as? Bool, true)
        run(200)
        press(now - 80)
        XCTAssertEqual(got(2), [], "done is the watch's word, not the app's")
        run(30)
        XCTAssertEqual(got(2), ["done"]); XCTAssertEqual(played, [[1, 0, 0, 7, 0, 0, 0x2C]])
        press(now - 80, n: 2)   // the same number again
        XCTAssertEqual(got(2), ["done", "done"]); XCTAssertEqual(played.count, 1)
        page(#""k":"ptr","x":4,"y":0"#); run(50)
        XCTAssertEqual(got(3), []); XCTAssertEqual(state["next"] as? String, "tap")
        h.hear(#"{"v":1,"sid":"a","s":9,"t":\#(now),"m":"web","k":"nav","d":"up"}"#); XCTAssertEqual(got(9), ["mode"])
        page(#""k":"say","text":"tell her I am late""#, n: 10); XCTAssertEqual(got(10), ["refused"])
        XCTAssertFalse(told.contains { "\($0)".contains("late") && $0["k"] as? String == "state" })
        code = 4; page(#""k":"nav","d":"up""#); run(30); XCTAssertEqual(got(11), ["busy"])
        code = 0; page(#""k":"what""#); XCTAssertEqual(got(12), ["refused"])
        page(#""k":"say","text":"phone off""#); XCTAssertEqual(got(13), ["done"]); XCTAssertFalse(h.on)
        page(#""k":"nav","d":"up""#); XCTAssertEqual(got(14), ["off"])
    }

    func testASlowOrSilentWatchStartsNothing() {
        answersAfter = 300   // the link is at rest
        begin(); run(2300)
        XCTAssertFalse(h.on); XCTAssertEqual(got(1), []); run(200)
        XCTAssertEqual(got(1), ["off"]); XCTAssertTrue((state["note"] as? String ?? "").contains("did not answer"))
        told = []; answersAfter = 900
        s = 0; page(#""k":"begin""#, sid: "b"); run(500)
        answersAfter = 20; owing = owing.map { (min($0.at, now + 10), $0.seq) }   // it woke
        run(800); XCTAssertTrue(h.on); XCTAssertEqual(got(1), ["done"])
        mute = true; run(8000); XCTAssertTrue(h.on)
        run(1500); XCTAssertFalse(h.on, "a watch that says nothing for nine seconds is gone")
    }

    func testTheBeatGoesEveryFourSecondsWhileTheGlassesAreThereAndNotAfter() {
        let before = seq
        run(40_000)
        XCTAssertTrue((9...11).contains(seq - before), "\(seq - before) beats in 40 s")
        XCTAssertTrue(played.isEmpty)
        h.lens(false)
        let after = seq
        run(20_000); h.tick(); XCTAssertEqual(seq, after)
        code = 1; h.lens(true); run(100)   // phone control is off on the watch
        XCTAssertEqual(state["why"] as? String, "watch"); begin(); XCTAssertEqual(got(1), ["off"])
        code = 0; run(4200); XCTAssertEqual(state["why"] as? String, "", "turned on again, it is found again")
    }

    func testMust6AQueueFromBeforePlaysNothingAndOnlyAFreshBeginStarts() {
        let old = now
        run(5000)
        s = 0
        page(#""k":"begin""#, t: old); run(100); XCTAssertFalse(h.on)            // a begin kept somewhere
        begin("b"); XCTAssertTrue(h.on)
        for i in 0..<5 { press(old + Int64(i) * 300, sid: "b", t: old + Int64(i) * 300 + 80); XCTAssertEqual(got(s), ["late"]) }
        run(100); XCTAssertTrue(played.isEmpty)
        page(#""k":"nav","d":"up""#, sid: "b", t: now + 51); XCTAssertEqual(got(s), ["refused"])   // a clock ahead of the phone's
        page(#""k":"end""#, sid: "b"); XCTAssertFalse(h.on)
        begin("b"); XCTAssertFalse(h.on, "a session that ended never comes back")
        page(#""k":"nav","d":"up""#, sid: "b"); XCTAssertEqual(got(s).last, "off")                 // nothing but a begin opens one
        begin("c"); XCTAssertTrue(h.on)
        page(#""k":"nav","d":"up""#, sid: "b", n: 50); XCTAssertEqual(got(50), ["off"])
        XCTAssertTrue(h.on)
    }

    func testNumbersRiseAcrossSessionsAnEndAlwaysActsAndANewNextIsToldAtOnce() {
        begin()
        page(#""k":"ptr","x":4,"y":0"#); XCTAssertEqual(state["next"] as? String, "tap")
        page(#""k":"nav","d":"up""#); XCTAssertEqual(state["next"] as? String, "select")   // no clock ran in between
        page(#""k":"ptr","x":9,"y":0"#); XCTAssertEqual(state["next"] as? String, "tap")
        page(#""k":"begin""#, sid: "b", n: 40); run(100)
        XCTAssertTrue(h.on); XCTAssertEqual(got(40), ["done"]); XCTAssertEqual(state["next"] as? String, "select")
        page(#""k":"nav","d":"up""#, sid: "b", n: 39); XCTAssertEqual(got(39), ["late"])
        page(#""k":"nav","d":"up""#, sid: "b", n: 41); run(50); XCTAssertEqual(got(41), ["done"])
        page(#""k":"end""#, sid: "b", n: 2, t: now - 60_000); XCTAssertFalse(h.on); XCTAssertEqual(got(2).last, "done")
        // the app starts again under the same channel: its lines still rise
        let n = told.compactMap { $0["n"] as? Int }.max()!
        now += 100; h.lens(false); make(); h.ping(hello(key)); h.lens(true)
        XCTAssertGreaterThan(state["n"] as! Int, n)
    }

    func testARoadThatBreaksWithAGrabHeldLetsGoAndEndsTheSession() {
        let breaks: [(ControlHostTests) -> Void] = [{ $0.h.lens(false) }, { $0.page(#""k":"end""#) }, { $0.h.lilyOn = false }, { $0.begin("z") }]
        for (i, end) in breaks.enumerated() {
            if i > 0 { h.lilyOn = true; h.lens(true); run(100) }
            begin("s\(i)"); XCTAssertTrue(h.on)
            s = 1
            h.hear(#"{"v":1,"sid":"s\#(i)","s":2,"t":\#(now),"m":"nav","k":"grab","ph":"down","g":1,"x":0,"y":0}"#); run(30)
            XCTAssertEqual(state["held"] as? Bool, true)
            played = []
            if i == 1 { h.hear(#"{"v":1,"sid":"s1","s":3,"t":\#(now),"k":"end"}"#) } else { end(self) }
            run(50)
            XCTAssertEqual(played.last?.prefix(1).first, 3); XCTAssertEqual(played.last?[3], 0, "break \(i) left a finger down")
            XCTAssertEqual(h.on, i == 3)
        }
    }

    func testMust1And3AFingerTheWatchDidNotTakeIsNotHeld() {
        begin()
        code = 4
        page(#""k":"grab","ph":"down","g":1,"x":0,"y":0"#); run(40)
        XCTAssertEqual(got(2), ["busy"]); XCTAssertEqual(state["held"] as? Bool, false)
        code = 0
        page(#""k":"grab","ph":"move","g":1,"x":9,"y":0"#); run(40)
        XCTAssertFalse(played.dropFirst().contains { $0[0] == 3 && $0[3] != 0 })
        code = 4; page(#""k":"ptr","x":5,"y":0"#); run(40); code = 0; played = []
        press(now - 5, x: 5, as: "tap"); run(100)
        XCTAssertEqual(played.first.map { Array($0[3...5]) }, [0, 0, 10], "the lost move goes first")
        XCTAssertEqual(played.map { $0[3] }, [0, 1, 0]); XCTAssertEqual(got(s), ["done"])
    }

    func testEveryLineOfStateIsNumberedAndComesEachSecond() {
        told = []; run(3000)
        let lines = told.filter { $0["k"] as? String == "state" }
        XCTAssertTrue((3...4).contains(lines.count), "\(lines.count)")
        begin(); page(#""k":"nav","d":"up""#); page(#""k":"ptr","x":1,"y":1"#); run(50)
        let n = told.compactMap { $0["n"] as? Int }
        XCTAssertEqual(n, n.sorted()); XCTAssertEqual(Set(n).count, n.count)
        for k in ["on", "why", "m", "next", "note", "held"] { XCTAssertNotNil(state[k], k) }
    }

    func testAllowingShowsTheNumberKeepsTheKeyAndTakesItBack() throws {
        keys.delete(); make(); h.lilyOn = true; h.ping(hello(nil)); h.lens(true)
        XCTAssertEqual(h.why, .key); XCTAssertEqual(state["why"] as? String, "app")
        XCTAssertFalse(h.asking); h.allow(); XCTAssertTrue(h.asking)
        h.allow(); XCTAssertEqual(posted.count, 1, "a second Allow in the same exchange")
        let (seq, k) = try offered()
        XCTAssertEqual(h.number?.count, 6); XCTAssertEqual(posted.count, 2)
        h.keyFrame(allowed(seq, k))
        XCTAssertNil(h.number); XCTAssertTrue(h.hasKey); XCTAssertNil(h.why); XCTAssertFalse(h.asking)
        XCTAssertEqual(WatchKey.load(keys), k)
        h.ping(hello(k)); h.forget(); XCTAssertNil(WatchKey.load(keys)); XCTAssertEqual(h.why, .key, "the watch still holds it, and it was his own")
        h.allow(); h.linkDropped(); XCTAssertNil(h.number); XCTAssertTrue(h.keyNote?.contains("Try again") == true)
    }

    private func said(_ seq: UInt16, _ result: UInt8) -> Frame { Frame(stream: 0xFF, type: .key, seq: seq, payload: Data([4, result])) }
    private func allowed(_ seq: UInt16, _ k: WatchKey) -> Frame { Frame(stream: 0xFF, type: .key, seq: seq, payload: Data([4, 0]) + k.proof) }

    /// The watch's half of the exchange `allow()` has just begun: its number, and the key both now hold.
    private func offered() throws -> (UInt16, WatchKey) {
        let watch = P256.KeyAgreement.PrivateKey(), ask = try XCTUnwrap(posted.last)
        h.keyFrame(Frame(stream: 0xFF, type: .key, seq: ask.seq, payload: Data([2]) + watch.publicKey.rawRepresentation))
        let show = [UInt8](try XCTUnwrap(posted.last).payload), pub = Data(show[1..<65]), salt = Data(show[65...])
        XCTAssertEqual(Data(SHA256.hash(data: Data("web4 commit 25".utf8) + pub + salt)), Data(ask.payload.dropFirst()))
        let z = try watch.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: pub)).withUnsafeBytes { Data($0) }
        let sum = Data(SHA256.hash(data: pub + watch.publicKey.rawRepresentation + salt))
        return (ask.seq, WatchKey(bytes: Data(HMAC<SHA256>.authenticationCode(for: Data("web4 key 25".utf8) + sum, using: SymmetricKey(data: z)))))
    }

    /// Another app can ask under his exchange's number, and its answer comes to him. Once the watch's half is here only his own press counts.
    func testAnAnswerToAnotherAppsQuestionDoesNotEndHisOwn() throws {
        keys.delete(); make(); h.lilyOn = true; h.ping(hello(nil)); h.lens(true)
        h.allow(); h.keyFrame(said(posted.last!.seq, 4)); XCTAssertFalse(h.asking, "before the watch's half it is the answer to his own")
        h.allow(); h.keyFrame(said(posted.last!.seq, 1)); XCTAssertFalse(h.asking); XCTAssertNil(h.number)
        h.allow()
        var (seq, k) = try offered()
        let number = try XCTUnwrap(h.number), note = h.keyNote
        h.keyFrame(said(seq, 4))
        XCTAssertEqual(h.number, number); XCTAssertEqual(h.keyNote, note); XCTAssertTrue(h.asking)
        h.keyFrame(allowed(seq, k))
        XCTAssertNil(h.number); XCTAssertEqual(WatchKey.load(keys), k); XCTAssertTrue(h.hasKey)
        h.forget(); h.allow()
        (seq, k) = try offered()
        h.keyFrame(said(seq, 1)); h.allow()
        XCTAssertTrue(h.asking); XCTAssertNotEqual(posted.last?.seq, seq); XCTAssertNil(h.number)
        h.keyFrame(allowed(seq, k)); XCTAssertNil(WatchKey.load(keys), "the old question's answer, after he asked anew")
        let new = try offered().0
        h.keyFrame(said(new, 2)); XCTAssertNil(h.number); XCTAssertFalse(h.asking, "every other answer still ends it")
    }

    /// An `ASK` during an open question is answered 4 or 5, never 1 (web4_key.h), so a 1 is his own No or a question already over: no Allow can follow.
    func testAnAnswerOfNoEndsTheQuestion() throws {
        keys.delete(); make(); h.lilyOn = true; h.ping(hello(nil)); h.lens(true); h.allow()
        let (seq, k) = try offered()
        XCTAssertNotNil(h.number)
        h.keyFrame(said(seq, 1))
        XCTAssertNil(h.number, "no digits stand after a No"); XCTAssertFalse(h.asking); XCTAssertEqual(h.keyNote, KeyExchange.watchSays[1])
        h.keyFrame(allowed(seq, k)); XCTAssertNil(WatchKey.load(keys)); XCTAssertFalse(h.hasKey)
        h.allow(); XCTAssertTrue(h.asking, "he may ask again at once"); XCTAssertNotEqual(posted.last?.seq, seq)
    }

    func testAWatchThatDoesNotAnswerIsSaidWithWhatToDo() {
        keys.delete(); make(); h.lilyOn = true; h.ping(hello(nil)); h.allow()
        let end = Date().addingTimeInterval(60)
        while h.asking, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(h.keyNote, "The watch did not answer. Try again. If your watch shows no question, wait a minute first.")
    }

    func testOnlyTheWatchesSealedWordCountsForAFrameOfOurs() {
        begin(); mute = true
        page(#""k":"nav","d":"up""#); let nav = seq
        XCTAssertTrue(h.answer(.ack(nav, 0))); XCTAssertEqual(got(2), [], "a 0 to another app's frame under our number")
        XCTAssertTrue(h.answer(.ack(nav, 1))); XCTAssertTrue(h.on, "a 1 to another app's junk ended his session")
        XCTAssertTrue(h.answer(Frame(stream: 0xFF, type: .ack, seq: nav, payload: Data([1]) + Data(count: 8)))); XCTAssertTrue(h.on)
        XCTAssertFalse(h.answer(.ack(nav &+ 1000, 1)), "a SYNC's answer is still Relay's")
        XCTAssertTrue(h.answer(ack(nav, 0))); XCTAssertEqual(got(2), ["done"])
        XCTAssertFalse(h.answer(ack(nav, 0)), "and it counts once")
        page(#""k":"nav","d":"up""#); XCTAssertTrue(h.answer(ack(seq, 1))); XCTAssertFalse(h.on, "the watch's own 1 ends it")
        // nor does an unsealed word start one, or say the watch refuses
        now += 5000; h.tick(); let beat = seq
        XCTAssertTrue(h.answer(.ack(beat, 1))); XCTAssertNil(h.why)
        s = 0; page(#""k":"begin""#, sid: "b"); XCTAssertTrue(h.answer(.ack(seq, 0))); XCTAssertFalse(h.on)
        XCTAssertTrue(h.answer(ack(seq, 0))); XCTAssertTrue(h.on)
    }

    func testTakingBackThePermissionLetsGoOfAHeldFingerFirst() {
        begin()
        page(#""k":"grab","ph":"down","g":1,"x":0,"y":0"#); run(30)
        XCTAssertEqual(state["held"] as? Bool, true); played = []
        h.forget()
        XCTAssertEqual(played.map { [$0[0], $0[3]] }, [[3, 0]], "the let-go needs the key")
        XCTAssertFalse(h.on); XCTAssertNil(WatchKey.load(keys)); XCTAssertEqual(h.why, .key)
    }

    func testANoteSaidAgainIsCountedAndUndoIsOfThisSession() {
        begin()
        page(#""k":"say","text":"open notes""#); let first = state
        XCTAssertEqual(got(2), ["refused"]); XCTAssertEqual(first["note"] as? String, "Typing is off for now")
        run(300); XCTAssertEqual(state["f"] as? Int, first["f"] as? Int, "nothing new was said")
        page(#""k":"say","text":"open notes""#)
        XCTAssertEqual(state["note"] as? String, "Typing is off for now")
        XCTAssertGreaterThan(state["f"] as? Int ?? 0, first["f"] as? Int ?? .max)
        page(#""k":"nav","d":"up""#); run(30)
        begin("b"); page(#""k":"sys","a":"undo""#, sid: "b"); run(30)
        XCTAssertEqual(got(2).last, "refused"); XCTAssertEqual(state["note"] as? String, "Nothing to undo")
    }

    /// Found by playing the app's lines to the page: the note came before the watch's word, which then wiped it off his strip.
    func testANoteWaitsForTheWatchesWord() throws {
        begin(); lines = []
        press(now - 5); run(10)
        XCTAssertEqual(got(2), []); XCTAssertNotEqual(state["note"] as? String, "Pressed", "nobody has taken it yet")
        run(30)
        let said = lines.map(\.line), answer = said.firstIndex { $0.contains(#""k":"got""#) }, note = said.firstIndex { $0.contains("Pressed") }
        XCTAssertLessThan(try XCTUnwrap(answer), try XCTUnwrap(note))
        code = 4; press(now - 5); run(30); XCTAssertEqual(got(3), ["busy"])
        XCTAssertEqual(state["note"] as? String, "Your watch was busy. Not done")
        // what the watch did not take is never said to be done, in that line or any after it
        var x = 0.0, g = 0
        let acts: [(String, () -> Void)] = [("Pressed", { self.press(self.now - 5, x: x) }), ("Next", { self.page(#""k":"nav","d":"right""#) }), ("Home", { self.page(#""k":"sys","a":"home""#) }),
                                            ("Holding", { self.page("\"k\":\"grab\",\"ph\":\"down\",\"g\":\(g),\"x\":\(x),\"y\":0") }), ("Tapped", { self.press(self.now - 5, x: x, as: "tap") })]
        for (c, r, says) in [(UInt8(4), "busy", "Your watch was busy. Not done"), (2, "late", "Your watch did not say yes in time. Look before you pinch"), (3, "refused", "Your watch could not do that")] {
            g += 1
            for (word, act) in acts {
                code = 0
                if word == "Holding" { x += 4; page("\"k\":\"ptr\",\"x\":\(x),\"y\":0"); run(30) }
                lines = []; code = c; act(); run(1200)
                XCTAssertEqual(got(s), [r], word); XCTAssertEqual(state["note"] as? String, says, word); XCTAssertEqual(h.note, says, word)
                XCTAssertFalse(lines.contains { $0.line.contains(#""state""#) && $0.line.contains(word) }, "\(word), \(r)")
            }
            code = 0; press(now - 5, x: x, as: "tap"); run(30); XCTAssertEqual(got(s), ["done"], "the tap after a refused one, \(r)")
            page(#""k":"nav","d":"up""#); run(1200)   // the highlight again: the next pinch is a press
        }
        // two on their way: the newer one's word is not wiped by the older one's refusal
        mute = true
        page(#""k":"nav","d":"up""#); let older = seq
        page(#""k":"nav","d":"down""#); let newer = seq
        XCTAssertTrue(h.answer(ack(newer, 0))); XCTAssertTrue(h.answer(ack(older, 4)))
        XCTAssertEqual(got(s - 1), ["busy"]); XCTAssertEqual(got(s).last, "done"); XCTAssertEqual(state["note"] as? String, "Down")
        mute = false; page(#""k":"say","text":"play""#); XCTAssertEqual(state["note"] as? String, "PLAY", "what needs no watch is said at once")
    }

    private func tap(_ sid: String = "a") { press(now - 5, x: 4, as: "tap", sid: sid) }
    private func grab(_ ph: String, _ g: Int, x: Int = 4) { page("\"k\":\"grab\",\"ph\":\"\(ph)\",\"g\":\(g),\"x\":\(x),\"y\":0") }
    private func aim(_ sid: String = "a") { page(#""k":"ptr","x":4,"y":0"#, sid: sid); run(30) }
    private var buttons: [UInt8] { played.filter { $0[0] == 3 }.map { $0[3] } }

    /// The watch plays a let-go also when it answers it 4 or 2 (web4_pipe.h, web4HidAdmit): with the finger-down taken, the tap was made.
    func testALetGoTheWatchPlayedIsDoneWhenItsFingerDownWasTaken() {
        let look = "Your watch did not say yes in time. Look before you pinch"
        begin(); aim()
        for c in [UInt8(2), 4] {   // rising: each grab needs a newer id
            mute = true; tap(); var up = seq
            XCTAssertTrue(h.answer(ack(up - 1, 0))); XCTAssertTrue(h.answer(.ack(up, c))); XCTAssertEqual(got(s), [], "an unsealed word")
            XCTAssertTrue(h.answer(ack(up, c))); XCTAssertEqual(got(s), ["done"], "\(c)"); XCTAssertEqual(state["note"] as? String, "Tapped", "\(c)")
            run(50); grab("down", Int(c)); XCTAssertTrue(h.answer(ack(seq, 0)))
            run(50); grab("up", Int(c)); XCTAssertTrue(h.answer(ack(seq, c)))
            XCTAssertEqual(got(s), ["done"], "a hold's let-go, \(c)"); XCTAssertEqual(state["note"] as? String, "Let go")
            // the finger-down was refused: not done, whatever the let-go says
            run(50); tap(); up = seq
            XCTAssertTrue(h.answer(ack(up - 1, 4))); XCTAssertTrue(h.answer(ack(up, c))); XCTAssertEqual(got(s), ["busy"])
            // no word on the finger-down, or none on the let-go, or an unsealed one: nobody knows
            run(50); tap(); up = seq; mute = false
            XCTAssertTrue(h.answer(ack(up, c))); run(10_100); XCTAssertEqual(got(s), ["late"]); XCTAssertEqual(state["note"] as? String, look)
            mute = true; tap(); up = seq; mute = false
            XCTAssertTrue(h.answer(ack(up - 1, 0))); XCTAssertTrue(h.answer(.ack(up, c))); run(10_100)
            XCTAssertEqual(got(s), ["late"]); XCTAssertEqual(state["note"] as? String, look)
        }
    }

    /// His hand stays still, so no move of the pointer comes between.
    func testAPinchAfterARefusedOneIsTaken() {
        begin(); aim()
        for (c, r) in [(UInt8(2), "late"), (3, "refused"), (4, "busy")] {
            code = c; tap(); run(60); XCTAssertEqual(got(s), [r])
            code = 0; played = []; run(300); XCTAssertEqual(buttons, [], "nothing goes again by itself")
            tap(); run(60); XCTAssertEqual(got(s), ["done"], "a tap after \(r)"); XCTAssertEqual(buttons, [1, 0])
            code = c; tap(); run(60); code = 0; played = []
            grab("down", Int(c)); run(60); XCTAssertEqual(got(s), ["done"], "a grab after \(r)"); XCTAssertEqual(state["held"] as? Bool, true)
            grab("up", Int(c)); run(60); XCTAssertEqual(got(s), ["done"]); XCTAssertEqual(buttons, [1, 0]); XCTAssertEqual(state["held"] as? Bool, false)
        }
    }

    func testADragWhoseLastMoveIsRefusedIsNotDoneAndTheNextPinchIsWhole() {
        begin(); aim(); grab("down", 1); run(60)
        mute = true; played = []; grab("up", 1, x: 9)
        XCTAssertEqual(buttons, [1, 0])
        XCTAssertTrue(h.answer(ack(seq - 1, 4))); XCTAssertTrue(h.answer(ack(seq, 4)))
        XCTAssertEqual(got(s), ["busy"], "it was let go short of where he let go"); XCTAssertEqual(state["held"] as? Bool, false)
        mute = false; played = []; run(300); XCTAssertEqual(buttons, [])
        press(now - 5, x: 9, as: "tap"); run(100)
        XCTAssertEqual(got(s), ["done"]); XCTAssertEqual(buttons, [0, 1, 0]); XCTAssertEqual(played.first.map { Array($0[3...5]) }, [0, 0, 10], "the lost move first, with the finger up")
    }

    /// How far the pointer went with the finger down since `played` was emptied.
    private var dragged: Int {
        played.filter { $0[0] == 3 && $0[3] != 0 }.reduce(0) { (sum: Int, p: [UInt8]) -> Int in sum + Int(Int16(bitPattern: UInt16(p[4]) << 8 | UInt16(p[5]))) }
    }
    /// He closes his fingers at 4; the watch answers that frame `code` after `ms`, or never.
    private func close(_ g: Int, code c: UInt8 = 0, after ms: Int64? = nil) {
        code = 0; aim(); played = []; mute = true; grab("down", g); mute = false
        if let ms { slow = (now + ms, seq, c) }
    }
    /// `run`, with the slow answer in it.
    private func pass(_ ms: Int64) {
        for _ in 0..<(ms / 10) {
            run(10)
            if let a = slow, a.at <= now { slow = nil; XCTAssertTrue(h.answer(ack(a.seq, a.code))) }
        }
    }

    /// The watch plays any frame with the button down as a press, so none goes before it has said yes to the finger-down.
    func testAMoveBehindARefusedFingerDownIsNeverAPress() {
        begin()
        for (g, (c, r)) in [(UInt8(4), "busy"), (2, "late")].enumerated() {
            close(g + 1, code: c, after: 40); let down = s
            for x in 5...9 { pass(20); grab("move", g + 1, x: x) }
            pass(700)
            XCTAssertEqual(buttons, [1, 0], "the refused one and the let-go, \(c)"); XCTAssertEqual(got(down), [r]); XCTAssertEqual(state["held"] as? Bool, false)
            played = []; press(now - 5, x: 9, as: "tap"); run(100)
            XCTAssertEqual(got(s), ["done"]); XCTAssertEqual(buttons, [0, 1, 0]); XCTAssertEqual(played.first.map { Array($0[3...5]) }, [0, 0, 10], "the way his hand went, finger up")
        }
    }

    func testAHoldWhoseFingerDownHasNoAnswerIsNeverPressedLate() {
        begin()
        for (g, moving) in [false, true].enumerated() {
            close(g + 1); let down = s
            for i in 1...45 { pass(30); if moving || i % 8 == 0 { grab("move", g + 1, x: moving ? 4 + i : 4) } }   // still, he is reported at 500 ms
            XCTAssertEqual(buttons, [1, 0], moving ? "moving" : "still"); XCTAssertEqual(state["held"] as? Bool, false, "let go once the watch has")
            pass(10_000); XCTAssertEqual(buttons, [1, 0]); XCTAssertEqual(got(down), ["late"]); XCTAssertTrue(h.on)
            aim(); played = []; tap(); run(60); XCTAssertEqual(got(s), ["done"]); XCTAssertEqual(buttons, [1, 0], "and his next pinch is whole")
        }
    }

    func testADragWaitsForItsFingerDownAndArrivesWhole() {
        begin()
        for (g, ms) in [Int64(20), 60, 280, 900].enumerated() {
            close(g + 1, after: ms); let down = s
            var x = 4, first: Int64?
            let from = now + 10
            while now < from + 1000 {
                pass(10)
                if first == nil, buttons.count > 1 { first = now - from; XCTAssertEqual(buttons, [1, 1], "one frame, not a replay"); XCTAssertEqual(dragged, (x - 4) * 2, "the newest place") }
                if (now - from) % 30 == 0 { x += 1; grab("move", g + 1, x: x) }
            }
            print("DRAG answer after \(ms) ms: the first move, made 10 ms after the finger-down, went \(first ?? -1) ms later")
            XCTAssertEqual(first, ms - 10); XCTAssertEqual(got(down), ["done"])
            grab("up", g + 1, x: x + 3); run(60)
            XCTAssertEqual(got(s), ["done"]); XCTAssertEqual(dragged, (x - 1) * 2); XCTAssertEqual(buttons.last, 0); XCTAssertEqual(buttons.filter { $0 == 0 }.count, 1)
        }
        // one short move, then a still hand: too old when the answer comes, it goes with his let-go
        close(9, after: 400); pass(10); grab("move", 9, x: 9); pass(450); grab("up", 9, x: 9); run(60)
        XCTAssertEqual(got(s), ["done"]); XCTAssertEqual(dragged, 10); XCTAssertEqual(buttons, [1, 1, 0])
    }

    func testFingersOpenedBeforeTheAnswerAreACleanPressOrNone() {
        begin()
        // taken: the drag is whole, also when his hand was still before he opened it
        for (g, x) in [(1, 9), (2, 12)] {
            close(g, after: 280); pass(10); grab("move", g, x: 9); pass(230); grab("up", g, x: x); let up = s
            XCTAssertEqual(got(up), []); pass(100)
            XCTAssertEqual(buttons, [1, 1, 0]); XCTAssertEqual(dragged, (x - 4) * 2); XCTAssertEqual(got(up), ["done"])
        }
        // no move: the let-go waits for nothing
        close(3, after: 280); pass(20); grab("up", 3); XCTAssertEqual(buttons, [1, 0]); pass(300); XCTAssertEqual(got(s), ["done"])
        // refused, or never answered: the finger comes up, and nobody says done
        for (g, c) in [(4, UInt8(4)), (5, 2), (6, 9)] {
            close(g, code: c, after: c == 9 ? nil : 60); let down = s
            pass(10); grab("move", g, x: 9); pass(10); grab("up", g, x: 9); let up = s
            pass(400); XCTAssertEqual(buttons, [1, 0], "\(c)"); XCTAssertEqual(got(up), ["late"], "\(c)"); XCTAssertEqual(state["held"] as? Bool, false)
            pass(10_000); XCTAssertEqual(buttons, [1, 0]); XCTAssertEqual(got(down), [c == 4 ? "busy" : "late"])
        }
        // the permission taken back in that moment: the let-go goes while there is a key
        close(7); pass(10); grab("move", 7, x: 9); h.forget(); XCTAssertEqual(buttons, [1, 0]); XCTAssertFalse(h.on)
    }

    func testARefusedTapThenTheLinkLostLeavesNothingBehind() {
        begin(); aim(); code = 4; tap(); run(60); XCTAssertEqual(got(s), ["busy"])
        code = 0; played = []; up = false; h.linkDropped(); run(300); XCTAssertFalse(h.on)
        up = true; h.ping(hello(key)); run(300); XCTAssertEqual(buttons, [], "nothing of before the break")
        begin("b"); XCTAssertTrue(h.on); aim("b"); played = []
        tap("b"); run(60); XCTAssertEqual(got(s).last, "done"); XCTAssertEqual(buttons, [1, 0])
    }

    func testALineTooLongForTheRoadLosesItsNoteAndNotItself() {
        begin()
        page(#""k":"say","text":"name this short""#); XCTAssertEqual(state["note"] as? String, "Saved short for this app")
        page("\"k\":\"say\",\"text\":\"name this \(String(repeating: "x", count: 900))\"")
        XCTAssertEqual(got(3), ["done"]); XCTAssertEqual(state["note"] as? String, ""); XCTAssertEqual(state["on"] as? Bool, true)
        run(2500)
        XCTAssertTrue(lines.allSatisfy { $0.line.utf8.count <= Web4Relay.RoadLink.most }, "\(lines.map(\.line.utf8.count).max()!) bytes: RoadLink drops it without a word")
    }

    /// The page and the app against each other: every line the page's own code sent in a made-up sitting, at its own time, through
    /// this host. The page believed it was answered `want`; the app must say the same, and play a press only where the page asked.
    /// With REPLAY_DIR set, everything the app said back is kept, for the page's test to hear.
    func testTheRecordedPageIsAnsweredAsThePageBelieved() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("page-lines.jsonl")
        let rows = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { try JSONDecoder().decode(PageLine.self, from: Data($0.utf8)) }
        XCTAssertGreaterThan(rows.count, 40)
        let echo = try XCTUnwrap(handEcho(rows[0].line, now: 5)); XCTAssertTrue(echo.contains(#""p":5"#))   // the extension's half answers the first
        h.lens(false); now = rows[0].at - 500; make(); h.ping(hello(key)); told = []; lines = []; played = []; owing = []; h.lens(true)
        func to(_ t: Int64) {
            while now < t {
                now += 1
                for o in owing where o.at <= now { XCTAssertTrue(h.answer(ack(o.seq, 0))) }
                owing.removeAll { $0.at <= now }
                if now % 50 == 0 { h.tick() }
            }
        }
        var out: [[String: Any]] = [], asked = 0
        func keep(_ after: Int) { for l in lines { out.append(["at": l.at, "after": after, "line": l.line]) }; lines = [] }
        for (i, r) in rows.enumerated().dropFirst() {
            to(r.at); keep(i - 1)
            let m = try XCTUnwrap(LensMessage(r.line), "line \(i) is not read"); XCTAssertNotEqual(m.what, .unknown, "line \(i): \(r.line)")
            h.hear(r.line)
            if case .event(.press) = m.what { asked += 1 }
            if case .event(.grab(.down, _, _, _)) = m.what { asked += 1 }
            keep(i)
        }
        to(now + 1500); keep(rows.count - 1)
        XCTAssertFalse(h.on)
        for (i, r) in rows.enumerated() {
            guard let want = r.want, let m = LensMessage(r.line) else { continue }
            // his leaving takes the let-go's answer with it when both come at once: the page has left too, and hears neither
            let left = rows[(i + 1)...].first.map { $0.at == r.at && LensMessage($0.line)?.what == .end } ?? false
            XCTAssertEqual(got(Int(m.n)).first, left ? nil : want, "line \(i): \(r.line)")
        }
        // a press is Space, Return, or a button that was up going down
        var down = false, presses = 0
        for p in played {
            if p[0] == 1, p[3] == 7, [0x28, 0x2C].contains(p[6]) { presses += 1 }
            if p[0] == 3 { if p[3] != 0, !down { presses += 1 }; down = p[3] != 0 }
            XCTAssertNotEqual(p[0], 2, "typed")
        }
        XCTAssertFalse(down); XCTAssertEqual(presses, asked + 3, "his pinches and grabs, and three taps in the match: one, then one and the bridge")
        // how each reason sounds
        let reasons: [(String, () -> Void)] = [("switch", { self.h.lilyOn = false }), ("key", { self.h.lilyOn = true; self.h.ping(self.hello(nil)) }), ("other", { self.h.ping(self.hello(WatchKey(bytes: Data(count: 32)))) }),
                                               ("watch", { self.up = false; self.h.linkDropped() }), ("old", { self.up = true; self.h.ping(Data([0x77, 0x34])); self.now += 15_000; self.h.ping(Data([0x77, 0x34])) })]
        for (why, make) in reasons { make(); h.tick(); out.append(["why": why, "line": try XCTUnwrap(lines.last?.line)]); lines = []; now += 1100 }
        out.append(["why": "asleep", "line": Web4RelayTests.AppRoad.away(now)])
        guard let dir = ProcessInfo.processInfo.environment["REPLAY_DIR"] else { return }
        let text = try out.map { String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self) + "\n" }.joined()
        try text.write(to: URL(fileURLWithPath: dir).appendingPathComponent("app-lines.jsonl"), atomically: true, encoding: .utf8)
    }
}
