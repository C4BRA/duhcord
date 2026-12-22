import DuhcordVoiceKit
import Foundation

/// The object the app talks to over XPC. Holds at most one call; everything about it runs on one serial queue.
// Voice service state is confined to its private serial queue.
final class VoiceService: NSObject, DuhcordVoiceProtocol, @unchecked Sendable {
    private weak var connection: NSXPCConnection?
    private let queue = DispatchQueue(label: "duhcord.voice", qos: .userInteractive)
    private var call: VoiceCall?
    private var streamCall: StreamCall?
    private var statsWanted = false

    init(connection: NSXPCConnection) {
        self.connection = connection
    }

    func join(_ requestData: Data) {
        guard let request = try? JSONDecoder().decode(VoiceJoinRequest.self, from: requestData) else { return }
        queue.async { [self] in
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
        queue.async { [self] in
            streamCall?.stop(reason: nil, report: false)
            streamCall = nil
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
        queue.async { [self] in
            streamCall?.stop(reason: nil, report: false)
            let stream = StreamCall(request: request, queue: queue)
            stream.onEvent = { [weak self, weak stream] event in
                guard let self else { return }
                if case .streamEnded = event, let stream, self.streamCall === stream { self.streamCall = nil }
                self.send(event)
            }
            self.streamCall = stream
            stream.start()
        }
    }

    func sendStreamVideoFrame(_ annexB: Data, timestamp: UInt32, isKeyframe: Bool) {
        queue.async { [self] in
            streamCall?.sendVideoFrame(annexB, timestamp: timestamp, isKeyframe: isKeyframe)
        }
    }

    func leaveStream() {
        queue.async { [self] in
            streamCall?.stop(reason: nil)
            streamCall = nil
        }
    }

    private func send(_ event: VoiceEvent) {
        guard let data = try? JSONEncoder().encode(event),
              let client = connection?.remoteObjectProxy as? DuhcordVoiceClientProtocol else { return }
        client.voiceEvent(data)
    }
}
