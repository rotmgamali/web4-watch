import AVFoundation
import Combine
import Speech

// The speech experiment (relay design build 9). Hard rule: sound is never written to disk, never sent
// anywhere but Apple's on-device recogniser, and zeroed in memory after each utterance; only words leave,
// and only to the watch.

/// Raw Opus packets (16 kHz mono, 20 ms) to PCM, in memory, with Apple's own codec.
final class OpusDecoder {
    static let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    static var opusDescription = AudioStreamBasicDescription(
        mSampleRate: 16000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
        mFramesPerPacket: 320, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)

    private let opusFormat: AVAudioFormat
    private let converter: AVAudioConverter

    init?() {
        guard let opus = AVAudioFormat(streamDescription: &OpusDecoder.opusDescription),
              let converter = AVAudioConverter(from: opus, to: OpusDecoder.pcmFormat) else { return nil }
        opusFormat = opus
        self.converter = converter
    }

    func decode(_ packet: Data) -> AVAudioPCMBuffer? {
        guard !packet.isEmpty,
              let out = AVAudioPCMBuffer(pcmFormat: OpusDecoder.pcmFormat, frameCapacity: 320 * 6) else { return nil } // a packet holds at most 120 ms
        let input = AVAudioCompressedBuffer(format: opusFormat, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        input.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        defer { memset(input.data, 0, packet.count) }

        var given = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if given { inputStatus.pointee = .noDataNow; return nil }   // noDataNow keeps Opus's state for the next packet
            given = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, out.frameLength > 0 else { return nil }
        return out
    }
}

/// Zero a buffer's samples in place, across its whole capacity: mDataByteSize follows frameLength (or what a
/// converter left there), and sound can sit past it.
func wipe(_ buffer: AVAudioPCMBuffer) {
    let bytes = Int(buffer.frameCapacity) * Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
    for b in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
        if let p = b.mData { memset(p, 0, bytes) }
    }
    buffer.frameLength = 0
}

/// One utterance's recogniser. Calls back on the main queue.
protocol Recognizer: AnyObject {
    func start(onWords: @escaping (String) -> Void, onDone: @escaping (String) -> Void, onFailed: @escaping (String) -> Void)
    func append(_ pcm: AVAudioPCMBuffer)
    func finish()
    func cancel()
    /// Sound the recogniser copied (format conversion), for the caller to zero.
    var copies: [AVAudioPCMBuffer] { get }
    /// Live talk: zero and drop the copies of sound up to `seconds` from the start (finalised past, or too old).
    func release(through seconds: Double)
}

extension Recognizer {
    func release(through seconds: Double) {}
}

/// The failure an on-device recogniser reports when Apple's model is not on the phone yet (live talk does not wait).
let speechModelMissing = "model-missing"
/// The failure the iOS 26 road reports when more than 30 s of sound waits for the analyzer (it runs slower than speech).
let speechBehind = "behind"
/// That bound: 30 s, or 150 s while a talk catches up on sound the watch held through a gap (update 20, contract 6:
/// held sound comes at up to twice real time). Main queue only.
var speechMaxBacklog = 30.0

/// Seconds of sound handed to the analyzer and not yet taken by it, across both of its queues. Read and written from
/// the main queue and from the analyzer's own, hence the lock.
final class Backlog: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds = 0.0
    func add(_ s: Double) -> Double { lock.lock(); defer { lock.unlock() }; seconds += s; return seconds }
}

/// The newest on-device recogniser the SDK has, else the older buffer API, on-device only.
func onDeviceRecognizer() -> Recognizer {
    #if compiler(>=6.2)
    if #available(iOS 26.0, *) { return AnalyzerRecognizer() }
    #endif
    return BufferRecognizer()
}

final class SpeechTest: ObservableObject {
    @Published var enabled = false   // the hidden test page's switch; off refuses the watch's speech streams
    @Published private(set) var live = ""
    @Published private(set) var log: [String] = []

    var onWords: ((UInt8, String) -> Void)?    // final words, to the watch only
    var makeRecognizer: () -> Recognizer = onDeviceRecognizer
    var isLocked: () -> Bool = { false }

    private var decoder: OpusDecoder?
    private var recognizer: Recognizer?
    private var listening = false
    private var held: [AVAudioPCMBuffer] = []
    private var utterance = 0
    private var ended: Date?

    /// One DATA payload of a speech stream: an Opus packet, or empty to end the utterance.
    func packet(_ stream: UInt8, _ opus: Data) {
        if opus.isEmpty { return endUtterance(stream) }
        if !listening { beginUtterance(stream) }
        guard let pcm = decoder?.decode(opus) else { return }
        held.append(pcm)
        recognizer?.append(pcm)
    }

    /// The stream closed or the link dropped.
    func close() {
        recognizer?.cancel()
        wipeAll()
    }

    func note(_ line: String) {
        let stamp = Date().formatted(date: .omitted, time: .standard)
        log.insert("\(stamp) \(line)\(isLocked() ? " [locked]" : "")", at: 0)
        if log.count > 200 { log.removeLast() }
    }

    private func beginUtterance(_ stream: UInt8) {
        recognizer?.cancel()
        wipeAll()
        utterance += 1
        let id = utterance
        decoder = OpusDecoder()
        if decoder == nil { note("no Opus decoder on this phone") }
        let r = makeRecognizer()
        recognizer = r
        listening = true
        live = ""
        note("utterance \(id) started")
        r.start(onWords: { [weak self] text in
            guard let self, self.utterance == id else { return }
            self.live = text
        }, onDone: { [weak self] text in
            guard let self, self.utterance == id, self.recognizer != nil else { return }
            let secs = self.ended.map { String(format: "%.1f s after the end", Date().timeIntervalSince($0)) } ?? ""
            self.note("utterance \(id) done, \(text.split(separator: " ").count) words \(secs)")
            self.live = text
            self.onWords?(stream, text)
            self.wipeAll()
        }, onFailed: { [weak self] why in
            guard let self, self.utterance == id, self.recognizer != nil else { return }
            self.note("utterance \(id) failed: \(why)")
            self.onWords?(stream, "")
            self.wipeAll()
        })
    }

    private func endUtterance(_ stream: UInt8) {
        guard listening, let r = recognizer else { onWords?(stream, ""); return }
        listening = false
        ended = Date()
        r.finish()
    }

    /// Zero every buffer of sound this utterance made, and drop the decoder, whose state holds recent sound.
    private func wipeAll() {
        (held + (recognizer?.copies ?? [])).forEach(wipe)
        held = []
        recognizer = nil
        decoder = nil
        listening = false
    }
}

/// iOS 17 to 25: SFSpeech's buffer API, refused unless the phone recognises on-device.
final class BufferRecognizer: Recognizer {
    let copies: [AVAudioPCMBuffer] = []
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    func start(onWords: @escaping (String) -> Void, onDone: @escaping (String) -> Void, onFailed: @escaping (String) -> Void) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), recognizer.supportsOnDeviceRecognition else {
            return onFailed("on-device recognition is not available; the network is never used")
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        self.request = request
        task = recognizer.recognitionTask(with: request) { result, error in
            DispatchQueue.main.async {
                if let result {
                    let text = result.bestTranscription.formattedString
                    result.isFinal ? onDone(text) : onWords(text)
                } else if let error {
                    onFailed(error.localizedDescription)
                }
            }
        }
    }

    func append(_ pcm: AVAudioPCMBuffer) { request?.append(pcm) }
    func finish() { request?.endAudio() }
    func cancel() { task?.cancel() }
}

#if compiler(>=6.2)
/// iOS 26: SpeechAnalyzer with SpeechTranscriber, which Apple says runs entirely on the device.
@available(iOS 26.0, *)
final class AnalyzerRecognizer: Recognizer {
    private(set) var copies: [AVAudioPCMBuffer] = []
    /// Live talk: each final piece, with where it ends in the sound (seconds from the start); partials are then the
    /// volatile words only, and nothing is gathered for onDone.
    var onFinal: ((String, Double) -> Void)?
    /// The speech test fetches a missing model and waits; live talk starts the fetch and fails with speechModelMissing.
    var installIfMissing = true
    private var copyEnds: [Double] = []
    private var fed = 0.0
    private var raw: AsyncStream<AVAudioPCMBuffer>.Continuation?
    private var task: Task<Void, Never>?
    private let backlog = Backlog()
    private var behind: (() -> Void)?

    func start(onWords: @escaping (String) -> Void, onDone: @escaping (String) -> Void, onFailed: @escaping (String) -> Void) {
        let (rawStream, raw) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        self.raw = raw
        behind = { onFailed(speechBehind) }
        let backlog = backlog
        task = Task { @MainActor [weak self] in
            do {
                let transcriber = SpeechTranscriber(locale: Locale(identifier: "en-US"), transcriptionOptions: [],
                                                    reportingOptions: [.volatileResults], attributeOptions: [])
                // fetches Apple's model once if missing; no sound is involved
                if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    guard self?.installIfMissing ?? true else {
                        Task { try? await install.downloadAndInstall() }
                        return onFailed(speechModelMissing)
                    }
                    try await install.downloadAndInstall()
                }
                let best: AVAudioFormat? = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
                guard let format = best else {
                    return onFailed("no audio format for the on-device transcriber")
                }
                let analyzer = SpeechAnalyzer(modules: [transcriber])
                let (input, feed) = AsyncStream<AnalyzerInput>.makeStream()
                // what the analyzer takes leaves the backlog
                try await analyzer.start(inputSequence: input.map { i in
                    _ = backlog.add(-Double(i.buffer.frameLength) / i.buffer.format.sampleRate)
                    return i
                })
                let results = Task { @MainActor () async throws -> String in
                    var done = ""
                    for try await r in transcriber.results {
                        let text = String(r.text.characters)
                        if let onFinal = self?.onFinal {
                            if r.isFinal { onWords(""); onFinal(text, CMTimeGetSeconds(r.range.end)) } else { onWords(text) }
                        } else if r.isFinal { done += text; onWords(done) } else { onWords(done + text) }
                    }
                    return done
                }
                var converter: AVAudioConverter?
                for await pcm in rawStream {
                    self?.fed += Double(pcm.frameLength) / pcm.format.sampleRate
                    if pcm.format == format { feed.yield(AnalyzerInput(buffer: pcm)); continue }
                    if converter == nil { converter = AVAudioConverter(from: pcm.format, to: format) }
                    guard let converter, let out = Self.convert(pcm, converter, format) else {
                        _ = backlog.add(-Double(pcm.frameLength) / pcm.format.sampleRate)
                        continue
                    }
                    self?.copies.append(out)
                    self?.copyEnds.append(self?.fed ?? 0)
                    feed.yield(AnalyzerInput(buffer: out))
                }
                feed.finish()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                onDone(try await results.value.trimmingCharacters(in: .whitespaces))
            } catch {
                onFailed(String(describing: error))
            }
        }
    }

    /// Past 30 s of sound waiting (the analyzer slower than speech, e.g. throttled or locked) the queues stop growing
    /// and the talk stops with why 8.
    func append(_ pcm: AVAudioPCMBuffer) {
        guard let raw else { return }
        guard backlog.add(Double(pcm.frameLength) / pcm.format.sampleRate) <= speechMaxBacklog else {
            _ = backlog.add(-Double(pcm.frameLength) / pcm.format.sampleRate)
            raw.finish()
            self.raw = nil
            behind?()
            behind = nil
            return
        }
        raw.yield(pcm)
    }
    func finish() { raw?.finish() }
    func cancel() { raw?.finish(); task?.cancel() }

    func release(through seconds: Double) {
        let n = copyEnds.prefix { $0 <= seconds }.count
        copies.prefix(n).forEach(wipe)
        copies.removeFirst(n)
        copyEnds.removeFirst(n)
    }

    private static func convert(_ pcm: AVAudioPCMBuffer, _ converter: AVAudioConverter, _ format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / pcm.format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(pcm.frameLength) * ratio) + 32) else { return nil }
        var given = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, s in
            if given { s.pointee = .noDataNow; return nil }
            given = true
            s.pointee = .haveData
            return pcm
        }
        return status == .error ? nil : out
    }
}
#endif
