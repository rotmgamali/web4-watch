import AVFoundation
import Foundation
import UIKit
// API sources, all read at meta/meta-wearables-dat-ios tag 1.2.0 unless marked:
//   Wearables.configure/shared, createSession, AutoDeviceSelector, DeviceSession start/stop/state/
//   statePublisher/errorPublisher, registrationState(Stream), startRegistration, handleUrl,
//   check/requestPermission(.microphone), openDATGlassesAppUpdate: MWDATCore.swiftinterface;
//   usage pattern: main plugins/mwdat-ios/skills/session-lifecycle, permissions-registration, getting-started.
//   addInputs, Inputs.events/statePublisher/errorPublisher, InputEvent and its cases, timestampMs, source:
//   MWDATInputs.swiftinterface; usage: main skills/inputs/SKILL.md.
//   addSpeech, Speech.start/stop/transcriptionPublisher/statePublisher/errorPublisher, TranscriptionResult:
//   MWDATSpeech.swiftinterface; usage: main skills/speech/SKILL.md.
import MWDATCore
import MWDATInputs
import MWDATSpeech

/// Band Probe: logs every Inputs event and Speech result, with the app in front, behind another app,
/// and with the phone locked. No network of its own, no account, nothing sent anywhere.
@MainActor
final class Probe: ObservableObject {
    struct Row: Identifiable { let id: Int; let text: String }

    @Published var rows: [Row] = []                 // newest first, the last 300
    @Published var counts: [String: Int] = [:]      // "front", "other app", "locked", "speech"
    @Published var status = "Not started"
    @Published var registration = "unknown"
    @Published var running = false
    @Published var needsGlassesUpdate = false
    @Published var speechOn = false
    @Published var keepAlive = false { didSet { if keepAlive != oldValue { setKeepAlive(keepAlive) } } }
    let fileURL: URL

    private var seq = 0
    private var floor = DelayFloor()
    private var delays: [String: [Int64]] = [:]
    private var session: DeviceSession?
    private var inputs: Inputs?
    private var speech: Speech?
    private var inputsTask: Task<Void, Never>?
    private var sessionTokens: [any AnyListenerToken] = []
    private var speechStartedAt = Date.distantPast
    private var locked = false
    private var logFile: FileHandle?
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        fileURL = docs.appendingPathComponent("band-probe-\(stamp).jsonl")
        // readable after the first unlock, so lines are still written while the phone is locked
        FileManager.default.createFile(atPath: fileURL.path, contents: nil,
                                       attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        logFile = try? FileHandle(forWritingTo: fileURL)
        locked = !UIApplication.shared.isProtectedDataAvailable
        mark("launch, iOS \(UIDevice.current.systemVersion)")
        do { try Wearables.configure() } catch { mark("toolkit configure failed: \(error)") }
        watchApp()
        Task { for await st in Wearables.shared.registrationStateStream() { registration = "\(st)" } }
    }

    // MARK: buttons

    func register() {
        Task {
            do { try await Wearables.shared.startRegistration() } catch { mark("register: \(error)") }
        }
    }

    func handle(url: URL) {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true else { return }
        Task {
            do { _ = try await Wearables.shared.handleUrl(url) } catch { mark("Meta AI callback: \(error)") }
        }
    }

    func start() { running = true; mark("start pressed"); startSession() }

    func stop() {
        running = false
        mark("stop pressed")
        session?.stop()
    }

    func updateGlassesApp() {
        Task {
            do { try await Wearables.shared.openDATGlassesAppUpdate() } catch { mark("glasses update: \(error)") }
        }
    }

    func setSpeech(_ on: Bool) {
        speechOn = on
        if on { Task { await enableSpeech() } } else { speech?.stop(); mark("speech off") }
    }

    // MARK: the session

    private func startSession() {
        guard running, session == nil else { return }
        guard Wearables.shared.registrationState == .registered else {
            status = "Not registered: tap Register first"
            mark(status)
            running = false
            return
        }
        do {
            let s = try Wearables.shared.createSession(deviceSelector: AutoDeviceSelector(wearables: Wearables.shared))
            session = s
            // listeners before start() so no transition is missed (skills/session-lifecycle)
            sessionTokens.append(s.statePublisher.listen { st in Task { @MainActor in self.sessionState(st) } })
            sessionTokens.append(s.errorPublisher.listen { e in Task { @MainActor in self.sessionError(e) } })
            try s.start()
            status = "Starting"
        } catch {
            mark("session start failed: \(error)")
            if (error as? DeviceSessionError) == .datAppOnTheGlassesUpdateRequired { needsGlassesUpdate = true }
            tearDown()
            retryLater()
        }
    }

    private func sessionState(_ st: DeviceSessionState) {
        mark("session \(st)")
        status = "Session \(st)"
        switch st {
        case .started:
            if inputs == nil, let s = session { attachInputs(s) }
            if speechOn, let s = session { attachSpeech(s) }
        case .stopped:
            tearDown()
            retryLater()   // a stopped session is terminal: a new one is made (skills/session-lifecycle)
        default:
            break          // paused: wait for the glasses to resume, never restart
        }
    }

    private func sessionError(_ e: DeviceSessionError) {
        mark("session error: \(e)")
        if e == .datAppOnTheGlassesUpdateRequired { needsGlassesUpdate = true }
    }

    private func tearDown() {
        inputsTask?.cancel()
        inputsTask = nil
        let old = sessionTokens
        sessionTokens = []
        Task { for t in old { await t.cancel() } }
        inputs = nil
        speech = nil
        session = nil
    }

    private func retryLater() {
        guard running else { status = "Stopped"; return }
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            startSession()
        }
    }

    // MARK: Inputs

    private func attachInputs(_ s: DeviceSession) {
        do {
            guard let i = try s.addInputs() else { mark("addInputs returned nothing (session not started?)"); return }
            inputs = i
            sessionTokens.append(i.statePublisher.listen { st in Task { @MainActor in self.mark("inputs \(st)") } })
            sessionTokens.append(i.errorPublisher.listen { e in Task { @MainActor in self.mark("inputs error: \(e)") } })
            let events = i.events
            inputsTask = Task.detached { [weak self] in
                for await e in events {
                    let now = phoneMonoMs()   // stamped before any hop to the main thread
                    await self?.got(e, at: now)
                }
            }
        } catch {
            mark("addInputs failed: \(error)")
        }
    }

    private func got(_ e: InputEvent, at now: Int64) {
        let raw = now - e.timestampMs
        let d = floor.delay(raw: raw)
        let ph = phase()
        let kind = Self.describe(e)
        counts[ph, default: 0] += 1
        delays[ph, default: []].append(d)
        write(["kind": kind, "source": "\(e.source)", "glassesMs": e.timestampMs, "phoneMs": now,
               "rawMs": raw, "delayMs": d, "phase": ph, "app": appState()])
        show("\(ph): \(kind)  +\(d) ms")
    }

    nonisolated static func describe(_ e: InputEvent) -> String {
        switch e {
        case .nav(let d, _, _): return "nav.\(d)"
        case .select: return "select"
        case .back: return "back"
        case .button(let b, _, _): return "button.\(b)"
        case .capture(let p, _, _): return "capture.\(p)"
        case .drag(let a, let x, let y, let dx, let dy, _, _): return "drag.\(a) x=\(x) y=\(y) dx=\(dx) dy=\(dy)"
        }
    }

    // MARK: Speech

    private func enableSpeech() async {
        do {
            // check silently first; ask only after his tap (skills/speech/SKILL.md)
            if try await Wearables.shared.checkPermissionStatus(.microphone) != .granted {
                let r = try await Wearables.shared.requestPermission(.microphone)
                guard r == .granted else { mark("microphone: \(r)"); speechOn = false; return }
            }
        } catch {
            mark("microphone permission: \(error)")
            speechOn = false
            return
        }
        mark("speech on")
        if let s = session, s.state == .started { attachSpeech(s) }
    }

    private func attachSpeech(_ s: DeviceSession) {
        if speech == nil {
            do {
                guard let sp = try s.addSpeech() else { mark("addSpeech returned nothing"); return }
                speech = sp
                sessionTokens.append(sp.transcriptionPublisher.listen { r in
                    let now = phoneMonoMs()
                    Task { @MainActor in self.heard(r, at: now) }
                })
                sessionTokens.append(sp.statePublisher.listen { st in Task { @MainActor in self.speechState(st) } })
                sessionTokens.append(sp.errorPublisher.listen { e in Task { @MainActor in self.mark("speech error: \(e)") } })
            } catch {
                mark("addSpeech failed: \(error)")
                return
            }
        }
        speechStartedAt = Date()
        speech?.start()
    }

    private func speechState(_ st: SpeechState) {
        mark("speech \(st)")
        // Speech "can stop after inactivity" (Meta, docs/develop/dat/speech): start again, at most every 5 s
        if st == .stopped, speechOn, Date().timeIntervalSince(speechStartedAt) > 5, let s = session, s.state == .started {
            attachSpeech(s)
        }
    }

    private func heard(_ r: TranscriptionResult, at now: Int64) {
        let ph = phase()
        if r.isFinal { counts["speech", default: 0] += 1 }
        write(["kind": "speech", "final": r.isFinal, "confidence": r.confidence, "text": r.text,
               "phoneMs": now, "phase": ph, "app": appState()])
        if r.isFinal { show("\(ph): said \"\(r.text)\"") }
    }

    // MARK: keep-alive (Apple's audio background mode, off by default so the plain Bluetooth result is clean)

    private func setKeepAlive(_ on: Bool) {
        do {
            if on {
                let a = AVAudioSession.sharedInstance()
                try a.setCategory(.playback, options: [.mixWithOthers])   // never silences his game
                try a.setActive(true)
                let fmt = engine.mainMixerNode.outputFormat(forBus: 0)
                if player.engine == nil {
                    engine.attach(player)
                    engine.connect(player, to: engine.mainMixerNode, format: fmt)
                }
                guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(fmt.sampleRate)),
                      let ch = buf.floatChannelData else { throw NSError(domain: "BandProbe", code: 1) }
                buf.frameLength = buf.frameCapacity
                for c in 0..<Int(fmt.channelCount) { ch[c].update(repeating: 0, count: Int(buf.frameLength)) }
                try engine.start()
                player.scheduleBuffer(buf, at: nil, options: .loops)
                player.play()
            } else {
                player.stop()
                engine.stop()
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
            mark("keep-alive \(on ? "on" : "off")")
        } catch {
            mark("keep-alive failed: \(error)")
            keepAlive = false
        }
    }

    // MARK: where the app is

    /// front = app on screen; other app = behind another app, phone unlocked; locked = protected data
    /// gone (needs a passcode; iOS takes it away about 10 s after the lock with Face ID).
    private func phase() -> String {
        if locked { return "locked" }
        return UIApplication.shared.applicationState == .active ? "front" : "other app"
    }

    private func appState() -> String {
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    private func watchApp() {
        let nc = NotificationCenter.default
        let named: [(Notification.Name, String)] = [
            (UIApplication.didBecomeActiveNotification, "app active"),
            (UIApplication.willResignActiveNotification, "app resigning"),
            (UIApplication.didEnterBackgroundNotification, "app in background"),
            (UIApplication.willEnterForegroundNotification, "app coming to front"),
            (UIApplication.protectedDataWillBecomeUnavailableNotification, "phone locked"),
            (UIApplication.protectedDataDidBecomeAvailableNotification, "phone unlocked"),
            (AVAudioSession.interruptionNotification, "audio interrupted"),
        ]
        for (name, note) in named {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    if name == UIApplication.protectedDataWillBecomeUnavailableNotification { self.locked = true }
                    if name == UIApplication.protectedDataDidBecomeAvailableNotification { self.locked = false }
                    self.mark(note)
                }
            }
        }
    }

    // MARK: the log

    func median(_ ph: String) -> String {
        guard let d = delays[ph], !d.isEmpty else { return "-" }
        return "\(d.sorted()[d.count / 2]) ms"
    }

    private func mark(_ note: String) {
        write(["kind": "mark", "note": note, "phoneMs": phoneMonoMs(), "app": appState()])
        show("· \(note)")
    }

    private func write(_ fields: [String: Any]) {
        seq += 1
        var f = fields
        f["seq"] = seq
        f["t"] = ISO8601DateFormatter.withMs.string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: f, options: [.sortedKeys]) else { return }
        do { try logFile?.write(contentsOf: data + Data([0x0A])) } catch { show("log write failed: \(error)") }
    }

    private func show(_ text: String) {
        rows.insert(Row(id: seq, text: text), at: 0)
        if rows.count > 300 { rows.removeLast(rows.count - 300) }
    }
}

extension ISO8601DateFormatter {
    static let withMs: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
