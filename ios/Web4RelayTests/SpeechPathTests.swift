import AVFoundation
import XCTest
@testable import Web4Relay

/// Stands in for Apple's recogniser, which the Simulator cannot run here; keeps every buffer it was given.
private final class FakeRecognizer: Recognizer {
    var given: [AVAudioPCMBuffer] = []
    var copies: [AVAudioPCMBuffer] = []
    private var done: ((String) -> Void)?

    func start(onWords: @escaping (String) -> Void, onDone: @escaping (String) -> Void, onFailed: @escaping (String) -> Void) { done = onDone }
    func append(_ pcm: AVAudioPCMBuffer) {
        given.append(pcm)
        copies.append(AVAudioPCMBuffer(pcmFormat: pcm.format, frameCapacity: pcm.frameCapacity)!) // a "conversion" to be wiped too
        copies.last!.frameLength = pcm.frameLength
        memcpy(copies.last!.floatChannelData![0], pcm.floatChannelData![0], Int(pcm.frameLength) * 4)
    }
    func finish() { done?("hello watch") }
    func cancel() {}
}

final class SpeechPathTests: XCTestCase {
    /// 20 ms Opus packets of a tone, made with Apple's own encoder.
    private func opusPackets(seconds: Double) throws -> [Data] {
        guard let opus = AVAudioFormat(streamDescription: &OpusDecoder.opusDescription),
              let encoder = AVAudioConverter(from: OpusDecoder.pcmFormat, to: opus) else {
            throw XCTSkip("no Opus encoder on this Simulator runtime")
        }
        var packets: [Data] = []
        for i in 0..<Int(seconds * 50) {
            let pcm = AVAudioPCMBuffer(pcmFormat: OpusDecoder.pcmFormat, frameCapacity: 320)!
            pcm.frameLength = 320
            for n in 0..<320 { pcm.floatChannelData![0][n] = 0.3 * sin(2 * .pi * 440 * Float(i * 320 + n) / 16000) }
            let out = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: max(encoder.maximumOutputPacketSize, 1500))
            var given = false
            var error: NSError?
            let status = encoder.convert(to: out, error: &error) { _, s in
                if given { s.pointee = .noDataNow; return nil }
                given = true
                s.pointee = .haveData
                return pcm
            }
            if status == .error { throw XCTSkip("Opus encode failed here: \(String(describing: error))") }
            if out.byteLength > 0 { packets.append(Data(bytes: out.data, count: Int(out.byteLength))) }
        }
        if packets.isEmpty { throw XCTSkip("the Opus encoder gave no packets here") }
        return packets
    }

    private func samples(_ b: AVAudioPCMBuffer) -> [Float] {
        Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameCapacity)))
    }

    func testOpusDecodesInMemory() throws {
        let packets = try opusPackets(seconds: 1)
        let decoder = try XCTUnwrap(OpusDecoder())
        let frames = packets.compactMap(decoder.decode).reduce(0) { $0 + Int($1.frameLength) }
        XCTAssertGreaterThan(frames, 16000 / 2, "most of one second came back as sound")
        XCTAssertNil(decoder.decode(Data()))
    }

    /// The hard rule: the audio path creates no file, and its sound is zeroed after the utterance.
    func testAudioPathWritesNoFileAndWipesTheSound() throws {
        let packets = (try? opusPackets(seconds: 1)) ?? (0..<50).map { _ in Data((0..<60).map { _ in UInt8.random(in: 0...255) }) }
        let before = fileSnapshot()

        let fake = FakeRecognizer()
        let test = SpeechTest()
        test.makeRecognizer = { fake }
        var words: [(UInt8, String)] = []
        test.onWords = { words.append(($0, $1)) }
        packets.forEach { test.packet(1, $0) }
        test.packet(1, Data())   // end of utterance

        XCTAssertEqual(fileSnapshot(), before, "the audio path created or changed a file")
        XCTAssertEqual(words.count, 1)
        XCTAssertEqual(words.first?.1, "hello watch")
        for b in fake.given + fake.copies {
            XCTAssertEqual(b.frameLength, 0)
            XCTAssertTrue(samples(b).allSatisfy { $0 == 0 }, "sound left in memory after the utterance")
        }
    }

    func testEmptyUtteranceStillSendsTheEndMark() {
        let test = SpeechTest()
        var words: [String] = []
        test.onWords = { words.append($1) }
        test.packet(0, Data())
        XCTAssertEqual(words, [""])
    }

    /// Every file under the app's home and the temporary folder, with its size and change time.
    private func fileSnapshot() -> [String: String] {
        var seen: [String: String] = [:]
        for root in [NSHomeDirectory(), NSTemporaryDirectory()] {
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
            guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys) else { continue }
            for case let url as URL in e {
                let v = try? url.resourceValues(forKeys: Set(keys))
                seen[url.path] = "\(v?.fileSize ?? -1) \(v?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
            }
        }
        return seen
    }
}
