import Foundation

// The pipe's wire format and its rules, with no Bluetooth or network in it, so it can be unit tested.
// The protocol itself is ../../PIPE.md.

enum FrameType: UInt8 {
    case open = 1, data, close, credit, ping, pong
    case act, ack, line, sync   // 7 to 10, on the link stream only (PIPE.md)
}

enum Target: UInt8 {
    case api = 1      // plain TCP to api.web4guru.com:443; the watch runs TLS itself
    case speech = 2   // the phone's on-device speech test, only while its switch is on
}

enum CloseReason: UInt8 {
    case normal = 0, refused, networkFailed, protocolError
}

struct Frame: Equatable {
    static let headerSize = 4
    static let linkStream: UInt8 = 0xFF

    var stream: UInt8
    var type: FrameType
    var seq: UInt16
    var payload: Data = Data()

    var bytes: Data {
        Data([stream, type.rawValue, UInt8(seq >> 8), UInt8(seq & 0xFF)]) + payload
    }

    /// nil for anything shorter than a header or of an unknown type.
    init?(_ data: Data) {
        let b = [UInt8](data)
        guard b.count >= Frame.headerSize, let type = FrameType(rawValue: b[1]) else { return nil }
        self.init(stream: b[0], type: type, seq: UInt16(b[2]) << 8 | UInt16(b[3]), payload: Data(b[Frame.headerSize...]))
    }

    init(stream: UInt8, type: FrameType, seq: UInt16, payload: Data = Data()) {
        self.stream = stream
        self.type = type
        self.seq = seq
        self.payload = payload
    }

    /// The phone's answer to one ACT (same seq): 0 delivered to Web4OS, 1 refused, 2 Web4OS not reached.
    static func ack(_ seq: UInt16, _ result: UInt8) -> Frame {
        Frame(stream: linkStream, type: .ack, seq: seq, payload: Data([result]))
    }

    /// A line for the watch to show: `buzz(1) fromlen(1) from text`, cut on a character to fit one frame.
    static func line(seq: UInt16, buzz: UInt8, from: String, text: String, maxPayload: Int) -> Frame {
        let f = Data(from.utf8.prefix(255))
        var t = text
        while 2 + f.count + t.utf8.count > maxPayload, !t.isEmpty { t.removeLast() }
        return Frame(stream: linkStream, type: .line, seq: seq, payload: Data([buzz, UInt8(f.count)]) + f + Data(t.utf8))
    }

    static let syncMaxBytes = 24_000

    /// watch_sync's result as SYNC pieces: `part(1) json-piece`, bit 7 on the last. nil when it cannot be carried.
    static func sync(seq: UInt16, json: Data, maxPayload: Int) -> [Frame]? {
        let size = maxPayload - 1
        guard !json.isEmpty, json.count <= syncMaxBytes, size > 0 else { return nil }
        let b = [UInt8](json)
        let starts = Array(stride(from: 0, to: b.count, by: size))
        guard starts.count <= 128 else { return nil }   // part has 7 bits
        return starts.enumerated().map { i, at in
            let part = UInt8(i) | (i == starts.count - 1 ? 0x80 : 0)
            return Frame(stream: linkStream, type: .sync, seq: seq, payload: Data([part]) + Data(b[at..<min(at + size, b.count)]))
        }
    }
}

/// One action from the watch's screens, joined from its ACT pieces.
struct WatchAction: Equatable {
    var seq: UInt16
    var kind: UInt8   // 1 answer a card, 2 put the card on the phone, 3 a prompt, 7 words
    var id: String    // the card's handle from the last SYNC, or ""
    var text: String
}

/// Joins ACT pieces (`kind(1) part(1) idlen(1) id text-piece`, bit 7 of part on the last). A piece out of
/// order or malformed drops the action: no ACK, so the watch shows "Not sent".
struct ActAssembler {
    private var seq: UInt16?
    private var head = Data()   // kind and id, repeated in every piece
    private var text = Data()
    private var next: UInt8 = 0

    mutating func add(_ f: Frame) -> WatchAction? {
        let p = [UInt8](f.payload)
        guard p.count >= 3, p.count >= 3 + Int(p[2]) else { reset(); return nil }
        let index = p[1] & 0x7F, last = p[1] & 0x80 != 0
        let head = Data([p[0]] + p[3..<(3 + Int(p[2]))])
        if index == 0 { reset(); seq = f.seq; self.head = head }
        guard seq == f.seq, index == next, head == self.head else { reset(); return nil }
        text += p[(3 + Int(p[2]))...]
        next += 1
        guard last else { return nil }
        let action = WatchAction(seq: f.seq, kind: p[0], id: String(decoding: head.dropFirst(), as: UTF8.self),
                                 text: String(decoding: text, as: UTF8.self))
        reset()
        return action
    }

    mutating func reset() { self = ActAssembler() }
}

/// Frames the watch may still send on one stream. Only the phone grants; the watch never sends beyond.
struct CreditCounter: Equatable {
    static let window = 16
    static let low = 8

    private(set) var available = 0   // granted, not yet used by the watch
    private(set) var pending = 0     // received, not yet passed on

    /// The first grant, sent once the stream's far end is ready.
    mutating func open() -> UInt16 {
        available = CreditCounter.window
        return UInt16(CreditCounter.window)
    }

    /// One frame arrived. false means the watch sent beyond its credit.
    mutating func consume() -> Bool {
        guard available > 0 else { return false }
        available -= 1
        pending += 1
        return true
    }

    /// One received frame was passed on. Returns a top-up grant once the watch's credit is low.
    mutating func delivered() -> UInt16? {
        pending = max(pending - 1, 0)
        guard available + pending <= CreditCounter.low else { return nil }
        let grant = CreditCounter.window - available - pending
        guard grant > 0 else { return nil }
        available += grant
        return UInt16(grant)
    }
}

enum PipeAction: Equatable {
    case send(Frame)                    // write to the watch
    case openAPI(UInt8)                 // open TCP for this stream
    case writeAPI(UInt8, Data)
    case closeAPI(UInt8)
    case speech(UInt8, Data)            // one Opus packet; empty ends the utterance
    case closeSpeech(UInt8)
    case action(WatchAction)            // a whole ACT, for the door
    case watchAck(UInt16, UInt8)        // the watch's ACK to a SYNC: 0 taken, 1 could not parse
}

/// The pipe's state machine: frames from the watch in, actions out.
final class PipeRouter {
    static let streams: Set<UInt8> = [0, 1]

    var speechAllowed: () -> Bool = { false }

    private struct Stream {
        var target: Target
        var credits = CreditCounter()
        var nextIn: UInt16 = 1     // OPEN was 0
        var nextOut: UInt16 = 0
    }
    private var open: [UInt8: Stream] = [:]
    private var acts = ActAssembler()

    func isOpen(_ s: UInt8) -> Bool { open[s] != nil }

    /// Bytes from the watch's UP characteristic.
    func receive(_ bytes: Data) -> [PipeAction] {
        guard let f = Frame(bytes) else { return [] }
        let s = f.stream
        switch f.type {
        case .ping:
            return [.send(Frame(stream: Frame.linkStream, type: .pong, seq: f.seq, payload: f.payload))]
        case .pong:
            return []
        case .open:
            guard PipeRouter.streams.contains(s), open[s] == nil, f.seq == 0,
                  let target = f.payload.first.flatMap(Target.init(rawValue:)),
                  target != .speech || speechAllowed()
            else {
                if open[s] != nil { return fail(s) }
                return [.send(Frame(stream: s, type: .close, seq: 0, payload: Data([CloseReason.refused.rawValue])))]
            }
            open[s] = Stream(target: target)
            if target == .api { return [.openAPI(s)] }
            return grant(s, open[s]!.credits.open())
        case .data:
            guard var st = open[s] else { return [] }
            guard f.seq == st.nextIn, st.credits.consume() else { return fail(s) }
            st.nextIn &+= 1
            open[s] = st
            if st.target == .api { return [.writeAPI(s, f.payload)] }
            // the speech test takes a packet at once
            return [.speech(s, f.payload)] + grant(s, open[s]!.credits.delivered())
        case .close:
            guard let st = open.removeValue(forKey: s) else { return [] }
            return [st.target == .api ? .closeAPI(s) : .closeSpeech(s)]
        case .credit:
            return open[s] == nil ? [] : fail(s)   // only the phone grants
        case .act:
            guard s == Frame.linkStream else { return [] }
            return acts.add(f).map { [.action($0)] } ?? []
        case .ack:
            guard s == Frame.linkStream else { return [] }
            return [.watchAck(f.seq, f.payload.first ?? 1)]
        case .line, .sync:
            return []   // phone to watch only
        }
    }

    /// The TCP connection for this stream is ready: give the watch its first credit.
    func apiReady(_ s: UInt8) -> [PipeAction] {
        guard open[s]?.target == .api else { return [] }
        return grant(s, open[s]!.credits.open())
    }

    /// One frame's bytes reached the TCP connection.
    func apiDelivered(_ s: UInt8) -> [PipeAction] {
        guard open[s]?.target == .api else { return [] }
        return grant(s, open[s]!.credits.delivered())
    }

    /// Bytes from the server, cut into DATA frames for the watch.
    func apiReceived(_ s: UInt8, _ data: Data, maxPayload: Int) -> [PipeAction] {
        guard open[s]?.target == .api else { return [] }
        return dataFrames(s, data, maxPayload: maxPayload)
    }

    /// The server or the network ended the connection.
    func apiClosed(_ s: UInt8, failed: Bool) -> [PipeAction] {
        guard open[s]?.target == .api else { return [] }
        return close(s, failed ? .networkFailed : .normal)
    }

    /// The final words of one utterance, then the empty end mark.
    func speechWords(_ s: UInt8, _ text: String, maxPayload: Int) -> [PipeAction] {
        guard open[s]?.target == .speech else { return [] }
        let words = text.isEmpty ? [] : dataFrames(s, Data(text.utf8), maxPayload: maxPayload)
        return words + dataFrames(s, Data(), maxPayload: maxPayload)
    }

    /// The Bluetooth link went down: drop every stream.
    func linkDropped() -> [PipeAction] {
        let actions: [PipeAction] = open.keys.sorted().map { s in open[s]!.target == .api ? .closeAPI(s) : .closeSpeech(s) }
        open = [:]
        acts.reset()
        return actions
    }

    private func next(_ s: UInt8) -> UInt16 {
        let n = open[s]!.nextOut
        open[s]!.nextOut &+= 1
        return n
    }

    private func grant(_ s: UInt8, _ n: UInt16?) -> [PipeAction] {
        guard let n, n > 0 else { return [] }
        return [.send(Frame(stream: s, type: .credit, seq: next(s), payload: Data([UInt8(n >> 8), UInt8(n & 0xFF)])))]
    }

    private func dataFrames(_ s: UInt8, _ data: Data, maxPayload: Int) -> [PipeAction] {
        let size = max(maxPayload, 1)
        let b = [UInt8](data)
        if b.isEmpty { return [.send(Frame(stream: s, type: .data, seq: next(s)))] }
        return stride(from: 0, to: b.count, by: size).map { i in
            .send(Frame(stream: s, type: .data, seq: next(s), payload: Data(b[i..<min(i + size, b.count)])))
        }
    }

    private func close(_ s: UInt8, _ reason: CloseReason) -> [PipeAction] {
        let frame = Frame(stream: s, type: .close, seq: next(s), payload: Data([reason.rawValue]))
        open[s] = nil
        return [.send(frame)]
    }

    /// The watch broke the rules on an open stream: tell it, and drop the far end.
    private func fail(_ s: UInt8) -> [PipeAction] {
        let target = open[s]!.target
        return close(s, .protocolError) + [target == .api ? .closeAPI(s) : .closeSpeech(s)]
    }
}
