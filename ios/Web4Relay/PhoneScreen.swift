import ReplayKit
import SwiftUI

/// Connecting this phone to Lily (once), and the button that starts sharing its screen with the glasses.
final class PhoneScreen: ObservableObject {
    @Published private(set) var pass = LilyStore().load()
    @Published private(set) var number: String?
    @Published private(set) var note: String?
    private var line: LilyLine?

    /// AltStore names the extension after its own name for the app; and it offers to take the extension out.
    static let sharer = Bundle.main.bundleIdentifier.map { $0 + ".screen" }
    static let present = Bundle.main.builtInPlugInsURL.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Web4Screen.appex").path) } ?? false

    func connect(_ typed: String) {
        guard let address = LilyStore.address(typed) else { note = "Type Lily's web address, as on your glasses."; return }
        PhoneScreen.askForLocalNetwork()   // iOS asks him now, with the app open: the extension can never ask
        note = "Asking Lily..."
        let l = LilyLine(address: address, key: nil)
        line = l
        l.post("/phone/ask", [:]) { [weak self] status, json in
            DispatchQueue.main.async {
                guard let self, self.line === l else { return }
                guard status == 200, let id = json["id"] as? String, let n = json["number"] as? String else {
                    self.note = json["error"] as? String ?? "Lily did not answer at that address."
                    return
                }
                self.number = n
                self.note = "Tell the pen this number."
                self.claim(l, id: id, address: address)
            }
        }
    }

    private func claim(_ l: LilyLine, id: String, address: String) {
        l.post("/phone/claim", ["id": id]) { [weak self] status, json in
            DispatchQueue.main.async {
                guard let self, self.line === l else { return }
                if status == 200, let key = json["key"] as? String {
                    self.number = nil
                    let p = LilyStore.Pass(address: address, key: key)
                    guard LilyStore.sharedGroup != nil, LilyStore().save(p) else {
                        self.note = "This install cannot share the key with its screen part. Tell the pen."
                        return
                    }
                    self.pass = p
                    self.note = nil
                } else if status == 403 {
                    self.number = nil
                    self.note = "That number has run out. Press Connect again."
                } else {   // waiting for the pen, or the network hiccuped
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if self.line === l { self.claim(l, id: id, address: address) } }
                }
            }
        }
    }

    func forget() { line = nil; number = nil; note = nil; LilyStore().delete(); pass = nil }

    /// Apple's way (TN3179): a UDP socket connected to a made-up neighbour brings up the question and sends nothing.
    private static func askForLocalNetwork() {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let start = list else { return }
        defer { freeifaddrs(start) }
        for i in sequence(first: start, next: { $0.pointee.ifa_next }) {
            guard i.pointee.ifa_flags & UInt32(IFF_BROADCAST) != 0, let sa = i.pointee.ifa_addr, sa.pointee.sa_family == AF_INET6 else { continue }
            var a = UnsafeRawPointer(sa).loadUnaligned(as: sockaddr_in6.self)
            let linkLocal = withUnsafeBytes(of: a.sin6_addr) { $0[0] == 0xfe && $0[1] & 0xc0 == 0x80 }
            guard linkLocal else { continue }
            withUnsafeMutableBytes(of: &a.sin6_addr) { b in for n in 8..<16 { b[n] = UInt8.random(in: 0...255) } }
            a.sin6_port = UInt16(9).bigEndian
            let s = socket(AF_INET6, SOCK_DGRAM, 0)
            guard s >= 0 else { return }
            _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
            close(s)
        }
    }
}

struct PhoneScreenSection: View {
    @StateObject private var screen = PhoneScreen()
    @State private var address = ""

    var body: some View {
        Section {
            if !PhoneScreen.present {
                Text("This install has no screen part. Install it again and choose Keep App Extensions.")
            } else if let pass = screen.pass {
                LabeledContent("Lily", value: URL(string: pass.address)?.host ?? "Connected")
                HStack {
                    Text("Share my screen")
                    Spacer()
                    BroadcastButton().frame(width: 52, height: 44)
                }
                Button("Disconnect from Lily", role: .destructive) { screen.forget() }
            } else {
                TextField("Lily's web address", text: $address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("Connect") { screen.connect(address) }
                if let n = screen.number { Text("\(n.prefix(3)) \(n.dropFirst(3))").font(.largeTitle.monospacedDigit()) }
            }
            if let note = screen.note { Text(note).font(.footnote) }
        } header: {
            Text("My screen on my glasses")
        } footer: {
            Text("Press the round button, then Start Broadcast. Your glasses then show this phone, straight from it; nothing is saved. It stops when the phone locks.")
        }
    }
}

/// iOS's own button: no app may start a broadcast without it.
struct BroadcastButton: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 52, height: 44))
        v.preferredExtension = PhoneScreen.sharer
        v.showsMicrophoneButton = false
        v.accessibilityLabel = "Share my screen"
        return v
    }
    func updateUIView(_ v: RPSystemBroadcastPickerView, context: Context) {}
}
