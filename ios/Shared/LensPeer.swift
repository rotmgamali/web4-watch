import CRtc
import Foundation

/// One pair of glasses at the other end of one data channel (libdatachannel). Direct roads only: no relay, no outside server.
/// Its callbacks come on the library's threads and only ever hop to `queue`; deleting it waits for them, so it is
/// deleted from `queue` and its raw pointer cannot outlive it.
final class LensPeer {
    var answer: ((String) -> Void)?
    var opened: (() -> Void)?
    var word: ((String) -> Void)?
    var closed: (() -> Void)?
    private(set) var open = false
    private let queue: DispatchQueue
    private var pc: Int32 = -1, dc: Int32 = -1, told = false

    private static let quiet: Void = {
        rtcInitLogger(RTC_LOG_NONE, nil)
        rtcSetThreadPoolSize(2)
    }()

    init(queue: DispatchQueue) { self.queue = queue }

    /// The glasses' offer in; `answer` is called once with ours, every address in it.
    func take(offer: String) -> Bool {
        _ = LensPeer.quiet
        var c = rtcConfiguration()
        pc = rtcCreatePeerConnection(&c)
        guard pc >= 0 else { return false }
        rtcSetUserPointer(pc, Unmanaged.passUnretained(self).toOpaque())
        rtcSetGatheringStateChangeCallback(pc) { _, state, p in
            if state == RTC_GATHERING_COMPLETE { LensPeer.hop(p) { $0.gathered() } }
        }
        rtcSetStateChangeCallback(pc) { _, state, p in
            if state == RTC_DISCONNECTED || state == RTC_FAILED || state == RTC_CLOSED { LensPeer.hop(p) { $0.lost() } }
        }
        rtcSetDataChannelCallback(pc) { _, dc, p in
            rtcSetOpenCallback(dc) { _, p in LensPeer.hop(p) { $0.open = true; $0.opened?() } }
            rtcSetClosedCallback(dc) { _, p in LensPeer.hop(p) { $0.lost() } }
            rtcSetMessageCallback(dc) { _, bytes, size, p in
                guard let bytes, size < 0, size > -200 else { return }   // a negative size marks text; the lens sends short words only
                let s = String(cString: bytes)
                LensPeer.hop(p) { $0.word?(s) }
            }
            LensPeer.hop(p) { $0.dc = dc }
        }
        return rtcSetRemoteDescription(pc, offer, "offer") >= 0
    }

    private static func hop(_ p: UnsafeMutableRawPointer?, _ go: @escaping (LensPeer) -> Void) {
        guard let p else { return }
        let me = Unmanaged<LensPeer>.fromOpaque(p).takeUnretainedValue()
        me.queue.async { [weak me] in if let me, me.pc >= 0 { go(me) } }
    }

    private func gathered() {
        guard !told else { return }
        var b = [CChar](repeating: 0, count: 16_384)
        guard rtcGetLocalDescription(pc, &b, Int32(b.count)) > 0 else { return lost() }
        told = true
        answer?(String(cString: b))
    }

    private func lost() { open = false; closed?() }

    func send(_ d: Data) -> Bool {
        guard open, dc >= 0, d.count <= rtcMaxMessageSize(dc) else { return false }
        return d.withUnsafeBytes { rtcSendMessage(dc, $0.bindMemory(to: CChar.self).baseAddress, Int32(d.count)) } >= 0
    }

    func send(_ s: String) { if open, dc >= 0 { rtcSendMessage(dc, s, -1) } }

    /// On `queue`.
    func close() {
        open = false
        if dc >= 0 { rtcDeleteDataChannel(dc); dc = -1 }
        if pc >= 0 { rtcDeletePeerConnection(pc); pc = -1 }
    }

    deinit { close() }
}
