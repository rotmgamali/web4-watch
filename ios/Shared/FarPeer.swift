import CryptoKit
import Foundation

/// One way of the far road. The line keeps order and loses nothing, so a message's place in it is its nonce: both ends count alike,
/// and nothing can be repeated, moved or left out.
struct FarWay {
    let key: SymmetricKey
    private var count: UInt64 = 0

    /// The two keys of one meeting, from either end; `glasses` and `phone` are the two public keys as they were sent.
    static func both(mine: P256.KeyAgreement.PrivateKey, theirs: Data, glasses: Data, phone: Data) throws -> (toPhone: FarWay, toGlasses: FarWay) {
        let shared = try mine.sharedSecretFromKeyAgreement(with: .init(x963Representation: theirs))
        func way(_ info: String) -> FarWay {
            FarWay(key: shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: glasses + phone, sharedInfo: Data(info.utf8), outputByteCount: 32))
        }
        return (way("web4 far glasses to phone"), way("web4 far phone to glasses"))
    }

    private init(key: SymmetricKey) { self.key = key }

    private mutating func nonce() throws -> AES.GCM.Nonce {
        defer { count += 1 }
        return try AES.GCM.Nonce(data: Data(count: 4) + withUnsafeBytes(of: count.bigEndian) { Data($0) })
    }

    mutating func seal(_ plain: Data) -> Data? {
        guard let n = try? nonce(), let box = try? AES.GCM.seal(plain, using: key, nonce: n) else { return nil }
        return box.ciphertext + box.tag
    }

    mutating func open(_ sealed: Data) -> Data? {
        guard let n = try? nonce(), let box = try? AES.GCM.SealedBox(nonce: n, ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)) else { return nil }
        return try? AES.GCM.open(box, using: key)
    }
}

/// The glasses by the far road: one WebSocket to Lily's own address, which passes on what it cannot read. The channels are LensPeer's,
/// as a byte before each message. Everything here is on `queue`; nothing is written or logged.
final class FarPeer: Peer {
    var answer: ((String) -> Void)?     // our public key, for Lily to hand over
    var opened: (() -> Void)?
    var word: ((String) -> Void)?
    var closed: (() -> Void)?
    var hand: ((String) -> Void)?
    var handOpen: ((Bool) -> Void)?
    private(set) var open = false
    private static let pictures: UInt8 = 0, words: UInt8 = 1, hands: UInt8 = 2
    private static let first = 15.0, silence = 6.0   // seconds for the first message, both lines and the answer; then without one: the glasses speak four times a second
    private let queue: DispatchQueue, road: () -> URLSessionWebSocketTask?
    private var line: URLSessionWebSocketTask?, timer: DispatchSourceTimer?, handIsOpen = false
    private var toGlasses: FarWay?, toPhone: FarWay?

    init(queue: DispatchQueue, road: @escaping () -> URLSessionWebSocketTask?) { self.queue = queue; self.road = road }

    /// The glasses' public key in; `answer` is called with ours, and the line is opened beside it.
    func take(offer: String) -> Bool {
        let mine = P256.KeyAgreement.PrivateKey(), pub = mine.publicKey.x963Representation
        guard let theirs = Data(base64Encoded: offer), let keys = try? FarWay.both(mine: mine, theirs: theirs, glasses: theirs, phone: pub), let line = road() else { return false }
        toPhone = keys.toPhone; toGlasses = keys.toGlasses
        self.line = line
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.setEventHandler { [weak self] in self?.lost() }
        timer = t
        wait(FarPeer.first)
        t.resume()
        line.resume()
        next(line)
        answer?(pub.base64EncodedString())
        return true
    }

    private func wait(_ seconds: Double) { timer?.schedule(deadline: .now() + seconds, leeway: .milliseconds(100)) }

    private func next(_ line: URLSessionWebSocketTask) {
        line.receive { [weak self] r in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, self.line != nil else { return }
                guard case .success(.data(let sealed)) = r, let plain = self.toPhone?.open(sealed), let channel = plain.first, channel <= FarPeer.hands else { return self.lost() }
                self.wait(FarPeer.silence)
                self.next(line)
                if !self.open { self.open = true; self.opened?() }
                self.hear(channel, plain.dropFirst())
            }
        }
    }

    /// The same lengths as on the direct road; longer is not the page's.
    private func hear(_ channel: UInt8, _ body: Data) {
        guard line != nil else { return }   // `opened` may have closed it
        if channel == FarPeer.words, body.count < 200 { word?(String(decoding: body, as: UTF8.self)) }
        guard channel == FarPeer.hands, body.count <= 1000 else { return }
        if !handIsOpen { handIsOpen = true; handOpen?(true) }
        if line != nil { hand?(String(decoding: body, as: UTF8.self)) }
    }

    private func lost() {
        guard line != nil else { return }
        close()
        closed?()
    }

    private func say(_ channel: UInt8, _ body: Data) -> Bool {
        guard open, let line, let sealed = toGlasses?.seal(Data([channel]) + body) else { return false }
        line.send(.data(sealed)) { [weak self] e in if e != nil { self?.queue.async { [weak self] in self?.lost() } } }
        return true
    }

    func send(_ d: Data) -> Bool { say(FarPeer.pictures, d) }
    func send(_ s: String) { _ = say(FarPeer.words, Data(s.utf8)) }
    func sendHand(_ s: String) { if handIsOpen { _ = say(FarPeer.hands, Data(s.utf8)) } }

    /// On `queue`.
    func close() {
        open = false
        timer?.cancel(); timer = nil
        line?.cancel(); line = nil
    }

    deinit { close() }
}
