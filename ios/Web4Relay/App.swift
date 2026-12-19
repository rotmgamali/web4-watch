import Speech
import SwiftUI
import UIKit
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        _ = Relay.shared   // made at every launch, including iOS's background relaunch for the watch, so restoration finds it
        return true
    }

    // "Open on phone" from the watch: the notification opens that card in Web4OS.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if let s = response.notification.request.content.userInfo["url"] as? String, let url = URL(string: s),
           url.scheme == "https", url.host == "app.web4guru.com" {
            UIApplication.shared.open(url)
        }
        done()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list])
    }
}

@main
struct Web4RelayApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @ObservedObject private var relay = Relay.shared
    @State private var showTest = false   // the speech test page stays hidden until a long press
    @State private var code = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Watch") {
                    LabeledContent("Link", value: relay.link.rawValue)
                    Button("Pair with the watch") { relay.pair() }
                }
                Section("Account") {
                    LabeledContent("Account", value: relay.account.text)
                    if case .paired = relay.account {
                        Button("Unpair", role: .destructive) { relay.unpairAccount() }
                    } else {
                        TextField("Pairing code", text: $code)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                        Button("Pair with my account") { relay.pairAccount(code: code); code = "" }
                    }
                    if let note = relay.pairingNote { Text(note).font(.footnote) }
                }
                Section {
                    LabeledContent("Last sync", value: relay.lastSync?.formatted(date: .abbreviated, time: .standard) ?? "Never")
                    LabeledContent("Last action", value: relay.lastAction ?? "None")
                    LabeledContent("Last relay", value: relay.lastRelay?.formatted(date: .abbreviated, time: .standard) ?? "Never")
                } footer: {
                    Text("Web4 Relay links your watch to your Web4 account. The watch's pairing is kept only in this phone's Keychain.")
                        .onLongPressGesture(minimumDuration: 2) { showTest.toggle() }
                }
                if showTest {
                    NavigationLink("Speech test") { SpeechTestView(speech: relay.speech) }
                }
            }
            .navigationTitle("Web4 Relay")
        }
    }
}

struct SpeechTestView: View {
    @ObservedObject var speech: SpeechTest

    var body: some View {
        List {
            Section {
                Toggle("Take speech from the watch", isOn: $speech.enabled)
                    .onChange(of: speech.enabled) { _, on in
                        if on { SFSpeechRecognizer.requestAuthorization { _ in } }
                    }
            } footer: {
                Text("Sound is decoded in memory, heard only by Apple's on-device recogniser, never saved, and wiped after each utterance. Only the words go back to the watch.")
            }
            Section("Live words") { Text(speech.live.isEmpty ? "…" : speech.live) }
            Section("Log") { ForEach(Array(speech.log.enumerated()), id: \.offset) { Text($0.element).font(.caption.monospaced()) } }
        }
        .navigationTitle("Speech test")
    }
}
