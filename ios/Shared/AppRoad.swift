import CryptoKit
import Foundation
import Network

// His hand's road inside the phone (piece 10): the broadcast extension has the glasses, the app has the watch. They talk over
// loopback, which any app on the phone can reach, so every message is authenticated with a secret only the two can read.

/// The phone's own clock in ms, the same in the app and the extension, going on while the phone sleeps. Every `t` of his hand is on it.
func phoneMonoMs() -> Int64 { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000) }

/// Where the app listens, and the secret: made anew each time it starts to listen, kept in the shared keychain group.
struct RoadPass: Codable, Equatable {
    var port: UInt16
    var secret: Data
    static let store = LilyStore(account: "road")
}

/// One loopback connection, the same code at both ends: 16 random bytes each way, then `len(2) body mac(16)`. The mac covers who
/// sent it, both random halves (in the key) and the message's place in the row, so nothing can be replayed, moved or made up.
final class RoadLink {
    enum Side: UInt8 { case app = 1, screen = 2 }
    static let most = 1000   // bytes in one message
    var ready: (() -> Void)?            // the far end's half is here: messages may go (it has proven nothing yet)
    var heard: ((String) -> Void)?      // one message that carried the right mac
    var gone: (() -> Void)?             // once, however it ended
    private let c: NWConnection, side: Side, secret: Data
    private let half = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    private var key: SymmetricKey?, sent: UInt64 = 0, got: UInt64 = 0, over = false

    init(_ c: NWConnection, side: Side, secret: Data) { self.c = c; self.side = side; self.secret = secret }

    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWParameters(tls: nil, tcp: tcp)
    }

    func start(on queue: DispatchQueue) {
        c.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            switch s {
            case .ready:
                self.c.send(content: self.half, completion: .idempotent)
                self.read(16) { far in
                    let (app, screen) = self.side == .app ? (self.half, far) : (far, self.half)
                    self.key = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: app + screen, using: SymmetricKey(data: self.secret)))
                    self.ready?()
                    self.next()
                }
            case .failed, .cancelled, .waiting: self.close()
            default: break
            }
        }
        c.start(queue: queue)
    }

    private func read(_ n: Int, _ then: @escaping (Data) -> Void) {
        c.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] d, _, _, _ in
            guard let self, !self.over else { return }
            guard let d, d.count == n else { return self.close() }
            then(d)
        }
    }

    private func next() {
        read(2) { l in
            let n = Int(l[l.startIndex]) << 8 | Int(l[l.startIndex + 1])
            guard n > 0, n <= RoadLink.most else { return self.close() }
            self.read(n + 16) { d in
                let body = Data(d.prefix(n)), from: Side = self.side == .app ? .screen : .app
                guard let key = self.key, let s = String(data: body, encoding: .utf8),
                      Data(HMAC<SHA256>.authenticationCode(for: RoadLink.row(from, self.got) + body, using: key)).prefix(16) == d.suffix(16) else { return self.close() }
                self.got += 1
                self.heard?(s)
                if !self.over { self.next() }
            }
        }
    }

    private static func row(_ side: Side, _ n: UInt64) -> Data { Data([side.rawValue]) + withUnsafeBytes(of: n.bigEndian) { Data($0) } }

    func send(_ s: String) {
        let body = Data(s.utf8)
        guard let key, !over, !body.isEmpty, body.count <= RoadLink.most else { return }
        let mac = Data(HMAC<SHA256>.authenticationCode(for: RoadLink.row(side, sent) + body, using: key)).prefix(16)
        sent += 1
        c.send(content: Data([UInt8(body.count >> 8), UInt8(body.count & 0xFF)]) + body + mac, completion: .idempotent)
    }

    func close() {
        guard !over else { return }
        over = true
        c.stateUpdateHandler = nil
        c.cancel()
        gone?()
        ready = nil; heard = nil; gone = nil
    }
}

/// The extension's end: what the glasses' `hand` channel says goes to the app, what the app says goes to the glasses. Nothing is
/// kept for later: while the app does not answer (iOS put it to sleep, or it is not running) his glasses are told so instead.
final class AppRoad {
    static let silence: Int64 = 2500   // ms without a word from the app, which speaks every second: it is asleep
    static let longest: Int64 = 10_000   // ms the most patient knock is given
    private let queue: DispatchQueue, pass: () -> RoadPass?, say: (String) -> Void
    private var link: RoadLink?, here = false
    private var patience = AppRoad.silence   // ms for this knock: twice as long after each one given up, so a slow road is not cut off for ever
    private var tried = Int64.min / 2, heard: Int64 = 0, spoke: Int64 = 0, told: Int64

    /// Everything on `queue`. `say` is the glasses' ear.
    init(queue: DispatchQueue, now: Int64 = phoneMonoMs(), pass: @escaping () -> RoadPass? = { RoadPass.store.read(RoadPass.self) }, say: @escaping (String) -> Void) {
        self.queue = queue; self.pass = pass; self.say = say
        told = now   // a second for the app to answer before it is called asleep
    }

    static func away(_ now: Int64) -> String {
        #"{"k":"state","n":\#(now),"on":false,"why":"app","m":"nav","next":"select","note":"","held":false}"#
    }

    func send(_ s: String) { if here { link?.send(s) } }

    func tick(_ now: Int64) {
        if link != nil, now - (here ? heard : tried) > (here ? AppRoad.silence : patience) {
            if !here { patience = min(patience * 2, AppRoad.longest) }
            close()
        }
        if link == nil, now - tried >= 1000 { tried = now; meet() }
        if here, now - spoke >= 1000 { spoke = now; link?.send(".") }   // the glasses are still there
        if !here, now - told >= 1000 { told = now; say(AppRoad.away(now)) }
    }

    private func meet() {
        guard let p = pass(), let port = NWEndpoint.Port(rawValue: p.port) else { return }
        let l = RoadLink(NWConnection(host: .ipv4(.loopback), port: port, using: RoadLink.parameters()), side: .screen, secret: p.secret)
        l.ready = { [weak l] in l?.send(".") }
        l.heard = { [weak self] s in
            guard let self else { return }
            self.here = true
            self.patience = AppRoad.silence
            self.heard = phoneMonoMs()
            self.say(s)
        }
        l.gone = { [weak self, weak l] in if let self, self.link === l { self.link = nil; self.here = false } }
        link = l
        l.start(on: queue)
    }

    func close() { let l = link; link = nil; here = false; l?.close() }
    deinit { link?.close() }
}

/// The page's clock question, answered by the extension at once; nil for anything else. Only a short line that names it is parsed.
func handEcho(_ s: String, now: Int64) -> String? {
    guard s.utf8.count < 100, s.contains("\"echo\""), let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any],
          o["k"] as? String == "echo", let e = (o["e"] as? NSNumber)?.doubleValue, e.isFinite else { return nil }
    return #"{"k":"echo","e":\#(e),"p":\#(now)}"#
}
