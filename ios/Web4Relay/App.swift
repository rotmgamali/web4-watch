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
                    if let note = relay.linkNote { Text(note).font(.footnote) }
                    Button(relay.link.pairButton) { relay.pair() }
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
                LiveTalkSection(relay: relay)
                PhoneControlSection(controls: relay.controls)
                PhoneScreenSection()
                Section("Why talks ended") {
                    if relay.talkEnds.list.isEmpty { Text("No talk has ended yet") }
                    ForEach(Array(relay.talkEnds.list.enumerated()), id: \.offset) { _, end in
                        LabeledContent(end.at.formatted(date: .abbreviated, time: .standard)) { Text(end.cause) }
                    }
                }
                if !relay.talkEnds.watchLog.isEmpty {
                    Section("Why talks ended, as the watch saw it") {
                        ForEach(Array(relay.talkEnds.watchLog.enumerated()), id: \.offset) { _, end in
                            LabeledContent(end.at?.formatted(date: .abbreviated, time: .standard) ?? "Watch clock not set") {
                                Text(end.words(phoneWords: Relay.talkWords))
                            }
                        }
                    }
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

/// Live talk: a double press on the watch streams its microphone here; the phone makes words and sends each phrase on.
struct LiveTalkSection: View {
    @ObservedObject var relay: Relay

    var body: some View {
        let t = relay.talk
        Section {
            Toggle("Live talk from the watch", isOn: $relay.talkAllowed)
                .onChange(of: relay.talkAllowed) { _, on in
                    if on { SFSpeechRecognizer.requestAuthorization { _ in } }
                }
            LabeledContent("Now", value: t.on ? "Listening" : "Off")
            Text(t.words.isEmpty ? "…" : t.words)
            LabeledContent("Heard by your phone", value: "\(t.heard)")
            LabeledContent("Sent to Web4", value: "\(t.sent)")
            LabeledContent("Taken by your team", value: "\(t.taken)")
            if t.waiting > 0 { LabeledContent("Waiting on the phone", value: "\(t.waiting)") }
            if t.dropped > 0 { LabeledContent("Not delivered", value: "\(t.dropped)") }
            LabeledContent("Sound from the watch", value: "\(t.fps) a second, \(t.lost) lost")
            LabeledContent("How words go", value: t.road)
            if let note = t.note { Text(note).font(.footnote) }
            LabeledContent("Last stop", value: t.lastStop)
        } header: {
            Text("Live talk")
        } footer: {
            Text("Double press the watch to start and again to stop. Your words are made on this phone; the sound is never saved and never leaves it.")
        }
        .onAppear {
            // ask once, while the app is open: iOS cannot ask with the phone in a pocket
            if relay.talkAllowed, SFSpeechRecognizer.authorizationStatus() == .notDetermined { SFSpeechRecognizer.requestAuthorization { _ in } }
        }
    }
}

/// Phone control: his hand and voice, from his glasses, drive this phone with the watch as its keyboard and pointer.
struct PhoneControlSection: View {
    @ObservedObject var controls: ControlHost

    var body: some View {
        Section {
            Toggle("Phone control from Lily", isOn: $controls.lilyOn)
            LabeledContent("Now", value: controls.on ? controls.mode.rawValue.uppercased() : "Off")
            if let why = controls.why, why != .off { Text(ControlHost.words(why)).font(.footnote) }
            if !controls.note.isEmpty { Text(controls.note).font(.footnote) }
            if controls.why == .key || controls.why == .other, !controls.asking {
                Text("First on your watch: open the screen named Watch, go to the bottom and press Allow a phone. Then press here within two minutes.").font(.footnote)
                Button("Allow phone control") { controls.allow() }
            }
            if let n = controls.number { Text("\(n.prefix(3)) \(n.suffix(3))").font(.largeTitle.monospacedDigit()) }
            if let k = controls.keyNote { Text(k).font(.footnote) }
            if controls.hasKey { Button("Take back the permission", role: .destructive) { controls.forget() } }
        } header: {
            Text("Phone control")
        } footer: {
            Text("Off until you turn it on. You allow it once, on your watch, by comparing six digits. If your watch shows a number and this app does not, press No on the watch. A press goes only from your own fresh pinch: nothing older than a second reaches the watch, and no spoken word sends, pays or approves.")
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
