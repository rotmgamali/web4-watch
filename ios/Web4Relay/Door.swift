import CryptoKit
import Foundation
import Security

/// One answer from Web4OS's watch door, as the app needs it.
enum DoorOutcome: Equatable {
    case ok(Data)                                   // the `result` object, minified with sorted keys
    case refused(String)                            // the plain `message`, shown to him as it is
    case busy(retryAfter: TimeInterval, String)     // 429: wait, then try again
    case unpaired                                   // 401: the credential is dead; stop calling
    case switchedOff                                // 501: the door is off for this account
    case unreached                                  // no answer, a redirect, a timeout, or not the contract's shape
    case late                                       // no answer by the caller's deadline; the call may still land

    static func parse(status: Int?, retryAfter: String?, body: Data?) -> DoorOutcome {
        guard let status else { return .unreached }
        let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let message = (json?["error"] as? [String: Any])?["message"] as? String
        switch status {
        case 401: return .unpaired
        case 501: return .switchedOff
        case 429: return .busy(retryAfter: min(max(retryAfter.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? 60, 1), 3600),
                               message ?? "Web4 is busy. Try again in a minute.")
        case 300..<400: return .unreached   // redirects are never followed
        default: break
        }
        guard let ok = json?["ok"] as? Bool else { return .unreached }
        if !ok { return message.map { .refused($0) } ?? .unreached }
        guard status == 200, let result = json?["result"] as? [String: Any], result["ok"] as? Bool != false,
              let bytes = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return .unreached }
        return .ok(bytes)
    }

    /// The ACK the watch gets for this outcome, and the plain line it shows beside it.
    var ack: (code: UInt8, line: String?) {
        switch self {
        case .ok: return (0, nil)
        case .refused(let m), .busy(_, let m): return (1, m)
        case .unpaired: return (1, "Unpaired. Pair Web4 Relay with your account on your phone.")
        case .switchedOff: return (1, "The watch is switched off for this account")
        case .unreached: return (2, nil)
        case .late: return (2, "Web4 did not answer in time. It may still have gone through.")
        }
    }
}

/// The buttons of one card from the last sync: what a kind 1 ACT's words are matched against.
struct CardButtons: Equatable {
    var yes: String?
    var no: String?
    var options: [String] = []

    static func from(syncResult: Data) -> [String: CardButtons] {
        let result = (try? JSONSerialization.jsonObject(with: syncResult)) as? [String: Any]
        var out: [String: CardButtons] = [:]
        for c in result?["cards"] as? [[String: Any]] ?? [] {
            guard let h = c["handle"] as? String else { continue }
            out[h] = CardButtons(yes: c["yes"] as? String, no: c["no"] as? String, options: c["options"] as? [String] ?? [])
        }
        return out
    }
}

/// What the phone does for one action from the watch.
enum DoorStep: Equatable {
    case door(command: String, args: [String: AnyHashable], nonceKey: String?)
    case notify(handle: String)   // put the card on the phone: a local notification, no door
    case refuse(String)           // the phone cannot carry it; the line says why

    static let notOnCard = "That choice is not on this card."

    static func step(for a: WatchAction, cards: [String: CardButtons], nonces: inout NonceBook) -> DoorStep {
        switch a.kind {
        case 1:
            guard let card = cards[a.id] else { return .refuse("That card is not on your account.") }
            // the watch shows and sends the card's words folded to its ASCII
            var matches: [AnyHashable] = []
            if let y = card.yes, watchASCII(y) == a.text { matches.append("yes") }
            if let n = card.no, watchASCII(n) == a.text { matches.append("no") }
            for (i, o) in card.options.enumerated() where watchASCII(o) == a.text { matches.append(i + 1) }
            guard matches.count == 1 else { return .refuse(notOnCard) }
            return .door(command: "watch_card_answer", args: ["cardHandle": a.id, "choice": matches[0]], nonceKey: nil)
        case 2:
            return a.id.isEmpty ? .refuse("That card is not on your account.") : .notify(handle: a.id)
        case 3, 7:
            let key = "\(a.kind)|\(a.id)|\(a.text)"
            var args: [String: AnyHashable] = ["text": a.text, "nonce": nonces.nonce(for: key)]
            if a.kind == 7, !a.id.isEmpty { args["cardHandle"] = a.id }
            return .door(command: "watch_say", args: args, nonceKey: key)
        default:
            return .refuse("This phone app does not know that action yet. Update Web4 Relay.")
        }
    }

    /// The card in Web4OS, for a kind 2 notification.
    static func cardURL(_ handle: String) -> URL? {
        var c = URLComponents(string: "https://app.web4guru.com/")
        c?.queryItems = [URLQueryItem(name: "card", value: handle)]
        return c?.url
    }
}

/// The same fold as the watch's web4Ascii (curly quotes, dashes, odd spaces to plain; other non-ASCII to "?").
func watchASCII(_ s: String) -> String {
    var out = ""
    for u in s.unicodeScalars {
        switch u.value {
        case 0x2018, 0x2019, 0x201A, 0x2032: out += "'"
        case 0x201C, 0x201D, 0x201E, 0x2033: out += "\""
        case 0x2010...0x2015, 0x2212: out += "-"
        case 0x2026: out += "..."
        case 0xA0, 0x2000...0x200A, 0x202F: out += " "
        case 0x200B, 0x200D, 0xFE0F: break
        case 0x0A: out += "\n"
        case 0..<0x20, 0x7F: out += " "
        case 0..<0x80: out.unicodeScalars.append(u)
        default: out += "?"
        }
    }
    return out
}

/// A watch_say's nonce lives until the door answers, so a retry of the same words is the same turn.
struct NonceBook {
    static let cap = 32
    private var nonces: [String: String] = [:]
    private var order: [String] = []

    mutating func nonce(for key: String) -> String {
        if let n = nonces[key] { return n }
        let n = UUID().uuidString   // A-F, 0-9 and "-": inside the door's alphabet
        nonces[key] = n
        order.append(key)
        if order.count > NonceBook.cap { nonces[order.removeFirst()] = nil }
        return n
    }

    mutating func settle(_ key: String) {
        nonces[key] = nil
        order.removeAll { $0 == key }
    }
}

/// Never sends the watch the same sync twice. Reset when the link comes up, so the first answer always goes.
struct SyncGate {
    private(set) var lastSent: Data?

    mutating func shouldSend(_ json: Data) -> Bool {
        let digest = Data(SHA256.hash(data: json))
        guard digest != lastSent else { return false }
        lastSent = digest
        return true
    }

    mutating func reset() { lastSent = nil }
}

/// The watch's credential, in this phone's Keychain only: never a file, a log or UserDefaults.
struct CredentialStore {
    var service = "web4.relay.watch-credential"
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "watch"]
    }

    @discardableResult
    func save(_ value: String) -> Bool {
        delete()
        var q = query
        q[kSecValueData as String] = Data(value.utf8)
        // readable after the first unlock, so the app can sync while the phone is locked; never leaves this device
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    func load() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// The Keychain's accessibility class for the stored item, for the test.
    func accessibility() -> String? {
        var q = query
        q[kSecReturnAttributes as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return (out as? [String: Any])?[kSecAttrAccessible as String] as? String
    }

    func delete() { SecItemDelete(query as CFDictionary) }
}

/// The door client: one POST per call, TLS by the system's trust, no cookie, no cache, no redirect followed.
final class Door: NSObject, URLSessionTaskDelegate {
    static let url = URL(string: "https://api.web4guru.com/v1/rpc")!
    static let timeout: TimeInterval = 20

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = Door.timeout
        c.timeoutIntervalForResource = Door.timeout
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }()

    /// `done` runs on the main queue, with the answer's body (for a refusal's code). Past `deadline` the call is
    /// cancelled and answers `.late`: the server may still have acted on it.
    func call(_ command: String, _ args: [String: AnyHashable], credential: String?, deadline: TimeInterval? = nil,
              done: @escaping (DoorOutcome, Data?) -> Void) {
        var r = URLRequest(url: Door.url)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let credential { r.setValue(credential, forHTTPHeaderField: "X-Machine-Credential") }
        r.httpBody = try? JSONSerialization.data(withJSONObject: ["command": command, "args": args.mapValues { $0.base }] as [String: Any])
        let task = session.dataTask(with: r) { data, response, error in
            // only the deadline below cancels a call (a refused redirect is not a cancel)
            if (error as? URLError)?.code == .cancelled { return done(.late, nil) }
            let http = response as? HTTPURLResponse
            done(DoorOutcome.parse(status: http?.statusCode, retryAfter: http?.value(forHTTPHeaderField: "Retry-After"), body: data), data)
        }
        task.resume()
        if let deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + deadline) {
                if task.state == .running { task.cancel() }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
