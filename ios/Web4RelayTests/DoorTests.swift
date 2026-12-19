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
        XCTAssertEqual(PipeRouter().receive(Frame(stream: 0xFF, type: .ack, seq: 12, payload: Data([1])).bytes), [.watchAck(12, 1)])
    }
}

final class MappingTests: XCTestCase {
    private let cards: [String: CardButtons] = [
        "evt_a": CardButtons(yes: "Yes, land it now", no: "Don\u{2019}t \u{2014} wait"),
        "evt_c": CardButtons(options: ["Monday", "Tuesday", "Thursday"]),
        "evt_d": CardButtons(yes: "Same", no: "Same"),
    ]

    func testCardAnswersMapToTheDoorsChoice() {
        var n = NonceBook()
        XCTAssertEqual(DoorStep.step(for: WatchAction(seq: 1, kind: 1, id: "evt_a", text: "Yes, land it now"), cards: cards, nonces: &n),
                       .door(command: "watch_card_answer", args: ["cardHandle": "evt_a", "choice": "yes"], nonceKey: nil))
        // the watch sends the words folded to its ASCII
        XCTAssertEqual(DoorStep.step(for: WatchAction(seq: 2, kind: 1, id: "evt_a", text: "Don't - wait"), cards: cards, nonces: &n),
                       .door(command: "watch_card_answer", args: ["cardHandle": "evt_a", "choice": "no"], nonceKey: nil))
        XCTAssertEqual(DoorStep.step(for: WatchAction(seq: 3, kind: 1, id: "evt_c", text: "Tuesday"), cards: cards, nonces: &n),
                       .door(command: "watch_card_answer", args: ["cardHandle": "evt_c", "choice": 2], nonceKey: nil))
        XCTAssertEqual(DoorStep.step(for: WatchAction(seq: 4, kind: 1, id: "evt_c", text: "Friday"), cards: cards, nonces: &n),
                       .refuse(DoorStep.notOnCard))
        XCTAssertEqual(DoorStep.step(for: WatchAction(seq: 5, kind: 1, id: "evt_d", text: "Same"), cards: cards, nonces: &n),
                       .refuse(DoorStep.notOnCard))   // two buttons with the same words: never guess
        XCTAssertEqual(DoorStep.step(for: WatchAction(seq: 6, kind: 1, id: "evt_zz", text: "Yes"), cards: cards, nonces: &n),
                       .refuse("That card is not on your account."))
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

    func testPromptsPhoneAndUnknownKinds() {
        var n = NonceBook()
        guard case .door(let cmd, let args, _) = DoorStep.step(for: WatchAction(seq: 1, kind: 3, id: "", text: "Where are we?"),
                                                              cards: cards, nonces: &n) else { return XCTFail() }
        XCTAssertEqual(cmd, "watch_say")
        XCTAssertEqual(args["text"], AnyHashable("Where are we?"))
        XCTAssertNil(args["cardHandle"])
        XCTAssertEqual(DoorStep.step(for: WatchAction(seq: 2, kind: 2, id: "evt_a", text: ""), cards: cards, nonces: &n), .notify(handle: "evt_a"))
        XCTAssertEqual(DoorStep.cardURL("evt a&b")?.absoluteString, "https://app.web4guru.com/?card=evt%20a%26b")
        guard case .refuse = DoorStep.step(for: WatchAction(seq: 3, kind: 4, id: "", text: ""), cards: cards, nonces: &n) else { return XCTFail() }
    }

    func testSyncResultGivesTheCardsButtons() {
        let json = Data(#"{"cards":[{"handle":"h1","yes":"Approve","no":"Decline"},{"handle":"h2","options":["A","B"]},{"kind":"no handle"}]}"#.utf8)
        XCTAssertEqual(CardButtons.from(syncResult: json), ["h1": CardButtons(yes: "Approve", no: "Decline"), "h2": CardButtons(options: ["A", "B"])])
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
        XCTAssertEqual(parse(501, nil).ack.line, "The watch is switched off for this account")
    }

    func testTwoWhenWeb4WasNotReached() {
        XCTAssertEqual(parse(nil, nil).ack.code, 2)                                      // timeout or no network
        XCTAssertEqual(parse(302, #"{"ok":true,"result":{}}"#).ack.code, 2)              // a redirect is never followed
        XCTAssertEqual(parse(502, "<html>bad gateway</html>").ack.code, 2)
        XCTAssertNil(parse(502, "<html>").ack.line)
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
