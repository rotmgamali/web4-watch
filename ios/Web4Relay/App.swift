import Speech
import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = Relay.shared   // made at every launch, including iOS's background relaunch for the watch, so restoration finds it
        return true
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

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Watch", value: relay.link.rawValue)
                    LabeledContent("Last relay", value: relay.lastRelay?.formatted(date: .abbreviated, time: .standard) ?? "Never")
                    Button("Pair") { relay.pair() }
                } footer: {
                    Text("Web4 Relay passes sealed bytes between your watch and Web4. It holds no account and no key.")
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
