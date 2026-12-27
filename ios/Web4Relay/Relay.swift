import Combine
import CoreBluetooth
import Network
import UIKit
import UserNotifications

/// The Bluetooth central, the TCP side of the pipe, and the relay between the watch and Web4OS's watch door.
/// The only secret is the watch's credential, kept in the Keychain (CredentialStore). Everything runs on the main queue.
final class Relay: NSObject, ObservableObject {
    static let shared = Relay()

    static let service = CBUUID(string: "4B4B4ECA-8488-452D-B702-5F123379ECD9")
    static let down = CBUUID(string: "D6F8A73D-885D-48D1-843E-3939D11F4C22")   // phone to watch, write without response
    static let up = CBUUID(string: "2069F8C6-B949-4B37-9DB3-5108D394A0D1")     // watch to phone, notify
    static let apiHost: NWEndpoint.Host = "api.web4guru.com"
    static let apiPort: NWEndpoint.Port = 443
    private static let savedWatch = "watchIdentifier"   // iOS's id for the bonded watch; not a secret
    private static let savedName = "watchName"          // the paired watch's short name; not a secret
    static let ackWindow: TimeInterval = 9               // the watch ignores an ACK after its 10 s
    static let actDeadline: TimeInterval = 8             // a door call for an ACT is cut off inside the ACK window
    private static let savedTalk = "liveTalk"            // the Live talk switch; not a secret
    static let pageNames: [UInt8: String] = [0: "Home", 1: "Needs you", 2: "Now", 3: "Say it for me", 4: "The watch",
                                             5: "A card", 6: "Replies", 7: "Conversation"]
    /// TALK state 2 and 3 sentences (PIPE.md), shown on the watch and on this screen.
    static let talkWords: [UInt8: String] = [
        1: "Stopped: unlock your phone",
        2: "Stopped: allow speech in Web4 Relay",
        3: "Stopped: speech is not available on your phone",
        4: "Stopped: your phone is setting up speech. Try again in a minute.",
        5: "Words stay on your phone: pair Web4 Relay with your account",
        6: "Words stay on your phone: the watch is switched off for this account",
        7: "Stopped: the phone cannot read the watch's sound",
        8: "Stopped: speech failed on your phone",
        9: "Stopped: live talk is off in Web4 Relay",
        10: "Stopped: an hour is the most for one talk",
        11: "Words wait on your phone until Web4 is ready",
        12: "Stopped: Web4 has not turned the watch on for this account. Unsent words are dropped.",
        13: "Stopped: a newer talk took over. Its words went as messages.",
        15: "Stopped: Web4 was not reached for 10 minutes"]   // 14 is the watch's own (update 20)
    static let endWords: [String: String] = ["pressed": "You stopped it on the watch", "silence": "Quiet for 10 minutes",
                                             "limit": "60 minutes reached", "lost": "The watch and the phone lost each other",
                                             "battery": "The watch's battery is low or it is warm"]

    enum Link: String {
        case off = "Bluetooth is off"
        case unauthorized = "Bluetooth not allowed"
        case unpaired = "Not paired"
        case searching = "Searching for the watch"
        case connecting = "Waiting for the watch"
        case connected = "Connected, securing the link"   // the radio link only
        case paired = "Connected"      // encrypted, and the watch accepted: its PING arrived
        /// Connected, the button never searches (a bonded watch does not advertise: FAULTS 448); it offers to pair again.
        var pairButton: String { self == .connected || self == .paired ? "Pair again" : "Pair with the watch" }
    }

    /// Why a talk ended, beyond the watch's own four reasons (FAULTS 453). Shown on this screen; the door's `why` stays one
    /// of its five (`TalkSender.whyFor`, "lost" for all of these).
    enum EndCause {
        static let watchStopped = "The watch stopped sending: no sound got through for 3 seconds"
        static let notReached = "Web4 not reached: words waited 30 seconds"
        static let linkDropped = "The watch and the phone lost each other"
        static let suspended = "The app was suspended by iOS"
        static let noSound = "The watch held the sound 2 minutes: the phone took none"   // update 20's CLOSE 6
        static let heldTooLong = "The watch did not come back within 150 seconds"        // update 20: link gone, no re-OPEN
        static let lostOrder = "The phone lost the sound's order"
    }

    /// The cause as exactly as the phone knows it: the watch's CLOSE reason (6 also for a link drop), whether the link
    /// dropped, whether the app had stopped running (no tick for 5 s), and whether words waited unsent 30 s (the watch's
    /// "Web4 not reached" rule, also reason 6 on update 19).
    /// `holds`: an update 20 talk (9-byte OPEN), where 6 means two minutes with no sound taken and 8 is Web4 not reached.
    /// A link drop is named before a sleep: on update 19 the drop is what ended it (FIX1 S3).
    static func endCause(reason: UInt8, linkDropped: Bool, appAsleep: Bool, doorBehind: Bool, holds: Bool = false) -> String {
        if reason == PipeRouter.talkBroken { return EndCause.lostOrder }   // a numbered talk is held instead (endTalk)
        if !linkDropped, reason == 8 { return EndCause.notReached }
        if !linkDropped, reason == 6, holds { return appAsleep ? EndCause.suspended : EndCause.noSound }
        if !linkDropped, reason != 6 {
            return TalkSender.whyFor[reason].flatMap { endWords[$0] } ?? "The watch ended the talk (reason \(reason))"
        }
        if linkDropped { return EndCause.linkDropped }
        if appAsleep { return EndCause.suspended }
        return doorBehind ? EndCause.notReached : EndCause.watchStopped
    }

    /// Page 7 is the conversation on update 20 (a numbered talk); on update 19 it is the notice overlay (FIX1 S5).
    static func pageName(_ page: UInt8, numbered: Bool) -> String {
        page == 7 && !numbered ? "A notice" : pageNames[page] ?? "Other"
    }

    /// Pair again never drops a link that works, nor a talk (live, or held through a drop): FIX1 S4. A link whose watch
    /// has not PINGed for 45 s (it PINGs every 15 s) is dead though iOS shows it connected: Pair again runs (FIX2 S-a).
    static func pairRefusal(link: Link, talking: Bool, pingAge: TimeInterval) -> String? {
        if link == .paired { return pingAge < 45 ? "Connected" : nil }
        return talking ? "A talk is on. End it on the watch first." : nil
    }

    enum Account: Equatable {
        case none, paired(String), unpaired, switchedOff
        var text: String {
            switch self {
            case .none: return "Not paired"
            case .paired(let name): return "Paired: \(name)"
            case .unpaired: return "Unpaired"
            case .switchedOff: return DoorOutcome.offLine
            }
        }
    }

    @Published private(set) var link = Link.unpaired
    @Published private(set) var lastRelay: Date?
    @Published private(set) var account = Account.none
    @Published private(set) var lastSync: Date?
    @Published private(set) var lastAction: String?
    @Published private(set) var pairingNote: String?
    @Published private(set) var linkNote: String?        // why a search for the watch stopped
    @Published private(set) var talkEnds = TalkEnds()    // why the last 20 talks ended, newest first
    let speech = SpeechTest()

    /// The Live talk section of the screen: plain words and counts, never what was said beyond the words forming.
    struct TalkScreen: Equatable {
        var on = false
        var words = ""
        var heard = 0, sent = 0, taken = 0, waiting = 0, dropped = 0
        var fps = 0, lost = 0
        var road = "No talk yet"
        var note: String?
        var lastStop = "None"
    }
    @Published private(set) var talk = TalkScreen()
    @Published var talkAllowed = UserDefaults.standard.object(forKey: Relay.savedTalk) as? Bool ?? true {
        didSet { UserDefaults.standard.set(talkAllowed, forKey: Relay.savedTalk) }
    }
    private var live: LiveTalk?
    private var liveStream: UInt8?            // nil with `live` set: an update 20 talk held through a link drop
    private var liveNumber: UInt32?           // the watch's number for this talk (update 20's 9-byte OPEN)
    private var numberedWatch = false         // the last talk came numbered: page 7 is the conversation (update 20)
    private var afterSync: [() -> Void] = []  // presses that wait for the first sync since launch (FIX1 S6)
    private var pingedAt = Date.distantPast   // the watch's last PING: Pair again runs on a link 45 s without one (FIX2 S-a)
    private var holdUntil: Date?              // a held talk ends as lost if the watch has not opened it again by then
    private var finishing: [LiveTalk] = []   // ended by the watch, still making their last phrases
    private var senders: [TalkSender] = []   // the newest is this talk's; older ones still sending what they hold
    private var watchView: WatchView?
    private var formingView: [String: String]?
    private var lastPhrase = ""
    private var lastSyncJSON: Data?
    private var lineN = 0
    private var syncWaits = true             // false once the door refuses waitMs: poll as usual during a talk
    private var talkTimer: Timer?
    private var talkSent: (status: TalkStatus, at: Date)?
    private var talkQueued = false
    private var linkDropping = false          // the closes now come from a link drop, not from the watch
    private var lastTick = Date.distantPast   // the talk timer's last second, and when it last found a gap
    private var sleptAt = Date.distantPast
    private var behindSince: Date?            // words heard but not sent (state 1): the watch's "not reached" clock
    private var searchStarted: Date?

    private var central: CBCentralManager!
    private var watch: CBPeripheral?
    private var downChar: CBCharacteristic?
    private let router = PipeRouter()
    private var tcp: [UInt8: NWConnection] = [:]
    // shortcut: unbounded queue to the watch; fine for sync-sized answers, add backpressure before large downloads
    private var outbox: [Data] = []

    private let door = Door()
    private let store = CredentialStore()
    private var credential: String?
    private var cards: [String: CardButtons] = [:]
    private var gate = SyncGate()
    private var nonces = NonceBook()
    private var syncing = false
    private var syncAgain = false   // an action was delivered while a sync was out
    private var nextSyncAt = Date.distantPast
    private var pause = DoorPause()      // a 429's wait, or the watch not switched on for this account
    private var budget = CallBudget()    // 60 calls a minute a watch, the dispatcher's bound
    private var budgetUntil = Date.distantPast   // a call of the phone's own waits for room until then
    private var menu = PromptMenu()      // the prompt menu the watch was last sent, with its version
    private var takesZone = false        // the door's last sync answer said `takesZone: true`
    private var linkSeq: UInt16 = 0   // SYNC, LINE, TALK and HID frames: one counter, so each ACK names one frame
    let controls = ControlHost()      // phone control: frame 14 to the watch

    private override init() {
        super.init()
        credential = store.load()
        if credential != nil { account = .paired(UserDefaults.standard.string(forKey: Relay.savedName) ?? "Watch") }
        router.speechAllowed = { [weak self] in self?.speech.enabled ?? false }
        controls.wake = { [weak self] in self?.flush() }
        controls.linkUp = { [weak self] in self?.link == .paired }
        controls.nextSeq = { [weak self] in
            guard let self else { return 0 }
            self.linkSeq &+= 1
            return self.linkSeq
        }
        controls.post = { [weak self] in self?.perform([.send($0)]) }
        controls.door.open()
        speech.onWords = { [weak self] s, text in
            guard let self else { return }
            self.perform(self.router.speechWords(s, text, maxPayload: self.maxPayload))
        }
        speech.isLocked = { !UIApplication.shared.isProtectedDataAvailable }
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
            self?.speech.note("phone locked")
        }
        nc.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
            self?.speech.note("phone unlocked")
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.tryNow()
            self?.controls.door.wake()
        }
        // The restore identifier lets iOS keep the link and relaunch the app for it.
        central = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionRestoreIdentifierKey: "web4.relay.central"])
    }

    /// The Pair button: find the watch's pipe service and connect; iOS shows the six digits on first use. A watch iOS
    /// still holds connected under its bond does not advertise, so take it first; a search that finds nothing stops in 15 s.
    func pair() {
        guard central.state == .poweredOn else { return }
        if let refusal = Relay.pairRefusal(link: link, talking: live != nil, pingAge: Date().timeIntervalSince(pingedAt)) { linkNote = refusal; return }
        if let watch { central.cancelPeripheralConnection(watch) }
        watch = nil
        linkNote = nil
        UserDefaults.standard.removeObject(forKey: Relay.savedWatch)
        if let p = central.retrieveConnectedPeripherals(withServices: [Relay.service]).first {
            UserDefaults.standard.set(p.identifier.uuidString, forKey: Relay.savedWatch)
            return connect(p)
        }
        link = .searching
        central.scanForPeripherals(withServices: [Relay.service])
        let started = Date()
        searchStarted = started
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.searchStarted == started, self.link == .searching else { return }
            self.central.stopScan()
            self.link = .unpaired
            self.linkNote = "The watch was not found. Wake it and tap Pair again; if it is still not found, restart the watch (hold its side button)."
        }
    }

    private var maxPayload: Int {
        (watch?.maximumWriteValueLength(for: .withoutResponse) ?? 20) - Frame.headerSize
    }

    private func connect(_ p: CBPeripheral) {
        watch = p
        searchStarted = nil
        linkNote = nil
        p.delegate = self
        link = .connecting
        // A connection request never times out: iOS connects whenever the watch advertises, even with the app asleep.
        central.connect(p, options: [CBConnectPeripheralOptionRequiresANCS: true])
    }

    private func reconnectKnown() {
        if let watch {   // restored by iOS
            if watch.state == .connected { watch.discoverServices([Relay.service]) } else { connect(watch) }
            return
        }
        if let id = UserDefaults.standard.string(forKey: Relay.savedWatch).flatMap(UUID.init(uuidString:)),
           let p = central.retrievePeripherals(withIdentifiers: [id]).first {
            return connect(p)
        }
        if let p = central.retrieveConnectedPeripherals(withServices: [Relay.service]).first {
            return connect(p)
        }
        link = .unpaired
    }

    private func dropLink() {
        if link == .paired || link == .connected { link = .connecting }
        downChar = nil
        outbox = []
        controls.linkDropped()
        linkDropping = true
        perform(router.linkDropped())
        linkDropping = false
    }

    private func perform(_ actions: [PipeAction]) {
        for action in actions {
            switch action {
            case .send(let frame):
                outbox.append(frame.bytes)
            case .openAPI(let s):
                openAPI(s)
            case .writeAPI(let s, let data):
                lastRelay = Date()
                tcp[s]?.send(content: data, completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if error == nil { self.perform(self.router.apiDelivered(s)) } else { self.apiEnded(s, failed: true) }
                })
            case .closeAPI(let s):
                tcp.removeValue(forKey: s)?.cancel()
            case .speech(let s, let opus):
                speech.packet(s, opus)
            case .closeSpeech:
                speech.close()
            case .action(let a):
                handle(a)
            case .watchAck(let seq, let code):
                if !controls.answer(seq: seq, code: code), code != 0 { lastAction = "The watch could not read the last sync" }
            case .openTalk(let s, let format, number: let number, resume: let resume):
                openTalk(s, format, number: number, resume: resume)
            case .talkLog(let ends):
                talkEnds.watch(ends)
            case .key(let frame):
                controls.keyFrame(frame)
            case .talk(_, let payload):
                live?.frame(payload)
            case .closeTalk(_, let reason):
                endTalk(reason)
            case .view(let v):
                watchView = v
            }
        }
        flush()
    }

    private func flush() {
        guard let watch, let downChar else { return }
        Relay.drain(&outbox, hid: controls.nextFrame, canWrite: { watch.canSendWriteWithoutResponse },
                    write: { watch.writeValue($0, for: downChar, type: .withoutResponse) })
    }

    /// Phone control goes before the outbox: a download's backlog would make a press late after its age was written.
    static func drain(_ outbox: inout [Data], hid: () -> Data?, canWrite: () -> Bool, write: (Data) -> Void) {
        while canWrite(), let next = hid() ?? (outbox.isEmpty ? nil : outbox.removeFirst()) { write(next) }
    }

    private func openAPI(_ s: UInt8) {
        let c = NWConnection(host: Relay.apiHost, port: Relay.apiPort, using: .tcp)
        tcp[s] = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c, self.tcp[s] === c else { return }
            switch state {
            case .ready:
                self.perform(self.router.apiReady(s))
                self.receive(s, c)
            case .failed, .waiting:
                self.apiEnded(s, failed: true)
            default:
                break
            }
        }
        c.start(queue: .main)
    }

    private func receive(_ s: UInt8, _ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self, self.tcp[s] === c else { return }
            if let data, !data.isEmpty {
                self.lastRelay = Date()
                self.perform(self.router.apiReceived(s, data, maxPayload: self.maxPayload))
            }
            if isComplete || error != nil {
                self.apiEnded(s, failed: error != nil)
            } else {
                self.receive(s, c)
            }
        }
    }

    private func apiEnded(_ s: UInt8, failed: Bool) {
        tcp.removeValue(forKey: s)?.cancel()
        perform(router.apiClosed(s, failed: failed))
    }
}

extension Relay: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let p = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first {
            watch = p
            p.delegate = self
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: reconnectKnown()
        case .unauthorized: link = .unauthorized; dropLink()
        default: link = .off; dropLink()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        central.stopScan()
        UserDefaults.standard.set(p.identifier.uuidString, forKey: Relay.savedWatch)
        connect(p)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        p.discoverServices([Relay.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        dropLink()
        if p == watch { connect(p) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        dropLink()
        if p == watch { connect(p) }
    }
}

extension Relay: CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = p.services?.first(where: { $0.uuid == Relay.service }) else { return }
        p.discoverCharacteristics([Relay.down, Relay.up], for: service)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        downChar = service.characteristics?.first { $0.uuid == Relay.down }
        // Subscribing needs an encrypted link, so this is where iOS asks to pair the first time.
        if let up = service.characteristics?.first(where: { $0.uuid == Relay.up }) { p.setNotifyValue(true, for: up) }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        if c.uuid == Relay.up, c.isNotifying { link = .connected }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard c.uuid == Relay.up, let value = c.value else { return }
        let ping = Frame(value).flatMap { $0.type == .ping ? $0 : nil }
        if ping != nil { perform(router.closeOrphanTalkOnce()) }   // before the PONG, so a re-OPEN can never cross it
        perform(router.receive(value))
        if let ping { pinged(); controls.ping(ping.payload) }
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        flush()
    }
}

// The relay to Web4OS. The watch's PING every 15 s wakes the app in the background: it is the only tick.
extension Relay {
    /// "Pairing code" from his Account page: trade it once for the watch's credential.
    func pairAccount(code: String) {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { pairingNote = "Type the pairing code from your Account page."; return }
        pairingNote = "Pairing..."
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }   // for "Open on phone"
        callDoor("watch_pair_redeem", ["code": code], credential: nil) { [weak self] outcome, _ in
            guard let self else { return }
            switch outcome {
            case .ok(let json):
                let result = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
                guard let cred = result?["credential"] as? String, !cred.isEmpty, self.store.save(cred) else {
                    self.pairingNote = "The phone could not keep the pairing. Make a new code and try again."
                    return
                }
                // the name is a machine id; show only its last part, as the Account page does
                let name = "Watch " + ((result?["name"] as? String)?.split(separator: "-").last.map(String.init) ?? "")
                UserDefaults.standard.set(name, forKey: Relay.savedName)
                self.credential = cred
                self.account = .paired(name)
                self.pairingNote = nil
                self.pause.tryNow()   // a new pairing tries now, even inside a 501's wait
                self.nextSyncAt = .distantPast
                if self.link == .paired { self.gate.reset(); self.sync() }
            case .refused(let m), .busy(_, let m): self.pairingNote = m
            case .switchedOff: self.pairingNote = DoorOutcome.offLine
            case .broken: self.pairingNote = DoorOutcome.brokenLine + ". Try again."
            case .unpaired, .unreached, .late, .held: self.pairingNote = "Web4 could not be reached. Try again."
            }
        }
    }

    /// Forget the credential on this phone. (The watch can also be removed on the Account page.)
    func unpairAccount() {
        store.delete()
        credential = nil
        account = .none
        cards = [:]
        gate.reset()
        UserDefaults.standard.removeObject(forKey: Relay.savedName)
    }

    fileprivate func pinged() {
        pingedAt = Date()
        if link == .connected {   // the first PING: the link is encrypted and the watch accepted
            link = .paired
            gate.reset()
            nextSyncAt = .distantPast
        }
        if Date() >= nextSyncAt { sync() }
    }

    /// He opened the app: if the watch is off for this account, ask once now (Web4 may have turned it on since).
    private func tryNow() {
        guard account == .switchedOff else { return }
        pause.tryNow()
        nextSyncAt = .distantPast
        sync()
    }

    private func sync() {
        guard let credential, pause.open(at: Date()) else { return }
        guard !syncing else { syncAgain = true; return }   // one sync out at a time: never two held
        syncing = true
        // during a talk the call waits up to 8 s for the CEO's next reply, back to back, so it reaches the watch at once
        let waiting = live != nil && syncWaits
        let zone = takesZone ? TimeZone.current.identifier : nil
        let args = Relay.syncArgs(lineN: lineN, wait: waiting, zone: zone)
        let asked = Date(), lineBefore = lineN
        callDoor("watch_sync", args, credential: credential) { [weak self] outcome, _ in
            guard let self else { return }
            self.syncing = false
            defer {
                if self.syncAgain {
                    self.syncAgain = false
                    self.sync()
                } else if self.live != nil, self.syncWaits || self.senders.last?.behind == true {
                    // held back to back; on a door that takes no wait, every 10 s while the team has not read every phrase
                    let gap = self.syncWaits ? Relay.heldSyncGap(outcome, waited: Date().timeIntervalSince(asked), newLine: self.lineN > lineBefore) : 10
                    let delay = max(asked.addingTimeInterval(gap), self.pause.until).timeIntervalSinceNow   // a 429 waits its time
                    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay)) { [weak self] in
                        if self?.live != nil { self?.sync() }
                    }
                }
                let presses = self.afterSync
                self.afterSync = []
                presses.forEach { $0() }
            }
            switch outcome {
            case .ok(let json):
                _ = self.pause.note(outcome, at: Date())
                self.lastSync = Date()
                if case .switchedOff = self.account { self.account = .paired(UserDefaults.standard.string(forKey: Relay.savedName) ?? "Watch") }
                self.cards = CardButtons.from(syncResult: json)
                let result = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
                let poll = result?["nextPollSec"] as? Int ?? 300
                self.nextSyncAt = Date().addingTimeInterval(TimeInterval(min(max(poll, 60), 3600)))
                self.lineN = (result?["line"] as? [String: Any])?["n"] as? Int ?? self.lineN
                self.takesZone = Relay.takesZone(json)
                // the door's count of what the team read in its current talk: "taken" catches up while he is quiet
                if let t = Relay.doorTalk(json) { self.senders.forEach { $0.noteTaken(t.taken, talk: t.id) } }
                self.lastSyncJSON = json
                self.sendSync(json)
            case .refused where zone != nil:   // the door no longer takes the zone: never send it again unasked
                self.takesZone = false
                self.nextSyncAt = .distantPast
            case .refused where waiting:   // the door takes no wait: poll at its own pace, even during a talk
                self.syncWaits = false
                self.nextSyncAt = Date().addingTimeInterval(60)
            default:
                self.settle(outcome)
                self.nextSyncAt = max(Date().addingTimeInterval(60), self.pause.until)
            }
        }
    }

    /// The pause between held syncs in a talk, counted from when the last was asked: 2 s after one that held or brought
    /// a new line, 5 s after a failure, 15 s when the door answered at once with nothing new (the door holds one wait a
    /// watch: another call holds it, so back off rather than spin).
    static func heldSyncGap(_ outcome: DoorOutcome, waited: TimeInterval, newLine: Bool) -> TimeInterval {
        guard case .ok = outcome else { return 5 }
        return waited < 1 && !newLine ? 15 : 2
    }

    /// watch_sync's args: `after` on every sync, the 8 s wait only in a talk, the zone only once the door takes it.
    static func syncArgs(lineN: Int, wait: Bool, zone: String?) -> [String: AnyHashable] {
        var args: [String: AnyHashable] = ["after": lineN]
        if wait { args["waitMs"] = 8000 }
        if let zone { args["zone"] = zone }
        return args
    }

    static func takesZone(_ syncResult: Data) -> Bool {
        ((try? JSONSerialization.jsonObject(with: syncResult)) as? [String: Any])?["takesZone"] as? Bool == true
    }

    /// The door's current talk in a sync answer (`talk: {id, taken}`, only for a business on the talk switch), or nil.
    static func doorTalk(_ syncResult: Data) -> (id: String, taken: Int)? {
        let t = ((try? JSONSerialization.jsonObject(with: syncResult)) as? [String: Any])?["talk"] as? [String: Any]
        guard let id = t?["id"] as? String, let taken = t?["taken"] as? Int else { return nil }
        return (id, taken)
    }

    private func sendSync(_ json: Data) {
        guard link == .paired else { return }
        guard let frames = Frame.sync(seq: linkSeq &+ 1, json: json, maxPayload: maxPayload) else {
            lastAction = "The sync was too large for the watch"
            return
        }
        guard gate.shouldSend(json) else { return }   // never the same answer twice
        menu = PromptMenu.from(syncResult: json)      // the menu the watch will draw, with its version
        linkSeq &+= 1
        perform(frames.map { .send($0) })
    }

    private func handle(_ a: WatchAction, started: Date = Date(), looked: Bool = false) {
        // a card it has not seen before the first sync since launch: sync, then look again, once
        if !looked, DoorStep.syncFirst(a, cards: cards, synced: lastSync != nil), credential != nil, pause.open(at: Date()) {
            afterSync.append { [weak self] in self?.handle(a, started: started, looked: true) }
            return sync()
        }
        let finish: (DoorOutcome?, UInt8, String?) -> Void = { [weak self] outcome, code, line in
            guard let self else { return }
            let late = Date().timeIntervalSince(started) > Relay.ackWindow
            var actions: [PipeAction] = []
            if !late { actions.append(.send(.ack(a.seq, code))) }
            let say = line ?? (late && code == 0 ? "That went through after all." : nil)
            if let say {
                self.linkSeq &+= 1
                actions.append(.send(.line(seq: self.linkSeq, buzz: 1, from: "Web4", text: say, maxPayload: self.maxPayload)))
            }
            self.perform(actions)
            let what = [1: "Card answer", 2: "Open on phone", 3: "Prompt", 7: "Words"][Int(a.kind)] ?? "Action"
            let unreached = outcome == .broken ? DoorOutcome.brokenLine : "Web4 not reached"   // the watch gets ACK 2 either way (FIX2 S-c)
            self.lastAction = "\(what): " + (code == 0 ? "sent" : code == 1 ? "refused" + (line.map { " (\($0))" } ?? "") : unreached)
            if let outcome { self.settle(outcome) }
            if code == 0, outcome != nil { self.sync() }   // after each delivered action
        }
        // a tap on a menu the door no longer has: sync again so the watch draws the new one
        let menuChanged: () -> Void = { [weak self] in
            finish(nil, 1, DoorStep.menuChanged)
            self?.gate.reset()
            self?.sync()
        }
        if looked, lastSync == nil { return finish(nil, 2, nil) }   // that sync did not answer: Web4 not reached, not "gone"
        switch DoorStep.step(for: a, cards: cards, menu: menu, nonces: &nonces, paired: credential != nil) {
        case .refuse(let m) where m == DoorStep.menuChanged:
            menuChanged()
        case .refuse(let m):
            finish(nil, 1, m)
        case .notify(let handle):
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                DispatchQueue.main.async {
                    guard settings.authorizationStatus == .authorized, let url = DoorStep.cardURL(handle) else {
                        return finish(nil, 1, "Allow notifications for Web4 Relay in the phone's Settings.")
                    }
                    let content = UNMutableNotificationContent()
                    content.title = "Open this card in Web4"
                    content.body = "Tap to see it on your phone."
                    content.userInfo = ["url": url.absoluteString]
                    let request = UNNotificationRequest(identifier: "card-\(a.seq)", content: content, trigger: nil)
                    UNUserNotificationCenter.current().add(request) { error in
                        DispatchQueue.main.async { finish(nil, error == nil ? 0 : 1, error == nil ? nil : "The phone could not show the card.") }
                    }
                }
            }
        case .door(let command, let args, let key):
            guard let credential else {
                return finish(nil, 2, "Open Web4 Relay on your phone and pair it with your account.")
            }
            guard pause.open(at: Date()) else { return finish(nil, 1, pause.line) }
            callDoor(command, args, credential: credential, deadline: Relay.actDeadline, pressed: true) { [weak self] outcome, body in
                guard let self else { return }
                if let key {
                    switch outcome {
                    case .ok, .refused: self.nonces.settle(key)   // the door answered: the turn is decided
                    default: break                                // keep the nonce: a retry is the same turn
                    }
                }
                // the door's "That prompt is no longer on the menu." (its menu changed since the watch drew it)
                if args["fromMenu"] != nil, case .refused = outcome, doorError(body).code == "invalid_input" { return menuChanged() }
                // a card the door says is answered on the phone (approve_on_phone, change_on_phone, open_on_phone): its
                // plain line goes to the watch with ACK 1, and nothing is retried
                let (code, line) = outcome.ack
                finish(outcome, code, line)
            }
        }
    }

    /// What every door call's outcome changes beyond its own answer.
    private func settle(_ outcome: DoorOutcome) {
        if pause.note(outcome, at: Date()) {
            unpairAccount()
            account = .unpaired   // shown until he pairs again; no call is made without a credential
        }
        if case .switchedOff = outcome {   // not on the watch's switch: say so, keep the pairing, call again only later
            account = .switchedOff
            nextSyncAt = pause.until
            dropWords()
        }
    }

    /// The watch is off for this account: no word waits to be sent later (the app may be ended, the switch may stay off),
    /// so the watch's line can say they are not sent and be true. A live talk stops with that line (why 12).
    private func dropWords() {
        senders.forEach { $0.drop() }
        finishing.forEach { $0.cancel() }
        finishing = []
        guard live != nil else { return }
        live?.cancel()
        stopTalk(12)
    }

    /// Every call runs inside background time, so the Bluetooth event that woke the app can finish it. A watch's call
    /// waits for room in its 60 a minute; a press that finds none is answered at once instead.
    private func callDoor(_ command: String, _ args: [String: AnyHashable], credential: String?, deadline: TimeInterval? = nil,
                          pressed: Bool = false, done: @escaping (DoorOutcome, Data?) -> Void) {
        if credential != nil, let wait = budget.take(at: Date(), pressed: pressed) {
            if pressed { return done(CallBudget.full, nil) }   // answers this press; pauses no other call
            budgetUntil = max(budgetUntil, Date().addingTimeInterval(wait))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                // a 429 or a 501 that came while it waited holds it too: never made, its caller waits for the pause
                guard self.pause.open(at: Date()) else { return done(.held, nil) }
                self.callDoor(command, args, credential: credential, deadline: deadline, done: done)
            }
            return
        }
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "web4.door") { UIApplication.shared.endBackgroundTask(task) }
        door.call(command, args, credential: credential, deadline: deadline) { outcome, body in
            done(outcome, body)
            UIApplication.shared.endBackgroundTask(task)
        }
    }
}

// Live talk (piece 5): the watch's sound to words on this phone, each phrase to the door. PIPE.md "Target 4".
extension Relay {
    private func openTalk(_ s: UInt8, _ format: UInt8, number: UInt32, resume: Bool) {
        if self.live != nil, liveStream == nil {   // a talk held through a link drop (update 20, contract 4)
            if resume, number == liveNumber { return resumeTalk(s) }
            endHeld()   // another talk: the held one is over
        }
        guard talkAllowed else { return refuseTalk(s, 9) }
        guard !pause.off(at: Date()) else { return refuseTalk(s, 12) }   // the watch is off for this account: no words kept
        guard let live = LiveTalk.onDevice(format: format) else { return refuseTalk(s, 7) }
        let sender = TalkSender(call: { [weak self] command, args, done in
            guard let self else { return }
            self.callDoor(command, args, credential: self.credential) { outcome, body in
                // a 501 to watch_talk means only that the door lacks it: the fallback road decides the rest
                if command == "watch_talk", case .switchedOff = outcome {} else { self.settle(outcome) }
                done(outcome, body)
            }
        })
        sender.canSend = { [weak self] in self.map { $0.credential != nil && $0.pause.open(at: Date()) } ?? false }
        sender.onChange = { [weak self] in self?.talkChanged() }
        sender.onLost = { [weak self, weak sender] in
            if let self, let sender, sender === self.senders.last { self.lostTalk() }
        }
        live.isLocked = { !UIApplication.shared.isProtectedDataAvailable }
        live.onPartial = { [weak self] text in
            guard let self else { return }
            if self.formingView == nil, !text.isEmpty { self.formingView = self.doorView() }   // the view at its first word
            self.talk.words = text
            self.talkChanged()
        }
        live.onPhrase = { [weak self, weak sender] text in
            guard let self, let sender else { return }
            sender.phrase(text, view: self.formingView ?? self.doorView())
            self.formingView = nil
            self.lastPhrase = text
        }
        live.onStop = { [weak self] why in self?.stopTalk(why) }
        if let why = live.start() { return refuseTalk(s, why) }
        self.live = live
        liveStream = s
        liveNumber = number == 0 ? nil : number
        numberedWatch = number != 0
        holdUntil = nil
        speechMaxBacklog = 30
        senders.forEach { $0.superseded = true }   // older talks finish as messages, never by opening a talk again
        senders.append(sender)
        talkEnds.opened(at: Date())
        lastTick = Date()
        behindSince = nil
        lastPhrase = ""
        formingView = nil
        talk = TalkScreen(on: true, road: "As you speak", lastStop: talk.lastStop)
        sender.start(view: doorView())
        perform(router.talkReady(s))
        if talkTimer == nil {
            talkTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.talkTick() }
        }
        sync()
    }

    /// The talk cannot start: tell the watch why (it stops its microphone), then close the stream.
    private func refuseTalk(_ s: UInt8, _ why: UInt8) {
        talk.lastStop = Relay.talkWords[why] ?? "Stopped"
        talkEnds.add(talk.lastStop, at: Date())
        sendTalk(TalkStatus(state: 2, why: why, text: talk.lastStop), now: true)
        perform(router.talkStopped(s, .refused))
    }

    /// The same talk again after a gap: the same door talk, sender and recogniser; the stream's frames from seq 1. Held
    /// sound comes at up to twice real time, so the iOS 26 analyzer may fall up to the hold behind (contract 6).
    private func resumeTalk(_ s: UInt8) {
        liveStream = s
        holdUntil = nil
        speechMaxBacklog = 150
        talk.on = true
        perform(router.talkReady(s))
        talkChanged()
        sync()
    }

    /// Update 20 holds the talk through a link drop and opens it again: keep everything for 150 s.
    private func holdTalk() {
        liveStream = nil
        holdUntil = Date().addingTimeInterval(150)
        talkChanged()
    }

    /// No re-OPEN within 150 s (or another talk came): end the held talk as lost.
    private func endHeld() {
        guard live != nil, liveStream == nil else { return }
        finishTalk(why: "lost", cause: EndCause.heldTooLong, at: Date())
    }

    /// The phone stops a running talk (recognition refused or failed): the watch first, then the door's end.
    private func stopTalk(_ why: UInt8) {
        guard live != nil else { return }
        let s = liveStream
        live = nil
        liveStream = nil
        liveNumber = nil
        holdUntil = nil
        senders.last?.end(why: why == 10 ? "limit" : "lost")
        talk.on = false
        talk.words = ""
        talk.lastStop = Relay.talkWords[why] ?? "Stopped"
        talkEnds.add(talk.lastStop, at: Date())
        var st = status()
        st.state = 2
        st.why = why
        st.text = talk.lastStop
        guard let s else { return }   // held: the link is down, the watch ends its own talk
        sendTalk(st, now: true)
        perform(router.talkStopped(s))
    }

    /// The watch ended the talk (or the link dropped): finish the last words, then tell the door, with the watch's why.
    private func endTalk(_ reason: UInt8) {
        guard live != nil else { return }
        // update 20 opens the same talk again, after a link drop or after the CLOSE 3 for a broken order (FIX1 S3)
        if linkDropping || reason == PipeRouter.talkBroken, liveNumber != nil { return holdTalk() }
        let now = Date()
        finishTalk(why: TalkSender.whyFor[reason] ?? "lost",
                   cause: Relay.endCause(reason: reason, linkDropped: linkDropping,
                                         appAsleep: now.timeIntervalSince(lastTick) > 5 || now.timeIntervalSince(sleptAt) < 5,
                                         doorBehind: behindSince.map { now.timeIntervalSince($0) >= 25 } ?? false,
                                         holds: liveNumber != nil),
                   at: now)
    }

    private func finishTalk(why: String, cause: String, at now: Date) {
        guard let live else { return }
        self.live = nil
        liveStream = nil
        liveNumber = nil
        holdUntil = nil
        talk.on = false
        talk.lastStop = cause
        talkEnds.add(cause, at: now)
        finishing.append(live)
        let sender = senders.last
        live.end { [weak self, weak live] in
            sender?.end(why: why)
            self?.finishing.removeAll { $0 === live }
            self?.talk.words = ""
        }
    }

    /// A newer talk took this one over at the door (`closed: "lost"`): stop the microphone with a plain CLOSE (the watch
    /// says "Stopped: the phone ended the talk"), keep its last words as messages, and never open it again.
    private func lostTalk() {
        guard let live else { return }
        let s = liveStream
        self.live = nil
        liveStream = nil
        liveNumber = nil
        holdUntil = nil
        talk.on = false
        talk.lastStop = Relay.talkWords[13]!
        talkEnds.add(talk.lastStop, at: Date())
        finishing.append(live)
        let sender = senders.last
        live.end { [weak self, weak live] in
            sender?.end(why: "lost")   // on the message road: closes the last thought, calls no watch_talk
            self?.finishing.removeAll { $0 === live }
            self?.talk.words = ""
        }
        var st = status()   // the reason first (the watch shows a state 2's text), then the CLOSE
        st.state = 2
        st.why = 13
        st.text = talk.lastStop
        guard let s else { return }
        sendTalk(st, now: true)
        perform(router.talkStopped(s))
    }

    private func talkTick() {
        let now = Date()
        if live != nil, now.timeIntervalSince(lastTick) > 5 { sleptAt = now }   // the app was not running: no tick for 5 s
        lastTick = now
        if let h = holdUntil, now >= h { endHeld() }
        if live != nil, senders.last?.unreached(for: TalkSender.keep) == true { stopTalk(15) }   // the hold has its end
        live?.tick()
        senders.forEach { $0.tick() }
        let current = senders.last
        senders.removeAll { $0.idle && $0 !== current }
        talkChanged()
        if live == nil, finishing.isEmpty, senders.allSatisfy(\.idle) {
            talkTimer?.invalidate()
            talkTimer = nil
        }
    }

    /// The bar's state from this talk's counts.
    private func status() -> TalkStatus {
        let sender = senders.last
        var st = TalkStatus(state: 1, why: 0, heard: sender?.heardForWatch ?? 0, sent: sender?.sent ?? 0, taken: sender?.taken ?? 0,
                            text: String((talk.words.isEmpty ? lastPhrase : talk.words).suffix(24)))
        // held by a 429, the door's rate limit or the 60 a minute, the door not reached for 20 s, or words owed 20 s on the
        // watch's own clock (a slow door: FIX2 M1; held until all are sent, so it cannot flap): say the words wait
        // (a 501 stops the talk: why 12)
        let held = !pause.open(at: Date()) || Date() < budgetUntil || sender?.held == true
            || sender?.unreached(for: TalkSender.unreachedHold) == true || sender?.owed(for: TalkSender.unreachedHold) == true
        if credential == nil { st.state = 3; st.why = 5 }
        else if held { st.state = 3; st.why = 11 }   // text stays his words (PIPE.md); the line is the why's
        return st
    }

    private func talkChanged() {
        if let sender = senders.last {
            talk.heard = sender.heard
            talk.sent = sender.sent
            talk.taken = sender.taken
            talk.waiting = sender.waiting
            talk.dropped = sender.dropped
            talk.road = holdUntil != nil ? "Holding: waiting for the watch to come back"
                : sender.road == .talk ? "As you speak" : "One message per pause"
            talk.note = sender.note
        }
        if let live {
            talk.fps = live.fps
            talk.lost = live.dropped
            let st = status()
            behindSince = st.state == 1 && st.heard > st.sent ? (behindSince ?? Date()) : nil
            sendTalk(st)
        }
    }

    /// TALK to the watch on each change, at most twice a second; a stop goes at once.
    private func sendTalk(_ st: TalkStatus, now: Bool = false) {
        guard link == .paired, now || st != talkSent?.status else { return }
        let wait = 0.5 - Date().timeIntervalSince(talkSent?.at ?? .distantPast)
        if !now, wait > 0 {
            if !talkQueued {
                talkQueued = true
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                    self?.talkQueued = false
                    self?.talkChanged()
                }
            }
            return
        }
        talkSent = (st, Date())
        linkSeq &+= 1
        perform([.send(.talk(seq: linkSeq, st, maxPayload: maxPayload))])
    }

    /// What he is looking at, for the door: the page in words, the card's handle, and its title from the last sync.
    private func doorView() -> [String: String] {
        guard let v = watchView else { return ["page": "Unknown"] }
        var out = ["page": Relay.pageName(v.page, numbered: numberedWatch)]
        let r = lastSyncJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let cards = r?["cards"] as? [[String: Any]] ?? [], now = r?["now"] as? [[String: Any]] ?? []
        var title: String?
        if !v.id.isEmpty {
            out["cardHandle"] = v.id
            title = cards.first { $0["handle"] as? String == v.id }?["title"] as? String
        } else if v.row >= 100, Int(v.row) - 100 < now.count {
            title = now[Int(v.row) - 100]["title"] as? String
        } else if Int(v.row) < cards.count {
            out["cardHandle"] = cards[Int(v.row)]["handle"] as? String
            title = cards[Int(v.row)]["title"] as? String
        }
        if let title { out["title"] = String(utf16Prefix(title[...], 160)) }
        return out
    }
}
