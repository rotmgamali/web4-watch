import CryptoKit
import Foundation
import Security

/// Lily's address and this phone's own key (and the `road` between the two), in the keychain group the app and its broadcast extension share.
struct LilyStore {
    struct Pass: Codable, Equatable { var address: String; var key: String }
    var group: String? = LilyStore.sharedGroup
    var account = "pass"

    /// AltStore puts his team in front of every group, so the team is read off an item of our own, never written down.
    static let sharedGroup: String? = {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "web4.team", kSecAttrAccount as String: "team"]
        var add = q
        add[kSecValueData as String] = Data([1])
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let made = SecItemAdd(add as CFDictionary, nil)
        guard made == errSecSuccess || made == errSecDuplicateItem else { return nil }
        var ask = q, out: CFTypeRef?
        ask[kSecReturnAttributes as String] = true
        guard SecItemCopyMatching(ask as CFDictionary, &out) == errSecSuccess,
              let has = (out as? [String: Any])?[kSecAttrAccessGroup as String] as? String, let dot = has.firstIndex(of: ".") else { return nil }
        return has[..<dot] + ".com.web4guru.relay.phone"
    }()

    private var query: [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "web4.lily.phone", kSecAttrAccount as String: account]
        if let group { q[kSecAttrAccessGroup as String] = group }
        return q
    }

    @discardableResult func save<T: Encodable>(_ pass: T) -> Bool {
        delete()
        var q = query
        q[kSecValueData as String] = try? JSONEncoder().encode(pass)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    func load() -> Pass? { read(Pass.self) }

    func read<T: Decodable>(_ type: T.Type) -> T? {
        var q = query, out: CFTypeRef?
        q[kSecReturnData as String] = true
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(type, from: d)
    }

    func delete() { SecItemDelete(query as CFDictionary) }

    /// What he typed as Lily's web address, or nil. Only https: the key travels with every call.
    static func address(_ typed: String) -> String? {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let u = URLComponents(string: t.contains("://") ? t : "https://" + t), u.scheme == "https", u.user == nil,
              let host = u.host, host.contains("."), !host.contains(" ") else { return nil }
        return "https://" + host + (u.port.map { ":\($0)" } ?? "")
    }
}

/// The introduction: Lily's server passes the glasses' offer to the phone and the answer back. And the far road's socket, for `FarPeer`.
class LilyLine: NSObject, URLSessionTaskDelegate {
    struct Offer: Equatable { var id: String; var sdp: String; var pub: String? }   // pub: the glasses' key, for the far road
    enum Heard: Equatable { case offer(Offer), nothing, forgotten, unreached }
    private let address: String, key: String?
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 40   // Lily answers a wait within 20 s
        c.httpCookieAcceptPolicy = .never
        c.httpShouldSetCookies = false
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    init(address: String, key: String?) { self.address = address; self.key = key }

    func post(_ path: String, _ body: [String: String], done: @escaping (Int?, [String: Any]) -> Void) {
        guard let url = URL(string: address + path) else { return done(nil, [:]) }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key { r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        session.dataTask(with: r) { data, response, _ in
            done((response as? HTTPURLResponse)?.statusCode, data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:])
        }.resume()
    }

    static func heard(_ status: Int?, _ json: [String: Any]) -> Heard {
        if status == 401 { return .forgotten }
        guard status == 200 else { return .unreached }
        guard let id = json["id"] as? String, let sdp = json["sdp"] as? String else { return .nothing }
        if sdp == "far", let pub = json["pub"] as? String, let raw = Data(base64Encoded: pub), (try? P256.KeyAgreement.PublicKey(x963Representation: raw)) != nil {
            return .offer(Offer(id: id, sdp: sdp, pub: pub))
        }
        return sdp.hasPrefix("v=0") ? .offer(Offer(id: id, sdp: sdp)) : .nothing
    }

    /// The phone's end of the far road, at the same address with the same key (and no redirect, below). Not yet started. Only https, as wss.
    func road(_ id: String) -> URLSessionWebSocketTask? {
        address.hasPrefix("https://") ? socket("wss" + address.dropFirst(5), id) : nil
    }

    /// Apart from `road` for the tests, whose doors on loopback have no lock.
    final func socket(_ base: String, _ id: String) -> URLSessionWebSocketTask? {
        guard var u = URLComponents(string: base + "/phone/road") else { return nil }
        u.queryItems = [URLQueryItem(name: "id", value: id)]
        guard let url = u.url else { return nil }
        var r = URLRequest(url: url)
        if let key { r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        return session.webSocketTask(with: r)
    }

    func close() { session.invalidateAndCancel() }

    // the key never follows a redirect
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
