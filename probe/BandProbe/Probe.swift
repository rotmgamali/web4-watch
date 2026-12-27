import AVFoundation
import Foundation
import UIKit
// API sources, all read at meta/meta-wearables-dat-ios tag 1.2.0 unless marked:
//   Wearables.configure/shared, createSession, AutoDeviceSelector, DeviceSession start/stop/state/
//   statePublisher/errorPublisher, registrationState(Stream), startRegistration, handleUrl,
//   check/requestPermission(.microphone), openDATGlassesAppUpdate: MWDATCore.swiftinterface;
//   usage pattern: main plugins/mwdat-ios/skills/session-lifecycle, permissions-registration, getting-started.
//   addInputs, removeInputs, Inputs.events/state/statePublisher/errorPublisher, InputsError, InputEvent and its
//   cases, timestampMs, source: MWDATInputs.swiftinterface; usage: main skills/inputs/SKILL.md ("A terminal error
//   ends the event stream but the capability remains attached"; "call session.removeInputs() before adding another").
//   addSpeech, Speech.start/stop/transcriptionPublisher/statePublisher/errorPublisher, TranscriptionResult:
//   MWDATSpeech.swiftinterface; usage: main skills/speech/SKILL.md.
import MWDATCore
import MWDATInputs
import MWDATSpeech

/// Band Probe: logs every Inputs event and Speech result, with the app in front, behind another app,
/// and with the phone locked. No network of its own and no account; our code sends nothing (Meta's toolkit
/// talks to Meta at registration). A heartbeat line every 5 s shows when iOS froze the app.
@MainActor
final class Probe: ObservableObject {
    struct Row: Identifiable { let id: Int; let text: String }

    @Published var rows: [Row] = []                 // newest first, the last 300
    @Published var counts: [String: Int] = [:]      // "front", "inactive", "other app", "locked", "speech"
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
    private var inputsTokens: [any AnyListenerToken] = []
    private var lastInputsError: InputsError?
    private var sessionTokens: [any AnyListenerToken] = []
    private var speechStartedAt = Date.distantPast
    private var heart = Heartbeat()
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
        if logFile == nil { show("LOG FILE COULD NOT BE OPENED: Export will be empty, tell the pen") }
        mark("launch, iOS \(UIDevice.current.systemVersion)")
        do { try Wearables.configure() } catch { mark("toolkit configure failed: \(error)") }
        watchApp()
        watchAudio()
        Task { while true { try? await Task.sleep(for: .seconds(5)); beat() } }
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
        cancelInputs()
        let old = sessionTokens
        sessionTokens = []
        Task { for t in old { await t.cancel() } }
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
            lastInputsError = nil
            inputsTokens = [
                i.statePublisher.listen { st in Task { @MainActor in self.mark("inputs \(st)") } },
                i.errorPublisher.listen { e in Task { @MainActor in self.lastInputsError = e; self.mark("inputs error: \(e)") } },
            ]
            let events = i.events
            inputsTask = Task.detached { [weak self] in
                for await e in events {
                    let now = phoneMonoMs()   // stamped before any hop to the main thread
                    await self?.got(e, at: now)
                }
                if !Task.isCancelled { await self?.inputsEnded() }   // cancelled = our own tear-down
            }
        } catch {
            mark("addInputs failed: \(error)")
        }
    }

    /// The stream ends on a terminal error while Inputs stays attached: remove it and attach it again,
    /// or every later case would read zero until a new session.
    private func inputsEnded() {
        mark("inputs stream ended")
        cancelInputs()
        if let s = session { do { try s.removeInputs() } catch { mark("removeInputs: \(error)") } }
        Task {
            try? await Task.sleep(for: .seconds(3))
            guard running, inputs == nil, let s = session, s.state == .started else { return }
            // permissionDenied is not fixed by trying again (skills/inputs/SKILL.md)
            if lastInputsError == .permissionDenied { mark("not attaching Inputs again: permissionDenied"); return }
            mark("attaching Inputs again")
            attachInputs(s)
        }
    }

    private func cancelInputs() {
        inputsTask?.cancel()
        inputsTask = nil
        let old = inputsTokens
        inputsTokens = []
        Task { for t in old { await t.cancel() } }
        inputs = nil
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
                try playSilence()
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

    private func playSilence() throws {
        let fmt = engine.mainMixerNode.outputFormat(forBus: 0)
        if player.engine == nil { engine.attach(player) }
        engine.connect(player, to: engine.mainMixerNode, format: fmt)   // again after a change: the format may differ
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(fmt.sampleRate)),
              let ch = buf.floatChannelData else { throw NSError(domain: "BandProbe", code: 1) }
        buf.frameLength = buf.frameCapacity
        for c in 0..<Int(fmt.channelCount) { ch[c].update(repeating: 0, count: Int(buf.frameLength)) }
        try engine.start()
        player.scheduleBuffer(buf, at: nil, options: .loops)
        player.play()
    }

    /// A stopped engine is a failed keep-alive by our own fault: start it again and say so in the log.
    /// The switch stays on after a failed restart, so the next heartbeat tries again.
    private func restartKeepAlive(_ why: String) {
        guard keepAlive else { return }
        mark("keep-alive restart: \(why)")
        player.stop()
        engine.stop()
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try playSilence()
            mark("keep-alive on")
        } catch {
            mark("keep-alive restart failed: \(error)")
        }
    }

    private func watchAudio() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
            Task { @MainActor in
                self.mark("audio engine configuration changed")
                self.restartKeepAlive("configuration change")
            }
        }
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { n in
            let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor in
                let ended = raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .ended
                self.mark(ended ? "audio interruption ended" : "audio interrupted")
                if ended { self.restartKeepAlive("interruption ended") }
            }
        }
    }

    // MARK: the heartbeat (not counted): a gap between two beats is the time iOS froze the app

    private func beat() {
        let now = phoneMonoMs()
        let (gap, frozen) = heart.beat(at: now)
        write(["kind": "beat", "phoneMs": now, "gapMs": gap, "frozen": frozen, "phase": phase(), "app": appState(),
               "session": session.map { "\($0.state)" } ?? "none", "inputs": inputs.map { "\($0.state)" } ?? "none",
               "keepAlive": keepAlive ? (engine.isRunning ? "running" : "stopped") : "off"])
        if frozen { show("· frozen \(gap / 1000) s, running again") }
        if keepAlive, !engine.isRunning { restartKeepAlive("engine found stopped") }
    }

    // MARK: where the app is

    /// front = app on screen; inactive = on its way in or out (app switcher, Control Center, lock in progress);
    /// other app = in the background, phone unlocked; locked = protected data gone (needs a passcode; iOS takes it
    /// away about 10 s after the lock with Face ID). Read live at the event, never from a cached flag.
    private func phase() -> String {
        if !UIApplication.shared.isProtectedDataAvailable { return "locked" }
        switch UIApplication.shared.applicationState {
        case .active: return "front"
        case .inactive: return "inactive"
        default: return "other app"
        }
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
        ]
        for (name, note) in named {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in self.mark(note) }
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
