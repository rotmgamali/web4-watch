import AVFoundation
import XCTest
@testable import Web4Relay

private func frame(_ stream: UInt8, _ type: FrameType, _ seq: UInt16, _ payload: [UInt8] = []) -> Data {
    Frame(stream: stream, type: type, seq: seq, payload: Data(payload)).bytes
}

/// 20 ms of one level at 16 kHz: a "word" is a run of blocks at its own level, silence is level 0.
private func block(_ level: Float, samples: Int = 320) -> AVAudioPCMBuffer {
    let b = AVAudioPCMBuffer(pcmFormat: OpusDecoder.pcmFormat, frameCapacity: AVAudioFrameCount(samples))!
    for n in 0..<samples { b.floatChannelData![0][n] = level }
    b.frameLength = AVAudioFrameCount(samples)
    return b
}

private func zeroed(_ b: AVAudioPCMBuffer) -> Bool {
    b.frameLength == 0 && UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameCapacity)).allSatisfy { $0 == 0 }
}

/// A stand-in for one on-device request: hears a word per run of blocks at one level ("w<level x 1000>").
private final class WordRecognizer: Recognizer {
    static var made: [WordRecognizer] = []
    var given: [AVAudioPCMBuffer] = []
    let copies: [AVAudioPCMBuffer] = []
    var failOnStart = false
    private var words: [String] = []
    private var lastLevel: Float = 0
    private var onWords: ((String) -> Void)?
    private var onDone: ((String) -> Void)?
    var onFailed: ((String) -> Void)?
    var onFinal: ((String, Double) -> Void)?
    private var fed = 0.0

    init() { WordRecognizer.made.append(self) }

    func start(onWords: @escaping (String) -> Void, onDone: @escaping (String) -> Void, onFailed: @escaping (String) -> Void) {
        self.onWords = onWords
        self.onDone = onDone
        self.onFailed = onFailed
    }
    func append(_ pcm: AVAudioPCMBuffer) {
        given.append(pcm)
        fed += Double(pcm.frameLength) / 16000
        let level = pcm.floatChannelData![0][0]
        if level > 0, level != lastLevel { words.append("w\(Int((level * 1000).rounded()))"); onWords?(words.joined(separator: " ")) }
        lastLevel = level
    }
    /// The single-session road: everything heard so far is final, up to here.
    func finalNow() { onFinal?(words.joined(separator: " "), fed); words = [] }
    func finish() { onDone?(words.joined(separator: " ")) }
    func cancel() {}
}

private func chained() -> LiveTalk {
    WordRecognizer.made = []
    let t = LiveTalk(format: 2, chained: true) { _ in WordRecognizer() }!
    t.readiness = { nil }
    return t
}

final class TalkFrameTests: XCTestCase {
    func testTalkLayoutAndSaturation() {
        let st = TalkStatus(state: 1, why: 0, heard: 3, sent: 2, taken: 70000, text: "hello")
        XCTAssertEqual([UInt8](Frame.talk(seq: 5, st, maxPayload: 240).bytes),
                       [0xFF, 11, 0, 5, 1, 0, 0, 3, 0, 2, 0xFF, 0xFF] + Array("hello".utf8))
        // the text keeps the newest words when the frame is small
        let small = Frame.talk(seq: 0, TalkStatus(state: 2, why: 7, text: "abcdefgh"), maxPayload: 11)
        XCTAssertEqual(small.payload.count, 11)
        XCTAssertEqual(String(decoding: small.payload.suffix(3), as: UTF8.self), "fgh")
    }

    /// FIX1 should 4 and 7: the new lines are plain ASCII and fit the watch's 99-byte TALK text whole, so a state 2
    /// (why 12, 13) is shown as the phone wrote it.
    func testNewTalkLinesFitTheWatch() {
        for why: UInt8 in [11, 12, 13] {
            let line = Relay.talkWords[why]!
            XCTAssertTrue(line.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value < 0x7F }, line)
            XCTAssertLessThanOrEqual(line.utf8.count, 99, line)
            let f = Frame.talk(seq: 1, TalkStatus(state: 2, why: why, text: line), maxPayload: 182)
            XCTAssertEqual(String(decoding: f.payload.dropFirst(8), as: UTF8.self), line, "whole at MTU 185")
        }
    }

    func testViewFromTheWatchAndHarmlessUnknowns() {
        let r = PipeRouter()
        XCTAssertEqual(r.receive(frame(0xFF, .view, 9, [5, 101, 3] + Array("e_1".utf8))), [.view(WatchView(page: 5, row: 101, id: "e_1"))])
        XCTAssertEqual(r.receive(frame(0xFF, .view, 9, [1, 255, 0])), [.view(WatchView(page: 1))])
        XCTAssertEqual(r.receive(frame(0xFF, .view, 9, [1, 255, 4, 65])), [])   // id past the end
        XCTAssertEqual(r.receive(frame(0, .view, 9, [1, 255, 0])), [])          // not the link stream
        XCTAssertEqual(r.receive(frame(0xFF, .talk, 1, [1, 0, 0, 0, 0, 0, 0, 0])), [])   // phone to watch only
        XCTAssertNil(Frame(Data([0xFF, 14, 0, 0])))                              // a type nobody knows yet (13 is TALKLOG)
    }

    func testTalkStreamOpensClosesAndStaysAlone() {
        let r = PipeRouter()
        XCTAssertEqual(r.receive(frame(1, .open, 0, [4, 1])), [.openTalk(1, 1)])
        XCTAssertEqual(r.talkReady(1), [.send(Frame(stream: 1, type: .credit, seq: 0, payload: Data([0, 32])))])
        XCTAssertEqual(r.receive(frame(0, .open, 0, [4, 2])), [.send(Frame(stream: 0, type: .close, seq: 0, payload: Data([1])))])
        XCTAssertEqual(r.receive(frame(1, .close, 0, [4])), [.closeTalk(1, 4)])   // quiet for 10 minutes
        _ = r.receive(frame(1, .open, 0, [4, 1]))
        XCTAssertEqual(r.linkDropped(), [.closeTalk(1, 6)])
        _ = r.receive(frame(1, .open, 0, [4, 9]))   // the app judges the format, so it can say why
        XCTAssertEqual(r.talkStopped(1, .refused), [.send(Frame(stream: 1, type: .close, seq: 0, payload: Data([1])))])
        XCTAssertFalse(r.isOpen(1))
    }

    func testCreditsStartAt32AndTopUpAt16() {
        let r = PipeRouter()
        _ = r.receive(frame(1, .open, 0, [4, 1]))
        _ = r.talkReady(1)
        for n in 1...15 {
            XCTAssertEqual(r.receive(frame(1, .data, UInt16(n), [0, 1, 7])), [.talk(1, Data([0, 1, 7]))], "frame \(n)")
        }
        XCTAssertEqual(r.receive(frame(1, .data, 16, [0])),
                       [.talk(1, Data([0])), .send(Frame(stream: 1, type: .credit, seq: 1, payload: Data([0, 16])))])
        for n in 17...48 { _ = r.receive(frame(1, .data, UInt16(n), [0])) }   // 32 more: the top-ups keep pace
        XCTAssertTrue(r.isOpen(1))
        XCTAssertEqual(r.receive(frame(1, .data, 50, [0])).first, .send(Frame(stream: 1, type: .close, seq: 4, payload: Data([3]))))   // a gap
    }

    func testDataBeyondCreditCloses() {
        let r = PipeRouter()
        _ = r.receive(frame(1, .open, 0, [4, 1]))   // no talkReady: no credit yet
        // FIX1 S3: a reason of its own, so a numbered talk is held (update 20 opens it again after the CLOSE 3)
        XCTAssertEqual(r.receive(frame(1, .data, 1, [0])),
                       [.send(Frame(stream: 1, type: .close, seq: 0, payload: Data([3]))), .closeTalk(1, PipeRouter.talkBroken)])
        XCTAssertFalse([0, 4, 5, 6, 7, 8].contains(PipeRouter.talkBroken), "never one of the watch's reasons")
    }
}

final class TalkSoundTests: XCTestCase {
    /// The standard IMA-ADPCM encoder, for the round trip.
    private func encode(_ pcm: [Int16]) -> (block: [UInt8], heard: [Int16]) {
        var predictor = Int32(pcm[0]), index = 0
        var out: [UInt8] = [UInt8(UInt16(bitPattern: pcm[0]) & 0xFF), UInt8(UInt16(bitPattern: pcm[0]) >> 8), 0, 0]
        var nibbles: [UInt8] = []
        var heard = [pcm[0]]
        for s in pcm.dropFirst() {
            let step = ImaAdpcm.steps[index]
            var diff = Int32(s) - predictor
            var code: UInt8 = 0
            if diff < 0 { code = 8; diff = -diff }
            var delta = step >> 3
            if diff >= step { code |= 4; diff -= step; delta += step }
            if diff >= step >> 1 { code |= 2; diff -= step >> 1; delta += step >> 1 }
            if diff >= step >> 2 { code |= 1; delta += step >> 2 }
            predictor = min(max(predictor + (code & 8 != 0 ? -delta : delta), -32768), 32767)
            index = min(max(index + ImaAdpcm.indexStep[Int(code & 7)], 0), 88)
            nibbles.append(code)
            heard.append(Int16(predictor))
        }
        for i in stride(from: 0, to: nibbles.count, by: 2) { out.append(nibbles[i] | (i + 1 < nibbles.count ? nibbles[i + 1] << 4 : 0)) }
        return (out, heard)
    }

    func testAdpcmRoundTrip() throws {
        let pcm = (0..<321).map { Int16(8000 * sin(Double($0) * 2 * .pi * 440 / 16000)) }
        let (block, heard) = encode(pcm)
        XCTAssertEqual(block.count, 164)
        let back = try XCTUnwrap(ImaAdpcm.decode(block))
        XCTAssertEqual(back, heard, "the decoder hears exactly what the encoder meant")
        XCTAssertNil(ImaAdpcm.decode([0, 0, 0, 0]))     // under 5 bytes
        XCTAssertNil(ImaAdpcm.decode([0, 0, 89, 0, 0]))  // index past 88
    }

    func testLostFramesBecomeSilenceAndBadFramesAreCounted() throws {
        let sound = try XCTUnwrap(TalkSound(format: 2))
        let out = sound.decode(Data([2, 0, 0, 0, 0] + [UInt8](repeating: 0x11, count: 160)))   // 2 lost, then 321 samples
        XCTAssertEqual(out.map(\.frameLength), [642, 321])
        XCTAssertEqual(sound.lost, 2)
        XCTAssertEqual(sound.decode(Data([0, 1, 2])).map(\.frameLength), [960])   // unreadable: 60 ms of silence
        XCTAssertEqual(sound.bad, 1)
        XCTAssertEqual(sound.decode(Data()), [])
        XCTAssertNil(TalkSound(format: 9))
        XCTAssertNil(LiveTalk(format: 0, chained: true) { _ in WordRecognizer() })   // the phone says why 7
    }

    func testLostSilenceIsCappedAt50FramesAndCountedInFull() throws {
        let sound = try XCTUnwrap(TalkSound(format: 2))
        let out = sound.decode(Data([255, 0, 0, 0, 0] + [UInt8](repeating: 0x11, count: 160)))
        XCTAssertEqual(out.map(\.frameLength), [16050, 321])   // 50 frames of 321 samples, then the frame
        XCTAssertEqual(sound.lost, 255)
    }

    func testOpusFrameParsing() throws {
        guard let sound = TalkSound(format: 1) else { throw XCTSkip("no Opus decoder on this Simulator runtime") }
        XCTAssertEqual(sound.decode(Data([1, 9, 1, 2])).map(\.frameLength).first, 960)   // a len past the end: 60 ms lost + 60 ms bad
        XCTAssertEqual(sound.bad, 1)
        XCTAssertEqual(sound.lost, 1)
        _ = sound.decode(Data([0, 1, 0, 1, 0, 1, 0, 1, 0]))   // four packets: more than PIPE.md's three is unreadable
        XCTAssertEqual(sound.bad, 2)
    }

    /// Item 7: at MTU 185 the watch sends 2 packets a DATA (and 1 at the end of a talk); each decodes as 3 do, and a
    /// frame's `lost` is that frame's length of silence each.
    func testOneTwoAndThreePacketFramesDecodeAlike() throws {
        let packets = try opusPackets(seconds: 0.2)   // 10 real packets, 60 bytes or so each
        guard packets.count >= 6, packets.allSatisfy({ $0.count <= 255 }) else { throw XCTSkip("the Opus encoder's packets do not fit here") }
        let frame = { (lost: UInt8, p: ArraySlice<Data>) -> Data in
            Data([lost] + p.flatMap { [UInt8($0.count)] + [UInt8]($0) })
        }
        for k in 1...3 {
            guard let sound = TalkSound(format: 1) else { throw XCTSkip("no Opus decoder on this Simulator runtime") }
            _ = sound.decode(frame(0, packets[0..<3]))   // the decoder's first packets (its warm-up is Apple's)
            let bad = sound.bad
            let out = sound.decode(frame(2, packets[3..<(3 + k)]))   // two frames lost before this one
            XCTAssertEqual(sound.bad, bad, "\(k) packets: read and decoded, not counted bad")
            XCTAssertEqual(out.first?.frameLength, AVAudioFrameCount(2 * k * 320), "\(k) packets: each lost frame is \(k) x 20 ms")
            XCTAssertGreaterThan(out.dropFirst().reduce(0) { $0 + Int($1.frameLength) }, 0, "\(k) packets: sound came out")
            XCTAssertEqual(sound.lost, 2)
        }
    }
}

final class ChainTests: XCTestCase {
    /// Words of 7 blocks (140 ms) back to back for two minutes, no pause: the 50 s cuts land inside words, and the
    /// phrases joined must be exactly the words spoken, none lost and none doubled.
    func testHardCutsLoseAndDoubleNoWord() {
        let talk = chained()
        var said: [String] = []
        talk.onPhrase = { said.append($0) }
        XCTAssertNil(talk.start())
        var spoken: [String] = []
        for id in 30..<(30 + 857) {
            spoken.append("w\(id)")
            for _ in 0..<7 { talk.feed(block(Float(id) / 1000)) }
        }
        var ended = false
        talk.end { ended = true }
        XCTAssertTrue(ended)
        XCTAssertGreaterThanOrEqual(WordRecognizer.made.count, 3, "two minutes needs at least two cuts")
        XCTAssertEqual(said.joined(separator: " ").split(separator: " ").map(String.init), spoken)
        XCTAssertTrue(said.allSatisfy { $0.count <= 400 })
    }

    /// Five words, then a second of silence, four times: each pause ends a phrase.
    func testPausesCutPhrases() {
        let talk = chained()
        var said: [String] = []
        talk.onPhrase = { said.append($0) }
        _ = talk.start()
        var groups: [String] = []
        var id = 100
        for _ in 0..<4 {
            var g: [String] = []
            for _ in 0..<5 { g.append("w\(id)"); for _ in 0..<10 { talk.feed(block(Float(id) / 1000)) }; id += 1 }
            groups.append(g.joined(separator: " "))
            for _ in 0..<50 { talk.feed(block(0)) }
        }
        XCTAssertEqual(said, groups, "four pauses, four phrases, before the end")
        talk.end {}
        XCTAssertEqual(said, groups)
    }

    func testDoubledWordAtTheJoin() {
        XCTAssertEqual(doubledAtJoin(["so", "the", "invoice"], ["Invoice,", "goes", "out"]), 1)
        XCTAssertEqual(doubledAtJoin(["a", "b", "c"], ["b", "c", "d"]), 2)
        XCTAssertEqual(doubledAtJoin(["a", "b"], ["c"]), 0)
        XCTAssertEqual(phrases(["aaaa", "bbbb", "cccc"], max: 9), ["aaaa bbbb", "cccc"])
    }
}

final class TalkBufferTests: XCTestCase {
    func testSoundIsZeroedOncePhrasedAndAtTheEnd() {
        let talk = chained()
        _ = talk.start()
        for _ in 0..<10 { talk.feed(block(0.2)) }
        for _ in 0..<50 { talk.feed(block(0)) }   // the pause: the first request is finished and its sound zeroed
        let first = WordRecognizer.made[0]
        XCTAssertTrue(first.given.allSatisfy(zeroed), "sound kept after its phrase")
        for _ in 0..<10 { talk.feed(block(0.3)) }
        talk.end {}
        XCTAssertTrue(talk.heldBuffers.isEmpty)
        XCTAssertTrue(WordRecognizer.made.flatMap(\.given).allSatisfy(zeroed), "sound kept after the talk")
    }

    func testNothingIsKeptPast60Seconds() {
        let talk = chained()
        var clock = Date()
        talk.now = { clock }
        _ = talk.start()
        for _ in 0..<10 { talk.feed(block(0.2)) }   // words, no pause, no final
        let early = WordRecognizer.made[0].given
        clock += 61
        talk.tick()
        XCTAssertTrue(talk.heldBuffers.isEmpty)
        XCTAssertTrue(early.allSatisfy(zeroed))
    }

    func testOneSessionZeroesWhatIsFinalisedPast() {
        WordRecognizer.made = []
        let talk = LiveTalk(format: 2, chained: false) { onFinal in let r = WordRecognizer(); r.onFinal = onFinal; return r }!
        talk.readiness = { nil }
        var said: [String] = []
        talk.onPhrase = { said.append($0) }
        _ = talk.start()
        let r = WordRecognizer.made[0]
        for _ in 0..<10 { talk.feed(block(0.2)) }
        r.finalNow()
        for _ in 0..<10 { talk.feed(block(0.3)) }
        XCTAssertEqual(said, ["w200"])
        XCTAssertEqual(talk.heldBuffers.count, 10, "only the sound not yet final is kept")
        XCTAssertTrue(r.given.prefix(10).allSatisfy(zeroed))
        XCTAssertFalse(r.given.suffix(10).contains(where: zeroed))
    }

    /// A corrupt `lost` byte on every frame, faster than the clock can sweep: at most 60 s of sound is held.
    func testHundredFramesWithLost255HoldAtMost60Seconds() {
        WordRecognizer.made = []
        let talk = LiveTalk(format: 2, chained: false) { _ in WordRecognizer() }!
        talk.readiness = { nil }
        _ = talk.start()
        let frame = Data([255, 0, 0, 0, 0] + [UInt8](repeating: 0x11, count: 160))
        for _ in 0..<100 { talk.frame(frame) }
        let held = talk.heldBuffers.reduce(0.0) { $0 + Double($1.frameLength) / 16000 }
        XCTAssertLessThanOrEqual(held, 60)
        XCTAssertGreaterThan(held, 50, "the newest sound is still with the recogniser")
        XCTAssertEqual(talk.dropped, 25500, "the full lost is still counted")
    }
}

final class TalkStopTests: XCTestCase {
    func testRefusedBeforeStart() {
        let talk = chained()
        talk.readiness = { 2 }
        XCTAssertEqual(talk.start(), 2)
    }

    func testLockedFailureStopsWithUnlock() {
        let talk = chained()
        var why: UInt8?
        talk.onStop = { why = $0 }
        talk.isLocked = { true }
        _ = talk.start()
        talk.feed(block(0.2))
        WordRecognizer.made[0].onFailed?("denied")
        XCTAssertEqual(why, 1)
        XCTAssertTrue(talk.heldBuffers.isEmpty)
    }

    func testThreeFailuresInARowStop() {
        let talk = chained()
        var why: UInt8?
        talk.onStop = { why = $0 }
        _ = talk.start()
        for n in 0..<3 { WordRecognizer.made[n].onFailed?("busy") }
        XCTAssertEqual(why, 8)
    }

    func testMissingModelSaysSettingUp() {
        WordRecognizer.made = []
        let talk = LiveTalk(format: 2, chained: false) { _ in WordRecognizer() }!
        talk.readiness = { nil }
        var why: UInt8?
        talk.onStop = { why = $0 }
        _ = talk.start()
        WordRecognizer.made[0].onFailed?(speechModelMissing)
        XCTAssertEqual(why, 4)
        let behind = LiveTalk(format: 2, chained: false) { _ in WordRecognizer() }!
        behind.readiness = { nil }
        behind.isLocked = { true }
        behind.onStop = { why = $0 }
        _ = behind.start()
        WordRecognizer.made[1].onFailed?(speechBehind)
        XCTAssertEqual(why, 8, "the analyzer fell 30 s behind")
    }

    /// One word, then 20 s of sound and no word: the recogniser has gone quiet, and the talk stops.
    func testSilentRecogniserStops() {
        let talk = chained()
        var why: UInt8?
        talk.onStop = { why = $0 }
        talk.isLocked = { true }
        _ = talk.start()
        for _ in 0..<900 { talk.feed(block(0.2)) }
        XCTAssertNil(why)
        for _ in 0..<200 { talk.feed(block(0.2)) }
        XCTAssertEqual(why, 1)
        XCTAssertTrue(talk.heldBuffers.isEmpty)
    }

    func testPhoneStopsATalkAt62Minutes() {
        let talk = chained()
        var clock = Date()
        talk.now = { clock }
        var why: UInt8?
        talk.onStop = { why = $0 }
        _ = talk.start()
        clock += 61 * 60
        talk.tick()
        XCTAssertNil(why)
        clock += 60
        talk.tick()
        XCTAssertEqual(why, 10)
    }
}

/// The door, as the tests answer it: one call at a time, never two at once.
private func str(_ a: [String: AnyHashable], _ k: String) -> String? { a[k] as? String }
private func int(_ a: [String: AnyHashable], _ k: String) -> Int? { a[k] as? Int }

private final class FakeDoor {
    var calls: [(command: String, args: [String: AnyHashable])] = []
    private var pending: ((DoorOutcome, Data?) -> Void)?

    func call(_ command: String, _ args: [String: AnyHashable], _ done: @escaping (DoorOutcome, Data?) -> Void) {
        XCTAssertNil(pending, "a second call while one is out")
        calls.append((command, args))
        pending = done
    }

    func answer(_ o: DoorOutcome, _ body: String? = nil) {
        let p = pending
        pending = nil
        p?(o, body.map { Data($0.utf8) })
    }

    func ok(taken: Int) { answer(.ok(Data("{\"ok\":true,\"taken\":\(taken)}".utf8))) }
    var last: [String: AnyHashable] { calls.last!.args }
}

final class TalkSenderTests: XCTestCase {
    private var door = FakeDoor()
    private var clock = Date()

    private func sender() -> TalkSender {
        door = FakeDoor()
        return TalkSender(call: { [unowned self] in self.door.call($0, $1, $2) }, now: { [unowned self] in self.clock })
    }

    func testOneAtATimeInOrder() {
        let s = sender()
        s.start(view: ["page": "Now"])
        s.phrase("one", view: ["page": "Now"])
        s.phrase("two", view: ["page": "Needs you", "cardHandle": "e_1"])
        s.end(why: "pressed")
        XCTAssertEqual(door.calls.count, 1)
        door.ok(taken: 0)
        door.ok(taken: 0)
        door.ok(taken: 1)
        door.ok(taken: 2)
        XCTAssertEqual(door.calls.map { int($0.args, "seq") }, [0, 1, 2, 3])
        XCTAssertEqual(door.calls.map { str($0.args, "op") }, ["start", "phrase", "phrase", "end"])
        XCTAssertEqual(str(door.calls[2].args, "text"), "two")
        XCTAssertEqual(door.calls[2].args["view"] as? [String: String], ["page": "Needs you", "cardHandle": "e_1"])
        XCTAssertEqual(str(door.last, "why"), "pressed")
        XCTAssertEqual(Set(door.calls.map { str($0.args, "talk") }).count, 1)
        XCTAssertTrue((s.heard, s.sent, s.taken, s.waiting) == (2, 2, 2, 0))
        XCTAssertTrue(s.idle)
    }

    func testUnreachedRetriesTheSameSeqAndText() {
        let s = sender()
        s.start(view: [:])
        door.ok(taken: 0)
        s.phrase("hello", view: [:])
        door.answer(.unreached)
        s.tick()
        XCTAssertEqual(door.calls.count, 2, "no retry before the backoff")
        clock += 3
        s.tick()
        XCTAssertEqual(door.calls.count, 3)
        XCTAssertEqual(int(door.last, "seq"), 1)
        XCTAssertEqual(str(door.last, "text"), "hello")
    }

    func testOutOfOrderResendsFromWhatTheDoorExpects() {
        let s = sender()
        s.start(view: [:])
        door.ok(taken: 0)
        s.phrase("a", view: [:])
        s.phrase("b", view: [:])
        door.answer(.late)                    // seq 1 timed out but landed
        clock += 3
        s.tick()
        door.answer(.refused("out of order"), #"{"ok":false,"error":{"code":"out_of_order","message":"x","expected":2}}"#)
        XCTAssertEqual(int(door.last, "seq"), 2)   // "a" counted sent; "b" goes next
        XCTAssertEqual(str(door.last, "text"), "b")
        XCTAssertEqual(s.sent, 1)
        let first = str(door.last, "talk")
        door.answer(.refused("out of order"), #"{"ok":false,"error":{"code":"out_of_order","message":"x","expected":0}}"#)
        // the door lost what we no longer hold: a new talk carries what is left
        XCTAssertNotEqual(str(door.last, "talk"), first)
        XCTAssertEqual(str(door.last, "op"), "start")
        door.ok(taken: 0)
        XCTAssertEqual(int(door.last, "seq"), 1)
        XCTAssertEqual(str(door.last, "text"), "b")
    }

    func testPhrasesWaitTenMinutesAtMost() {
        let s = sender()
        var paired = false
        s.canSend = { paired }
        s.start(view: [:])
        s.phrase("a", view: [:])
        s.phrase("b", view: [:])
        XCTAssertTrue(door.calls.isEmpty)
        XCTAssertEqual(s.waiting, 2)
        clock += 601
        s.tick()
        XCTAssertTrue((s.waiting, s.dropped) == (0, 2))
        paired = true
        s.tick()
        XCTAssertEqual(str(door.last, "op"), "start", "the talk itself still opens")
    }

    func testNo501FallsBackToOneSayPerThought() {
        let s = sender()
        s.start(view: ["page": "Now"])
        door.answer(.switchedOff)
        XCTAssertEqual(s.road, .say)
        s.phrase("land the chat page", view: ["page": "Needs you", "cardHandle": "e_7"])
        clock += 2
        s.phrase("tonight", view: [:])
        s.tick()
        XCTAssertEqual(door.calls.count, 1, "the thought is still open")
        clock += 4
        s.tick()
        XCTAssertEqual(door.calls.last?.command, "watch_say")
        XCTAssertEqual(str(door.last, "text"), "land the chat page tonight")
        XCTAssertEqual(str(door.last, "cardHandle"), "e_7")
        let nonce = str(door.last, "nonce")
        XCTAssertNotNil(nonce)
        door.answer(.unreached)
        clock += 3
        s.tick()
        XCTAssertEqual(str(door.last, "nonce"), nonce, "a retry is the same message")
        door.answer(.ok(Data("{\"ok\":true}".utf8)))
        XCTAssertTrue((s.sent, s.taken) == (2, 0), "no reader confirms watch_say words: sent, never taken")
    }

    func testClosedTalkStartsANewOneAndResendsThePhrase() {
        let s = sender()
        s.start(view: [:])
        door.ok(taken: 0)
        s.phrase("still here", view: [:])
        let first = str(door.last, "talk")
        // the door's word for a talk it closed after 10 quiet minutes
        door.answer(.refused("That talk was closed. Start a new talk."),
                    #"{"ok":false,"error":{"code":"out_of_order","message":"That talk was closed. Start a new talk.","expected":0}}"#)
        XCTAssertEqual(str(door.last, "op"), "start")
        XCTAssertNotEqual(str(door.last, "talk"), first)
        door.ok(taken: 0)
        XCTAssertEqual(str(door.last, "text"), "still here")
        XCTAssertEqual(int(door.last, "seq"), 1)
        XCTAssertEqual(s.dropped, 0)
    }

    func testRateLimitWaitsAndKeepsThePhrase() {
        let s = sender()
        s.start(view: [:])
        door.ok(taken: 0)
        s.phrase("hold on", view: [:])
        door.answer(.refused("slow down"), #"{"ok":false,"error":{"code":"rate_limited","message":"slow down"}}"#)
        s.tick()
        XCTAssertEqual(door.calls.count, 2)
        clock += 61
        s.tick()
        XCTAssertEqual(door.calls.count, 3)
        XCTAssertEqual(str(door.last, "text"), "hold on")
        XCTAssertEqual(int(door.last, "seq"), 1)
        XCTAssertEqual(s.dropped, 0)
    }

    /// Item 1: `closed: "lost"` (a newer start took over): this talk falls back and is never started again.
    func testLostTalkFallsBackAndNeverRestarts() {
        let s = sender()
        var lost = 0
        s.onLost = { lost += 1 }
        s.start(view: [:])
        door.ok(taken: 0)
        s.phrase("first words", view: ["page": "Now"])
        let talk = str(door.last, "talk")
        door.answer(.refused("A newer talk from your watch took over from this one. Your phone keeps these words."),
                    #"{"ok":false,"error":{"code":"out_of_order","message":"A newer talk from your watch took over from this one. Your phone keeps these words.","expected":0,"closed":"lost"}}"#)
        XCTAssertEqual(lost, 1)
        XCTAssertEqual(s.road, .say)
        XCTAssertEqual(s.taken, 0)
        s.phrase("more words", view: [:])
        s.end(why: "pressed")
        XCTAssertEqual(door.calls.last?.command, "watch_say")
        XCTAssertEqual(str(door.last, "text"), "first words more words")
        door.answer(.ok(Data("{\"ok\":true}".utf8)))
        XCTAssertEqual(door.calls.filter { str($0.args, "op") == "start" }.count, 1, "never a second start")
        XCTAssertFalse(door.calls.contains { $0.command == "watch_talk" && str($0.args, "talk") != talk })
        XCTAssertEqual(door.calls.filter { str($0.args, "op") == "end" }.count, 0, "a lost talk is closed already")
        XCTAssertEqual(s.sent, 2)
        XCTAssertTrue(s.idle)
    }

    /// Item 1 with the read's should 1: an older talk still sending never starts again once a newer talk began, whatever
    /// the door's reason, so two talks cannot close each other in turn.
    func testOlderSenderNeverFightsTheNewerTalk() {
        for closed in ["silence", "unknown", "limit"] {
            let a = sender()
            a.start(view: [:])
            door.ok(taken: 0)
            a.superseded = true             // the watch started talk B while talk A's phrase waited
            a.phrase("held while out of reach", view: [:])
            door.answer(.refused("closed"), "{\"ok\":false,\"error\":{\"code\":\"out_of_order\",\"message\":\"closed\",\"expected\":0,\"closed\":\"\(closed)\"}}")
            XCTAssertEqual(a.road, .say, closed)
            XCTAssertEqual(door.calls.filter { str($0.args, "op") == "start" }.count, 1, closed)
        }
        // not superseded: a quiet-closed talk still starts a new one (the door's state file)
        let c = sender()
        c.start(view: [:])
        door.ok(taken: 0)
        c.phrase("x", view: [:])
        door.answer(.refused("closed"), #"{"ok":false,"error":{"code":"out_of_order","message":"closed","expected":0,"closed":"silence"}}"#)
        XCTAssertEqual(str(door.last, "op"), "start")
    }

    /// FIX1 should 1: an older talk whose start has not landed (unreached, backing off) never sends it once a newer talk
    /// began: it would close the newer one. Its words go as messages.
    func testSupersededStartThatHasNotLandedNeverGoes() {
        let a = sender()
        a.start(view: [:])
        door.answer(.unreached)        // talk A's start: not landed
        a.phrase("words from talk A", view: [:])
        a.superseded = true            // he started talk B
        clock += 3
        a.tick()
        a.end(why: "pressed")
        XCTAssertEqual(door.calls.filter { str($0.args, "op") == "start" }.count, 1, "the start is never sent again")
        XCTAssertEqual(a.road, .say)
        XCTAssertEqual(door.calls.last?.command, "watch_say")
        XCTAssertEqual(str(door.last, "text"), "words from talk A")
    }

    /// FIX1 should 4: words held by a 429 or the door's rate limit are `held` (the watch is told they wait); a door not
    /// reached is not (the watch's own 30 s stop tells him that).
    func testHeldWhileTheDoorAsksToWaitNotWhenUnreached() {
        let s = sender()
        s.start(view: [:])
        door.ok(taken: 0)
        s.phrase("one", view: [:])
        door.answer(.busy(retryAfter: 42, "Slow down."))
        XCTAssertTrue(s.held)
        clock += 42
        XCTAssertFalse(s.held)
        s.tick()
        door.answer(.refused("slow down"), #"{"ok":false,"error":{"code":"rate_limited","message":"slow down"}}"#)
        XCTAssertTrue(s.held)
        clock += 60
        s.tick()
        door.answer(.unreached)
        XCTAssertFalse(s.held)
    }

    /// FIX1 should 4 on a 501: nothing waiting is ever sent, so the watch's "Unsent words are dropped" is true.
    func testDropSendsNothingMore() {
        let s = sender()
        s.start(view: [:])
        door.ok(taken: 0)
        s.phrase("one", view: [:])
        s.phrase("two", view: [:])
        s.drop()                        // "one" is out; it may land, counted dropped all the same
        door.ok(taken: 1)
        s.phrase("three", view: [:])    // a late phrase is not taken on
        clock += 700
        s.tick()
        XCTAssertEqual(door.calls.count, 2, "nothing after the drop")
        XCTAssertTrue((s.waiting, s.dropped, s.heard) == (0, 2, 2))
        XCTAssertTrue(s.idle)
    }

    /// FIX1 should 5: a call held back by a pause was never made: the same phrase and seq go when the pause ends, with no
    /// "not reached" note and no backoff.
    func testHeldCallGoesAgainWithTheSameSeq() {
        let s = sender()
        var open = true
        s.canSend = { open }
        s.start(view: [:])
        door.ok(taken: 0)
        s.phrase("wait", view: [:])
        open = false
        door.answer(.held)
        XCTAssertNil(s.note)
        s.tick()
        XCTAssertEqual(door.calls.count, 2, "nothing while the pause lasts")
        open = true
        s.tick()
        XCTAssertEqual(door.calls.count, 3)
        XCTAssertEqual(int(door.last, "seq"), 1)
        XCTAssertEqual(str(door.last, "text"), "wait")
    }

    func testA429WaitsItsRetryAfter() {
        let s = sender()
        s.start(view: [:])
        door.ok(taken: 0)
        s.phrase("wait for it", view: [:])
        door.answer(.busy(retryAfter: 42, "Slow down."))
        clock += 41
        s.tick()
        XCTAssertEqual(door.calls.count, 2)
        clock += 1
        s.tick()
        XCTAssertEqual(door.calls.count, 3)
        XCTAssertEqual(str(door.last, "text"), "wait for it")
    }

    /// Item 5: sizes are the door's `.length`, UTF-16 units, cut on whole characters.
    func testCutsCountUTF16Units() {
        let word = String(repeating: "\u{1F600}", count: 300)   // 300 characters, 600 units
        let out = phrases([word], max: 400)
        XCTAssertEqual(out.map(\.utf16.count), [400, 200])
        XCTAssertEqual(out.joined(), word, "no character split")
        XCTAssertEqual(phrases(["ab", String(repeating: "c", count: 12)], max: 5), ["ab", "ccccc", "ccccc", "cc"], "the order kept")
        XCTAssertEqual(phrases(["\u{e9}t\u{e9}", "d\u{e9}j\u{e0}"], max: 8), ["\u{e9}t\u{e9} d\u{e9}j\u{e0}"])
        XCTAssertEqual(String(utf16Prefix("a\u{1F600}b"[...], 2)), "a", "never half a pair")
        XCTAssertEqual(utf16Prefix("abc"[...], 3), "abc")
    }

    func testUnknownCommandAndMachineScopeAlsoFallBack() {
        for code in ["unknown_command", "machine_scope", "not_implemented"] {
            let s = sender()
            s.start(view: [:])
            door.answer(.refused("no"), "{\"ok\":false,\"error\":{\"code\":\"\(code)\",\"message\":\"no\"}}")
            XCTAssertEqual(s.road, .say, code)
        }
    }

    func testThoughtsCloseAt30SecondsAndSaysStayUnder60AnHour() {
        let s = sender()
        s.start(view: [:])
        door.answer(.switchedOff)
        for _ in 0..<31 { s.phrase("word", view: [:]); clock += 1; s.tick() }
        XCTAssertEqual(door.calls.count, 2, "30 s of steady talk closes one thought")
        door.answer(.ok(Data("{\"ok\":true}".utf8)))
        for _ in 0..<70 {
            s.phrase("more", view: [:])
            clock += 5
            s.tick()
            if door.calls.last?.command == "watch_say" { door.answer(.ok(Data("{\"ok\":true}".utf8))) }
        }
        XCTAssertEqual(door.calls.filter { $0.command == "watch_say" }.count, 60)
        XCTAssertGreaterThan(s.waiting, 0)
    }

    func testLateAckTellsTheWatch() {
        XCTAssertEqual(DoorOutcome.late.ack.code, 2)
        XCTAssertNotNil(DoorOutcome.late.ack.line)
    }

    /// Piece 7 item 2 (FAULTS 458): while he is quiet the phone makes no watch_talk call, so taken caught up only at his
    /// next phrase. watch_sync's `talk` (the door's current talk, held back to back in a talk) now carries it.
    func testTakenCatchesUpFromTheSyncWhileHeIsQuiet() {
        let s = sender()
        s.start(view: [:])
        door.ok(taken: 0)
        s.phrase("one", view: [:])
        door.ok(taken: 0)
        s.phrase("two", view: [:])
        door.ok(taken: 1)
        XCTAssertTrue((s.sent, s.taken) == (2, 1))
        XCTAssertTrue(s.behind, "sent is ahead of taken: keep asking")
        s.noteTaken(2, talk: "tother")
        XCTAssertEqual(s.taken, 1, "another talk's count is not this one's")
        s.noteTaken(2, talk: s.talk)
        XCTAssertEqual(s.taken, 2)
        XCTAssertFalse(s.behind, "they agree: stop asking")
        s.noteTaken(9, talk: s.talk)
        XCTAssertEqual(s.taken, 2, "never above what this phone sent")
        XCTAssertEqual(door.calls.count, 3, "the sender makes no call of its own for it")
        s.phrase("three", view: [:])
        door.ok(taken: 2)
        XCTAssertTrue(s.behind)
        s.end(why: "pressed")
        XCTAssertFalse(s.behind, "the talk ended: stop asking")
        let t = Relay.doorTalk(Data(#"{"ok":true,"talk":{"id":"tabc","open":true,"sent":3,"taken":2}}"#.utf8))
        XCTAssertEqual(t?.id, "tabc")
        XCTAssertEqual(t?.taken, 2)
        XCTAssertNil(Relay.doorTalk(Data(#"{"ok":true,"talk":null}"#.utf8)))
        XCTAssertNil(Relay.doorTalk(Data(#"{"ok":true}"#.utf8)), "a business off the talk switch gets no talk")
    }

    func testTheFallbackRoadNeverShowsTaken() {
        let s = sender()
        s.start(view: [:])
        door.answer(.switchedOff)
        s.phrase("one", view: [:])
        s.noteTaken(1, talk: s.talk)
        XCTAssertEqual(s.taken, 0, "nobody confirms reading watch_say words")
        XCTAssertFalse(s.behind)
    }

    /// FIX1 S1: the watch's `heard` is what is sent or on its way, so a phrase the door refused, or a thought still
    /// gathering on the message road, never runs its 30 s "Web4 not reached" clock. The phone's screen keeps every phrase.
    func testTheWatchHearsOnlyWhatIsSentOrOnItsWay() {
        let s = sender()
        s.start(view: [:])
        door.ok(taken: 0)
        s.phrase("zzzzzzzzzz", view: [:])
        door.answer(.refused("That does not read as words."),
                    #"{"ok":false,"error":{"code":"invalid_input","message":"That does not read as words."}}"#)
        XCTAssertTrue((s.heard, s.sent, s.dropped) == (1, 0, 1))
        XCTAssertEqual(s.heardForWatch, s.sent, "a refused phrase leaves the watch's heard equal to sent")
        s.phrase("next", view: [:])
        XCTAssertEqual(s.heardForWatch, 1, "a phrase on its way counts")
        door.ok(taken: 1)
        XCTAssertEqual(s.heardForWatch, s.sent)
        XCTAssertEqual(s.heard, 2, "the phone's own count keeps every phrase")

        let m = sender()
        m.start(view: [:])
        door.answer(.switchedOff)
        m.phrase("a thought still gathering", view: [:])
        XCTAssertTrue((m.heard, m.heardForWatch, m.sent) == (1, 0, 0), "a thought still gathering does not count")
        clock += 4
        m.tick()
        XCTAssertEqual(door.calls.last?.command, "watch_say")
        XCTAssertEqual(m.heardForWatch, 1, "closed and on its way, it counts")
    }

    /// Each second up to `until`, the door not reached: every try that goes out fails at once.
    private func unreachedUntil(_ s: TalkSender, _ until: Date) {
        while clock < until {
            clock += 1
            let n = door.calls.count
            s.tick()
            if door.calls.count > n { door.answer(.unreached) }
        }
    }

    /// FIX1 R1 (the pen's ruling 312; RULINGS 307: a gap never ends a talk): after 20 s of tries that did not reach the
    /// door, the phone holds the watch's "not reached" clock (Relay: TALK state 3, why 11). The words wait in memory and go
    /// when the door answers; the first answer makes it live again.
    func testUnreachedTwentySecondsHoldsAndTheWordsWait() {
        let s = sender()
        s.start(view: [:])
        door.ok(taken: 0)
        let t0 = clock
        s.phrase("still here", view: [:])
        door.answer(.unreached)
        unreachedUntil(s, t0 + 19)
        XCTAssertFalse(s.unreached(for: TalkSender.unreachedHold), "19 s: live")
        unreachedUntil(s, t0 + 20)
        XCTAssertTrue(s.unreached(for: TalkSender.unreachedHold), "20 s: held")
        XCTAssertTrue((s.waiting, s.dropped, s.sent) == (1, 0, 0), "the words wait")
        clock += 30
        s.tick()
        XCTAssertEqual(str(door.last, "text"), "still here")
        door.ok(taken: 1)
        XCTAssertFalse(s.unreached(for: TalkSender.unreachedHold), "the first delivery: live again")
        XCTAssertTrue((s.waiting, s.dropped, s.sent) == (0, 0, 1), "not lost")

        s.phrase("again", view: [:])
        let t1 = clock
        clock = t1 + 20   // the call hangs to its 20 s timeout
        door.answer(.unreached)
        XCTAssertTrue(s.unreached(for: TalkSender.unreachedHold), "counted from the try, not from its answer")
        clock += 25
        s.tick()
        door.answer(.refused("That does not read as words."),
                    #"{"ok":false,"error":{"code":"invalid_input","message":"That does not read as words."}}"#)
        XCTAssertFalse(s.unreached(for: TalkSender.unreachedHold), "the door answered: reached, even by a refusal")
    }

    /// FIX1 R1: the hold cannot last for ever. Ten minutes unreached (the phone's own 10 minute rule) ends the talk, named.
    func testTenMinutesUnreachedEndsTheTalkNamed() {
        let s = sender()
        s.start(view: [:])
        let t0 = clock
        door.answer(.unreached)
        unreachedUntil(s, t0 + 599)
        XCTAssertFalse(s.unreached(for: TalkSender.keep))
        unreachedUntil(s, t0 + 600)
        XCTAssertTrue(s.unreached(for: TalkSender.keep), "Relay.talkTick stops the talk: why 15")
        XCTAssertEqual(Relay.talkWords[15], "Stopped: Web4 was not reached for 10 minutes")
    }

    /// M1: a slow door, never a failed try, holds the watch's clock too (ruling 312): 20 s of words owed, unbroken.
    func testASlowDoorHoldsTheWatchsClockToo() {
        let s = sender()
        s.start(view: [:]); door.ok(taken: 0)
        let t0 = clock
        s.phrase("one", view: [:])                       // its call goes at t0
        clock = t0 + 9; s.phrase("two", view: [:])
        clock = t0 + 19; door.ok(taken: 1)              // "one" answered after 19 s; "two" goes now
        XCTAssertFalse(s.unreached(for: TalkSender.unreachedHold), "no try failed")
        XCTAssertFalse(s.owed(for: TalkSender.unreachedHold), "19 s owed: live")
        clock = t0 + 20; s.tick()
        XCTAssertTrue(s.owed(for: TalkSender.unreachedHold), "20 s owed, unbroken: held, though sent went up")
        clock = t0 + 34; door.ok(taken: 2)
        XCTAssertFalse(s.owed(for: TalkSender.unreachedHold), "all sent: live again")
        XCTAssertTrue((s.sent, s.dropped) == (2, 0), "nothing lost")
    }

    /// FIX2: held for owed words cannot flap. Once held it stays held while sent climbs, until heard (as told to the watch)
    /// equals sent; then the next phrase starts a fresh clock, as the watch's does.
    func testHeldForOwedWordsStaysHeldUntilAllAreSent() {
        let s = sender()
        s.start(view: [:]); door.ok(taken: 0)
        let t0 = clock
        s.phrase("one", view: [:])
        clock = t0 + 5; s.phrase("two", view: [:])
        clock = t0 + 10; s.phrase("three", view: [:])
        clock = t0 + 20; s.tick()
        XCTAssertTrue(s.owed(for: TalkSender.unreachedHold), "20 s owed")
        for (n, at) in [(1, 22.0), (2, 26.0)] {
            clock = t0 + at; door.ok(taken: n); s.tick()
            XCTAssertTrue(s.sent < s.heardForWatch && s.owed(for: TalkSender.unreachedHold), "sent \(n) of 3: still held")
        }
        clock = t0 + 30; door.ok(taken: 3)
        XCTAssertEqual(s.sent, s.heardForWatch)
        XCTAssertNil(s.owedSince, "all sent: live")
        clock = t0 + 31; s.phrase("four", view: [:])
        XCTAssertEqual(s.owedSince, t0 + 31, "a fresh clock")
        clock = t0 + 50; s.tick()
        XCTAssertFalse(s.owed(for: TalkSender.unreachedHold), "19 s owed: live")
        s.drop()
        XCTAssertNil(s.owedSince, "dropped: nothing owed to the watch")
    }

    /// FIX2 S-c: an answer the phone cannot read is counted as not reached (the watch's state as before), and the phone's
    /// own screen names it.
    func testAnAnswerThePhoneCannotReadIsNamedOnThePhoneOnly() {
        let s = sender()
        s.start(view: [:]); door.ok(taken: 0)
        s.phrase("one", view: [:])
        door.answer(.broken)
        XCTAssertEqual(s.note, "Web4 answered with an error. Trying again.")
        XCTAssertTrue(s.unreached(for: 0), "counted as not reached: the 20 s hold and the 10 minutes run on it")
        XCTAssertTrue((s.waiting, s.sent, s.dropped) == (1, 0, 0), "the words wait")
        clock += 3; s.tick()
        door.answer(.unreached)
        XCTAssertEqual(s.note, "Web4 not reached. Trying again.")
        XCTAssertTrue(DoorOutcome.broken.ack.code == 2 && DoorOutcome.broken.ack.line == nil, "the watch is told not reached, as before")
    }
}

/// Piece 7 item 3 (FAULTS 453): why each talk ended, kept on the phone, newest first.
final class TalkEndTests: XCTestCase {
    private let suite = "web4.relay.test-talk-ends"
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() { defaults.removePersistentDomain(forName: suite) }
    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    func testTheLast20EndsAreKeptNewestFirstAcrossLaunches() {
        var e = TalkEnds(defaults: defaults, now: t0)
        XCTAssertTrue(e.list.isEmpty)
        for i in 0..<25 { e.add("cause \(i)", at: t0 + TimeInterval(i)) }
        XCTAssertEqual(e.list.count, 20)
        XCTAssertEqual(e.list.first, TalkEnds.End(at: t0 + 24, cause: "cause 24"))
        XCTAssertEqual(e.list.last?.cause, "cause 5")
        XCTAssertEqual(TalkEnds(defaults: defaults, now: t0 + 99).list, e.list, "kept on the phone, not in memory")
    }

    func testATalkTheAppNeverSawEndIsNamedAtTheNextLaunch() {
        var e = TalkEnds(defaults: defaults, now: t0)
        e.opened(at: t0)
        e.add("You stopped it on the watch", at: t0 + 5)
        XCTAssertEqual(TalkEnds(defaults: defaults, now: t0 + 60).list.count, 1, "an end was noted: nothing to add")
        e.opened(at: t0 + 100)   // and then iOS ends the app
        let next = TalkEnds(defaults: defaults, now: t0 + 900)
        XCTAssertEqual(next.list.first, TalkEnds.End(at: t0 + 900, cause: TalkEnds.suspended))
        XCTAssertEqual(TalkEnds(defaults: defaults, now: t0 + 901).list.count, 2, "said once")
    }

    func testEachCauseAsExactlyAsThePhoneKnowsIt() {
        func cause(_ r: UInt8, link: Bool = false, asleep: Bool = false, behind: Bool = false) -> String {
            Relay.endCause(reason: r, linkDropped: link, appAsleep: asleep, doorBehind: behind)
        }
        XCTAssertEqual(cause(0, asleep: true), "You stopped it on the watch", "his press is his press")
        XCTAssertEqual(cause(4), "Quiet for 10 minutes")
        XCTAssertEqual(cause(5), "60 minutes reached")
        XCTAssertEqual(cause(7), "The watch's battery is low or it is warm")
        XCTAssertEqual(cause(6), Relay.EndCause.watchStopped)
        XCTAssertEqual(cause(6, behind: true), Relay.EndCause.notReached)
        XCTAssertEqual(cause(6, link: true), Relay.EndCause.linkDropped)
        XCTAssertEqual(cause(6, link: true, behind: true), Relay.EndCause.linkDropped)
        XCTAssertEqual(cause(6, asleep: true), Relay.EndCause.suspended)
        XCTAssertEqual(cause(6, link: true, asleep: true), Relay.EndCause.linkDropped, "FIX1 S3: the drop is what ended it")
        XCTAssertEqual(cause(PipeRouter.talkBroken), Relay.EndCause.lostOrder, "FIX1 S3: a talk with no number")
        XCTAssertEqual(cause(PipeRouter.talkBroken, asleep: true), Relay.EndCause.lostOrder)
        XCTAssertEqual(cause(2), "The watch ended the talk (reason 2)")
        XCTAssertEqual(Set([Relay.EndCause.watchStopped, Relay.EndCause.notReached, Relay.EndCause.linkDropped,
                            Relay.EndCause.suspended, TalkEnds.suspended, Relay.EndCause.lostOrder]).count, 6, "each told apart")
        XCTAssertEqual(TalkEnds.suspended, "The app was closed during the talk (seen when it next ran)", "FIX1 S7: maybe his swipe")
        XCTAssertEqual(TalkSender.whyFor[6], "lost", "the door takes only its five whys: every other cause stays on the phone")
    }
}

/// Piece 7 item 6: watch update 20's contract (`PIPE.md` "Update 20" on `watch/fw-update-20` 0a7f6cfde3de), rules 1, 5,
/// 7, 9 and 10 as the router and the screen read them. The hold and resume itself (rule 4) is in `Relay`, read in code.
final class Update20Tests: XCTestCase {
    func testNineByteOpenCarriesTheTalkNumberAndResume() {
        let r = PipeRouter()
        XCTAssertEqual(r.receive(frame(1, .open, 0, [4, 1, 0, 0, 1, 2, 0, 0, 0])), [.openTalk(1, 1, number: 258, resume: false)])
        _ = r.linkDropped()
        XCTAssertEqual(r.receive(frame(1, .open, 0, [4, 1, 0, 0, 1, 2, 1, 0, 42])), [.openTalk(1, 1, number: 258, resume: true)])
        _ = r.linkDropped()
        XCTAssertEqual(r.receive(frame(0, .open, 0, [4, 1])), [.openTalk(0, 1)], "update 19: no number, as before")
        _ = r.linkDropped()
        XCTAssertEqual(r.receive(frame(0, .open, 0, [4, 1, 0, 0, 0, 0, 1, 0, 0])), [.openTalk(0, 1)], "number 0 is none")
    }

    func testDataOnAStreamThePhoneDoesNotHoldGetsCloseThreeOnce() {
        let r = PipeRouter()
        XCTAssertEqual(r.receive(frame(1, .data, 7, [0])), [.send(Frame(stream: 1, type: .close, seq: 0, payload: Data([3])))])
        XCTAssertEqual(r.receive(frame(1, .data, 8, [0])), [], "once")
        XCTAssertEqual(r.receive(frame(1, .open, 0, [4, 1, 0, 0, 0, 9, 1, 0, 3])), [.openTalk(1, 1, number: 9, resume: true)])
        _ = r.talkReady(1)
        XCTAssertEqual(r.receive(frame(1, .data, 1, [0])), [.talk(1, Data([0]))], "the reopened stream takes frames from seq 1")
        _ = r.talkStopped(1)
        XCTAssertEqual(r.receive(frame(1, .data, 2, [0])), [], "frames in flight after the phone's own CLOSE get nothing")
        XCTAssertEqual(r.receive(frame(0xFF, .data, 1, [0])), [], "never on the link stream")
    }

    func testTalkLogIsReadAndWorded() {
        let payload: [UInt8] = [1, 2,
                                6, 0, 0, 125, 0, 120, 0, 5, 0x6B, 0x49, 0xD2, 0x00,
                                8, 1, 0, 30, 0, 0, 0, 0, 0, 0, 0, 0]
        let ends = [WatchTalkEnd(cause: 6, phoneWhy: 0, seconds: 125, held: 120, unsent: 5, at: Date(timeIntervalSince1970: 1_800_000_000)),
                    WatchTalkEnd(cause: 8, phoneWhy: 1, seconds: 30, held: 0, unsent: 0, at: nil)]
        XCTAssertEqual(PipeRouter().receive(frame(0xFF, .talklog, 3, payload)), [.talkLog(ends)])
        XCTAssertEqual(PipeRouter().receive(frame(0xFF, .talklog, 3, Array(payload.dropLast()))), [], "short: dropped")
        XCTAssertEqual(PipeRouter().receive(frame(0xFF, .talklog, 3, [2, 0])), [], "a version it does not know")
        XCTAssertEqual(PipeRouter().receive(frame(1, .talklog, 3, payload)), [], "link stream only")
        XCTAssertEqual(ends[0].words(phoneWords: Relay.talkWords), "The phone took no sound for 2 minutes. 125 s long, 120 s held, 5 s not sent")
        XCTAssertEqual(ends[1].words(phoneWords: Relay.talkWords), "Stopped: unlock your phone. 30 s long")
        XCTAssertEqual(WatchTalkEnd(cause: 99, phoneWhy: 0, seconds: 1, held: 0, unsent: 0).words(phoneWords: [:]), "Ended (cause 99). 1 s long")

        let suite = "web4.relay.test-watch-ends"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        var e = TalkEnds(defaults: d)
        e.watch(ends)
        XCTAssertEqual(TalkEnds(defaults: d).watchLog, ends, "kept on the phone")
        d.removePersistentDomain(forName: suite)
    }

    func testUpdate20CausesAndTheConversationPage() {
        XCTAssertEqual(Relay.endCause(reason: 8, linkDropped: false, appAsleep: false, doorBehind: false), Relay.EndCause.notReached)
        XCTAssertEqual(Relay.endCause(reason: 6, linkDropped: false, appAsleep: false, doorBehind: true, holds: true), Relay.EndCause.noSound,
                       "on update 20, 6 is two minutes with no sound taken; not reached is 8")
        XCTAssertEqual(Relay.endCause(reason: 6, linkDropped: false, appAsleep: true, doorBehind: false, holds: true), Relay.EndCause.suspended)
        XCTAssertEqual(Relay.endCause(reason: 6, linkDropped: false, appAsleep: false, doorBehind: true), Relay.EndCause.notReached,
                       "update 19's 6 is still read as before")
        XCTAssertEqual(TalkSender.whyFor[8] ?? "lost", "lost", "the door has no why for 8")
        XCTAssertEqual(Relay.pageNames[7], "Conversation")
    }

    /// FIX1 S2 (READ-WATCH-UPDATE-20 should 4): the first PING after a launch, before its PONG, a watch still holding a
    /// talk this app never saw gets CLOSE 3 on the talk stream once, and opens it again.
    func testTheFirstPingAfterALaunchClosesAnOrphanTalkOnce() {
        let r = PipeRouter()
        XCTAssertEqual(r.closeOrphanTalkOnce(), [.send(Frame(stream: 1, type: .close, seq: 0, payload: Data([3])))])
        XCTAssertEqual(r.closeOrphanTalkOnce(), [], "once")
        XCTAssertEqual(r.receive(frame(1, .data, 7, [0])), [], "and the DATA rule does not say it again")
        _ = r.linkDropped()
        XCTAssertEqual(r.closeOrphanTalkOnce(), [], "once a launch: a talk held through a drop is never closed")

        let held = PipeRouter()
        _ = held.receive(frame(1, .open, 0, [4, 1]))
        XCTAssertEqual(held.closeOrphanTalkOnce(), [], "a talk this app holds is never closed")
    }

    /// FIX1 S5 (READ-WATCH-UPDATE-20 should 5): page 7 is the conversation only on a numbered talk; on update 19 it is
    /// the notice overlay.
    func testPageSevenIsAConversationOnlyOnANumberedTalk() {
        XCTAssertEqual(Relay.pageName(7, numbered: true), "Conversation")
        XCTAssertEqual(Relay.pageName(7, numbered: false), "A notice")
        XCTAssertEqual(Relay.pageName(2, numbered: false), "Now")
        XCTAssertEqual(Relay.pageName(2, numbered: true), "Now")
        XCTAssertEqual(Relay.pageName(99, numbered: true), "Other")
    }
}
