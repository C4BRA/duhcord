import Foundation

/// RTP packets carrying Opus audio, sealed with a `TransportCipher`.
public enum RTP {
    /// Discord's payload type for Opus.
    static let opusPayloadType: UInt8 = 0x78
    /// Default Discord Go Live H.264 video RTP payload type.
    public static let h264PayloadType: UInt8 = 101

    public struct Packet: Equatable {
        public let sequence: UInt16
        public let timestamp: UInt32
        public let ssrc: UInt32
        public let payloadType: UInt8
        public let marker: Bool
        /// The (still end-to-end encrypted) media frame or RTP video payload.
        public let payload: [UInt8]

        public init(sequence: UInt16, timestamp: UInt32, ssrc: UInt32, payloadType: UInt8 = 0x78,
                    marker: Bool = false, payload: [UInt8]) {
            self.sequence = sequence
            self.timestamp = timestamp
            self.ssrc = ssrc
            self.payloadType = payloadType
            self.marker = marker
            self.payload = payload
        }
    }

    /// Builds one outgoing Opus packet: the 12-byte header, then the sealed payload.
    public static func seal(_ payload: [UInt8], sequence: UInt16, timestamp: UInt32, ssrc: UInt32, nonce: UInt32,
                            cipher: TransportCipher) throws -> [UInt8] {
        try sealMedia(payload, payloadType: opusPayloadType, marker: false, sequence: sequence,
                      timestamp: timestamp, ssrc: ssrc, nonce: nonce, cipher: cipher)
    }

    /// Builds one outgoing RTP packet with explicit payload type and marker bit (used for H.264 Go Live video).
    public static func sealMedia(_ payload: [UInt8], payloadType: UInt8, marker: Bool, sequence: UInt16,
                                 timestamp: UInt32, ssrc: UInt32, nonce: UInt32,
                                 cipher: TransportCipher) throws -> [UInt8] {
        let ptByte: UInt8 = (payloadType & 0x7F) | (marker ? 0x80 : 0x00)
        var header: [UInt8] = [0x80, ptByte]
        header += [UInt8(sequence >> 8), UInt8(truncatingIfNeeded: sequence)]
        header += TransportCipher.bigEndian(timestamp)
        header += TransportCipher.bigEndian(ssrc)
        return header + (try cipher.seal(payload, header: header, nonce: nonce))
    }

    /// Opens an incoming Opus packet. Nil for RTCP, other payload types, and anything malformed or forged.
    public static func open(_ data: [UInt8], cipher: TransportCipher) -> Packet? {
        openMedia(data, expectedPayloadType: opusPayloadType, cipher: cipher)
    }

    /// Opens an incoming RTP packet matching `expectedPayloadType` (or any non-RTCP payload type if nil).
    public static func openMedia(_ data: [UInt8], expectedPayloadType: UInt8?, cipher: TransportCipher) -> Packet? {
        guard data.count >= 12 + TransportCipher.tagSize + TransportCipher.nonceSize,
              data[0] >> 6 == 2 else { return nil }
        let pt = data[1] & 0x7F
        // Exclude RTCP payload types (72...76 in RFC 5761 muxing)
        guard !(72...76).contains(pt) else { return nil }
        if let expected = expectedPayloadType, pt != expected { return nil }
        let marker = (data[1] & 0x80) != 0
        let csrcCount = Int(data[0] & 0x0F)
        let hasExtension = data[0] & 0x10 != 0
        let hasPadding = data[0] & 0x20 != 0

        // "rtpsize": the header, its CSRCs and the extension preamble are authenticated in the clear;
        // the extension body is encrypted along with the payload.
        let headerSize = 12 + 4 * csrcCount
        let clearSize = headerSize + (hasExtension ? 4 : 0)
        guard data.count >= clearSize + TransportCipher.tagSize + TransportCipher.nonceSize,
              var plain = cipher.open(data[clearSize...], header: data[..<clearSize]) else { return nil }

        if hasExtension {
            let extensionSize = 4 * (Int(data[headerSize + 2]) << 8 | Int(data[headerSize + 3]))
            guard plain.count >= extensionSize else { return nil }
            plain.removeFirst(extensionSize)
        }
        if hasPadding {
            guard let padding = plain.last, Int(padding) >= 1, Int(padding) <= plain.count else { return nil }
            plain.removeLast(Int(padding))
        }
        return Packet(sequence: UInt16(data[2]) << 8 | UInt16(data[3]),
                      timestamp: readUInt32(data, at: 4),
                      ssrc: readUInt32(data, at: 8),
                      payloadType: pt,
                      marker: marker,
                      payload: plain)
    }

    static func readUInt32(_ data: [UInt8], at i: Int) -> UInt32 {
        UInt32(data[i]) << 24 | UInt32(data[i + 1]) << 16 | UInt32(data[i + 2]) << 8 | UInt32(data[i + 3])
    }
}

/// Discord's UDP IP discovery: learns the public address and port the voice server sees for us.
public enum IPDiscovery {
    public static func request(ssrc: UInt32) -> [UInt8] {
        // Type 1 (request), length 70, SSRC, then 64 bytes of address and 2 of port, all zero.
        let typeAndLength: [UInt8] = [0x00, 0x01, 0x00, 70]
        return typeAndLength + TransportCipher.bigEndian(ssrc) + [UInt8](repeating: 0, count: 66)
    }

    public static func parse(_ data: [UInt8]) -> (address: String, port: UInt16)? {
        guard data.count >= 74, data[0] == 0x00, data[1] == 0x02 else { return nil }
        let addressBytes = data[8..<72].prefix { $0 != 0 }
        guard !addressBytes.isEmpty, let address = String(bytes: addressBytes, encoding: .ascii) else { return nil }
        let port = UInt16(data[72]) << 8 | UInt16(data[73])
        return (address, port)
    }
}

/// The voice gateway's binary messages (the DAVE MLS opcodes). Server messages start with a big-endian sequence
/// number; client messages don't.
public struct VoiceBinaryMessage: Equatable {
    public let sequence: UInt16
    public let opcode: UInt8
    public let payload: [UInt8]

    public init?(_ data: [UInt8]) {
        guard data.count >= 3 else { return nil }
        sequence = UInt16(data[0]) << 8 | UInt16(data[1])
        opcode = data[2]
        payload = Array(data[3...])
    }

    /// For messages that start with a transition ID (opcodes 29 and 30): the ID and the MLS message after it.
    public var transition: (id: UInt16, body: [UInt8])? {
        guard payload.count >= 2 else { return nil }
        return (UInt16(payload[0]) << 8 | UInt16(payload[1]), Array(payload[2...]))
    }

    public static func outgoing(opcode: UInt8, payload: [UInt8]) -> Data {
        Data([opcode] + payload)
    }
}

/// RFC 6184 H.264 RTP Packetizer & Depacketizer for Go Live video streams (`V-06`).
/// Splits Annex-B access units into Single NAL Unit or FU-A fragmented RTP payloads and reassembles them back.
public enum H264RTP {
    public struct Fragment: Equatable, Sendable {
        public let payload: [UInt8]
        public let marker: Bool
    }

    /// Splits an Annex-B byte stream (3-byte `00 00 01` or 4-byte `00 00 00 01` start codes) into raw NAL units.
    public static func splitAnnexBNALUs(_ data: [UInt8]) -> [[UInt8]] {
        var nalus: [[UInt8]] = []
        let n = data.count
        var i = 0
        var currentStart: Int?

        while i < n {
            let is4 = i + 3 < n && data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1
            let is3 = !is4 && i + 2 < n && data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1
            if is4 || is3 {
                if let start = currentStart, start < i {
                    nalus.append(Array(data[start..<i]))
                }
                i += is4 ? 4 : 3
                currentStart = i
            } else {
                i += 1
            }
        }
        if let start = currentStart, start < n {
            nalus.append(Array(data[start..<n]))
        } else if currentStart == nil && !data.isEmpty {
            nalus.append(data)
        }
        return nalus
    }

    /// Packetizes an Annex-B frame (which may contain SPS/PPS + IDR or a single P-slice) into RFC 6184 RTP payloads.
    public static func packetize(annexB: [UInt8], mtu: Int = 1160) -> [Fragment] {
        let maxPayload = max(64, mtu)
        let nalus = splitAnnexBNALUs(annexB).filter { !$0.isEmpty }
        guard !nalus.isEmpty else { return [] }
        var out: [Fragment] = []
        for (nalIdx, nalu) in nalus.enumerated() {
            let isLastNAL = nalIdx == nalus.count - 1
            if nalu.count <= maxPayload {
                out.append(Fragment(payload: nalu, marker: isLastNAL))
            } else {
                // RFC 6184 Section 5.8: FU-A fragmentation (type 28)
                let nalHeader = nalu[0]
                let fuIndicator: UInt8 = (nalHeader & 0xE0) | 28
                let nalType: UInt8 = nalHeader & 0x1F
                let chunkLimit = maxPayload - 2
                var offset = 1
                while offset < nalu.count {
                    let end = min(nalu.count, offset + chunkLimit)
                    let isStart = offset == 1
                    let isEnd = end == nalu.count
                    var fuHeader: UInt8 = nalType
                    if isStart { fuHeader |= 0x80 }
                    if isEnd { fuHeader |= 0x40 }
                    var pkt = [UInt8]()
                    pkt.reserveCapacity(2 + (end - offset))
                    pkt.append(fuIndicator)
                    pkt.append(fuHeader)
                    pkt.append(contentsOf: nalu[offset..<end])
                    out.append(Fragment(payload: pkt, marker: isLastNAL && isEnd))
                    offset = end
                }
            }
        }
        return out
    }

    /// Stateful RFC 6184 depacketizer reassembling Single NAL, STAP-A, and FU-A packets into Annex-B frames.
    /// Enforces RTP sequence continuity inside each access unit and a strict per-frame byte cap.
    public final class Depacketizer {
        public static let maxFrameBytes = 2 * 1024 * 1024
        private var currentTimestamp: UInt32?
        private var lastSequence: UInt16?
        private var frameBuffer: [UInt8] = []
        private var fuBuffer: [UInt8] = []
        private var inFU = false
        private var sawIDR = false
        private var corrupted = false
        private static let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

        public init() {}

        public func reset() {
            currentTimestamp = nil
            lastSequence = nil
            frameBuffer.removeAll(keepingCapacity: true)
            fuBuffer.removeAll(keepingCapacity: true)
            inFU = false
            sawIDR = false
            corrupted = false
        }

        private func clearFrame() {
            frameBuffer.removeAll(keepingCapacity: true)
            fuBuffer.removeAll(keepingCapacity: true)
            inFU = false
            sawIDR = false
            corrupted = false
        }

        /// Feeds one RTP video payload. Returns a complete Annex-B access unit when the marker bit ends a valid frame.
        public func push(payload: [UInt8], timestamp: UInt32, marker: Bool,
                         sequence: UInt16? = nil) -> (annexB: [UInt8], timestamp: UInt32, isKeyframe: Bool)? {
            guard !payload.isEmpty else { return nil }
            let sameFrame = (currentTimestamp == timestamp)
            if !sameFrame {
                // New frame started: discard any incomplete prior access unit.
                clearFrame()
                currentTimestamp = timestamp
            }

            if let seq = sequence {
                if sameFrame, let prev = lastSequence {
                    let delta = Int16(bitPattern: seq &- prev)
                    if delta <= 0 {
                        // Duplicate or out-of-order stale packet.
                        return nil
                    }
                    if delta > 1 {
                        // Packet loss mid-frame: mark access unit corrupted so we don't emit broken NALUs.
                        corrupted = true
                        frameBuffer.removeAll(keepingCapacity: true)
                        fuBuffer.removeAll(keepingCapacity: true)
                        inFU = false
                    }
                }
                lastSequence = seq
            }

            if corrupted {
                if marker { clearFrame() }
                return nil
            }

            let nalType = payload[0] & 0x1F
            if nalType != 28 && inFU {
                // Previous FU-A never terminated before a new NAL arrived: discard corrupted frame.
                corrupted = true
                frameBuffer.removeAll(keepingCapacity: true)
                fuBuffer.removeAll(keepingCapacity: true)
                inFU = false
                if marker { clearFrame() }
                return nil
            }

            switch nalType {
            case 1...23:
                // Single NAL Unit
                guard frameBuffer.count + Self.startCode.count + payload.count <= Self.maxFrameBytes else {
                    corrupted = true
                    frameBuffer.removeAll(keepingCapacity: true)
                    if marker { clearFrame() }
                    return nil
                }
                if nalType == 5 { sawIDR = true }
                frameBuffer.append(contentsOf: Self.startCode)
                frameBuffer.append(contentsOf: payload)
            case 24:
                // STAP-A: multiple aggregated NALUs prefixed by 2-byte big-endian lengths
                var offset = 1
                while offset + 2 <= payload.count {
                    let size = (Int(payload[offset]) << 8) | Int(payload[offset + 1])
                    offset += 2
                    guard size > 0, offset + size <= payload.count else { break }
                    guard frameBuffer.count + Self.startCode.count + size <= Self.maxFrameBytes else {
                        corrupted = true
                        frameBuffer.removeAll(keepingCapacity: true)
                        if marker { clearFrame() }
                        return nil
                    }
                    let slice = payload[offset..<(offset + size)]
                    if (slice.first ?? 0) & 0x1F == 5 { sawIDR = true }
                    frameBuffer.append(contentsOf: Self.startCode)
                    frameBuffer.append(contentsOf: slice)
                    offset += size
                }
            case 28:
                // FU-A fragment
                guard payload.count >= 2 else { return nil }
                let fuIndicator = payload[0]
                let fuHeader = payload[1]
                let start = (fuHeader & 0x80) != 0
                let end = (fuHeader & 0x40) != 0
                let origType = fuHeader & 0x1F
                let fragBytes = payload.count - 2
                if start {
                    if inFU {
                        corrupted = true
                        frameBuffer.removeAll(keepingCapacity: true)
                        fuBuffer.removeAll(keepingCapacity: true)
                        inFU = false
                        if marker { clearFrame() }
                        return nil
                    }
                    guard frameBuffer.count + Self.startCode.count + 1 + fragBytes <= Self.maxFrameBytes else {
                        corrupted = true
                        frameBuffer.removeAll(keepingCapacity: true)
                        if marker { clearFrame() }
                        return nil
                    }
                    fuBuffer.removeAll(keepingCapacity: true)
                    let reconstructedHeader = (fuIndicator & 0xE0) | origType
                    fuBuffer.append(reconstructedHeader)
                    fuBuffer.append(contentsOf: payload[2...])
                    inFU = true
                    if origType == 5 { sawIDR = true }
                } else if inFU {
                    guard frameBuffer.count + fuBuffer.count + Self.startCode.count + fragBytes <= Self.maxFrameBytes else {
                        corrupted = true
                        frameBuffer.removeAll(keepingCapacity: true)
                        fuBuffer.removeAll(keepingCapacity: true)
                        inFU = false
                        if marker { clearFrame() }
                        return nil
                    }
                    fuBuffer.append(contentsOf: payload[2...])
                } else {
                    // Continuation fragment without start: missing start packet.
                    corrupted = true
                    frameBuffer.removeAll(keepingCapacity: true)
                    if marker { clearFrame() }
                    return nil
                }
                if end && inFU {
                    frameBuffer.append(contentsOf: Self.startCode)
                    frameBuffer.append(contentsOf: fuBuffer)
                    fuBuffer.removeAll(keepingCapacity: true)
                    inFU = false
                }
            default:
                break
            }

            guard marker else { return nil }
            defer { clearFrame() }
            guard !corrupted, !inFU, !frameBuffer.isEmpty else { return nil }
            return (frameBuffer, timestamp, sawIDR)
        }
    }
}
