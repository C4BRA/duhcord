import AVFoundation
import DuhcordVoiceKit
import Foundation

/// The object the app talks to over XPC. Holds at most one voice call (on `queue`) and one Go Live stream
/// (on `streamQueue` so high-rate video frames never add jitter to 20 ms voice audio).
final class VoiceService: NSObject, DuhcordVoiceProtocol, @unchecked Sendable {
    private weak var connection: NSXPCConnection?
    private let queue = DispatchQueue(label: "duhcord.voice", qos: .userInteractive)
    private let streamQueue = DispatchQueue(label: "duhcord.stream", qos: .userInteractive)
    private var call: VoiceCall?
    private var streamCall: StreamCall?
    private var micTestAudio: AudioIO?
    private var lastMicTestEmit: UInt64 = 0
    private var statsWanted = false

    init(connection: NSXPCConnection) {
        self.connection = connection
    }

    func join(_ requestData: Data) {
        guard let request = try? JSONDecoder().decode(VoiceJoinRequest.self, from: requestData) else { return }
        queue.async { [self] in
            stopMicTestLocked()
            call?.stop(reason: nil, report: false)
            let call = VoiceCall(request: request, queue: queue)
            call.onEvent = { [weak self, weak call] event in
                guard let self else { return }
                if case .ended = event, let call, self.call === call { self.call = nil }
                self.send(event)
            }
            self.call = call
            call.start()
            call.setStatsWanted(statsWanted)
        }
    }

    func setMuted(_ muted: Bool, deafened: Bool) {
        queue.async { [self] in call?.setMuted(muted, deafened: deafened) }
    }

    func setAudio(_ settings: Data) {
        guard let settings = try? JSONDecoder().decode(VoiceAudioSettings.self, from: settings) else { return }
        queue.async { [self] in call?.setAudio(settings) }
    }

    func leave() {
        streamQueue.async { [self] in
            streamCall?.stop(reason: nil, report: false)
            streamCall = nil
        }
        queue.async { [self] in
            stopMicTestLocked()
            call?.stop(reason: nil)
            call = nil
        }
    }

    func setStatsWanted(_ wanted: Bool) {
        queue.async { [self] in
            statsWanted = wanted
            call?.setStatsWanted(wanted)
        }
    }

    func joinStream(_ requestData: Data) {
        guard let request = try? JSONDecoder().decode(StreamJoinRequest.self, from: requestData) else { return }
        streamQueue.async { [self] in
            streamCall?.stop(reason: nil, report: false)
            let stream = StreamCall(request: request, queue: streamQueue)
            stream.onEvent = { [weak self, weak stream] event in
                guard let self else { return }
                if case .streamEnded = event, let stream, self.streamCall === stream { self.streamCall = nil }
                self.send(event)
            }
            stream.onVideoFrame = { [weak self] key, annexB, ts, isKey in
                self?.sendVideoFrame(key, annexB: annexB, timestamp: ts, isKeyframe: isKey)
            }
            self.streamCall = stream
            stream.start()
        }
    }

    func sendStreamVideoFrame(_ annexB: Data, timestamp: UInt32, isKeyframe: Bool) {
        streamQueue.async { [self] in
            streamCall?.sendVideoFrame(annexB, timestamp: timestamp, isKeyframe: isKeyframe)
        }
    }

    func leaveStream() {
        streamQueue.async { [self] in
            streamCall?.stop(reason: nil)
            streamCall = nil
        }
    }

    func startMicTest(_ inputDeviceUID: String?) {
        let uid = VoiceAudioSettings.uid(inputDeviceUID)
        queue.async { [self] in
            stopMicTestLocked()
            let beginCapture: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                self.queue.async {
                    let io = AudioIO()
                    self.lastMicTestEmit = 0
                    io.onFrame = { [weak svc = self] frame in
                        guard let svc else { return }
                        let now = DispatchTime.now().uptimeNanoseconds
                        if now - svc.lastMicTestEmit < 50_000_000 { return } // ~20 Hz meter updates
                        svc.lastMicTestEmit = now
                        let rms = (frame.reduce(0) { $0 + $1 * $1 } / Float(max(frame.count, 1))).squareRoot()
                        svc.send(.micTestLevel(min(1.0, rms * 4.0)))
                    }
                    do {
                        try io.run(capture: true, playback: false, inputUID: uid, outputUID: nil,
                                   outputVolume: 0, voiceProcessing: false)
                        self.micTestAudio = io
                    } catch {
                        self.send(.microphoneDenied)
                    }
                }
            }
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                beginCapture()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                    if granted {
                        beginCapture()
                    } else {
                        self?.send(.microphoneDenied)
                    }
                }
            default:
                send(.microphoneDenied)
            }
        }
    }

    func stopMicTest() {
        queue.async { [self] in
            stopMicTestLocked()
        }
    }

    private func stopMicTestLocked() {
        micTestAudio?.stop()
        micTestAudio = nil
    }

    private func send(_ event: VoiceEvent) {
        guard let data = try? JSONEncoder().encode(event),
              let client = connection?.remoteObjectProxy as? DuhcordVoiceClientProtocol else { return }
        client.voiceEvent(data)
    }

    private func sendVideoFrame(_ streamKey: String, annexB: Data, timestamp: UInt32, isKeyframe: Bool) {
        guard let client = connection?.remoteObjectProxy as? DuhcordVoiceClientProtocol else { return }
        client.streamVideoFrame(streamKey, annexB: annexB, timestamp: timestamp, isKeyframe: isKeyframe)
    }
}
