import Security
import XCTest
@testable import Web4Relay

private func act(_ seq: UInt16, kind: UInt8, part: UInt8, last: Bool, id: String, _ text: String) -> Data {
    let head: [UInt8] = [kind, part | (last ? 0x80 : 0), UInt8(id.utf8.count)]
    return Frame(stream: 0xFF, type: .act, seq: seq, payload: Data(head) + Data(id.utf8) + Data(text.utf8)).bytes
}

final class ActTests: XCTestCase {
    func testPiecesJoinInOrderIntoOneAction() {
        let r = PipeRouter()
        XCTAssertEqual(r.receive(act(4, kind: 7, part: 0, last: false, id: "evt_1", "Wait until ")), [])
        XCTAssertEqual(r.receive(act(4, kind: 7, part: 1, last: true, id: "evt_1", "morning.")),
                       [.action(WatchAction(seq: 4, kind: 7, id: "evt_1", text: "Wait until morning."))])
        XCTAssertEqual(r.receive(act(5, kind: 2, part: 0, last: true, id: "evt_2", "")),
                       [.action(WatchAction(seq: 5, kind: 2, id: "evt_2", text: ""))])
    }

    func testOutOfOrderMalformedOrOffStreamDropsTheAction() {
        let r = PipeRouter()
        XCTAssertEqual(r.receive(act(1, kind: 3, part: 1, last: true, id: "", "late")), [])          // no first piece
        _ = r.receive(act(2, kind: 3, part: 0, last: false, id: "", "a"))
        XCTAssertEqual(r.receive(act(3, kind: 3, part: 1, last: true, id: "", "b")), [])             // another seq
        _ = r.receive(act(6, kind: 3, part: 0, last: false, id: "", "a"))
        XCTAssertEqual(r.receive(act(6, kind: 7, part: 1, last: true, id: "", "b")), [])             // kind changed
        XCTAssertEqual(r.receive(Frame(stream: 0xFF, type: .act, seq: 7, payload: Data([1, 0x80, 9, 65])).bytes), [])  // id past the end
        XCTAssertEqual(r.receive(Frame(stream: 0, type: .act, seq: 8, payload: Data([3, 0x80, 0])).bytes), [])  // not the link stream
        _ = r.receive(act(9, kind: 3, part: 0, last: false, id: "", "a"))
        _ = r.linkDropped()
        XCTAssertEqual(r.receive(act(9, kind: 3, part: 1, last: true, id: "", "b")), [])             // the drop forgot it
    }

    func testWatchAckToASyncIsPassedUp() {
        XCTAssertEqual(PipeRouter().receive(Frame(stream: 0xFF, type: .ack, seq: 12, payload: Data([1])).bytes), [.watchAck(Frame(stream: 0xFF, type: .ack, seq: 12, payload: Data([1])))])
    }
}

final class MappingTests: XCTestCase {
    private let cards: [String: CardButtons] = [
        "evt_a": CardButtons(yes: "Yes, land it now", no: "Don\u{2019}t \u{2014} wait"),
        "evt_c": CardButtons(options: ["Monday", "Tuesday", "Thursday"]),
        "evt_d": CardButtons(yes: "Same", no: "Same"),
        "answer-12": CardButtons(yes: "Got it"),   // an answer card: one button, no "no"
    ]

    /// Piece 7 item 1 (READ-WATCH-REPLIES-FIX1 M2): the watch sends the CHOICE ("yes", "no", "1" to "3", PIPE.md v1d),
    /// never the button's words; the phone maps it to the card's button and refuses anything else as before.
    func testCardAnswersMapTheWatchsChoiceNotTheWords() {
        var n = NonceBook()
        func step(_ id: String, _ text: String) -> DoorStep {
            DoorStep.step(for: WatchAction(seq: 1, kind: 1, id: id, text: text), cards: cards, nonces: &n)
        }
        func sent(_ id: String, _ choice: AnyHashable) -> DoorStep {
            .door(command: "watch_card_answer", args: ["cardHandle": id, "choice": choice], nonceKey: nil)
        }
        XCTAssertEqual(step("answer-12", "yes"), sent("answer-12", "yes"), "Got it is pressed from the watch")
        for refused in ["no", "1", "Got it", "Yes", ""] {
            XCTAssertEqual(step("answer-12", refused), .refuse(DoorStep.notOnCard), refused)
        }
        XCTAssertEqual(step("evt_a", "yes"), sent("evt_a", "yes"))
        XCTAssertEqual(step("evt_a", "no"), sent("evt_a", "no"))
        XCTAssertEqual(step("evt_a", "Yes, land it now"), .refuse(DoorStep.notOnCard), "words are not a choice")
        XCTAssertEqual(step("evt_c", "1"), sent("evt_c", 1))
        XCTAssertEqual(step("evt_c", "3"), sent("evt_c", 3))
        for refused in ["0", "4", "01", "+2", "yes", "no", "Tuesday"] {
            XCTAssertEqual(step("evt_c", refused), .refuse(DoorStep.notOnCard), refused)
        }
        XCTAssertEqual(step("evt_d", "no"), sent("evt_d", "no"), "two buttons with the same words are told apart by the choice")
        XCTAssertEqual(step("evt_zz", "yes"), .refuse(DoorStep.gone), "FIX1 S6: answered or cleared elsewhere")
        XCTAssertEqual(DoorStep.gone, "That card is no longer waiting.")
    }

    /// FIX1 S6: a card the phone has not seen, before its first sync since launch (iOS may have woken the app for this
    /// very press), is looked for after a sync, never refused at once.
    func testAMissingCardSyncsFirstOnceAfterALaunch() {
        func press(_ id: String, kind: UInt8 = 1) -> WatchAction { WatchAction(seq: 1, kind: kind, id: id, text: "yes") }
        XCTAssertTrue(DoorStep.syncFirst(press("evt_zz"), cards: cards, synced: false))
        XCTAssertFalse(DoorStep.syncFirst(press("evt_zz"), cards: cards, synced: true), "synced: no longer waiting")
        XCTAssertFalse(DoorStep.syncFirst(press("evt_a"), cards: cards, synced: false), "a card it has goes at once")
        XCTAssertFalse(DoorStep.syncFirst(press("", kind: 3), cards: cards, synced: false))
    }

    /// FIX2 S-b: a press while the phone holds no credential (it has no cards and cannot sync) says to pair.
    func testAPressWithNoPairingSaysToPair() {
        var n = NonceBook()
        let press = WatchAction(seq: 1, kind: 1, id: "evt_zz", text: "yes")
        XCTAssertEqual(DoorStep.step(for: press, cards: [:], nonces: &n, paired: false), .refuse(DoorStep.pairFirst))
        XCTAssertEqual(DoorStep.pairFirst, "Pair your account in the app first.")
        XCTAssertEqual(DoorStep.step(for: press, cards: [:], nonces: &n, paired: true), .refuse(DoorStep.gone), "paired: gone")
    }

    func testWordsKeepTheirNonceUntilTheDoorAnswers() {
        var n = NonceBook()
        let say = WatchAction(seq: 1, kind: 7, id: "evt_a", text: "Wait until morning.")
        guard case .door(let cmd, let args, let key?) = DoorStep.step(for: say, cards: cards, nonces: &n) else { return XCTFail() }
        XCTAssertEqual(cmd, "watch_say")
        XCTAssertEqual(args["cardHandle"], AnyHashable("evt_a"))
        let nonce = args["nonce"]
        // a retry (a new ACT seq, same words) before the door answered is the same turn
        guard case .door(_, let again, _) = DoorStep.step(for: WatchAction(seq: 2, kind: 7, id: "evt_a", text: "Wait until morning."),
                                                         cards: cards, nonces: &n) else { return XCTFail() }
        XCTAssertEqual(again["nonce"], nonce)
        n.settle(key)
        guard case .door(_, let fresh, _) = DoorStep.step(for: say, cards: cards, nonces: &n) else { return XCTFail() }
        XCTAssertNotEqual(fresh["nonce"], nonce)
        let s = fresh["nonce"] as? String ?? ""
        XCTAssertTrue((1...128).contains(s.count) && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
    }

    func testPhoneAndUnknownKinds() {
        var n = NonceBook()
        XCTAssertEqual(DoorStep.step(for: WatchAction(seq: 2, kind: 2, id: "evt_a", text: ""), cards: cards, nonces: &n), .notify(handle: "evt_a"))
        XCTAssertEqual(DoorStep.cardURL("evt a&b")?.absoluteString, "https://app.web4guru.com/?card=evt%20a%26b")
        guard case .refuse = DoorStep.step(for: WatchAction(seq: 3, kind: 4, id: "", text: ""), cards: cards, nonces: &n) else { return XCTFail() }
    }

    /// Item 2: a tap sends the prompt's place on the menu the watch drew and that menu's version, never its words.
    func testPromptTapSendsItsPlaceAndVersionNeverTheText() {
        var n = NonceBook()
        let long = String(repeating: "a", count: 298) + "\u{2026} and more"   // the watch keeps 298 + nothing: "..." does not fit
        let menu = PromptMenu(texts: ["Where are we on everything?", "Land it \u{2014} tonight", long], version: "0a1b2c3d4e5f")
        guard case .door(let cmd, let args, let key?) = DoorStep.step(for: WatchAction(seq: 1, kind: 3, id: "", text: "Land it - tonight"),
                                                                     cards: cards, menu: menu, nonces: &n) else { return XCTFail() }
        XCTAssertEqual(cmd, "watch_say")
        XCTAssertEqual(args["fromMenu"], AnyHashable(1))
        XCTAssertEqual(args["promptsVersion"], AnyHashable("0a1b2c3d4e5f"))
        XCTAssertNil(args["text"], "never the menu's text, never both")
        XCTAssertNil(args["cardHandle"])
        XCTAssertNotNil(args["nonce"])
        n.settle(key)
        // the watch's 300-byte cut, as its web4Ascii makes it
        guard case .door(_, let cut, _) = DoorStep.step(for: WatchAction(seq: 2, kind: 3, id: "", text: String(repeating: "a", count: 298)),
                                                        cards: cards, menu: menu, nonces: &n) else { return XCTFail() }
        XCTAssertEqual(cut["fromMenu"], AnyHashable(2))
        // words that are not on the menu the watch was sent: refused on the phone, nothing called
        XCTAssertEqual(DoorStep.step(for: WatchAction(seq: 3, kind: 3, id: "", text: "Something else"), cards: cards, menu: menu, nonces: &n),
                       .refuse(DoorStep.menuChanged))
        XCTAssertEqual(DoorStep.step(for: WatchAction(seq: 4, kind: 3, id: "", text: "Where are we?"), cards: cards, nonces: &n),
                       .refuse(DoorStep.menuChanged), "no menu sent yet")
        // a door that names no version gets none
        guard case .door(_, let old, _) = DoorStep.step(for: WatchAction(seq: 5, kind: 3, id: "", text: "Where are we on everything?"),
                                                        cards: cards, menu: PromptMenu(texts: menu.texts, version: nil), nonces: &n) else { return XCTFail() }
        XCTAssertEqual(old["fromMenu"], AnyHashable(0))
        XCTAssertNil(old["promptsVersion"])
        XCTAssertNil(old["text"])
    }

    /// FIX1 must 1: two prompts whose words differ only where the watch folds to "?" are refused on the phone, never sent
    /// as the other entry; exact duplicates send the same words, so either place is fine.
    func testLookAlikePromptsAreRefusedNeverSentAsTheOther() {
        var n = NonceBook()
        for (a, b, tapped) in [("Send the \u{20AC} report", "Send the \u{A3} report", "Send the ? report"),
                               ("Call Ren\u{E9}e", "Call Ren\u{E8}e", "Call Ren?e"),
                               ("Done \u{1F44D}", "Done \u{1F44E}", "Done ?")] {
            XCTAssertEqual(watchASCII(a, cap: 300), tapped)
            XCTAssertEqual(watchASCII(b, cap: 300), tapped)
            let menu = PromptMenu(texts: ["Where are we?", a, b], version: "0a1b2c3d4e5f")
            XCTAssertEqual(DoorStep.step(for: WatchAction(seq: 1, kind: 3, id: "", text: tapped), cards: [:], menu: menu, nonces: &n),
                           .refuse(DoorStep.lookAlike), a)
        }
        let dup = PromptMenu(texts: ["Same words", "Other", "Same words"], version: "0a1b2c3d4e5f")
        guard case .door(_, let args, _) = DoorStep.step(for: WatchAction(seq: 2, kind: 3, id: "", text: "Same words"),
                                                         cards: [:], menu: dup, nonces: &n) else { return XCTFail() }
        XCTAssertEqual(args["fromMenu"], AnyHashable(0))
        XCTAssertNotEqual(DoorStep.lookAlike, DoorStep.menuChanged, "not the resync line: the menu did not change")
    }

    func testMenuAndItsVersionFromTheSync() {
        let with = Data(#"{"prompts":[{"label":"A","hint":"","text":"Say A"},{"label":"B","hint":"","text":"Say B"}],"promptsVersion":"abc123abc123"}"#.utf8)
        XCTAssertEqual(PromptMenu.from(syncResult: with), PromptMenu(texts: ["Say A", "Say B"], version: "abc123abc123"))
        XCTAssertEqual(PromptMenu.from(syncResult: Data(#"{"prompts":[],"promptsVersion":""}"#.utf8)), PromptMenu(texts: [], version: ""))
        XCTAssertEqual(PromptMenu.from(syncResult: Data(#"{"prompts":[{"label":"A","text":"Say A"}]}"#.utf8)).version, nil,
                       "absent: a door before the menu version")
    }

    /// Item 3: a card the door marks `phone` is answered on the phone; a door that says so is shown, never retried.
    func testPhoneCardsAreAnsweredOnThePhone() {
        var n = NonceBook()
        let json = Data(#"{"cards":[{"handle":"h1","answer":"here","yes":"Approve"},{"handle":"h2","answer":"phone"},{"handle":"h3"}]}"#.utf8)
        let cards = CardButtons.from(syncResult: json)
        XCTAssertEqual(cards["h2"]?.phone, true)
        XCTAssertEqual(cards["h3"]?.phone, true, "anything but here is phone, as the watch reads it")
        XCTAssertEqual(DoorStep.step(for: WatchAction(seq: 1, kind: 1, id: "h2", text: "yes"), cards: cards, nonces: &n), .refuse(DoorStep.onPhone))
        guard case .door = DoorStep.step(for: WatchAction(seq: 2, kind: 1, id: "h1", text: "yes"), cards: cards, nonces: &n) else { return XCTFail() }
        for (code, message) in [("approve_on_phone", "Approve this on your phone"),
                                ("change_on_phone", "Change your answer on your phone."),
                                ("open_on_phone", "This card could not be answered from the watch. Open it on your phone.")] {
            let o = DoorOutcome.parse(status: 200, retryAfter: nil,
                                      body: Data("{\"ok\":false,\"error\":{\"code\":\"\(code)\",\"message\":\"\(message)\"}}".utf8))
            XCTAssertEqual(o, .refused(message))
            XCTAssertEqual(o.ack.code, 1, "refused: the watch shows the line and does not try again")
            XCTAssertEqual(o.ack.line, message)
        }
    }

    func testSyncResultGivesTheCardsButtons() {
        let json = Data(#"{"cards":[{"handle":"h1","answer":"here","yes":"Approve","no":"Decline"},{"handle":"h2","answer":"here","options":["A","B"]},{"kind":"no handle"}]}"#.utf8)
        XCTAssertEqual(CardButtons.from(syncResult: json), ["h1": CardButtons(yes: "Approve", no: "Decline"), "h2": CardButtons(options: ["A", "B"])])
    }
}

/// Items 4 and 6: one sync at a time, the 60 a minute, a 429's wait, and the watch not switched on.
final class PaceTests: XCTestCase {
    func testWorstCaseStaysInside60CallsAMinute() {
        var budget = CallBudget()
        let start = Date()
        var made: [(at: TimeInterval, pressed: Bool)] = []
        var talkFree = 0.0, syncFree = 0.0, pressFree = 0.0   // when each caller may ask again
        // ten minutes, every 50 ms: the talk sender and the sync loop ask the moment they may (answers come at once),
        // and he presses every second
        for step in 0..<12000 {
            let t = Double(step) * 0.05
            for which in 0..<3 {
                let pressed = which == 2
                let free = [talkFree, syncFree, pressFree][which]
                guard t >= free, !pressed || step % 20 == 0 else { continue }
                if let wait = budget.take(at: start.addingTimeInterval(t), pressed: pressed) {
                    if !pressed { if which == 0 { talkFree = t + wait } else { syncFree = t + wait } }
                } else {
                    made.append((t, pressed))
                }
            }
        }
        var worst = 0, worstBackground = 0
        for (i, c) in made.enumerated() {
            let window = made[i...].prefix { $0.at < c.at + 60 }
            worst = max(worst, window.count)
            worstBackground = max(worstBackground, window.filter { !$0.pressed }.count)
        }
        XCTAssertLessThanOrEqual(worst, 58, "never more than 58: a margin of 2 under the dispatcher's 60 (FIX1 should 6)")
        XCTAssertGreaterThan(worst, 48, "presses still go on top of a full background")
        XCTAssertLessThanOrEqual(worstBackground, 48)
        XCTAssertGreaterThanOrEqual(made.filter(\.pressed).count, 90, "his presses find about 10 a minute")
    }

    func testHeldSyncBacksOffWhenAnsweredAtOnce() {
        let ok = DoorOutcome.ok(Data("{}".utf8))
        XCTAssertEqual(Relay.heldSyncGap(ok, waited: 8, newLine: false), 2)
        XCTAssertEqual(Relay.heldSyncGap(ok, waited: 0.2, newLine: true), 2)
        XCTAssertEqual(Relay.heldSyncGap(ok, waited: 0.2, newLine: false), 15, "another call holds the one wait: back off")
        XCTAssertEqual(Relay.heldSyncGap(.unreached, waited: 0, newLine: false), 5)
        XCTAssertEqual(Relay.heldSyncGap(.broken, waited: 0, newLine: false), 5)
    }

    func testA429WaitsTheTimeItNames() {
        var p = DoorPause()
        let t = Date()
        XCTAssertFalse(p.note(.busy(retryAfter: 42, "Slow down."), at: t))
        XCTAssertFalse(p.open(at: t.addingTimeInterval(41)))
        XCTAssertTrue(p.open(at: t.addingTimeInterval(42)))
        XCTAssertEqual(p.line, "Slow down.")
    }

    func testSwitchedOffSaysSoStopsCallingAndKeepsThePairing() {
        // the dispatcher's 501 with nobody on the switch, or this business not on it
        let body = Data(#"{"ok":false,"error":{"code":"not_implemented","message":"Command 'watch_sync' is not implemented in the translation layer"}}"#.utf8)
        let off = DoorOutcome.parse(status: 501, retryAfter: nil, body: body)
        XCTAssertEqual(off, .switchedOff)
        XCTAssertEqual(off.ack.line, "Web4 has not turned the watch on for this account yet")
        var p = DoorPause()
        let t = Date()
        XCTAssertFalse(p.note(off, at: t), "the pairing is kept")
        XCTAssertEqual(p.line, DoorOutcome.offLine)
        XCTAssertFalse(p.open(at: t.addingTimeInterval(599)))
        XCTAssertTrue(p.open(at: t.addingTimeInterval(600)))
        XCTAssertFalse(p.note(off, at: t.addingTimeInterval(600)))
        XCTAssertFalse(p.open(at: t.addingTimeInterval(600 + 1199)), "then 20 minutes")
        var t2 = t.addingTimeInterval(1800), waits: [TimeInterval] = []
        for _ in 0..<4 { _ = p.note(off, at: t2); waits.append(p.until.timeIntervalSince(t2).rounded()); t2 = p.until }
        XCTAssertEqual(waits, [2400, 3600, 3600, 3600], "doubling, at most an hour")
        _ = p.note(.ok(Data("{}".utf8)), at: t2)
        _ = p.note(off, at: t2)
        XCTAssertEqual(p.until.timeIntervalSince(t2), 600, accuracy: 0.001, "an ok starts over at 10 minutes")
        XCTAssertTrue(p.note(.unpaired, at: t2), "only a 401 forgets the credential")
    }

    /// FIX1 should 2: opening the app (or a new pairing) clears a 501's wait so the phone asks now; the doubling stays,
    /// and a 429's wait is never cleared.
    func testOpeningTheAppTriesNowInsideA501() {
        var p = DoorPause()
        let t = Date()
        _ = p.note(.switchedOff, at: t)
        XCTAssertTrue(p.off(at: t.addingTimeInterval(5)))
        p.tryNow()
        XCTAssertTrue(p.open(at: t.addingTimeInterval(5)))
        XCTAssertFalse(p.off(at: t.addingTimeInterval(5)))
        _ = p.note(.switchedOff, at: t.addingTimeInterval(5))
        XCTAssertEqual(p.until.timeIntervalSince(t.addingTimeInterval(5)), 1200, accuracy: 0.001, "the doubling is kept")
        var q = DoorPause()
        _ = q.note(.busy(retryAfter: 42, "Slow down."), at: t)
        _ = q.note(.switchedOff, at: t)
        q.tryNow()
        XCTAssertFalse(q.open(at: t.addingTimeInterval(41)), "a 429 still waits its Retry-After")
        XCTAssertEqual(q.line, "Slow down.")
        XCTAssertTrue(q.open(at: t.addingTimeInterval(42)))
    }

    /// FIX1 should 3: a press refused by the phone's own budget is answered alone; it pauses no other call.
    func testAPressWithNoRoomPausesNothing() {
        var p = DoorPause()
        let t = Date()
        XCTAssertFalse(p.note(CallBudget.full, at: t))
        XCTAssertTrue(p.open(at: t), "sync and talk go on")
        XCTAssertEqual(CallBudget.full.ack.code, 1)
        XCTAssertEqual(CallBudget.full.ack.line, "The watch has used its calls for this minute. Try again soon.")
        // the old answer, a made-up 429, paused every call
        _ = p.note(.busy(retryAfter: 30, "x"), at: t)
        XCTAssertFalse(p.open(at: t))
    }

    /// FIX1 should 5: a call that waited for room and found a pause is never made: `.held`, answered as not reached.
    func testAHeldCallIsNeverMadeAndPausesNothing() {
        var p = DoorPause()
        XCTAssertFalse(p.note(.held, at: Date()))
        XCTAssertTrue(p.open(at: Date()))
        XCTAssertEqual(DoorOutcome.held.ack.code, 2)
    }
}

final class AckTests: XCTestCase {
    private func parse(_ status: Int?, _ body: String?, retry: String? = nil) -> DoorOutcome {
        DoorOutcome.parse(status: status, retryAfter: retry, body: body.map { Data($0.utf8) })
    }

    func testZeroOnlyWhenTheDoorSaidOk() {
        let ok = parse(200, #"{"ok":true,"result":{"ok":true,"line":"Sent.","b":"x/y"}}"#)
        XCTAssertEqual(ok, .ok(Data(#"{"b":"x/y","line":"Sent.","ok":true}"#.utf8)))
        XCTAssertEqual(ok.ack.code, 0)
        XCTAssertNil(ok.ack.line)
        XCTAssertEqual(parse(200, #"{"result":{}}"#).ack.code, 2)                       // no ok: not the contract
        XCTAssertEqual(parse(200, #"{"ok":true,"result":{"ok":false}}"#).ack.code, 2)
    }

    func testRefusalIsOneWithTheDoorsPlainMessage() {
        let r = parse(200, #"{"ok":false,"error":{"code":"approve_on_phone","message":"Approve this on your phone"}}"#)
        XCTAssertEqual(r.ack.code, 1)
        XCTAssertEqual(r.ack.line, "Approve this on your phone")   // the message, never the code
        let busy = parse(429, #"{"ok":false,"error":{"code":"rate_limited","message":"Slow down."}}"#, retry: "30")
        XCTAssertEqual(busy, .busy(retryAfter: 30, "Slow down."))
        XCTAssertEqual(busy.ack.code, 1)
        XCTAssertEqual(parse(429, nil, retry: "Wed, 21 Oct 2026 07:28:00 GMT"), .busy(retryAfter: 60, "Web4 is busy. Try again in a minute."))
        XCTAssertEqual(parse(401, #"{"ok":false,"error":{"code":"unauthenticated","message":"x"}}"#), .unpaired)
        XCTAssertEqual(parse(501, nil), .switchedOff)
        XCTAssertEqual(parse(501, nil).ack.line, "Web4 has not turned the watch on for this account yet")
    }

    func testTwoWhenWeb4WasNotReached() {
        XCTAssertEqual(parse(nil, nil).ack.code, 2)                                      // timeout or no network
        XCTAssertEqual(parse(302, #"{"ok":true,"result":{}}"#).ack.code, 2)              // a redirect is never followed
        XCTAssertEqual(parse(502, "<html>bad gateway</html>").ack.code, 2)
        XCTAssertNil(parse(502, "<html>").ack.line)
    }

    /// FIX2 S-c: Web4 answered but not readably (a 5xx that is not JSON; the door's JSON with no readable result): named
    /// "Web4 answered with an error" on the phone; the watch still gets ACK 2, no line. No answer, a redirect, or a 200 page
    /// that is not JSON (a hotel's Wi-Fi) stays "not reached".
    func testAnAnswerThePhoneCannotReadIsNamedButAckedAsNotReached() {
        for o in [parse(502, "<html>bad gateway</html>"), parse(503, nil), parse(500, #"{"error":"x"}"#),
                  parse(200, #"{"ok":true,"result":{"ok":false}}"#), parse(200, #"{"ok":true}"#), parse(500, #"{"ok":false}"#)] {
            XCTAssertEqual(o, .broken)
            XCTAssertTrue(o.ack.code == 2 && o.ack.line == nil)
        }
        for o in [parse(nil, nil), parse(302, #"{"ok":true,"result":{}}"#), parse(200, "<html>sign in to the Wi-Fi</html>"),
                  parse(404, "<html>")] {
            XCTAssertEqual(o, .unreached)
        }
        var p = DoorPause()
        XCTAssertFalse(p.note(.broken, at: Date()))
        XCTAssertTrue(p.open(at: Date()), "pauses nothing")
        XCTAssertEqual(DoorOutcome.brokenLine, "Web4 answered with an error")
    }

    func testAckAndLineFrames() {
        XCTAssertEqual([UInt8](Frame.ack(0x0102, 1).bytes), [0xFF, 8, 1, 2, 1])
        let line = Frame.line(seq: 3, buzz: 1, from: "Web4", text: String(repeating: "\u{2014}", count: 100), maxPayload: 50)
        XCTAssertLessThanOrEqual(line.payload.count, 50)
        XCTAssertEqual([UInt8](line.payload.prefix(6)), [1, 4] + Array("Web4".utf8))
        XCTAssertNotNil(String(data: line.payload.dropFirst(6), encoding: .utf8))         // cut on a character
    }
}

final class SyncTests: XCTestCase {
    func testNeverTheSameAnswerTwice() {
        var g = SyncGate()
        let a = Data(#"{"waiting":1}"#.utf8), b = Data(#"{"waiting":2}"#.utf8)
        XCTAssertTrue(g.shouldSend(a))
        XCTAssertFalse(g.shouldSend(a))
        XCTAssertTrue(g.shouldSend(b))
        XCTAssertFalse(g.shouldSend(b))
        g.reset()                       // the link came up again: the first answer always goes
        XCTAssertTrue(g.shouldSend(b))
    }

    func testSyncPiecesCarryTheBytesUnchanged() {
        let json = Data((0..<1000).map { _ in UInt8(ascii: "x") })
        let frames = Frame.sync(seq: 9, json: json, maxPayload: 240)!
        XCTAssertEqual(frames.count, 5)                                                   // 239 per piece
        XCTAssertTrue(frames.allSatisfy { $0.stream == 0xFF && $0.type == .sync && $0.seq == 9 })
        XCTAssertEqual(frames.map { $0.payload.first! }, [0, 1, 2, 3, 0x84] as [UInt8])
        XCTAssertEqual(frames.reduce(Data()) { $0 + $1.payload.dropFirst() }, json)
        XCTAssertNil(Frame.sync(seq: 1, json: Data(count: 24_001), maxPayload: 240))      // over the ruled bound
        XCTAssertNil(Frame.sync(seq: 1, json: Data(count: 2_000), maxPayload: 16))        // more than 128 pieces
        XCTAssertNil(Frame.sync(seq: 1, json: Data(), maxPayload: 240))
    }
}

final class CredentialTests: XCTestCase {
    private let store = CredentialStore(service: "web4.relay.test-credential")
    private let value = "test-cred-" + UUID().uuidString

    override func tearDown() { store.delete() }

    func testKeptInTheKeychainOnThisDeviceOnlyAndNowhereElse() throws {
        XCTAssertNil(store.load())
        XCTAssertTrue(store.save(value))
        XCTAssertEqual(store.load(), value)
        XCTAssertEqual(store.accessibility(), kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertTrue(store.save(value + "2"))                                            // a new pairing replaces the old
        XCTAssertEqual(store.load(), value + "2")

        // no value in UserDefaults, in the app's only log, in the store's own description, or in any file of the app
        let defaults = UserDefaults.standard.dictionaryRepresentation().values.map { "\($0)" }.joined()
        XCTAssertFalse(defaults.contains(value))
        XCTAssertFalse(Relay.shared.speech.log.joined().contains(value))
        XCTAssertFalse(String(describing: store).contains(value))
        let needle = Data(value.utf8)
        let home = URL(fileURLWithPath: NSHomeDirectory())
        guard let files = FileManager.default.enumerator(at: home, includingPropertiesForKeys: nil) else { return XCTFail("no home") }
        for case let file as URL in files {
            guard let d = try? Data(contentsOf: file, options: .mappedIfSafe), d.count < 20_000_000 else { continue }
            XCTAssertNil(d.range(of: needle), file.lastPathComponent)
        }

        store.delete()
        XCTAssertNil(store.load())
    }
}

/// Piece 7 items 4 and 5: the Pair button with the watch connected, and what every sync carries.
final class Piece7RelayTests: XCTestCase {
    /// FAULTS 448: connected, the button never starts a search the watch cannot answer; it says so and offers Pair again.
    func testThePairButtonSaysConnectedAndOffersPairAgain() {
        XCTAssertEqual(Relay.Link.paired.rawValue, "Connected")
        XCTAssertEqual(Relay.Link.paired.pairButton, "Pair again")
        XCTAssertEqual(Relay.Link.connected.pairButton, "Pair again")
        for l in [Relay.Link.unpaired, .searching, .connecting, .off, .unauthorized] {
            XCTAssertEqual(l.pairButton, "Pair with the watch", l.rawValue)
        }
    }

    /// FIX1 S4: Pair again never drops a link that works, and never a talk (live, or held through a drop).
    func testPairAgainNeverDropsAWorkingLinkOrATalk() {
        XCTAssertEqual(Relay.pairRefusal(link: .paired, talking: false, pingAge: 0), "Connected")
        XCTAssertEqual(Relay.pairRefusal(link: .paired, talking: true, pingAge: 0), "Connected")
        XCTAssertEqual(Relay.pairRefusal(link: .connecting, talking: true, pingAge: 0), "A talk is on. End it on the watch first.")
        for l in [Relay.Link.unpaired, .searching, .connecting, .connected, .off] {
            XCTAssertNil(Relay.pairRefusal(link: l, talking: false, pingAge: 0), l.rawValue)
        }
    }

    /// FIX2 S-a: a link iOS shows connected whose watch has not PINGed for 45 s (three PINGs missed) is dead: Pair again
    /// runs, a talk on it too (no sound can come over it), so he is never stranded.
    func testPairAgainRunsOnALinkWhosePingsStopped() {
        XCTAssertEqual(Relay.pairRefusal(link: .paired, talking: false, pingAge: 44.9), "Connected")
        XCTAssertNil(Relay.pairRefusal(link: .paired, talking: false, pingAge: 45))
        XCTAssertNil(Relay.pairRefusal(link: .paired, talking: true, pingAge: 60))
        XCTAssertNil(Relay.pairRefusal(link: .paired, talking: false, pingAge: .infinity), "never PINGed")
        XCTAssertEqual(Relay.pairRefusal(link: .unpaired, talking: true, pingAge: 60), "A talk is on. End it on the watch first.",
                       "a talk held through a drop still waits for the watch")
    }

    /// `after` on every sync; the 8 s wait only in a talk; the phone's zone only once the door said `takesZone: true`
    /// (today's door refuses an unknown key).
    func testEverySyncSendsAfterAndTheZoneOnlyWhenTheDoorTakesIt() {
        XCTAssertEqual(Relay.syncArgs(lineN: 7, wait: false, zone: nil), ["after": 7])
        XCTAssertEqual(Relay.syncArgs(lineN: 7, wait: true, zone: nil), ["waitMs": 8000, "after": 7])
        XCTAssertEqual(Relay.syncArgs(lineN: 0, wait: false, zone: "Asia/Makassar"), ["after": 0, "zone": "Asia/Makassar"])
        XCTAssertFalse(Relay.takesZone(Data(#"{"ok":true,"nextPollSec":300}"#.utf8)))
        XCTAssertFalse(Relay.takesZone(Data(#"{"takesZone":"yes"}"#.utf8)))
        XCTAssertTrue(Relay.takesZone(Data(#"{"takesZone":true}"#.utf8)))
    }
}
