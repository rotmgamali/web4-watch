import AVFoundation
import Speech

// Live talk (iPhone relay piece 5, PIPE.md "Target 4"): the watch's sound made into words on this phone, phrase by
// phrase. Hard rule, as for the speech test: the sound is decoded in memory, heard only by Apple's on-device
// recogniser, never written anywhere, and zeroed once the recogniser has finalised past it, or at 60 s whatever happens.

/// IMA-ADPCM, one mono block in the WAV layout: `sample0(2, int16 LE) index(1) 0(1)`, then 4-bit codes, low nibble first.
enum ImaAdpcm {
    static let steps: [Int32] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107,
        118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963,
        1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894,
        6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767]
    static let indexStep = [-1, -1, -1, -1, 2, 4, 6, 8]

    /// nil for a block under 5 bytes or with an index past 88.
    static func decode(_ b: [UInt8]) -> [Int16]? {
        guard b.count >= 5, b[2] <= 88 else { return nil }
        var predictor = Int32(Int16(bitPattern: UInt16(b[0]) | UInt16(b[1]) << 8))
        var index = Int(b[2])
        var out = [Int16(predictor)]
        out.reserveCapacity(1 + 2 * (b.count - 4))
        for byte in b[4...] {
            for code in [byte & 0x0F, byte >> 4] {
                let step = steps[index]
                var diff = step >> 3
                if code & 4 != 0 { diff += step }
                if code & 2 != 0 { diff += step >> 1 }
                if code & 1 != 0 { diff += step >> 2 }
                predictor = min(max(predictor + (code & 8 != 0 ? -diff : diff), -32768), 32767)
                index = min(max(index + indexStep[Int(code & 7)], 0), 88)
                out.append(Int16(predictor))
            }
        }
        return out
    }
}

/// `frames` of silence at 16 kHz, for frames the watch dropped (the recogniser's timing holds).
func silence(_ frames: Int) -> AVAudioPCMBuffer? {
    guard frames > 0, let b = AVAudioPCMBuffer(pcmFormat: OpusDecoder.pcmFormat, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
    memset(b.floatChannelData![0], 0, frames * 4)
    b.frameLength = AVAudioFrameCount(frames)
    return b
}

/// One talk DATA payload (`lost(1)` then the sound) to PCM buffers: the silence for dropped frames, then the frame.
final class TalkSound {
    static let maxSilentFrames = 50
    private let format: UInt8
    private var opus: OpusDecoder?
    private(set) var lost = 0   // frames the watch dropped (its `lost` bytes)
    private(set) var bad = 0    // frames the phone could not read

    init?(format: UInt8) {
        switch format {
        case 1: guard let d = OpusDecoder() else { return nil }; opus = d
        case 2: break
        default: return nil
        }
        self.format = format
    }

    func decode(_ payload: Data) -> [AVAudioPCMBuffer] {
        let p = [UInt8](payload)
        guard let dropped = p.first else { return [] }   // an empty DATA is ignored
        var sound: [AVAudioPCMBuffer] = []
        var length = 0
        if format == 1 {
            var packets: [Data] = []
            var i = 1
            while i < p.count {
                let n = Int(p[i])
                guard n > 0, i + 1 + n <= p.count else { packets = []; break }
                packets.append(Data(p[(i + 1)..<(i + 1 + n)]))
                i += 1 + n
            }
            if packets.count > 3 { packets = [] }   // PIPE.md: 1 to 3 packets; more is unreadable
            sound = packets.compactMap { opus?.decode($0) }
            length = packets.count * 320
        } else if let samples = ImaAdpcm.decode(Array(p.dropFirst())), let b = AVAudioPCMBuffer(pcmFormat: OpusDecoder.pcmFormat, frameCapacity: AVAudioFrameCount(samples.count)) {
            for (n, v) in samples.enumerated() { b.floatChannelData![0][n] = Float(v) / 32768 }
            b.frameLength = AVAudioFrameCount(samples.count)
            sound = [b]
            length = samples.count
        }
        if sound.isEmpty { bad += 1; length = 960 }
        lost += Int(dropped)
        // at most 50 frames (about 3 s) of silence for one frame: a corrupt `lost` byte must not make megabytes
        return [silence(min(Int(dropped), TalkSound.maxSilentFrames) * length)].compactMap { $0 } + (sound.isEmpty ? [silence(960)].compactMap { $0 } : sound)
    }
}

/// A pause in his speech, from the decoded sound's level against the quietest of the last 5 s.
struct PauseMeter {
    static let pause = 0.7
    private var recent: [Float] = []
    private(set) var quiet = 0.0   // seconds of quiet up to now

    mutating func add(_ b: AVAudioPCMBuffer) {
        let n = Int(b.frameLength)
        guard n > 0, let d = b.floatChannelData?[0] else { return }
        var sum: Float = 0
        for i in 0..<n { sum += d[i] * d[i] }
        let rms = (sum / Float(n)).squareRoot()
        recent.append(rms)
        if recent.count > 250 { recent.removeFirst() }
        // shortcut: a fixed band (0.002 to 0.02 RMS) around the noise floor; tune on his watch's microphone if cuts land mid-word
        let threshold = min(max((recent.min() ?? 0) * 4, 0.002), 0.02)
        quiet = rms < threshold ? quiet + Double(n) / 16000 : 0
    }

    mutating func reset() { quiet = 0 }
}

/// How many words at the start of `next` repeat the end of `prev` (at most three): the word doubled at a join.
func doubledAtJoin(_ prev: [String], _ next: [String]) -> Int {
    let norm = { (w: String) in w.lowercased().filter { $0.isLetter || $0.isNumber } }
    let a = prev.suffix(3).map(norm), b = next.map(norm)
    for k in stride(from: min(3, a.count, b.count), through: 1, by: -1) where Array(a.suffix(k)) == Array(b.prefix(k)) {
        return k
    }
    return 0
}

/// Words into phrases of at most `max` UTF-16 units (the door's count), cut on a word (a longer word is cut where it
/// must be, on a whole character).
func phrases(_ words: [String], max: Int = 400) -> [String] {
    var out: [String] = [], cur = ""
    for var w in words {
        if w.utf16.count > max, !cur.isEmpty { out.append(cur); cur = "" }   // keep the order
        while w.utf16.count > max {
            var head = utf16Prefix(w[...], max)
            if head.isEmpty { head = w.prefix(1) }   // one character wider than the bound (not speech): the door refuses it
            out.append(String(head))
            w = String(w[head.endIndex...])
        }
        if cur.isEmpty { cur = w } else if cur.utf16.count + 1 + w.utf16.count <= max { cur += " " + w } else { out.append(cur); cur = w }
    }
    if !cur.isEmpty { out.append(cur) }
    return out
}

/// One talk's recogniser. iOS 26: one SpeechAnalyzer session for the whole talk, each final result a phrase.
/// iOS 17 to 25: on-device SFSpeech requests chained at his pauses (0.7 s) or at 50 s, the last 0.3 s fed to both,
/// the doubled word dropped. Everything on the main queue.
final class LiveTalk {
    static let cutAt = 50.0, overlap = 0.3, keepAtMost: TimeInterval = 60, endWait: TimeInterval = 10
    /// A recogniser that hears this much sound above the pause level and makes no word has gone quiet: stop.
    static let deafAfter = 20.0
    /// The phone's own limit on a talk (the watch and the door cap it at 60 minutes): TALK state 2, why 10.
    static let backstop: TimeInterval = 62 * 60

    var onPartial: ((String) -> Void)?   // the words now forming
    var onPhrase: ((String) -> Void)?    // one final phrase, in order
    var onStop: ((UInt8) -> Void)?       // recognition refused or failed: the TALK why (PIPE.md)
    var isLocked: () -> Bool = { false }
    var now: () -> Date = Date.init
    var readiness: () -> UInt8?

    let chained: Bool
    private let sound: TalkSound
    private let makeSegment: (@escaping (String, Double) -> Void) -> Recognizer

    private struct Held { let buffer: AVAudioPCMBuffer; let segment: Int; let at: Date; let end: Double }
    private var held: [Held] = []
    private struct Segment { let id: Int; let r: Recognizer; let overlap: Bool; var partial = ""; var ended = false; var finalText: String? }
    private var segments: [Segment] = []   // oldest first; the last is the one being fed
    private var nextId = 0
    private var fed = 0.0                  // seconds of sound handed to the recogniser
    private var segmentSound = 0.0
    private var meter = PauseMeter()
    private var tail: (segment: Int, words: [String])?
    private var failures = 0
    private var finishing: (() -> Void)?
    private var stopped = false
    private var started: Date?
    private var loudSinceWords = 0.0       // seconds of sound above the pause level since the last word
    private(set) var frames = 0, fps = 0
    private var framesAtTick = 0

    var dropped: Int { sound.lost + sound.bad }
    var heldBuffers: [AVAudioPCMBuffer] { held.map(\.buffer) }   // for the tests

    init?(format: UInt8, chained: Bool, makeSegment: @escaping (@escaping (String, Double) -> Void) -> Recognizer) {
        guard let sound = TalkSound(format: format) else { return nil }
        self.sound = sound
        self.chained = chained
        self.makeSegment = makeSegment
        readiness = { LiveTalk.speechReadiness(chained: chained) }
    }

    /// The recogniser this phone has.
    static func onDevice(format: UInt8) -> LiveTalk? {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return LiveTalk(format: format, chained: false) { onFinal in
                let a = AnalyzerRecognizer()
                a.installIfMissing = false
                a.onFinal = onFinal
                return a
            }
        }
        #endif
        return LiveTalk(format: format, chained: true) { _ in BufferRecognizer() }
    }

    /// nil when on-device speech can run; else the TALK why: 2 not allowed, 3 no on-device recogniser.
    static func speechReadiness(chained: Bool) -> UInt8? {
        switch SFSpeechRecognizer.authorizationStatus() {
        // not yet asked: "allow speech" on both roads (the app asks when it opens; iOS cannot ask from a pocket)
        case .denied, .restricted, .notDetermined: return 2
        default: break
        }
        guard chained else { return nil }   // iOS 26 reports a missing model when it starts
        guard let r = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), r.supportsOnDeviceRecognition else { return 3 }
        return nil
    }

    /// nil when started; else the TALK why.
    func start() -> UInt8? {
        if let why = readiness() { stopped = true; return why }
        started = now()
        newSegment(overlap: [])
        return nil
    }

    /// One talk DATA payload.
    func frame(_ payload: Data) {
        guard !stopped, finishing == nil else { return }
        frames += 1
        for pcm in sound.decode(payload) { feed(pcm) }
        sweep()
    }

    /// Once a second: frames a second, and the 60 s rule.
    func tick() {
        fps = frames - framesAtTick
        framesAtTick = frames
        sweep()
    }

    /// The talk ended: finish the words still forming, then `done` (after the last phrase), then zero everything.
    func end(_ done: @escaping () -> Void) {
        guard finishing == nil else { return }
        guard !stopped else { return done() }
        finishing = done
        if let i = segments.indices.last {
            segments[i].ended = true
            segments[i].r.finish()
        }
        if finishing != nil, segments.isEmpty { return complete() }
        // a recogniser that never answers must not hold the end
        DispatchQueue.main.asyncAfter(deadline: .now() + LiveTalk.endWait) { [weak self] in self?.complete() }
    }

    /// Drop the talk at once (the phone stopped it): no more phrases, everything zeroed.
    func cancel() {
        stopped = true
        finishing = nil
        segments.forEach { $0.r.cancel() }
        wipeAll()
        segments = []
    }

    /// One decoded buffer to the recogniser (internal, not private, so the tests can feed exact sound).
    func feed(_ pcm: AVAudioPCMBuffer) {
        guard let i = segments.indices.last else { return }
        let secs = Double(pcm.frameLength) / 16000
        fed += secs
        held.append(Held(buffer: pcm, segment: segments[i].id, at: now(), end: fed))
        segments[i].r.append(pcm)
        meter.add(pcm)
        loudSinceWords += meter.quiet == 0 ? secs : 0
        // a recogniser that goes silent with no error (a likely way for "locked" to fail) stops rather than pretend
        if loudSinceWords >= LiveTalk.deafAfter { return stop(isLocked() ? 1 : 8) }
        guard chained else { return }
        segmentSound += secs
        if (!segments[i].partial.isEmpty && meter.quiet >= PauseMeter.pause) || segmentSound >= LiveTalk.cutAt { cut() }
    }

    /// Start the next request before the old one ends; the last 0.3 s of sound goes to both.
    private func cut() {
        guard let old = segments.indices.last else { return }
        var copies: [AVAudioPCMBuffer] = []
        var secs = 0.0
        for h in held.reversed() where h.segment == segments[old].id {
            if secs >= LiveTalk.overlap { break }
            guard let c = AVAudioPCMBuffer(pcmFormat: h.buffer.format, frameCapacity: h.buffer.frameLength) else { continue }
            memcpy(c.floatChannelData![0], h.buffer.floatChannelData![0], Int(h.buffer.frameLength) * 4)
            c.frameLength = h.buffer.frameLength
            copies.insert(c, at: 0)
            secs += Double(c.frameLength) / 16000
        }
        segments[old].ended = true
        let r = segments[old].r
        newSegment(overlap: copies)
        r.finish()
    }

    private func newSegment(overlap: [AVAudioPCMBuffer]) {
        nextId += 1
        let id = nextId
        let r = makeSegment { [weak self] text, end in self?.finalPiece(text, through: end) }
        segments.append(Segment(id: id, r: r, overlap: !overlap.isEmpty))
        segmentSound = overlap.reduce(0) { $0 + Double($1.frameLength) / 16000 }
        meter.reset()
        r.start(onWords: { [weak self] in self?.words(id, $0) },
                onDone: { [weak self] in self?.done(id, $0) },
                onFailed: { [weak self] in self?.failed(id, $0) })
        for c in overlap {
            held.append(Held(buffer: c, segment: id, at: now(), end: fed))
            r.append(c)
        }
    }

    private func index(_ id: Int) -> Int? { segments.firstIndex { $0.id == id } }

    private func words(_ id: Int, _ text: String) {
        guard let i = index(id) else { return }
        segments[i].partial = text
        if !text.isEmpty { loudSinceWords = 0 }
        if i == segments.count - 1, finishing == nil { onPartial?(text) }
    }

    private func done(_ id: Int, _ text: String) {
        guard let i = index(id) else { return }
        // the whole talk's session finished (its phrases came as final pieces); unasked, it is a failure
        if !chained { return finishing != nil ? complete() : stop(8) }
        segments[i].finalText = text
        if !segments[i].ended {   // the request ended by itself: the next one takes the sound from here
            segments[i].ended = true
            if finishing == nil { newSegment(overlap: []) }
        }
        flush()
    }

    private func failed(_ id: Int, _ why: String) {
        guard let i = index(id), !stopped else { return }
        if !chained {
            if finishing != nil { return complete() }
            return stop(why == speechModelMissing ? 4 : why == speechBehind ? 8 : isLocked() ? 1 : 8)
        }
        if segments[i].ended {   // e.g. "no speech detected" after a silent stretch: what it had is the phrase
            segments[i].finalText = segments[i].partial
            return flush()
        }
        if isLocked() { return stop(1) }
        failures += 1
        if failures >= 3 { return stop(8) }
        segments[i].ended = true
        segments[i].finalText = segments[i].partial
        if finishing == nil { newSegment(overlap: []) }
        flush()
    }

    /// iOS 26: one final piece of the whole talk's session; the sound up to `end` is finalised past.
    private func finalPiece(_ text: String, through end: Double) {
        guard !stopped else { return }   // the talk was completed or cancelled: its words were already handed on
        if !text.isEmpty { loudSinceWords = 0 }
        emit(text, segment: segments.first?.id ?? 0, joinCheck: false)
        let n = held.prefix { $0.end <= end }.count
        held.prefix(n).forEach { wipe($0.buffer) }
        held.removeFirst(n)
        segments.first?.r.release(through: end)
    }

    /// Chained: hand on every finished request's phrase, oldest first.
    private func flush() {
        while let s = segments.first, let text = s.finalText {
            emit(text, segment: s.id, joinCheck: s.overlap)
            wipeSegment(s.id)
            segments.removeFirst()
        }
        if finishing != nil, segments.isEmpty { complete() }
    }

    private func emit(_ text: String, segment: Int, joinCheck: Bool) {
        var words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if joinCheck, let t = tail, t.segment == segment - 1 {
            let doubled = doubledAtJoin(t.words, words)
            words.removeFirst(doubled)
        }
        guard !words.isEmpty else { return }
        tail = (segment, Array(words.suffix(3)))
        failures = 0
        phrases(words).forEach { onPhrase?($0) }
    }

    private func complete() {
        guard let done = finishing else { return }
        finishing = nil
        // the words still forming are kept, on both roads (iOS 26: the volatile words the 10 s wait cut short)
        for s in segments { emit(s.finalText ?? s.partial, segment: s.id, joinCheck: s.overlap) }
        segments.forEach { $0.r.cancel() }
        wipeAll()
        segments = []
        stopped = true
        done()
    }

    private func stop(_ why: UInt8) {
        cancel()
        onStop?(why)
    }

    private func wipeSegment(_ id: Int) {
        held.filter { $0.segment == id }.forEach { wipe($0.buffer) }
        held.removeAll { $0.segment == id }
    }

    /// The 60 s rule, by the clock and by the sound: no sound is kept longer, whatever the recogniser has done.
    /// Also the phone's own 62-minute backstop (it runs on every frame and every tick).
    private func sweep() {
        if !stopped, let s = started, now().timeIntervalSince(s) >= LiveTalk.backstop { return stop(10) }
        let cutoff = now().addingTimeInterval(-LiveTalk.keepAtMost), soundCutoff = fed - LiveTalk.keepAtMost
        // by its start, so the sound held is 60 s at most, not 60 s plus one buffer
        let n = held.prefix { $0.at < cutoff || $0.end - Double($0.buffer.frameLength) / 16000 < soundCutoff }.count
        guard n > 0 else { return }
        let through = held[n - 1].end
        held.prefix(n).forEach { wipe($0.buffer) }
        held.removeFirst(n)
        segments.forEach { $0.r.release(through: through) }
    }

    private func wipeAll() {
        held.forEach { wipe($0.buffer) }
        held = []
        segments.forEach { $0.r.copies.forEach(wipe) }
    }
}
