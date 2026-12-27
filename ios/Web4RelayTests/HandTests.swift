import CryptoKit
import Network
import XCTest
@testable import Web4Relay

// The hand's road (piece 10): the key he gives on the watch, against the vectors its firmware is tested with, and the loopback
// road from the broadcast extension to the app. RoadLink, AppRoad, RoadPass and handEcho here are the extension's own, compiled
// into this target; LensDoor is the app's: the two halves really meet.

private let vectors: [String: Data] = {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../test/u25_vectors.txt")
    var all: [String: Data] = [:]
    for line in ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n") where !line.hasPrefix("#") {
        let p = line.split(separator: " "), h = Array(p[1].utf8)
        all[String(p[0])] = Data(stride(from: 0, to: h.count, by: 2).map { UInt8(String(decoding: h[$0..<$0 + 2], as: UTF8.self), radix: 16)! })
    }
    return all
}()

final class WatchKeyTests: XCTestCase {
    private func v(_ n: String) throws -> Data { try XCTUnwrap(vectors[n], n) }
    private func frame(_ n: String) throws -> Frame { try XCTUnwrap(Frame(try v(n))) }
    private func exchange() throws -> KeyExchange {
        KeyExchange(seq: 0x0102, mine: try .init(rawRepresentation: try v("phone_private")), salt: try v("salt"))
    }

    func testGivingTheKeyIsTheVectorsByteForByte() throws {
        var e = try exchange()
        XCTAssertEqual(e.ask.bytes, try v("ask"))
        XCTAssertEqual(e.take(try frame("offer")), .show(try frame("show"), number: String(decoding: try v("number_ascii"), as: UTF8.self)))
        let key = WatchKey(bytes: try v("key"))
        XCTAssertEqual(e.take(try frame("answer_allowed")), .kept(key))
        XCTAssertEqual(key.id, try v("keyid")); XCTAssertEqual(key.proof, try v("proof"))
        var no = try exchange()
        _ = no.take(try frame("offer"))
        XCTAssertEqual(no.take(try frame("answer_no")), .over(KeyExchange.watchSays[1]!))
        XCTAssertTrue(KeyExchange.watchSays[1]!.contains("Allow a phone"), "an ASK he did not open on the watch is answered 1 too")
        XCTAssertTrue(KeyExchange.watchSays[4]!.contains("not from this app. Press No there"))
    }

    func testAnythingElseGivesNoKey() throws {
        var e = try exchange()
        XCTAssertEqual(e.take(try frame("answer_allowed")), .over("The watch's answer was broken. Try again."), "an Allow before there is a number to compare")
        var other = try frame("offer"); other.seq += 1
        XCTAssertEqual(e.take(other), .ignored)
        var bad = try frame("offer"); bad.payload[bad.payload.count - 1] ^= 1   // not on the curve
        XCTAssertEqual(e.take(bad), .over("The watch's answer was broken. Try again."))
        var short = try frame("offer"); short.payload.removeLast()
        XCTAssertEqual(e.take(short), .over("The watch's answer was broken. Try again."))
        e = try exchange()
        _ = e.take(try frame("offer"))
        XCTAssertEqual(e.take(try frame("offer")), .ignored, "a second half after ours is shown could be picked to fit the number")
        var forged = try frame("answer_allowed"); forged.payload[5] ^= 1
        XCTAssertEqual(e.take(forged), .over("The watch's answer was broken. Try again."))
        XCTAssertNotEqual(KeyExchange(seq: 1).ask.payload, KeyExchange(seq: 1).ask.payload, "a new key and salt each time")
    }

    func testEverySealAndTheBeatAreTheVectors() throws {
        let key = WatchKey(bytes: try v("key")), nonce = try v("nonce")
        let cases: [(String, UInt16, HidCommand, Int64)] = [("hid_beat", 0x0103, .beat, 5), ("hid_home", 0x0104, Keys.home, 12),
                                                           ("hid_point", 0x0105, .point(buttons: 1, dx: -2, dy: 300, wheel: -1), 70), ("hid_type", 0xFFFF, .type("Hi there"), 0)]
        for (name, seq, cmd, age) in cases {
            let f = Frame(stream: Frame.linkStream, type: .hid, seq: seq, payload: try XCTUnwrap(cmd.payload(age: age)))
            XCTAssertEqual(key.seal(f, nonce: nonce).bytes, try v(name), name)
        }
    }

    func testTheWatchesWordIsTheVectorsAndNothingElseIs() throws {
        let key = WatchKey(bytes: try v("key")), nonce = try v("nonce")
        for (name, seq, result) in [("ack_beat", UInt16(0x0103), UInt8(0)), ("ack_beat_cannot", 0x0103, 1), ("ack_home", 0x0104, 0), ("ack_point_old", 0x0105, 2), ("ack_type_full", 0xFFFF, 4)] {
            let f = try frame(name)
            XCTAssertEqual(f.type, .ack); XCTAssertEqual(f.seq, seq, name); XCTAssertEqual(f.payload.first, result, name)
            XCTAssertTrue(key.vouches(for: f, nonce: nonce), name)
            for i in 0..<f.payload.count { var bad = f; bad.payload[bad.payload.startIndex + i] ^= 1; XCTAssertFalse(key.vouches(for: bad, nonce: nonce), "\(name), byte \(i)") }
            var other = f; other.seq ^= 1; XCTAssertFalse(key.vouches(for: other, nonce: nonce), "another frame's answer")
            XCTAssertFalse(key.vouches(for: f, nonce: Data(count: 16)), "another connection's")
            XCTAssertFalse(WatchKey(bytes: Data(count: 32)).vouches(for: f, nonce: nonce))
            for n in 0..<f.payload.count { var short = f; short.payload = f.payload.prefix(n); XCTAssertFalse(key.vouches(for: short, nonce: nonce)) }
        }
        XCTAssertFalse(key.vouches(for: try frame("ack_wrong_seal"), nonce: nonce))
        XCTAssertFalse(key.vouches(for: key.seal(Frame(stream: 0xFF, type: .ack, seq: 0x0104, payload: Data([0])), nonce: nonce), nonce: nonce), "our own seal sent back")
    }

    func testWhatAWatchSaysAndWhatAnOlderOneSays() throws {
        let h = try XCTUnwrap(WatchHello(try frame("ping_key").payload))
        XCTAssertEqual(h.keyid, try v("keyid")); XCTAssertEqual(h.nonce, try v("nonce"))
        XCTAssertEqual(WatchHello(try frame("ping_no_key").payload)?.keyid, Data(count: 4))
        for old in [Data([0x77, 0x34]), Data(), Data(count: 23), try frame("ping_key").payload.dropLast()] { XCTAssertNil(WatchHello(old)) }
    }

    func testTheKeyIsKeptByTheAppAndItsFrameReachesTheHost() throws {
        let store = CredentialStore(service: "web4.test.watch-key"), key = WatchKey(bytes: try v("key"))
        defer { store.delete() }
        XCTAssertTrue(key.save(store)); XCTAssertEqual(WatchKey.load(store), key)
        store.delete(); XCTAssertNil(WatchKey.load(store))
        XCTAssertTrue(store.save("AAAA")); XCTAssertNil(WatchKey.load(store))
        let r = PipeRouter()
        XCTAssertEqual(r.receive(try v("offer")), [.key(try frame("offer"))])
        XCTAssertNotEqual(r.receive(Frame(stream: 1, type: .key, seq: 1, payload: Data([2])).bytes), [.key(Frame(stream: 1, type: .key, seq: 1, payload: Data([2])))])
        XCTAssertEqual(r.receive(try v("ping_key")), [.send(Frame(stream: 0xFF, type: .pong, seq: 8, payload: try frame("ping_key").payload))])
    }
}

final class AppRoadTests: XCTestCase {
    private var door = LensDoor(), pass: Web4RelayTests.RoadPass?, heard: [String] = [], changes: [Bool] = []
    private var road: Web4RelayTests.AppRoad?, said: [String] = [], ticking = true

    override func setUp() {
        door = LensDoor()
        door.keep = { [unowned self] p in self.pass = .init(port: p.port, secret: p.secret) }
        door.heard = { [unowned self] s in self.heard.append(s) }
        door.changed = { [unowned self] on in self.changes.append(on) }
        door.open()
        XCTAssertTrue(until(60) { self.pass != nil }, "nothing listens")   // the hosted Mac stops for half a minute now and then
    }

    override func tearDown() { road?.close(); door.close(); until(0.05) { false } }

    @discardableResult private func until(_ s: Double, _ ok: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(s)
        while !ok() {
            if Date() > end { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            if ticking { road?.tick(phoneMonoMs()) }
        }
        return true
    }

    private func screen(_ p: Web4RelayTests.RoadPass?) -> Web4RelayTests.AppRoad {
        let r = Web4RelayTests.AppRoad(queue: .main, pass: { p }) { [unowned self] s in self.said.append(s) }
        road = r
        return r
    }

    func testHisHandGetsToTheAppAndItsWordBackInOrder() {
        let r = screen(pass)
        r.send("lost: nobody has answered yet")
        XCTAssertTrue(until(3) { self.changes == [true] })
        door.send("hello")
        XCTAssertTrue(until(1) { self.said == ["hello"] })
        for i in 0..<200 { r.send("line \(i)") }
        XCTAssertTrue(until(2) { self.heard.count == 200 })
        XCTAssertEqual(heard, (0..<200).map { "line \($0)" })
        r.send(String(repeating: "x", count: 1001)); r.send(""); r.send("after")
        XCTAssertTrue(until(1) { self.heard.last == "after" }); XCTAssertEqual(heard.count, 201)
        r.close(); road = nil
        XCTAssertTrue(until(1) { self.changes == [true, false] }, "a broken road is known at once")
    }

    func testWhileTheAppIsAsleepTheGlassesAreToldAndItIsFoundAgain() {
        let r = screen(pass)   // it takes the connection and says nothing
        XCTAssertTrue(until(3) { self.said.contains { $0.contains(#""why":"app""#) } })
        r.send("a pinch nobody may play later")
        XCTAssertTrue(until(3) { self.changes.last == true })
        door.send("awake")
        XCTAssertTrue(until(2) { self.said.last == "awake" })
        let n = said.count, t = phoneMonoMs()
        XCTAssertTrue(until(5) { self.said.count >= n + 2 }, "silence is not noticed")   // and again each second
        XCTAssertGreaterThan(phoneMonoMs() - t, 2400)
        XCTAssertTrue(heard.isEmpty)
        let o = try? JSONSerialization.jsonObject(with: Data(said.last!.utf8)) as? [String: Any]
        XCTAssertEqual(o?["on"] as? Bool, false); XCTAssertEqual(o?["k"] as? String, "state"); XCTAssertNotNil(o?["n"] as? Int)
    }

    func testAScreenThatStopsSpeakingIsGoneAfterThreeSeconds() {
        _ = screen(pass)
        XCTAssertTrue(until(3) { self.changes == [true] })
        door.send("x"); until(0.2) { false }
        ticking = false
        XCTAssertFalse(until(1.5) { self.door.tick(phoneMonoMs()); return self.changes.count > 1 })
        XCTAssertTrue(until(3) { self.door.tick(phoneMonoMs()); return self.changes == [true, false] })
    }

    func testNobodyElseOnThePhoneGetsIn() {
        let wrong = Web4RelayTests.RoadPass(port: pass!.port, secret: Data(count: 32))
        let liar = screen(wrong)
        XCTAssertFalse(until(1.5) { !self.changes.isEmpty })
        liar.close(); road = nil
        // strangers that hold every place, and say nothing or rubbish
        let strangers = (0..<12).map { _ in NWConnection(host: .ipv4(.loopback), port: .init(rawValue: pass!.port)!, using: .tcp) }
        defer { strangers.forEach { $0.cancel() } }
        for (i, c) in strangers.enumerated() { c.start(queue: .main); if i % 2 == 0 { c.send(content: Data(repeating: 0, count: 400), completion: .idempotent) } }
        until(0.3) { false }
        let t = phoneMonoMs()
        _ = screen(pass)
        XCTAssertTrue(until(40) { self.changes == [true] }, "strangers kept him out")   // long only for the hosted Mac's own stops
        print("STRANGERS: his own road was up after \(phoneMonoMs() - t) ms")
        XCTAssertTrue(heard.isEmpty)
    }

    /// Every place is taken by silent strangers, and he knocks once: the oldest makes room, so his own is never the one turned away.
    func testADoorFullOfStrangersStillOpensForHim() {
        var strangers: [NWConnection] = [], next: Int64 = 0
        defer { strangers.forEach { $0.cancel() } }
        XCTAssertTrue(until(40) {
            if phoneMonoMs() >= next {
                next = phoneMonoMs() + 2500
                for _ in 0..<8 { let c = NWConnection(host: .ipv4(.loopback), port: .init(rawValue: pass!.port)!, using: .tcp); c.start(queue: .main); strangers.append(c) }
            }
            return door.knocking.count == 8
        }, "the door was never full")
        screen(pass).tick(phoneMonoMs())
        ticking = false   // no second try
        XCTAssertTrue(until(20) { self.changes == [true] }, "strangers kept him out")
        XCTAssertTrue(heard.isEmpty)
    }

    /// One that knows the secret (it stands in for a listener on the wire): a message kept and sent again, or its own answer sent back, ends the road.
    func testAMessageIsGoodOnceAndOnlyInItsDirection() {
        let half = Data(repeating: 5, count: 16), pass = pass!
        func one(_ side: UInt8, _ n: UInt64, _ body: String, _ key: SymmetricKey) -> Data {
            let b = Data(body.utf8), row = Data([side]) + withUnsafeBytes(of: n.bigEndian) { Data($0) }
            return Data([0, UInt8(b.count)]) + b + Data(HMAC<SHA256>.authenticationCode(for: row + b, using: key)).prefix(16)
        }
        for (what, second) in [("again", { (k: SymmetricKey) in one(2, 0, "one", k) }), ("back", { k in one(1, 1, "two", k) })] {
            heard = []; changes = []
            let c = NWConnection(host: .ipv4(.loopback), port: .init(rawValue: pass.port)!, using: .tcp)
            c.start(queue: .main)
            c.send(content: half, completion: .idempotent)
            c.receive(minimumIncompleteLength: 16, maximumLength: 16) { d, _, _, _ in
                guard let app = d else { return }
                let key = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: app + half, using: SymmetricKey(data: pass.secret)))
                c.send(content: one(2, 0, "one", key) + second(key), completion: .idempotent)
            }
            XCTAssertTrue(until(20) { self.changes == [true, false] }, what)   // long only for the hosted Mac's own stops
            XCTAssertEqual(heard, ["one"], what)
            c.cancel()
        }
    }

    func testTheNewestScreenIsTheOne() {
        let first = screen(pass)
        XCTAssertTrue(until(3) { self.changes == [true] })
        let second = screen(pass)
        XCTAssertTrue(until(3) { self.changes == [true, false, true] })
        door.send("x")
        XCTAssertTrue(until(1) { self.said.contains("x") })
        first.send("old"); second.send("new")
        XCTAssertTrue(until(1) { !self.heard.isEmpty }); XCTAssertEqual(heard, ["new"])
        first.close()
    }

    func testShould6TheClocksQuestionIsAnsweredAtOnceAndNothingElseIs() throws {
        let back = try XCTUnwrap(handEcho(#"{"v":1,"k":"echo","e":1234}"#, now: 987_654))
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(back.utf8)) as? [String: Any])
        XCTAssertEqual(o["k"] as? String, "echo"); XCTAssertEqual(o["e"] as? Int, 1234); XCTAssertEqual(o["p"] as? Int, 987_654)
        for no in [#"{"v":1,"k":"say","text":"\"echo\""}"#, #"{"v":1,"k":"echo"}"#, #"{"v":1,"k":"echo","e":"5"}"#, "echo", #""echo""#] { XCTAssertNil(handEcho(no, now: 1), no) }
        XCTAssertEqual(Web4Relay.phoneMonoMs(), phoneMonoMs(), accuracy: 5)   // both parts of the app read one clock
    }

    func testTheRoadsSecretAndLilysKeyAreKeptApart() {
        let road = Web4RelayTests.LilyStore(group: nil, account: "test-road"), lily = Web4RelayTests.LilyStore(group: nil, account: "test-pass")
        defer { road.delete(); lily.delete() }
        XCTAssertTrue(road.save(pass!)); XCTAssertTrue(lily.save(.init(address: "https://a.b", key: "k") as Web4RelayTests.LilyStore.Pass))
        XCTAssertEqual(road.read(Web4RelayTests.RoadPass.self), pass); XCTAssertEqual(lily.load()?.key, "k")
        XCTAssertNil(lily.read(Web4RelayTests.RoadPass.self))
    }
}
