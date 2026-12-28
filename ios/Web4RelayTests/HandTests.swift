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
    private var clocks: Clocks?

    override func setUp() {
        clocks = Clocks()
        door = LensDoor()
        door.keep = { [unowned self] p in self.pass = .init(port: p.port, secret: p.secret) }
        door.heard = { [unowned self] s in self.heard.append(s) }
        door.changed = { [unowned self] on in self.changes.append(on) }
        door.open()
        XCTAssertTrue(until(60) { self.pass != nil }, "nothing listens")   // the hosted Mac stops for half a minute now and then
    }

    override func tearDown() {
        road?.close(); door.close(); until(0.05) { false }
        print("STANDSTILL \(name): \(clocks!.stop())")
    }

    @discardableResult private func until(_ s: Double, _ ok: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(s)
        while !ok() {
            if Date() > end { return false }
            clocks!.main { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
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

    /// Everything the app says takes three seconds to arrive: six there and back, more than the first knocks are given, and still he gets in.
    func testASlowRoadIsGivenLongerEachTimeAndNeverBecomesNever() throws {
        let slow = try NWListener(using: .tcp), port = NWEndpoint.Port(rawValue: pass!.port)!
        var all: [NWConnection] = [], knocks: [Int64] = []
        defer { slow.cancel(); all.forEach { $0.cancel() } }
        func carry(_ a: NWConnection, _ b: NWConnection, after: Double) {
            a.receive(minimumIncompleteLength: 1, maximumLength: 2000) { d, _, over, e in
                guard let d, !over, e == nil else { return b.cancel() }
                DispatchQueue.main.asyncAfter(deadline: .now() + after) { b.send(content: d, completion: .idempotent) }
                carry(a, b, after: after)
            }
        }
        slow.newConnectionHandler = { c in
            let on = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
            knocks.append(phoneMonoMs()); all += [c, on]
            c.start(queue: .main); on.start(queue: .main)
            carry(c, on, after: 0); carry(on, c, after: 3)
        }
        slow.start(queue: .main)
        XCTAssertTrue(until(20) { (slow.port?.rawValue ?? 0) != 0 })
        _ = screen(.init(port: slow.port!.rawValue, secret: pass!.secret))
        door.changed = { [unowned self] on in self.changes.append(on); if on { self.door.send("hello") } }
        XCTAssertTrue(until(60) { self.said.contains("hello") }, "slow became never: \(knocks.count) knocks"); XCTAssertEqual(changes.last, true)
        XCTAssertGreaterThan(knocks.count, 1, "the first is given up, so a dead road is still found out soon")
    }

    /// EXPERIMENT, this round only: for four seconds nobody reads this program's error output. Does his road stand still, and does Apple's Network without us?
    func testExperimentNobodyReadsTheErrorOutput() {
        var ends: [Int32] = [0, 0]
        pipe(&ends)
        let real = dup(2), junk = [UInt8](repeating: 10, count: 4096), out = ends[1], reader = ends[0]
        _ = fcntl(out, F_SETFL, O_NONBLOCK)
        while write(out, junk, 4096) > 0 {}
        while write(out, junk, 1) > 0 {}
        _ = fcntl(out, F_SETFL, 0)
        dup2(out, 2)
        let mine = Clocks(), t = phoneMonoMs()
        Thread.detachNewThread { sleep(4); var b = [UInt8](repeating: 0, count: 65536); while read(reader, &b, 65536) > 0 {} }
        let stranger = NWConnection(host: .ipv4(.loopback), port: .init(rawValue: pass!.port)!, using: .tcp)
        stranger.start(queue: .main); stranger.send(content: Data(count: 400), completion: .idempotent)   // turned away: Apple's Network writes a line about it
        until(0.5) { false }
        _ = screen(pass)
        let up = until(30) { self.changes == [true] }, took = phoneMonoMs() - t
        dup2(real, 2); close(out)
        print("EXPERIMENT mode \(ProcessInfo.processInfo.environment["OS_ACTIVITY_MODE"] ?? "-"): up \(up) \(took) ms after the output stopped being read; it was read again at 4000; \(mine.stop())")
        stranger.cancel()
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

/// Who stood still, when one of the tests above did: each clock's longest gap in ms. None of the first four runs a line of ours.
/// `thread` a plain thread that only sleeps (the machine, or this whole program), `sockets` a byte over bare loopback sockets and
/// back (the system's network), `Network` the same through Apple's Network on a queue of its own, `print` how long this program's
/// error output took nothing more (Apple's network writes its log lines there, and waits), `main` the main thread's turns, where the door lives.
private final class Clocks {
    private let lock = NSLock(), began = phoneMonoMs()
    private var over = false, worst: [String: (ms: Int64, at: Int64)] = [:]
    private var far: NWConnection?, near: NWConnection?, listener: NWListener?

    private func saw(_ who: String, from t: Int64) {
        let ms = phoneMonoMs() - t
        lock.withLock { if ms > worst[who]?.ms ?? -1 { worst[who] = (ms, t - began) } }
    }
    private var going: Bool { lock.withLock { !over } }

    func main(_ turn: () -> Void) { let t = phoneMonoMs(); turn(); saw("main", from: t) }

    func stop() -> String {
        lock.withLock { over = true }
        near?.cancel(); far?.cancel(); listener?.cancel()
        return lock.withLock { ["thread", "sockets", "Network", "print", "main"].map { "\($0) \(worst[$0].map { "\($0.ms) ms at \($0.at)" } ?? "never ran")" }.joined(separator: ", ") }
    }

    init() {
        Thread.detachNewThread { [self] in while going { let t = phoneMonoMs(); usleep(10_000); saw("thread", from: t) } }
        Thread.detachNewThread { [self] in
            while going {
                let t = phoneMonoMs()
                var p = pollfd(fd: 2, events: Int16(POLLOUT), revents: 0)
                while going, poll(&p, 1, 10) == 0 {}
                saw("print", from: t); usleep(10_000)
            }
        }
        Thread.detachNewThread { [self] in bare() }
        let q = DispatchQueue(label: "clocks"), l = try? NWListener(using: .tcp)
        listener = l
        l?.newConnectionHandler = { [weak self] c in self?.lock.withLock { self?.far = c }; c.start(queue: q); Clocks.echo(c) }
        l?.stateUpdateHandler = { [weak self, weak l] s in
            guard let self, case .ready = s, let port = l?.port else { return }
            let c = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
            self.lock.withLock { self.near = c }
            c.start(queue: q)
            self.round(c, q)
        }
        l?.start(queue: q)
    }

    private static func echo(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1) { d, _, _, _ in if let d { c.send(content: d, completion: .idempotent); echo(c) } }
    }

    private func round(_ c: NWConnection, _ q: DispatchQueue) {
        let t = phoneMonoMs()
        c.send(content: Data([1]), completion: .idempotent)
        c.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] d, _, _, _ in
            guard let self, d != nil else { return }
            self.saw("Network", from: t)
            q.asyncAfter(deadline: .now() + 0.01) { [weak self] in if let self, self.going { self.round(c, q) } }
        }
    }

    private func bare() {
        var a = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size), b: UInt8 = 1
        a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let door = socket(AF_INET, SOCK_STREAM, 0), one = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(door); close(one) }
        let up = withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(door, $0, n) == 0 && listen(door, 1) == 0 && getsockname(door, $0, &n) == 0 && connect(one, $0, n) == 0 }
        }
        guard up else { return }
        let two = accept(door, nil, nil)
        defer { close(two) }
        while going {
            let t = phoneMonoMs()
            guard send(one, &b, 1, 0) == 1, recv(two, &b, 1, 0) == 1, send(two, &b, 1, 0) == 1, recv(one, &b, 1, 0) == 1 else { return }
            saw("sockets", from: t); usleep(10_000)
        }
    }
}
