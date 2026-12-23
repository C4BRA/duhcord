import DuhcordCore
import DuhcordVoiceKit
import Foundation
import Network

/// Dedicated Go Live screen share media session running inside the sandboxed `DuhcordVoice.xpc` helper (`V-06`).
/// Connects to Discord's stream RTC WebSocket v8 + UDP transport, runs DAVE MLS video E2EE, and sends/receives
/// RFC 6184 H.264 RTP packets without ever exposing the user's account token.
final class StreamCall: @unchecked Sendable {
    var onEvent: ((VoiceEvent) -> Void)?
    /// Direct binary frame callback so decoded remote video bypasses JSON/Base64 XPC encoding.
    var onVideoFrame: ((_ streamKey: String, _ annexB: Data, _ timestamp: UInt32, _ isKeyframe: Bool) -> Void)?

    private let request: StreamJoinRequest
    private let queue: DispatchQueue
    private var stopped = false

    // Stream gateway WebSocket
    private var socket: URLSessionWebSocketTask?
    private var heartbeat: DispatchSourceTimer?
    private var awaitingAck = false
    private var lastSequence = -1
    private var resuming = false
    private var resumeAttempted = false

    // UDP & RTP
    private var udp: NWConnection?
    private var timers: [DispatchSourceTimer] = []
    private var protocolSelected = false
    private var keepAliveCounter: UInt32 = 0
    private var audioSSRC: UInt32 = 0
    private var videoSSRC: UInt32 = 0
    private var rtxSSRC: UInt32 = 0
    private var videoPayloadType: UInt8 = RTP.h264PayloadType
    private var mode: TransportCipher.Mode?
    private var cipher: TransportCipher?
    private var sendSequence = UInt16.random(in: 0 ... .max)
    private var sendNonce: UInt32 = 0

    // DAVE & incoming video state
    private var dave: Dave?
    private var connected = false
    private var encrypted = false
    private var reportedEncryption: Bool?
    private var videoUsersBySSRC: [UInt32: String] = [:]
    private var depacketizers: [UInt32: H264RTP.Depacketizer] = [:]
    private var primaryStreamerID: String?

    init(request: StreamJoinRequest, queue: DispatchQueue) {
        self.request = request
        self.queue = queue
        if let parsed = StreamKey(rawValue: request.streamKey) {
            self.primaryStreamerID = parsed.userID
        }
    }

    func start() {
        onEvent?(.streamConnecting(streamKey: request.streamKey, isHosting: request.isHosting))
        // Per Discord's DAVE Go Live protocol, the MLS group ID for a stream server is `rtc_server_id - 1`.
        let groupID: UInt64
        if let rtc = UInt64(request.rtcServerID), rtc > 0 {
            groupID = rtc - 1
        } else {
            groupID = UInt64(request.channelID) ?? 0
        }
        guard let dave = Dave(selfUserID: request.userID, groupID: groupID) else {
            stop(reason: "Couldn't initialize Go Live end-to-end encryption.")
            return
        }
        dave.sendJSON = { [weak self] op, data in self?.sendJSON(op: op, data) }
        dave.sendBinary = { [weak self] op, payload in self?.sendBinary(op, payload) }
        dave.onEncryptionChange = { [weak self] on in
            self?.encrypted = on
            self?.reportConnected()
        }
        self.dave = dave
        openSocket()
    }

    func stop(reason: String?, report: Bool = true) {
        guard !stopped else { return }
        stopped = true
        heartbeat?.cancel()
        timers.forEach { $0.cancel() }
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        udp?.cancel()
        udp = nil
        dave = nil
        depacketizers.removeAll()
        if report { onEvent?(.streamEnded(streamKey: request.streamKey, reason: reason)) }
    }

    /// Sends one hardware-encoded H.264 Annex-B access unit from the main app over DAVE + RFC 6184 RTP + AEAD UDP.
    func sendVideoFrame(_ annexB: Data, timestamp: UInt32, isKeyframe: Bool) {
        guard connected, !stopped, request.isHosting, let cipher, let udp, videoSSRC != 0 else { return }
        // Fail-closed: never send unencrypted Go Live frames before DAVE establishes a key ratchet.
        guard encrypted, let sealedFrame = dave?.encryptVideo([UInt8](annexB), ssrc: videoSSRC) else { return }
        let fragments = H264RTP.packetize(annexB: sealedFrame)
        for frag in fragments {
            guard let pkt = try? RTP.sealMedia(
                frag.payload,
                payloadType: videoPayloadType,
                marker: frag.marker,
                sequence: sendSequence,
                timestamp: timestamp,
                ssrc: videoSSRC,
                nonce: sendNonce,
                cipher: cipher
            ) else { continue }
            sendSequence &+= 1
            sendNonce &+= 1
            udp.send(content: Data(pkt), completion: .idempotent)
        }
    }

    // MARK: - Stream WebSocket

    private func openSocket() {
        guard let url = URL(string: "wss://\(request.endpoint)/?v=8"), SecureSession.isVoiceHost(url.host) else {
            stop(reason: "Discord sent an unexpected Go Live server.")
            return
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.setValue(ClientIdentity.userAgent, forHTTPHeaderField: "User-Agent")
        let task = SecureSession.voice.session.webSocketTask(with: urlRequest)
        task.maximumMessageSize = 2 << 20
        socket = task
        task.resume()
        receive(on: task)
    }

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard task === self.socket, !self.stopped else { return }
                switch result {
                case .success(.string(let text)):
                    self.handleJSON(Data(text.utf8))
                case .success(.data(let data)):
                    self.handleBinary([UInt8](data))
                case .success:
                    break
                case .failure:
                    self.socketClosed(code: task.closeCode == .invalid ? nil : task.closeCode.rawValue)
                    return
                }
                self.receive(on: task)
            }
        }
    }

    private func socketClosed(code: Int?) {
        heartbeat?.cancel()
        heartbeat = nil
        socket = nil
        switch code {
        case 4014?: stop(reason: "Disconnected from the stream.")
        case 4006?, 4009?: stop(reason: "The stream session expired.")
        case 4021?: stop(reason: "Discord is rate limiting stream connections. Try again in a moment.")
        case 4022?: stop(reason: "The stream ended.")
        case let code? where (4000..<5000).contains(code) && code != 4015:
            stop(reason: "The stream server closed the connection (code \(code)).")
        default:
            guard connected, !resumeAttempted else {
                stop(reason: "Stream connection closed.")
                return
            }
            resumeAttempted = true
            resuming = true
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, !self.stopped else { return }
                self.openSocket()
            }
        }
    }

    private func handleJSON(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let op = Self.int(json["op"]) else { return }
        if let seq = Self.int(json["seq"]) { lastSequence = seq }
        let d = json["d"] as? [String: Any] ?? [:]

        switch op {
        case 8: // Hello
            startHeartbeat(milliseconds: Double(Self.int(d["heartbeat_interval"]) ?? 41_250))
            if resuming {
                sendJSON(op: 7, [
                    "server_id": request.rtcServerID,
                    "session_id": request.sessionID,
                    "token": request.token,
                    "seq_ack": lastSequence,
                ])
            } else {
                var identify: [String: Any] = [
                    "server_id": request.rtcServerID,
                    "user_id": request.userID,
                    "session_id": request.sessionID,
                    "token": request.token,
                    "video": true,
                    "max_dave_protocol_version": Int(Dave.maxProtocolVersion),
                ]
                if request.isHosting {
                    identify["streams"] = [[
                        "type": "screen",
                        "rid": "100",
                        "quality": 100,
                    ] as [String: Any]]
                }
                sendJSON(op: 0, identify)
            }

        case 9: // Resumed
            resuming = false
            resumeAttempted = false

        case 2: // Ready
            ready(d)

        case 4: // Session Description
            sessionDescription(d)

        case 6: // Heartbeat ACK
            awaitingAck = false

        case 12: // Video SSRC announcement from another streamer
            if let uid = d["user_id"] as? String {
                var wants: [String: Any] = ["any": 100]
                if let vssrc = Self.int(d["video_ssrc"]), vssrc != 0 {
                    let s = UInt32(truncatingIfNeeded: vssrc)
                    videoUsersBySSRC[s] = uid
                    wants[String(s)] = 100
                }
                if let streams = d["streams"] as? [[String: Any]] {
                    for s in streams {
                        if let ssrc = Self.int(s["ssrc"]), ssrc != 0 {
                            let u = UInt32(truncatingIfNeeded: ssrc)
                            videoUsersBySSRC[u] = uid
                            wants[String(u)] = 100
                        }
                    }
                }
                if !request.isHosting {
                    sendJSON(op: 15, wants)
                }
            }

        case 11: // Clients Connect
            dave?.clientsConnected(d["user_ids"] as? [String] ?? [])

        case 13: // Client Disconnect
            if let uid = d["user_id"] as? String {
                dave?.clientDisconnected(uid)
                for (ssrc, owner) in videoUsersBySSRC where owner == uid {
                    videoUsersBySSRC[ssrc] = nil
                    depacketizers[ssrc] = nil
                }
            }

        case 21:
            if let id = Self.uint16(d["transition_id"]), let version = Self.uint16(d["protocol_version"]) {
                dave?.prepareTransition(id: id, version: version)
            }
        case 22:
            if let id = Self.uint16(d["transition_id"]) { dave?.executeTransition(id: id) }
        case 24:
            if let epoch = Self.int(d["epoch"]), let version = Self.uint16(d["protocol_version"]) {
                dave?.prepareEpoch(epoch, version: version)
            }
        default:
            break
        }
    }

    private func handleBinary(_ bytes: [UInt8]) {
        guard let msg = VoiceBinaryMessage(bytes) else { return }
        lastSequence = Int(msg.sequence)
        switch msg.opcode {
        case 25: dave?.externalSender(msg.payload)
        case 27: dave?.proposals(msg.payload)
        case 29: if let t = msg.transition { dave?.announceCommit(transitionID: t.id, commit: t.body) }
        case 30: if let t = msg.transition { dave?.welcome(transitionID: t.id, welcome: t.body) }
        default: break
        }
    }

    private func ready(_ d: [String: Any]) {
        guard let ssrc = Self.int(d["ssrc"]), let ip = d["ip"] as? String, let port = Self.uint16(d["port"]),
              let modes = d["modes"] as? [String], let mode = TransportCipher.Mode.preferred(from: modes),
              IPv4Address(ip) != nil || IPv6Address(ip) != nil,
              let endpointPort = NWEndpoint.Port(rawValue: port) else {
            stop(reason: "The stream server sent an unexpected reply.")
            return
        }
        self.audioSSRC = UInt32(truncatingIfNeeded: ssrc)
        if let streams = d["streams"] as? [[String: Any]], let first = streams.first,
           let vssrc = Self.int(first["ssrc"]), vssrc != 0 {
            self.videoSSRC = UInt32(truncatingIfNeeded: vssrc)
            self.rtxSSRC = Self.int(first["rtx_ssrc"]).map { UInt32(truncatingIfNeeded: $0) } ?? (self.videoSSRC &+ 1)
        } else {
            self.videoSSRC = self.audioSSRC &+ 1
            self.rtxSSRC = self.audioSSRC &+ 2
        }
        self.mode = mode
        dave?.assignSSRC(self.audioSSRC)
        dave?.assignVideoSSRC(self.videoSSRC)
        openUDP(host: NWEndpoint.Host(ip), port: endpointPort)
    }

    private func sessionDescription(_ d: [String: Any]) {
        let keyBytes = (d["secret_key"] as? [Any] ?? []).compactMap { Self.int($0).map { UInt8(truncatingIfNeeded: $0) } }
        guard let name = d["mode"] as? String, let mode = TransportCipher.Mode(rawValue: name),
              let cipher = TransportCipher(mode: mode, secretKey: keyBytes) else {
            stop(reason: "The stream server sent an unexpected session.")
            return
        }
        self.cipher = cipher
        if let codec = d["video_codec"] as? String, !codec.isEmpty {
            guard codec.uppercased() == "H264" else {
                stop(reason: "This stream uses \(codec), which isn't supported yet (only H.264 is supported).")
                return
            }
            videoPayloadType = RTP.h264PayloadType
        }
        dave?.protocolSelected(version: Self.uint16(d["dave_protocol_version"]) ?? 0)
        connected = true

        if request.isHosting {
            // Announce our H.264 screen share video stream (Op 12)
            sendJSON(op: 12, [
                "audio_ssrc": Int(audioSSRC),
                "video_ssrc": Int(videoSSRC),
                "rtx_ssrc": Int(rtxSSRC),
                "streams": [[
                    "type": "video",
                    "rid": "100",
                    "ssrc": Int(videoSSRC),
                    "rtx_ssrc": Int(rtxSSRC),
                    "active": true,
                    "quality": 100,
                    "max_bitrate": 4_000_000,
                    "max_framerate": request.fps,
                    "max_resolution": ["type": "fixed", "width": request.width, "height": request.height] as [String: Any],
                ] as [String: Any]],
            ])
        } else {
            // Request full-quality video forwarding from Discord's SFU (Op 15 MEDIA_SINK_WANTS).
            sendJSON(op: 15, ["any": 100])
        }
        reportConnected()
    }

    private func openUDP(host: NWEndpoint.Host, port: NWEndpoint.Port) {
        let conn = NWConnection(host: host, port: port, using: .udp)
        udp = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, conn === self.udp else { return }
            switch state {
            case .ready: self.discoverAddress()
            case .failed: self.stop(reason: "Couldn't reach the stream media server.")
            default: break
            }
        }
        conn.start(queue: queue)
        receiveUDP(on: conn)
    }

    private func discoverAddress() {
        let req = IPDiscovery.request(ssrc: audioSSRC)
        for attempt in 0..<3 {
            schedule(after: Double(attempt), repeating: nil) { [weak self] in
                guard let self, !self.protocolSelected else { return }
                self.udp?.send(content: Data(req), completion: .idempotent)
            }
        }
        schedule(after: 6, repeating: nil) { [weak self] in
            guard let self, !self.protocolSelected else { return }
            self.stop(reason: "The stream media server didn't answer.")
        }
    }

    private func receiveUDP(on conn: NWConnection) {
        conn.receiveMessage { [weak self, weak conn] data, _, _, error in
            guard let self, let conn, conn === self.udp, !self.stopped else { return }
            if let data { self.udpPacket([UInt8](data)) }
            if error == nil {
                self.receiveUDP(on: conn)
            } else {
                // Keep receiving across transient UDP ICMP errors while connection remains open.
                switch conn.state {
                case .cancelled, .failed: break
                default: self.receiveUDP(on: conn)
                }
            }
        }
    }

    private func udpPacket(_ bytes: [UInt8]) {
        guard let cipher else {
            guard !protocolSelected, let mode, let discovered = IPDiscovery.parse(bytes) else { return }
            protocolSelected = true
            let codecs: [[String: Any]] = [
                ["name": "opus", "type": "audio", "priority": 1000, "payload_type": 120,
                 "encode": false, "decode": false],
                ["name": "H264", "type": "video", "priority": 1000,
                 "payload_type": Int(RTP.h264PayloadType), "rtx_payload_type": Int(RTP.h264PayloadType + 1),
                 "encode": request.isHosting, "decode": true],
            ]
            sendJSON(op: 1, [
                "protocol": "udp",
                "codecs": codecs,
                "data": ["address": discovered.address, "port": Int(discovered.port), "mode": mode.rawValue] as [String: Any],
            ])
            startKeepAlive()
            return
        }

        // Only decode video when watching another user's stream.
        guard !request.isHosting else { return }
        guard let packet = RTP.openMedia(bytes, expectedPayloadType: videoPayloadType, cipher: cipher) else { return }
        let depack = depacketizers[packet.ssrc] ?? {
            let d = H264RTP.Depacketizer()
            depacketizers[packet.ssrc] = d
            return d
        }()
        guard let assembled = depack.push(payload: packet.payload, timestamp: packet.timestamp,
                                          marker: packet.marker, sequence: packet.sequence) else { return }
        guard let senderID = videoUsersBySSRC[packet.ssrc] ?? primaryStreamerID else { return }
        // DAVE video decryption (fail-closed)
        guard let clearAnnexB = dave?.decryptVideo(assembled.annexB, from: senderID) else { return }
        onVideoFrame?(request.streamKey, Data(clearAnnexB), assembled.timestamp, assembled.isKeyframe)
    }

    private func startHeartbeat(milliseconds: Double) {
        heartbeat?.cancel()
        awaitingAck = false
        let interval = min(max(milliseconds / 1000, 1), 60)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.awaitingAck {
                self.stop(reason: "Stream heartbeat timed out.")
                return
            }
            self.awaitingAck = true
            self.sendJSON(op: 3, ["t": Int(Date().timeIntervalSince1970 * 1000), "seq_ack": self.lastSequence])
        }
        heartbeat = timer
        timer.resume()
    }

    private func startKeepAlive() {
        schedule(after: 5, repeating: 5) { [weak self] in
            guard let self, let udp = self.udp else { return }
            self.keepAliveCounter &+= 1
            var packet = [UInt8](repeating: 0, count: 8)
            withUnsafeBytes(of: self.keepAliveCounter.littleEndian) { packet.replaceSubrange(0..<4, with: $0) }
            udp.send(content: Data(packet), completion: .idempotent)
        }
    }

    private func schedule(after delay: Double, repeating interval: Double?, _ action: @escaping @Sendable () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        if let interval {
            timer.schedule(deadline: .now() + delay, repeating: interval)
        } else {
            timer.schedule(deadline: .now() + delay)
        }
        timer.setEventHandler(handler: action)
        timers.append(timer)
        timer.resume()
    }

    private func sendJSON(op: Int, _ d: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: ["op": op, "d": d]),
              let text = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(text)) { _ in }
    }

    private func sendBinary(_ op: UInt8, _ payload: [UInt8]) {
        socket?.send(.data(VoiceBinaryMessage.outgoing(opcode: op, payload: payload))) { _ in }
    }

    private func reportConnected() {
        guard connected, !stopped, reportedEncryption != encrypted else { return }
        reportedEncryption = encrypted
        onEvent?(.streamConnected(streamKey: request.streamKey, isHosting: request.isHosting, endToEndEncrypted: encrypted))
    }

    private static func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }
    private static func uint16(_ value: Any?) -> UInt16? { int(value).flatMap { UInt16(exactly: $0) } }
}
