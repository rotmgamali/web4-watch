import Foundation

// The pipe's wire format and its rules, with no Bluetooth or network in it, so it can be unit tested.
// The protocol itself is ../../PIPE.md.

enum FrameType: UInt8 {
    case open = 1, data, close, credit, ping, pong
    case act, ack, line, sync   // 7 to 10, on the link stream only (PIPE.md)
    case talk, view             // 11 phone to watch, 12 watch to phone: live talk (PIPE.md target 4)
    case talklog                // 13 watch to phone: why its last talks ended (update 20)
    case hid                    // 14 phone to watch: the phone's keyboard and pointer (update 21; Controls.swift)
    case key                    // 15 both ways: giving this app its own key (update 25; WatchKey.swift)
}

enum Target: UInt8 {
    case api = 1      // plain TCP to api.web4guru.com:443; the watch runs TLS itself
    case speech = 2   // the phone's on-device speech test, only while its switch is on
    case talk = 4     // live talk: the watch's microphone, made into words on the phone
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
    /// The live talk's state for the watch's bar: `state(1) why(1) heard(2) sent(2) taken(2) text`.
    static func talk(seq: UInt16, _ s: TalkStatus, maxPayload: Int) -> Frame {
        let n = { (v: Int) -> [UInt8] in let c = UInt16(min(max(v, 0), 65535)); return [UInt8(c >> 8), UInt8(c & 0xFF)] }
        var t = s.text
        while 8 + t.utf8.count > maxPayload, !t.isEmpty { t.removeFirst() }   // keep the newest words
        return Frame(stream: linkStream, type: .talk, seq: seq,
                     payload: Data([s.state, s.why] + n(s.heard) + n(s.sent) + n(s.taken)) + Data(t.utf8))
    }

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

/// What the watch's bar shows during a live talk (PIPE.md `TALK`).
struct TalkStatus: Equatable {
    var state: UInt8 = 0   // 0 none, 1 live, 2 stopped (microphone off now), 3 live, words kept on the phone
    var why: UInt8 = 0
    var heard = 0, sent = 0, taken = 0
    var text = ""
}

/// What he is looking at on the watch (PIPE.md `VIEW`): `page(1) row(1) idlen(1) id`.
struct WatchView: Equatable {
    var page: UInt8
    var row: UInt8   // 0 to 9 a card, 100 + n the n-th Now item, 255 none
    var id: String   // the card's handle from the last SYNC, or ""

    init(page: UInt8, row: UInt8 = 255, id: String = "") { self.page = page; self.row = row; self.id = id }

    init?(_ payload: Data) {
        let p = [UInt8](payload)
        guard p.count >= 3, p.count >= 3 + Int(p[2]) else { return nil }
        self.init(page: p[0], row: p[1], id: String(decoding: p[3..<(3 + Int(p[2]))], as: UTF8.self))
    }
}

/// One talk end from the watch's `TALKLOG` (update 20): `cause phoneWhy seconds(2) held(2) unsent(2) at(4)`, big-endian.
struct WatchTalkEnd: Codable, Equatable {
    var cause: UInt8, phoneWhy: UInt8
    var seconds: Int, held: Int, unsent: Int
    var at: Date?   // nil: the watch's clock was not set

    static let causes: [UInt8: String] = [
        0: "You stopped it on the watch", 4: "Quiet for 10 minutes", 5: "60 minutes reached",
        6: "The phone took no sound for 2 minutes", 7: "The watch's battery is low or it is warm",
        9: "The phone closed the talk", 10: "The phone was out of reach for 2 minutes",
        11: "The watch's microphone did not start", 12: "The link was too small for sound",
        13: "The phone app was too old for live talk", 14: "Web4 not reached: words waited 30 seconds"]

    /// The payload `version(1)=1 count(1)` then `count` ends, newest first; nil if it is not that.
    static func parse(_ payload: Data) -> [WatchTalkEnd]? {
        let p = [UInt8](payload)
        guard p.count >= 2, p[0] == 1, p.count >= 2 + 12 * Int(p[1]) else { return nil }
        let n2 = { (i: Int) in Int(p[i]) << 8 | Int(p[i + 1]) }
        return (0..<Int(p[1])).map { k in
            let b = 2 + 12 * k
            let t = UInt32(p[b + 8]) << 24 | UInt32(p[b + 9]) << 16 | UInt32(p[b + 10]) << 8 | UInt32(p[b + 11])
            return WatchTalkEnd(cause: p[b], phoneWhy: p[b + 1], seconds: n2(b + 2), held: n2(b + 4), unsent: n2(b + 6),
                                at: t == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(t)))
        }
    }

    /// The cause in plain words, with the talk's length, its hold and the sound that never went.
    func words(phoneWords: [UInt8: String]) -> String {
        let why = cause == 8 ? (phoneWords[phoneWhy] ?? "The phone stopped it") : (WatchTalkEnd.causes[cause] ?? "Ended (cause \(cause))")
        var out = "\(why.hasSuffix(".") ? String(why.dropLast()) : why). \(seconds) s long"
        if held > 0 { out += ", \(held) s held" }
        if unsent > 0 { out += ", \(unsent) s not sent" }
        return out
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
    var window = 16
    var low = 8

    private(set) var available = 0   // granted, not yet used by the watch
    private(set) var pending = 0     // received, not yet passed on

    /// The first grant, sent once the stream's far end is ready.
    mutating func open() -> UInt16 {
        available = window
        return UInt16(window)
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
        guard available + pending <= low else { return nil }
        let grant = window - available - pending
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
    // a live talk opened on this stream, in this sound format; update 20's 9-byte OPEN adds the watch's number for the
    // talk (0: none, update 19) and whether this OPEN resumes it after a gap
    case openTalk(UInt8, UInt8, number: UInt32 = 0, resume: Bool = false)
    case talk(UInt8, Data)              // one talk DATA payload: lost(1) then the sound
    case closeTalk(UInt8, UInt8)        // the talk ended; the watch's reason (PIPE.md), 6 for a link drop
    case view(WatchView)
    case action(WatchAction)            // a whole ACT, for the door
    case watchAck(Frame)                // the watch's ACK to a SYNC (0 taken, 1 could not parse), or a sealed one to a frame 14
    case talkLog([WatchTalkEnd])        // the watch's last talk ends, newest first
    case key(Frame)                     // the watch's part of giving the key
}

/// The pipe's state machine: frames from the watch in, actions out.
final class PipeRouter {
    static let streams: Set<UInt8> = [0, 1]

    var speechAllowed: () -> Bool = { false }
    static let talkFormats: Set<UInt8> = [1, 2]   // 1 Opus, 2 IMA-ADPCM
    static let talkLost: UInt8 = 6                // a talk ended by a link drop: the watch's "lost"
    static let talkBroken: UInt8 = 0xFE           // the phone lost a talk stream's order (FIX1 S3); never sent by the watch

    private struct Stream {
        var target: Target
        var credits = CreditCounter()
        var nextIn: UInt16 = 1     // OPEN was 0
        var nextOut: UInt16 = 0
    }
    private var open: [UInt8: Stream] = [:]
    private var closed: Set<UInt8> = []   // streams the phone closed or answered: late DATA on them gets no CLOSE
    private var acts = ActAssembler()

    func isOpen(_ s: UInt8) -> Bool { open[s] != nil }

    private var orphanChecked = false
    /// At each PING, before its PONG (READ-WATCH-UPDATE-20 should 4): the first after a launch, a watch still holding a talk
    /// this app never saw (its stream open, no credit) gets CLOSE 3 on the talk stream once, and opens it again. Never a
    /// stream this app holds or closed, and never again this launch (a talk held through a link drop is this app's own).
    func closeOrphanTalkOnce() -> [PipeAction] {
        guard !orphanChecked else { return [] }
        orphanChecked = true
        guard open[1] == nil, closed.insert(1).inserted else { return [] }   // 1: the watch's TALK_STREAM
        return [.send(Frame(stream: 1, type: .close, seq: 0, payload: Data([CloseReason.protocolError.rawValue])))]
    }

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
                  target != .speech || speechAllowed(),
                  target != .talk || !open.values.contains(where: { $0.target == .talk })   // one talk at a time
            else {
                if open[s] != nil { return fail(s) }
                closed.insert(s)
                return [.send(Frame(stream: s, type: .close, seq: 0, payload: Data([CloseReason.refused.rawValue])))]
            }
            closed.remove(s)
            if target == .talk {
                // the app decides off and unknown formats, so it can tell the watch why (TALK, then talkStopped)
                open[s] = Stream(target: target, credits: CreditCounter(window: 32, low: 16))
                let p = [UInt8](f.payload)
                let number = p.count >= 9 ? UInt32(p[2]) << 24 | UInt32(p[3]) << 16 | UInt32(p[4]) << 8 | UInt32(p[5]) : 0
                return [.openTalk(s, p.count > 1 ? p[1] : 0, number: number, resume: number != 0 && p[6] == 1)]
            }
            open[s] = Stream(target: target)
            if target == .api { return [.openAPI(s)] }
            return grant(s, open[s]!.credits.open())
        case .data:
            guard var st = open[s] else {
                // a stream the phone does not hold (the app restarted with the link up): say so once, so update 20
                // opens its talk again; never after the phone's own CLOSE, and never on the link stream
                guard PipeRouter.streams.contains(s), closed.insert(s).inserted else { return [] }
                return [.send(Frame(stream: s, type: .close, seq: 0, payload: Data([CloseReason.protocolError.rawValue])))]
            }
            guard f.seq == st.nextIn, st.credits.consume() else { return fail(s) }
            st.nextIn &+= 1
            open[s] = st
            if st.target == .api { return [.writeAPI(s, f.payload)] }
            // the speech test and the talk take a frame at once (decoded and handed to the recogniser)
            return [st.target == .talk ? .talk(s, f.payload) : .speech(s, f.payload)] + grant(s, open[s]!.credits.delivered())
        case .close:
            guard let st = open.removeValue(forKey: s) else { return [] }
            return [farEnd(s, st.target, reason: f.payload.first ?? 0)]
        case .credit:
            return open[s] == nil ? [] : fail(s)   // only the phone grants
        case .act:
            guard s == Frame.linkStream else { return [] }
            return acts.add(f).map { [.action($0)] } ?? []
        case .ack:
            guard s == Frame.linkStream else { return [] }
            return [.watchAck(f)]
        case .view:
            guard s == Frame.linkStream, let v = WatchView(f.payload) else { return [] }
            return [.view(v)]
        case .talklog:
            guard s == Frame.linkStream, let ends = WatchTalkEnd.parse(f.payload) else { return [] }
            return [.talkLog(ends)]
        case .key:
            return s == Frame.linkStream ? [.key(f)] : []
        case .line, .sync, .talk, .hid:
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

    /// The app accepted the talk: give the watch its first 32 credits.
    func talkReady(_ s: UInt8) -> [PipeAction] {
        guard open[s]?.target == .talk else { return [] }
        return grant(s, open[s]!.credits.open())
    }

    /// The phone stopped the talk (after its TALK stop): close the stream with `reason`.
    func talkStopped(_ s: UInt8, _ reason: CloseReason = .normal) -> [PipeAction] {
        guard open[s]?.target == .talk else { return [] }
        return close(s, reason)
    }

    /// The final words of one utterance, then the empty end mark.
    func speechWords(_ s: UInt8, _ text: String, maxPayload: Int) -> [PipeAction] {
        guard open[s]?.target == .speech else { return [] }
        let words = text.isEmpty ? [] : dataFrames(s, Data(text.utf8), maxPayload: maxPayload)
        return words + dataFrames(s, Data(), maxPayload: maxPayload)
    }

    /// The Bluetooth link went down: drop every stream.
    func linkDropped() -> [PipeAction] {
        let actions: [PipeAction] = open.keys.sorted().map { s in farEnd(s, open[s]!.target, reason: PipeRouter.talkLost) }
        open = [:]
        closed = []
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
        closed.insert(s)
        return [.send(frame)]
    }

    /// The watch broke the rules on an open stream (a gap broke the frames' order): tell it, and drop the far end. A talk
    /// gets a reason of its own: the app holds a numbered one (update 20 opens it again on the CLOSE 3) and names the rest.
    private func fail(_ s: UInt8) -> [PipeAction] {
        let target = open[s]!.target
        return close(s, .protocolError) + [farEnd(s, target, reason: PipeRouter.talkBroken)]
    }

    private func farEnd(_ s: UInt8, _ target: Target, reason: UInt8) -> PipeAction {
        switch target {
        case .api: return .closeAPI(s)
        case .speech: return .closeSpeech(s)
        case .talk: return .closeTalk(s, reason)
        }
    }
}
