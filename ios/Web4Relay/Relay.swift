import Combine
import CoreBluetooth
import Network
import UIKit

/// The Bluetooth central and the TCP side of the pipe. It holds no sign-in, no key and no secret:
/// it copies sealed bytes between the watch and one fixed address. Everything runs on the main queue.
final class Relay: NSObject, ObservableObject {
    static let shared = Relay()

    static let service = CBUUID(string: "4B4B4ECA-8488-452D-B702-5F123379ECD9")
    static let down = CBUUID(string: "D6F8A73D-885D-48D1-843E-3939D11F4C22")   // phone to watch, write without response
    static let up = CBUUID(string: "2069F8C6-B949-4B37-9DB3-5108D394A0D1")     // watch to phone, notify
    static let apiHost: NWEndpoint.Host = "api.web4guru.com"
    static let apiPort: NWEndpoint.Port = 443
    private static let savedWatch = "watchIdentifier"   // iOS's id for the bonded watch; not a secret

    enum Link: String {
        case off = "Bluetooth is off"
        case unauthorized = "Bluetooth not allowed"
        case unpaired = "Not paired"
        case searching = "Searching for the watch"
        case connecting = "Waiting for the watch"
        case connected = "Watch connected"
    }

    @Published private(set) var link = Link.unpaired
    @Published private(set) var lastRelay: Date?
    let speech = SpeechTest()

    private var central: CBCentralManager!
    private var watch: CBPeripheral?
    private var downChar: CBCharacteristic?
    private let router = PipeRouter()
    private var tcp: [UInt8: NWConnection] = [:]
    // shortcut: unbounded queue to the watch; fine for sync-sized answers, add backpressure before large downloads
    private var outbox: [Data] = []

    private override init() {
        super.init()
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
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        flush()
    }
}
