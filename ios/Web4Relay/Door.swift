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
    case broken                                     // Web4 answered but not readably: counted as unreached (FIX2 S-c)
    case late                                       // no answer by the caller's deadline; the call may still land
    case held                                       // never made: a pause began while it waited for room in the 60

    /// A 501 on a watch door: the business is not on the watch's switch (or nobody is). The pairing is kept.
    static let offLine = "Web4 has not turned the watch on for this account yet"
    /// `.broken` on the phone's screen only; the watch is told "not reached" as before.
    static let brokenLine = "Web4 answered with an error"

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
        // a server's 5xx is Web4 answering badly; a 200 page that is not JSON may be a hotel's Wi-Fi: not reached (FIX2 S-c)
        guard let ok = json?["ok"] as? Bool else { return (500..<600).contains(status) ? .broken : .unreached }
        if !ok { return message.map { .refused($0) } ?? .broken }
        guard status == 200, let result = json?["result"] as? [String: Any], result["ok"] as? Bool != false,
              let bytes = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return .broken }
        return .ok(bytes)
    }

    /// The ACK the watch gets for this outcome, and the plain line it shows beside it.
    var ack: (code: UInt8, line: String?) {
        switch self {
        case .ok: return (0, nil)
        case .refused(let m), .busy(_, let m): return (1, m)
        case .unpaired: return (1, "Unpaired. Pair Web4 Relay with your account on your phone.")
        case .switchedOff: return (1, DoorOutcome.offLine)
        case .unreached, .held, .broken: return (2, nil)
        case .late: return (2, "Web4 did not answer in time. It may still have gone through.")
        }
    }
}

/// The buttons of one card from the last sync: which choices a kind 1 ACT may carry.
struct CardButtons: Equatable {
    var yes: String?
    var no: String?
    var options: [String] = []
    var phone = false   // `answer` is not "here": the watch draws only "Open on phone" (the door judges; so does the watch)

    static func from(syncResult: Data) -> [String: CardButtons] {
        let result = (try? JSONSerialization.jsonObject(with: syncResult)) as? [String: Any]
        var out: [String: CardButtons] = [:]
        for c in result?["cards"] as? [[String: Any]] ?? [] {
            guard let h = c["handle"] as? String else { continue }
            out[h] = CardButtons(yes: c["yes"] as? String, no: c["no"] as? String, options: c["options"] as? [String] ?? [],
                                 phone: c["answer"] as? String != "here")
        }
        return out
    }
}

/// The prompt menu in the last SYNC the watch was sent (what it drew), with the door's version of that menu.
/// `version` nil: the door names none (`promptsVersion` absent), so none is sent back.
struct PromptMenu: Equatable {
    var texts: [String] = []
    var version: String?

    static func from(syncResult: Data) -> PromptMenu {
        let result = (try? JSONSerialization.jsonObject(with: syncResult)) as? [String: Any]
        let prompts = result?["prompts"] as? [[String: Any]] ?? []
        return PromptMenu(texts: prompts.map { $0["text"] as? String ?? "" }, version: result?["promptsVersion"] as? String)
    }
}

/// What the phone does for one action from the watch.
enum DoorStep: Equatable {
    case door(command: String, args: [String: AnyHashable], nonceKey: String?)
    case notify(handle: String)   // put the card on the phone: a local notification, no door
    case refuse(String)           // the phone cannot carry it; the line says why

    static let notOnCard = "That choice is not on this card."
    static let gone = "That card is no longer waiting."
    /// A press while the phone holds no credential: it has no cards and cannot sync (FIX2 S-b).
    static let pairFirst = "Pair your account in the app first."
    /// A press on a card the phone has not seen, before its first sync since launch (iOS may have woken the app for this
    /// very press): sync first, then look again (FIX1 S6).
    static func syncFirst(_ a: WatchAction, cards: [String: CardButtons], synced: Bool) -> Bool {
        a.kind == 1 && cards[a.id] == nil && !synced
    }
    static let onPhone = "Answer this on your phone."
    /// A tap on a menu the door no longer has: the phone syncs again, so the watch draws the new menu.
    static let menuChanged = "That prompt is no longer on the menu. Your watch has the new menu now."
    /// Two prompts with different words that the watch draws alike: the phone cannot tell which he tapped.
    static let lookAlike = "Two prompts look the same on your watch. Say it instead."

    static func step(for a: WatchAction, cards: [String: CardButtons], menu: PromptMenu = PromptMenu(),
                     nonces: inout NonceBook, paired: Bool = true) -> DoorStep {
        switch a.kind {
        case 1:
            guard let card = cards[a.id] else { return .refuse(paired ? gone : pairFirst) }   // answered or cleared since (synced first: Relay)
            guard !card.phone else { return .refuse(onPhone) }
            // the watch sends the CHOICE (PIPE.md v1d): "yes", "no", or the option's number "1" to "3", never the words
            let choice: AnyHashable
            switch a.text {
            case "yes" where card.yes != nil: choice = "yes"
            case "no" where card.no != nil: choice = "no"
            default:
                guard ["1", "2", "3"].contains(a.text), let i = Int(a.text), i <= card.options.count else { return .refuse(notOnCard) }
                choice = i
            }
            return .door(command: "watch_card_answer", args: ["cardHandle": a.id, "choice": choice], nonceKey: nil)
        case 2:
            return a.id.isEmpty ? .refuse("That card is not on your account.") : .notify(handle: a.id)
        case 3:
            // The watch sends the prompt's words as it drew them (folded, cut to its 300 bytes). The door gets only the
            // prompt's place on that menu and the menu's version, never words: a changed menu is refused, not re-pointed.
            let hits = menu.texts.indices.filter { !menu.texts[$0].isEmpty && watchASCII(menu.texts[$0], cap: 300) == a.text }
            guard let i = hits.first else { return .refuse(menuChanged) }
            // the fold makes "€" and "£" (an accent, an emoji) the same "?": never send another entry's words.
            // Exact duplicates send the same words, so the first is fine.
            guard Set(hits.map { menu.texts[$0] }).count == 1 else { return .refuse(lookAlike) }
            let key = "3|\(menu.version ?? "")|\(i)"
            var args: [String: AnyHashable] = ["fromMenu": i, "nonce": nonces.nonce(for: key)]
            if let v = menu.version { args["promptsVersion"] = v }
            return .door(command: "watch_say", args: args, nonceKey: key)
        case 7:
            let key = "\(a.kind)|\(a.id)|\(a.text)"
            var args: [String: AnyHashable] = ["text": a.text, "nonce": nonces.nonce(for: key)]
            if !a.id.isEmpty { args["cardHandle"] = a.id }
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

/// The same fold as the watch's web4Ascii (curly quotes, dashes, odd spaces to plain; other non-ASCII to "?"), and its
/// cut: at most `cap` bytes, stopping at the first replacement that does not fit whole.
func watchASCII(_ s: String, cap: Int = .max) -> String {
    var out = ""
    var n = 0
    for u in s.unicodeScalars {
        let rep: String
        switch u.value {
        case 0x2018, 0x2019, 0x201A, 0x2032: rep = "'"
        case 0x201C, 0x201D, 0x201E, 0x2033: rep = "\""
        case 0x2010...0x2015, 0x2212: rep = "-"
        case 0x2026: rep = "..."
        case 0xA0, 0x2000...0x200A, 0x202F: rep = " "
        case 0x200B, 0x200D, 0xFE0F: rep = ""
        case 0x0A: rep = "\n"
        case 0..<0x20, 0x7F: rep = " "
        case 0..<0x80: rep = String(u)
        default: rep = "?"
        }
        guard n + rep.utf8.count <= cap else { break }
        n += rep.utf8.count
        out += rep
    }
    return out
}

/// The longest head of `s` within `max` UTF-16 units (the door counts JavaScript's `.length`), cut on a whole character.
func utf16Prefix(_ s: Substring, _ max: Int) -> Substring {
    var units = 0
    var end = s.startIndex
    for c in s {
        units += c.utf16.count
        guard units <= max else { break }
        end = s.index(after: end)
    }
    return s[..<end]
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

/// When the phone may call the watch's doors again, and the line a press gets until then.
struct DoorPause {
    static let firstOff: TimeInterval = 600, mostOff: TimeInterval = 3600
    private(set) var busyUntil = Date.distantPast   // a 429's Retry-After
    private(set) var offUntil = Date.distantPast    // a 501: the watch not switched on for this account
    private var busyLine = ""
    private var offWait = DoorPause.firstOff
    var until: Date { max(busyUntil, offUntil) }
    var line: String { offUntil > busyUntil ? DoorOutcome.offLine : busyLine }

    func open(at t: Date) -> Bool { t >= until }
    func off(at t: Date) -> Bool { t < offUntil }

    /// He opened the app, or paired again: Web4 may have turned the watch on. Clears the 501's wait (not its doubling,
    /// so another 501 waits longer still) and never a 429's.
    mutating func tryNow() { offUntil = .distantPast }

    /// Notes one door answer. A 429 waits its Retry-After. A 501 (the watch not switched on for this account) stops every
    /// call for 10 minutes, doubling to an hour while it lasts; an ok starts over. True only for a 401: forget the credential.
    mutating func note(_ outcome: DoorOutcome, at t: Date) -> Bool {
        switch outcome {
        case .ok:
            offWait = DoorPause.firstOff
        case .busy(let wait, let m):
            busyUntil = max(busyUntil, t.addingTimeInterval(wait))
            busyLine = m
        case .switchedOff:
            offUntil = max(offUntil, t.addingTimeInterval(offWait))
            offWait = min(offWait * 2, DoorPause.mostOff)
        case .unpaired:
            return true
        default:
            break
        }
        return false
    }
}

/// The dispatcher allows a watch 60 calls a minute; the phone keeps a margin of 2 for network jitter at the door. Calls
/// the phone makes by itself (sync, talk) use at most 48 of any 60 s, so his presses always find room; a press past 58
/// is not made.
struct CallBudget {
    static let perMinute = 58, background = 48
    /// A press with no room: answered on the phone, a refusal (never `.busy`), so it pauses no other call.
    static let full = DoorOutcome.refused("The watch has used its calls for this minute. Try again soon.")
    private var stamps: [Date] = []

    /// nil: the call goes now and is counted. Else the seconds until it may.
    mutating func take(at t: Date, pressed: Bool) -> TimeInterval? {
        stamps.removeAll { t.timeIntervalSince($0) >= 60 }
        let limit = pressed ? CallBudget.perMinute : CallBudget.background
        guard stamps.count >= limit else { stamps.append(t); return nil }
        return max(0.05, 60 - t.timeIntervalSince(stamps[stamps.count - limit]))
    }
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
