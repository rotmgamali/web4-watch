import Foundation

/// The door's error code, the seq `watch_talk` expects, and why a talk is closed, from a refusal's body.
func doorError(_ body: Data?) -> (code: String?, expected: Int?, closed: String?) {
    let e = (body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["error"] as? [String: Any]
    return (e?["code"] as? String, e?["expected"] as? Int, e?["closed"] as? String)
}

/// One talk's phrases to the door (design section 3; PIPE.md "Where the phrases go"). `watch_talk`, one call at a time,
/// in order; when the door has no `watch_talk`, one `watch_say` per thought. Phrases wait in memory only, 10 minutes at
/// most, then are dropped and counted. Everything on the main queue; the clock is injected for the tests.
final class TalkSender {
    enum Road: Equatable { case talk, say }
    static let keep: TimeInterval = 600, quiet: TimeInterval = 4, thoughtMax: TimeInterval = 30, sayPerHour = 60
    static let noTalkDoor: Set<String> = ["not_implemented", "unknown_command", "machine_scope"]
    /// The watch's CLOSE reason on a talk stream (PIPE.md) as the door's `why`.
    static let whyFor: [UInt8: String] = [0: "pressed", 4: "silence", 5: "limit", 6: "lost", 7: "battery"]

    typealias Call = (_ command: String, _ args: [String: AnyHashable], _ done: @escaping (DoorOutcome, Data?) -> Void) -> Void

    private struct Item {
        var op: String                  // start, phrase, end (watch_talk); say (watch_say)
        var text = ""
        var view: [String: String]?
        var why = ""
        var made: Date
        var last: Date                  // a thought's newest phrase
        var phrases = 0                 // phrases this item carries
        var seq: Int?                   // given at the first try, kept for every retry
        var nonce: String?
        var words: Bool { op == "phrase" || op == "say" }
    }

    var canSend: () -> Bool = { true }   // false while the phone holds no credential: words wait
    var onChange: (() -> Void)?
    var onLost: (() -> Void)?            // a newer talk took this one over at the door
    /// A newer talk has started on this phone: this sender never opens a talk again (a start would close the newer one).
    var superseded = false
    private let call: Call
    private let now: () -> Date

    private(set) var road = Road.talk
    private(set) var heard = 0, sent = 0, taken = 0, dropped = 0
    private(set) var note: String?          // the door's last plain sentence, or why words wait
    private(set) var talk = TalkSender.newTalk()
    var waiting: Int { queue.reduce(0) { $0 + $1.phrases } + (thought?.phrases ?? 0) }
    /// The watch's TALK `heard`: phrases sent or on their way, never one the door refused or the phone dropped, nor a thought
    /// still gathering on the message road (the watch ends a talk when heard stays above sent for 30 s). FIX1 S1.
    var heardForWatch: Int { heard - dropped - (thought?.phrases ?? 0) }
    /// After this long unreached the watch is told the words wait (TALK state 3, why 11), so its 30 s rule never ends the
    /// talk (the pen's ruling 312; RULINGS 307: a gap never ends a talk). Ten minutes (`keep`) ends it, named.
    static let unreachedHold: TimeInterval = 20
    func unreached(for seconds: TimeInterval) -> Bool { unreachedSince.map { now().timeIntervalSince($0) >= seconds } ?? false }
    /// When the first try that did not reach the door was made (a call can hang to its 20 s timeout); nil once it answers.
    private(set) var unreachedSince: Date?
    /// Since when the watch has counted words not yet sent, unbroken (its own 30 s "Web4 not reached" clock runs on this in
    /// state 1); nil once all are sent. A slow door is a gap too (ruling 312, RULINGS 307).
    private(set) var owedSince: Date?
    func owed(for seconds: TimeInterval) -> Bool { owedSince.map { now().timeIntervalSince($0) >= seconds } ?? false }
    private func noteOwed() { owedSince = heardForWatch > sent ? (owedSince ?? now()) : nil }
    private var callAt = Date.distantPast
    var idle: Bool { ended && queue.isEmpty && thought == nil && !busy }
    /// Words wait because the door asked the phone to (a 429, its rate limit, the 60 an hour), not because it is unreached.
    var held: Bool { now() < heldUntil }
    private var heldUntil = Date.distantPast

    private var nextSeq = 0
    private var queue: [Item] = []
    private var thought: Item?
    private var busy = false
    private var ended = false
    private var retryAt = Date.distantPast
    private var backoff: TimeInterval = 2
    private var says: [Date] = []
    private var firstView: [String: String] = [:]
    private var takenSeq = 0, ackedThisTalk = 0, takenBefore = 0
    /// A live talk whose team has not read every phrase sent: the sync loop keeps asking the door (FAULTS 458).
    var behind: Bool { !ended && road == .talk && sent > taken }

    init(call: @escaping Call, now: @escaping () -> Date = Date.init) {
        self.call = call
        self.now = now
    }

    static func newTalk() -> String {
        "t" + String((0..<16).map { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()! })
    }

    func start(view: [String: String]) {
        firstView = view
        queue.append(Item(op: "start", view: view, made: now(), last: now()))
        pump()
    }

    func phrase(_ text: String, view: [String: String]) {
        guard !ended else { return }   // after `end` or `drop` no word is taken on (the watch was told they are not sent)
        heard += 1
        if road == .talk {
            queue.append(Item(op: "phrase", text: text, view: view, made: now(), last: now(), phrases: 1))
        } else {
            think(text, view: view, at: now())
        }
        pump()
    }

    func end(why: String) {
        guard !ended else { return }
        ended = true
        if road == .talk { queue.append(Item(op: "end", why: why, made: now(), last: now())) } else { closeThought() }
        pump()
    }

    /// The watch is off for this account (a 501): nothing waiting is ever sent, so the watch's "not sent" stays true.
    /// Counted as dropped; this sender is done. A call already out may still land: counted dropped all the same.
    func drop() {
        dropped += waiting
        queue = []
        thought = nil
        ended = true
        noteOwed()
        onChange?()
    }

    /// Once a second: close a quiet thought, drop phrases older than 10 minutes, retry when due.
    func tick() {
        let t = now()
        if let th = thought, t.timeIntervalSince(th.last) >= TalkSender.quiet || t.timeIntervalSince(th.made) >= TalkSender.thoughtMax {
            closeThought()
        }
        let old = { (i: Item) in i.words && t.timeIntervalSince(i.made) > TalkSender.keep }   // start and end carry no words
        if let th = thought, old(th) { dropped += th.phrases; thought = nil }
        var restartNeeded = false
        queue = queue.enumerated().compactMap { pair -> Item? in
            let (n, item) = pair
            guard old(item), !(n == 0 && busy) else { return item }
            dropped += item.phrases
            if item.seq != nil { restartNeeded = true }   // tried, maybe landed: its number cannot be reused
            return nil
        }
        if restartNeeded { restart() }
        pump()
    }

    // MARK: the live road

    private func pump() {
        defer { noteOwed(); onChange?() }
        guard !busy, now() >= retryAt, canSend(), !queue.isEmpty else { return }
        if road == .talk, superseded, queue[0].op == "start" {   // not landed yet: going now would close the newer talk
            fallBack()
            guard !queue.isEmpty else { return }
        }
        if road == .say { return pumpSay() }
        if queue[0].seq == nil { queue[0].seq = nextSeq }
        let item = queue[0]
        var args: [String: AnyHashable] = ["talk": talk, "seq": item.seq!, "op": item.op]
        if item.op == "phrase" { args["text"] = item.text }
        if let v = item.view { args["view"] = v }
        if item.op == "end" { args["why"] = item.why }
        busy = true
        callAt = now()
        call("watch_talk", args) { [weak self] outcome, body in self?.talked(outcome, body) }
    }

    /// Any answer means the door was reached (a refusal too: else a refused last phrase would hold the watch for nothing).
    private func answered(_ outcome: DoorOutcome) {
        switch outcome {
        case .unreached, .late, .held, .broken: break
        default: unreachedSince = nil
        }
    }

    private func talked(_ outcome: DoorOutcome, _ body: Data?) {
        busy = false
        answered(outcome)
        guard road == .talk, let item = queue.first else { return pump() }
        let error = doorError(body)
        switch outcome {
        case .ok(let json):
            let r = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
            if let t = r?["taken"] as? Int { takenSeq = max(takenSeq, t) }
            delivered()
        case .refused where error.code == "out_of_order":
            // the next number: our last try landed after all; anything else: the door holds less (or more) than we
            // think, and what we no longer hold cannot be resent, so a new talk carries what we still have. `expected`
            // 0 is the door's word for a talk closed (10 quiet minutes, the 60-minute cap) or not on this account.
            // `closed: "lost"`: a newer start took over. Never restart it (two talks would close each other): fall back.
            if let e = error.expected, let seq = item.seq, e == seq + 1 {
                delivered()
            } else if error.expected == 0, error.closed == "lost" {
                fallBack()
                note = "A newer talk took over from this one. Its words go as one message per pause."
                onLost?()
            } else {
                restart()
            }
        case .switchedOff:
            fallBack()
        case .refused where TalkSender.noTalkDoor.contains(error.code ?? ""):
            fallBack()
        case .refused(let m) where error.code == "rate_limited" && item.op != "start":
            hold(60, m)   // the door's bound is a minute's: wait and keep the phrase
        case .refused(let m):
            note = m
            if item.op == "start" { fallBack() } else { dropped += queue.removeFirst().phrases }
        case .busy(let wait, let m):
            hold(wait, m)
        case .unreached, .late, .broken:
            retry(outcome)
        case .held:
            break   // never made: it goes when the pause ends (canSend)
        case .unpaired:
            note = "Not paired with your account"
        }
        pump()
    }

    private func hold(_ wait: TimeInterval, _ m: String) {
        retryAt = now().addingTimeInterval(wait)
        heldUntil = retryAt
        note = m
    }

    private func delivered() {
        let item = queue.removeFirst()
        nextSeq = (item.seq ?? nextSeq) + 1
        if item.op == "phrase" { sent += 1; ackedThisTalk += 1 }
        countTaken()
        backoff = 2
        note = nil
    }

    private func countTaken() {
        taken = takenBefore + min(max(takenSeq, 0), ackedThisTalk)   // phrases are seq 1 to n; start is 0
    }

    /// The door's `taken` for its current talk, from a watch_sync answer: the count catches up while he is quiet.
    func noteTaken(_ seq: Int, talk id: String) {
        guard id == talk, road == .talk else { return }   // the fallback road shows sent, never taken
        takenSeq = max(takenSeq, min(seq, nextSeq - 1))   // never past the last piece the door answered
        countTaken()
        onChange?()
    }

    private func restart() {
        if superseded { return fallBack() }
        takenBefore = taken
        takenSeq = 0
        ackedThisTalk = 0
        talk = TalkSender.newTalk()
        nextSeq = 0
        queue.removeAll { $0.op == "start" }
        for i in queue.indices { queue[i].seq = nil }
        queue.insert(Item(op: "start", view: firstView, made: now(), last: now()), at: 0)
    }

    private func retry(_ outcome: DoorOutcome) {
        if unreachedSince == nil { unreachedSince = callAt }
        retryAt = now().addingTimeInterval(backoff)
        backoff = min(backoff * 2, 30)
        note = (outcome == .broken ? DoorOutcome.brokenLine : "Web4 not reached") + ". Trying again."
    }

    // MARK: the fallback road

    private func fallBack() {
        road = .say
        taken = 0   // no reader confirms watch_say words: the watch shows "sent", never "taken"
        note = "Words go as one message per pause for this account for now"
        let waiting = queue.filter { $0.op == "phrase" }
        queue = []
        for p in waiting { think(p.text, view: p.view ?? [:], at: p.made) }
        if ended { closeThought() }
    }

    private func think(_ text: String, view: [String: String], at t: Date) {
        if thought == nil {
            thought = Item(op: "say", text: text, view: view, made: t, last: t, phrases: 1)
        } else {
            thought!.text += " " + text
            thought!.last = t
            thought!.phrases += 1
        }
    }

    /// A thought becomes one watch_say (more only past the door's 500 characters).
    private func closeThought() {
        guard let th = thought else { return }
        thought = nil
        let pieces = phrases(th.text.split(whereSeparator: \.isWhitespace).map(String.init), max: 500)
        for (n, text) in pieces.enumerated() {
            queue.append(Item(op: "say", text: text, view: th.view, made: th.made, last: th.last,
                              phrases: n == pieces.count - 1 ? th.phrases : 0))
        }
    }

    private func pumpSay() {
        let t = now()
        says.removeAll { t.timeIntervalSince($0) >= 3600 }
        guard says.count < TalkSender.sayPerHour else {
            return hold(says[0].addingTimeInterval(3600).timeIntervalSince(t), "60 messages from the watch this hour: words wait on the phone")
        }
        if queue[0].nonce == nil { queue[0].nonce = UUID().uuidString }   // a retry is the same message
        var args: [String: AnyHashable] = ["text": queue[0].text, "nonce": queue[0].nonce!]
        if let h = queue[0].view?["cardHandle"] { args["cardHandle"] = h }
        busy = true
        callAt = now()
        call("watch_say", args) { [weak self] outcome, body in self?.said(outcome, body) }
    }

    private func said(_ outcome: DoorOutcome, _ body: Data?) {
        busy = false
        answered(outcome)
        guard !queue.isEmpty else { return pump() }
        let code = doorError(body).code
        switch outcome {
        case .ok:
            sent += queue.removeFirst().phrases
            says.append(now())
            backoff = 2
            note = nil
        case .refused where code == "unknown_card":
            queue[0].view?["cardHandle"] = nil   // the card is gone; the words still go
        case .refused(let m) where code == "rate_limited":
            hold(300, m)
        case .refused(let m):
            dropped += queue.removeFirst().phrases
            note = m
        case .busy(let wait, let m):
            hold(wait, m)
        case .switchedOff:   // the phone drops what waits and stops the talk (Relay.settle): nothing more is sent
            retryAt = now().addingTimeInterval(60)
            note = DoorOutcome.offLine
        case .unreached, .late, .broken:
            retry(outcome)
        case .held:
            break
        case .unpaired:
            note = "Not paired with your account"
        }
        pump()
    }
}

/// Why each talk ended, the last 20, newest first (FAULTS 453). Kept on this phone in UserDefaults: a time and a plain
/// cause, never a word he said. A talk still open when the app is ended is named at the next launch.
struct TalkEnds {
    struct End: Codable, Equatable { var at: Date; var cause: String }
    static let cap = 20
    static let suspended = "The app was closed during the talk (seen when it next ran)"   // iOS, or his swipe
    private static let key = "talkEnds", openKey = "talkOpenSince", watchKey = "watchTalkEnds"
    private(set) var list: [End] = []
    private(set) var watchLog: [WatchTalkEnd] = []   // the watch's own last ends (update 20's TALKLOG), newest first
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, now: Date = Date()) {
        self.defaults = defaults
        list = defaults.data(forKey: TalkEnds.key).flatMap { try? JSONDecoder().decode([End].self, from: $0) } ?? []
        watchLog = defaults.data(forKey: TalkEnds.watchKey).flatMap { try? JSONDecoder().decode([WatchTalkEnd].self, from: $0) } ?? []
        if defaults.object(forKey: TalkEnds.openKey) != nil { add(TalkEnds.suspended, at: now) }
    }

    /// A talk is open: if the app is ended before its end is noted, the next launch says so.
    func opened(at t: Date) { defaults.set(t, forKey: TalkEnds.openKey) }

    /// The watch sends its whole log after each sync: keep the newest copy.
    mutating func watch(_ ends: [WatchTalkEnd]) {
        guard ends != watchLog else { return }
        watchLog = ends
        defaults.set(try? JSONEncoder().encode(ends), forKey: TalkEnds.watchKey)
    }

    mutating func add(_ cause: String, at t: Date) {
        list = Array(([End(at: t, cause: cause)] + list).prefix(TalkEnds.cap))
        defaults.set(try? JSONEncoder().encode(list), forKey: TalkEnds.key)
        defaults.removeObject(forKey: TalkEnds.openKey)
    }
}
