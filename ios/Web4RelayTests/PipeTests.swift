import XCTest
@testable import Web4Relay

final class FrameTests: XCTestCase {
    func testHeaderIsStreamTypeSeqBigEndian() {
        let f = Frame(stream: 1, type: .data, seq: 0x0102, payload: Data([0xAA]))
        XCTAssertEqual([UInt8](f.bytes), [1, 2, 0x01, 0x02, 0xAA])
        XCTAssertEqual(Frame(f.bytes), f)
    }

    func testRefusesShortOrUnknown() {
        XCTAssertNil(Frame(Data([0, 2, 0])))
        XCTAssertNil(Frame(Data([0, 0x63, 0, 0])))   // 9 was unknown before LINE took it
        XCTAssertEqual(Frame(Data([0, 3, 0, 7]))?.payload, Data())
    }
}

final class CreditTests: XCTestCase {
    func testWatchCannotSendBeyondItsCredit() {
        var c = CreditCounter()
        XCTAssertFalse(c.consume())
        XCTAssertEqual(c.open(), 16)
        for _ in 0..<16 { XCTAssertTrue(c.consume()) }
        XCTAssertFalse(c.consume())
    }

    func testTopsUpOnlyWhenLowAndNeverAboveTheWindow() {
        var c = CreditCounter()
        _ = c.open()
        for _ in 0..<8 { XCTAssertTrue(c.consume()) }
        XCTAssertNil(c.delivered())                 // 8 available + 7 pending: not low
        for _ in 0..<7 { _ = c.delivered() }        // 8 available + 0 pending: low
        XCTAssertEqual(c.available, 16)
        for _ in 0..<16 { XCTAssertTrue(c.consume()) }
        for _ in 0..<7 { XCTAssertNil(c.delivered()) }  // 0 available + 9 pending: not low yet
        XCTAssertEqual(c.delivered(), 8)            // 0 + 8 pending: refill only up to the window
        XCTAssertEqual(c.available + c.pending, 16)
    }
}

final class RouterTests: XCTestCase {
    private func frame(_ s: UInt8, _ t: FrameType, _ seq: UInt16, _ p: [UInt8] = []) -> Data {
        Frame(stream: s, type: t, seq: seq, payload: Data(p)).bytes
    }

    func testPingGetsPong() {
        let r = PipeRouter()
        XCTAssertEqual(r.receive(frame(0xFF, .ping, 7, [1, 2])), [.send(Frame(stream: 0xFF, type: .pong, seq: 7, payload: Data([1, 2])))])
    }

    func testOnlyTheAPIIsAcceptedAndSpeechOnlyWhenSwitchedOn() {
        let r = PipeRouter()
        let refused = PipeAction.send(Frame(stream: 0, type: .close, seq: 0, payload: Data([CloseReason.refused.rawValue])))
        XCTAssertEqual(r.receive(frame(0, .open, 0, [9])), [refused])
        XCTAssertEqual(r.receive(frame(0, .open, 0, [2])), [refused])
        XCTAssertEqual(r.receive(frame(0, .open, 0, [])), [refused])
        XCTAssertEqual(r.receive(frame(2, .open, 0, [1])).count, 1)   // only streams 0 and 1
        XCTAssertFalse(r.isOpen(2))
        XCTAssertEqual(r.receive(frame(0, .open, 0, [1])), [.openAPI(0)])
        r.speechAllowed = { true }
        XCTAssertEqual(r.receive(frame(1, .open, 0, [2])),
                       [.send(Frame(stream: 1, type: .credit, seq: 0, payload: Data([0, 16])))])
    }

    func testAPIStreamFlow() {
        let r = PipeRouter()
        _ = r.receive(frame(0, .open, 0, [1]))
        XCTAssertEqual(r.apiReady(0), [.send(Frame(stream: 0, type: .credit, seq: 0, payload: Data([0, 16])))])
        XCTAssertEqual(r.receive(frame(0, .data, 1, [5, 6])), [.writeAPI(0, Data([5, 6]))])
        let down = r.apiReceived(0, Data(repeating: 1, count: 5), maxPayload: 2)
        XCTAssertEqual(down.count, 3)
        XCTAssertEqual(down.last, .send(Frame(stream: 0, type: .data, seq: 3, payload: Data([1]))))
        XCTAssertEqual(r.receive(frame(0, .close, 2)), [.closeAPI(0)])
        XCTAssertFalse(r.isOpen(0))
    }

    func testDataBeyondCreditOrOutOfOrderClosesTheStream() {
        let r = PipeRouter()
        _ = r.receive(frame(0, .open, 0, [1]))
        // no credit granted yet (TCP not ready)
        XCTAssertEqual(r.receive(frame(0, .data, 1)),
                       [.send(Frame(stream: 0, type: .close, seq: 0, payload: Data([CloseReason.protocolError.rawValue]))), .closeAPI(0)])
        _ = r.receive(frame(1, .open, 0, [1]))
        _ = r.apiReady(1)
        XCTAssertEqual(r.receive(frame(1, .data, 5)).last, .closeAPI(1))
        XCTAssertFalse(r.isOpen(1))
    }

    func testSpeechWordsEndWithEmptyMarkAndLinkDropClosesAll() {
        let r = PipeRouter()
        r.speechAllowed = { true }
        _ = r.receive(frame(1, .open, 0, [2]))
        XCTAssertEqual(r.receive(frame(1, .data, 1, [0xFC])).first, .speech(1, Data([0xFC])))
        let words = r.speechWords(1, "hi", maxPayload: 240)
        XCTAssertEqual(words, [.send(Frame(stream: 1, type: .data, seq: 1, payload: Data("hi".utf8))),
                               .send(Frame(stream: 1, type: .data, seq: 2))])
        _ = r.receive(frame(0, .open, 0, [1]))
        XCTAssertEqual(r.linkDropped(), [.closeAPI(0), .closeSpeech(1)])
        XCTAssertTrue(r.speechWords(1, "late", maxPayload: 240).isEmpty)
    }
}
