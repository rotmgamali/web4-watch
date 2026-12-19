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

    enum Link: String {
        case off = "Bluetooth is off"
        case unauthorized = "Bluetooth not allowed"
        case unpaired = "Not paired"
        case searching = "Searching for the watch"
        case connecting = "Waiting for the watch"
        case connected = "Connected"   // the radio link only
        case paired = "Paired"         // encrypted, and the watch accepted: its PING arrived
    }

    enum Account: Equatable {
        case none, paired(String), unpaired, switchedOff
        var text: String {
            switch self {
            case .none: return "Not paired"
            case .paired(let name): return "Paired: \(name)"
            case .unpaired: return "Unpaired"
            case .switchedOff: return "The watch is switched off for this account"
            }
        }
    }

    @Published private(set) var link = Link.unpaired
    @Published private(set) var lastRelay: Date?
    @Published private(set) var account = Account.none
    @Published private(set) var lastSync: Date?
    @Published private(set) var lastAction: String?
    @Published private(set) var pairingNote: String?
    let speech = SpeechTest()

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
    private var blockedUntil = Date.distantPast
    private var busyLine = ""
    private var linkSeq: UInt16 = 0   // SYNC and LINE frames

    private override init() {
        super.init()
        credential = store.load()
        if credential != nil { account = .paired(UserDefaults.standard.string(forKey: Relay.savedName) ?? "Watch") }
        router.speechAllowed = { [weak self] in self?.speech.enabled ?? false }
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
        // The restore identifier lets iOS keep the link and relaunch the app for it.
        central = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionRestoreIdentifierKey: "web4.relay.central"])
    }

    /// The Pair button: find the watch's pipe service and connect; iOS shows the six digits on first use.
    func pair() {
        guard central.state == .poweredOn else { return }
        if let watch { central.cancelPeripheralConnection(watch) }
        watch = nil
        UserDefaults.standard.removeObject(forKey: Relay.savedWatch)
        link = .searching
        central.scanForPeripherals(withServices: [Relay.service])
    }

    private var maxPayload: Int {
        (watch?.maximumWriteValueLength(for: .withoutResponse) ?? 20) - Frame.headerSize
    }

    private func connect(_ p: CBPeripheral) {
        watch = p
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
        perform(router.linkDropped())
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
            case .watchAck(_, let code):
                if code != 0 { lastAction = "The watch could not read the last sync" }
            }
        }
        flush()
    }

    private func flush() {
        guard let watch, let downChar else { return }
        while !outbox.isEmpty, watch.canSendWriteWithoutResponse {
            watch.writeValue(outbox.removeFirst(), for: downChar, type: .withoutResponse)
        }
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
        perform(router.receive(value))
        if Frame(value)?.type == .ping { pinged() }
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
        callDoor("watch_pair_redeem", ["code": code], credential: nil) { [weak self] outcome in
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
                self.nextSyncAt = .distantPast
                if self.link == .paired { self.gate.reset(); self.sync() }
            case .refused(let m), .busy(_, let m): self.pairingNote = m
            case .switchedOff: self.pairingNote = "The watch is switched off for this account"
            case .unpaired, .unreached: self.pairingNote = "Web4 could not be reached. Try again."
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
        if link == .connected {   // the first PING: the link is encrypted and the watch accepted
            link = .paired
            gate.reset()
            nextSyncAt = .distantPast
        }
        if Date() >= nextSyncAt { sync() }
    }

    private func sync() {
        guard let credential, Date() >= blockedUntil else { return }
        guard !syncing else { syncAgain = true; return }
        syncing = true
        callDoor("watch_sync", [:], credential: credential) { [weak self] outcome in
            guard let self else { return }
            self.syncing = false
            defer { if self.syncAgain { self.syncAgain = false; self.sync() } }
            switch outcome {
            case .ok(let json):
                self.lastSync = Date()
                if case .switchedOff = self.account { self.account = .paired(UserDefaults.standard.string(forKey: Relay.savedName) ?? "Watch") }
                self.cards = CardButtons.from(syncResult: json)
                let poll = ((try? JSONSerialization.jsonObject(with: json)) as? [String: Any])?["nextPollSec"] as? Int ?? 300
                self.nextSyncAt = Date().addingTimeInterval(TimeInterval(min(max(poll, 60), 3600)))
                self.sendSync(json)
            case .switchedOff:
                self.account = .switchedOff
                self.nextSyncAt = Date().addingTimeInterval(3600)
            default:
                self.settle(outcome)
                self.nextSyncAt = Date().addingTimeInterval(60)
            }
        }
    }

    private func sendSync(_ json: Data) {
        guard link == .paired else { return }
        guard let frames = Frame.sync(seq: linkSeq &+ 1, json: json, maxPayload: maxPayload) else {
            lastAction = "The sync was too large for the watch"
            return
        }
        guard gate.shouldSend(json) else { return }   // never the same answer twice
        linkSeq &+= 1
        perform(frames.map { .send($0) })
    }

    private func handle(_ a: WatchAction) {
        let started = Date()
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
            self.lastAction = "\(what): " + (code == 0 ? "sent" : code == 1 ? "refused" + (line.map { " (\($0))" } ?? "") : "Web4 not reached")
            if let outcome { self.settle(outcome) }
            if code == 0, outcome != nil { self.sync() }   // after each delivered action
        }
        switch DoorStep.step(for: a, cards: cards, nonces: &nonces) {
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
            guard Date() >= blockedUntil else { return finish(nil, 1, busyLine) }
            callDoor(command, args, credential: credential) { [weak self] outcome in
                guard let self else { return }
                if let key {
                    switch outcome {
                    case .ok, .refused: self.nonces.settle(key)   // the door answered: the turn is decided
                    default: break                                // keep the nonce: a retry is the same turn
                    }
                }
                let (code, line) = outcome.ack
                finish(outcome, code, line)
            }
        }
    }

    /// What every door call's outcome changes beyond its own answer.
    private func settle(_ outcome: DoorOutcome) {
        switch outcome {
        case .busy(let wait, let m):
            blockedUntil = Date().addingTimeInterval(wait)
            busyLine = m
        case .unpaired:
            unpairAccount()
            account = .unpaired   // shown until he pairs again; no call is made without a credential
        case .switchedOff:
            account = .switchedOff
            nextSyncAt = Date().addingTimeInterval(3600)
        default:
            break
        }
    }

    /// Every call runs inside background time, so the Bluetooth event that woke the app can finish it.
    private func callDoor(_ command: String, _ args: [String: AnyHashable], credential: String?, done: @escaping (DoorOutcome) -> Void) {
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "web4.door") { UIApplication.shared.endBackgroundTask(task) }
        door.call(command, args, credential: credential) { outcome in
            done(outcome)
            UIApplication.shared.endBackgroundTask(task)
        }
    }
}
