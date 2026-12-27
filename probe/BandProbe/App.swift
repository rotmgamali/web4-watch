import SwiftUI

@main
struct BandProbeApp: App {
    @StateObject private var probe = Probe()

    var body: some Scene {
        WindowGroup {
            ProbeView(probe: probe)
                .onOpenURL { probe.handle(url: $0) }   // Meta AI calls back here (skills/getting-started, step 4)
        }
    }
}

struct ProbeView: View {
    @ObservedObject var probe: Probe

    var body: some View {
        NavigationStack {
            List {
                Section("Status") {
                    LabeledContent("Registration", value: probe.registration)
                    LabeledContent("Session", value: probe.status)
                }
                Section {
                    Button("Register with Meta AI") { probe.register() }
                    if probe.running {
                        Button("Stop", role: .destructive) { probe.stop() }
                    } else {
                        Button("Start") { probe.start() }
                    }
                    Toggle("Speech (glasses turn words into text)",
                           isOn: Binding(get: { probe.speechOn }, set: { probe.setSpeech($0) }))
                    Toggle("Silent-audio keep-alive", isOn: $probe.keepAlive)
                    ShareLink("Export log", item: probe.fileURL)
                    if probe.needsGlassesUpdate {
                        Button("Update the toolkit app on the glasses") { probe.updateGlassesApp() }
                    }
                }
                Section("Gestures counted (median delay above the fastest)") {
                    ForEach(["front", "inactive", "other app", "locked"], id: \.self) { ph in
                        LabeledContent(ph, value: "\(probe.counts[ph] ?? 0)  ·  \(probe.median(ph))")
                    }
                    LabeledContent("speech (final)", value: "\(probe.counts["speech"] ?? 0)")
                }
                Section("Log, newest first") {
                    ForEach(probe.rows) { Text($0.text).font(.caption.monospaced()) }
                }
            }
            .navigationTitle("Band Probe")
        }
    }
}
