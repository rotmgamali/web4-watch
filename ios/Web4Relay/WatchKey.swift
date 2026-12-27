import CryptoKit
import Foundation

// PIPE.md "Update 25": the key he gives this app on the watch's own screen, and the seal it puts on every frame 14, so no other
// app on the phone can play keys through the watch. Vectors for all of it: test/u25_vectors.txt.

/// What an update 25 watch says in each PING; nil from an older one.
struct WatchHello: Equatable {
    var keyid: Data   // four zeros: it holds no key
    var nonce: Data   // this connection's

    init?(_ ping: Data) {
        let p = Data(ping)
        guard p.count == 23, p.prefix(3) == Data([0x77, 0x34, 1]) else { return nil }
        keyid = p.subdata(in: 3..<7)
        nonce = p.subdata(in: 7..<23)
    }
}

struct WatchKey: Equatable {
    var bytes: Data   // 32

    private func mac(_ m: Data) -> Data { Data(HMAC<SHA256>.authenticationCode(for: m, using: SymmetricKey(data: bytes))) }
    var id: Data { mac(Data("web4 id 25".utf8)).prefix(4) }
    var proof: Data { mac(Data("web4 kept 25".utf8)).prefix(8) }

    func seal(_ f: Frame, nonce: Data) -> Frame {
        var f = f
        f.payload += mac(Data([1]) + nonce + f.bytes).prefix(8)
        return f
    }

    /// The watch's own word on a frame 14 of ours: `result seal(8)`, sealed the other way (02). Every other ACK is worth nothing.
    func vouches(for ack: Frame, nonce: Data) -> Bool {
        var f = ack
        f.payload = ack.payload.prefix(1)
        return ack.payload.count == 9 && ack.payload.suffix(8) == mac(Data([2]) + nonce + f.bytes).prefix(8)
    }

    /// The app's own keychain item (first group of its entitlements: the extension cannot read it), this device only.
    static let store = CredentialStore(service: "web4.relay.watch-control-key")
    static func load(_ s: CredentialStore) -> WatchKey? { s.load().flatMap { Data(base64Encoded: $0) }.flatMap { $0.count == 32 ? WatchKey(bytes: $0) : nil } }
    func save(_ s: CredentialStore) -> Bool { s.save(bytes.base64EncodedString()) }
}

/// Giving the key, once: ask with a commitment, take the watch's half, show ours, then he compares the six digits and presses Allow.
struct KeyExchange {
    enum Step: Equatable { case show(Frame, number: String), kept(WatchKey), over(String), ignored }
    static let watchSays: [UInt8: String] = [1: "The watch said no. On the watch, open the screen named Watch, go to the bottom and press Allow a phone. Then press Allow phone control here within two minutes.", 2: "The watch waited a minute for you. Try again.",
                                             3: "The watch could not check this phone. Try again.", 4: "Your watch may be showing a question that is not from this app. Press No there. Then wait ten seconds and try again.",
                                             5: "Phone control is off on the watch. Turn it on there first, at the bottom of the screen named Watch."]
    let seq: UInt16
    private let mine: P256.KeyAgreement.PrivateKey, salt: Data
    private var key: WatchKey?

    init(seq: UInt16, mine: P256.KeyAgreement.PrivateKey = .init(), salt: Data = Data((0..<16).map { _ in UInt8.random(in: 0...255) })) {
        self.seq = seq; self.mine = mine; self.salt = salt
    }

    private var pub: Data { mine.publicKey.rawRepresentation }
    private func frame(_ payload: Data) -> Frame { Frame(stream: Frame.linkStream, type: .key, seq: seq, payload: payload) }

    var ask: Frame { frame(Data([1]) + Data(SHA256.hash(data: Data("web4 commit 25".utf8) + pub + salt))) }

    mutating func take(_ f: Frame) -> Step {
        let p = [UInt8](f.payload)
        guard f.seq == seq, let kind = p.first else { return .ignored }
        switch kind {
        case 2 where key == nil:
            guard p.count == 65, let far = try? P256.KeyAgreement.PublicKey(rawRepresentation: p[1...]),
                  let z = try? mine.sharedSecretFromKeyAgreement(with: far).withUnsafeBytes({ Data($0) }) else { return .over("The watch's answer was broken. Try again.") }
            let h = Data(SHA256.hash(data: pub + Data(p[1...]) + salt)), by = SymmetricKey(data: z)
            func mac(_ label: String) -> Data { Data(HMAC<SHA256>.authenticationCode(for: Data(label.utf8) + h, using: by)) }
            key = WatchKey(bytes: mac("web4 key 25"))
            let n = mac("web4 number 25").prefix(4).reduce(0) { $0 << 8 | Int($1) } % 1_000_000
            return .show(frame(Data([3]) + pub + salt), number: String(format: "%06d", n))
        case 4 where p.count >= 2 && p[1] == 4 && key != nil:
            return .ignored   // the watch is busy with this very exchange: another app asked under its number
        case 4 where p.count >= 2 && p[1] != 0:
            return .over(KeyExchange.watchSays[p[1]] ?? "The watch said no.")
        case 4:
            guard let key, Data(p.dropFirst(2)) == key.proof else { return .over("The watch's answer was broken. Try again.") }
            return .kept(key)
        default:
            return .ignored
        }
    }
}
