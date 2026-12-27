import ReplayKit

/// The broadcast extension: iOS hands it every picture of his screen; it goes to his glasses and nowhere else.
/// Everything it does is in `ScreenShare`, which knows nothing of ReplayKit's life cycle.
final class SampleHandler: RPBroadcastSampleHandler {
    private var share: ScreenShare?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        guard let pass = LilyStore().load() else { return stop("Open Web4 Relay and connect this phone to Lily first.") }
        let s = ScreenShare(line: LilyLine(address: pass.address, key: pass.key))
        s.ended = { [weak self] why in self?.stop(why) }
        s.start()
        share = s
    }

    override func broadcastFinished() { share?.stop(); share = nil }

    override func processSampleBuffer(_ sample: CMSampleBuffer, with type: RPSampleBufferType) {
        guard type == .video, let picture = CMSampleBufferGetImageBuffer(sample) else { return }   // his sound is never touched
        let way = CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber
        share?.take(picture, turn: ScreenPlan.turn(orientation: way?.uint32Value ?? 1),
                    at: CMSampleBufferGetPresentationTimeStamp(sample).seconds * 1000)
    }

    private func stop(_ why: String) {
        finishBroadcastWithError(NSError(domain: "Web4Screen", code: 1, userInfo: [NSLocalizedDescriptionKey: why]))
    }
}
