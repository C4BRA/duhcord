import AVFoundation
import AudioToolbox
import CoreAudio
import DuhcordVoiceKit
import os

/// Mixes everyone's decoded audio for the speakers.
///
/// Written from the call's queue, read on the real-time audio thread. Each speaker has a fixed ring buffer
/// allocated up front; the audio thread only takes a short lock and copies, and never allocates.
final class Mixer: @unchecked Sendable {
    /// Interleaved stereo samples per speaker: 0.5 s of room.
    private static let capacity = 48_000
    /// Start playing a speaker once 40 ms is buffered; trim back to 60 ms if they drift past 200 ms.
    private static let primeLevel = 2 * Opus.frameSize * 2
    private static let trimAbove = 10 * Opus.frameSize * 2
    private static let trimTo = 3 * Opus.frameSize * 2

    private final class Ring {
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: Mixer.capacity)
        var start = 0
        var count = 0
        var playing = false
        deinit { samples.deallocate() }
    }

    private let lock = OSAllocatedUnfairLock()
    private var rings: [UInt32: Ring] = [:]

    /// Adds decoded audio (interleaved stereo) for the speaker with this SSRC.
    func push(_ samples: [Float], for ssrc: UInt32) {
        let incoming = rings[ssrc]
        let ring: Ring
        if let incoming {
            ring = incoming
        } else {
            ring = Ring()
            lock.withLockUnchecked { rings[ssrc] = ring }
        }
        lock.withLockUnchecked {
            for sample in samples.suffix(Self.capacity) {
                if ring.count == Self.capacity {
                    ring.start = (ring.start + 1) % Self.capacity
                    ring.count -= 1
                }
                ring.samples[(ring.start + ring.count) % Self.capacity] = sample
                ring.count += 1
            }
            if ring.count > Self.trimAbove {
                let drop = ring.count - Self.trimTo
                ring.start = (ring.start + drop) % Self.capacity
                ring.count -= drop
            }
        }
    }

    func remove(_ ssrc: UInt32) {
        let removed: Ring? = lock.withLockUnchecked { rings.removeValue(forKey: ssrc) }
        _ = removed // Deallocate outside lock so real-time audio render never blocks.
    }

    func removeAll() {
        let removed: [UInt32: Ring] = lock.withLockUnchecked {
            let copy = rings
            rings.removeAll()
            return copy
        }
        _ = removed
    }

    /// Fills the output (non-interleaved stereo) for the audio hardware. Real-time thread.
    func render(frames: Int, into buffers: UnsafeMutableAudioBufferListPointer) {
        guard buffers.count >= 2,
              let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return }
        left.update(repeating: 0, count: frames)
        right.update(repeating: 0, count: frames)
        lock.withLockUnchecked {
            for ring in rings.values {
                if !ring.playing {
                    guard ring.count >= Self.primeLevel else { continue }
                    ring.playing = true
                }
                let available = min(frames, ring.count / 2)
                for i in 0..<available {
                    left[i] += ring.samples[(ring.start + 2 * i) % Self.capacity]
                    right[i] += ring.samples[(ring.start + 2 * i + 1) % Self.capacity]
                }
                ring.start = (ring.start + 2 * available) % Self.capacity
                ring.count -= 2 * available
                // Ran dry: wait for a little to build up again rather than stuttering.
                if available < frames { ring.playing = false }
            }
        }
    }
}

/// The microphone and speakers for a call, through AVAudioEngine with Apple's voice processing (echo
/// cancellation, noise suppression, automatic gain).
///
/// Rebuilt whenever mute or deafen changes: the microphone is only opened while unmuted and nothing runs while
/// deafened, so macOS's microphone indicator is on exactly when Duhcord can hear you.
final class AudioIO: @unchecked Sendable {
    private static let stereo = AVAudioFormat(standardFormatWithSampleRate: Opus.sampleRate, channels: 2)!
    private static let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Opus.sampleRate, channels: 1,
                                            interleaved: false)!

    let mixer = Mixer()
    /// 20 ms of mono microphone audio at 48 kHz, delivered on an audio thread.
    var onFrame: (([Float]) -> Void)?
    /// Fired when CoreAudio hardware devices or default input/output devices change mid-call.
    var onDevicesChanged: (() -> Void)?

    private var engine: AVAudioEngine?
    private var capturing = false
    private var tapBuffer: TapBuffer?
    /// The call's speaker volume. 1 leaves the samples as they are; this never changes the Mac's volume.
    private var outputVolume: Float = 1
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var listenerQueue: DispatchQueue?
    private var listenersRegistered = false
    private var configObserver: NSObjectProtocol?

    deinit {
        stopMonitoringDevices()
        stop()
    }

    func startMonitoringDevices(on queue: DispatchQueue) {
        guard !listenersRegistered else { return }
        listenerQueue = queue
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onDevicesChanged?()
        }
        deviceListenerBlock = block
        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultInputDevice,
            kAudioHardwarePropertyDefaultOutputDevice,
        ]
        for selector in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, queue, block
            )
        }
        listenersRegistered = true
    }

    func stopMonitoringDevices() {
        guard listenersRegistered, let block = deviceListenerBlock, let queue = listenerQueue else { return }
        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultInputDevice,
            kAudioHardwarePropertyDefaultOutputDevice,
        ]
        for selector in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, queue, block
            )
        }
        listenersRegistered = false
        deviceListenerBlock = nil
        listenerQueue = nil
    }

    func setOutputVolume(_ volume: Float) {
        outputVolume = VoiceAudioSettings.volume(volume)
        engine?.mainMixerNode.outputVolume = outputVolume
    }

    /// `inputUID` and `outputUID` nil keep the system default. A device that can't be opened is skipped, and the
    /// call stays on the default, so a missing microphone doesn't end it.
    func run(capture: Bool, playback: Bool, inputUID: String?, outputUID: String?, outputVolume: Float,
             voiceProcessing: Bool = true) throws {
        stop()
        guard capture || playback else { return }
        setOutputVolume(outputVolume)
        let engine = AVAudioEngine()

        if capture {
            let input = engine.inputNode
            // Select hardware device before enabling voice processing so VPIO binds to the chosen device.
            select(inputUID, on: input)
            if playback { select(outputUID, on: engine.outputNode) }
            try input.setVoiceProcessingEnabled(voiceProcessing)
            if voiceProcessing, #available(macOS 14.0, *) {
                // Voice processing lowers other apps' audio by default; keep that to a minimum.
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: true, duckingLevel: .min)
            }
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0 else {
                throw NSError(domain: "DuhcordVoice.AudioIO", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Microphone input reported a 0 Hz sample rate"])
            }
            let needsFullFormatConvert = format.commonFormat != .pcmFormatFloat32 || format.isInterleaved
            let converter: AVAudioConverter?
            if !needsFullFormatConvert && format.sampleRate == Opus.sampleRate {
                converter = nil
            } else if needsFullFormatConvert {
                guard let created = AVAudioConverter(from: format, to: Self.mono) else {
                    throw NSError(domain: "DuhcordVoice.AudioIO", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "Could not configure audio input converter"])
                }
                converter = created
            } else {
                guard let monoInput = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                                                    channels: 1, interleaved: false),
                      let created = AVAudioConverter(from: monoInput, to: Self.mono) else {
                    throw NSError(domain: "DuhcordVoice.AudioIO", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "Could not configure audio input converter"])
                }
                converter = created
            }
            let tapBuffer = TapBuffer()
            self.tapBuffer = tapBuffer
            input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(Opus.frameSize), format: format) { [weak self] buffer, _ in
                self?.captured(buffer, converter: converter, fullFormatConvert: needsFullFormatConvert, tapBuffer: tapBuffer)
            }
            capturing = true
        }

        if playback {
            if !capture { select(outputUID, on: engine.outputNode) }
            let mixer = self.mixer
            let source = AVAudioSourceNode(format: Self.stereo) { _, _, frameCount, bufferList -> OSStatus in
                mixer.render(frames: Int(frameCount), into: UnsafeMutableAudioBufferListPointer(bufferList))
                return noErr
            }
            engine.attach(source)
            engine.connect(source, to: engine.mainMixerNode, format: Self.stereo)
        }

        engine.prepare()
        engine.mainMixerNode.outputVolume = self.outputVolume
        do {
            try engine.start()
        } catch {
            if capturing {
                engine.inputNode.removeTap(onBus: 0)
                capturing = false
            }
            tapBuffer?.invalidate()
            tapBuffer = nil
            throw error
        }
        self.engine = engine
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            if let q = self.listenerQueue {
                q.async { self.onDevicesChanged?() }
            } else {
                self.onDevicesChanged?()
            }
        }
    }

    /// Opens one device on an input or output node. Failure leaves the system default in place.
    private func select(_ uid: String?, on node: AVAudioNode) {
        guard let device = AudioDevices.deviceID(forUID: uid) else { return }
        guard let unit = (node as? AVAudioIONode)?.audioUnit else { return }
        var id = device
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        if status != noErr {
            voiceLog.error("audio device unavailable, using the system default")
        }
    }

    func stop() {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        let wasCapturing = capturing
        capturing = false
        tapBuffer?.invalidate()
        tapBuffer = nil
        guard let engine else { return }
        // The input node is only touched if it was used: creating it can wake the microphone.
        if wasCapturing { engine.inputNode.removeTap(onBus: 0) }
        engine.stop()
        self.engine = nil
        mixer.removeAll()
    }

    /// Converts mic buffer (interleaved, non-float32, multi-channel, or non-48 kHz) to 48 kHz mono 20 ms frames.
    private func captured(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter?, fullFormatConvert: Bool,
                          tapBuffer: TapBuffer) {
        guard buffer.frameLength > 0 else { return }
        var samples: [Float]
        if let converter {
            let sourceBuffer: AVAudioPCMBuffer
            if fullFormatConvert {
                sourceBuffer = buffer
            } else {
                guard let channel = buffer.floatChannelData?[0],
                      let mono = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: buffer.frameLength),
                      let monoChannel = mono.floatChannelData?[0] else { return }
                monoChannel.update(from: channel, count: Int(buffer.frameLength))
                mono.frameLength = buffer.frameLength
                sourceBuffer = mono
            }
            let capacity = AVAudioFrameCount(Double(sourceBuffer.frameLength) * Opus.sampleRate / max(1, converter.inputFormat.sampleRate)) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: Self.mono, frameCapacity: capacity) else { return }
            let input = ConverterInput(sourceBuffer)
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                input.next(status)
            }
            guard error == nil, let converted = out.floatChannelData?[0] else { return }
            samples = Array(UnsafeBufferPointer(start: converted, count: Int(out.frameLength)))
        } else {
            guard let channel = buffer.floatChannelData?[0] else { return }
            samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }

        for frame in tapBuffer.push(samples, frameSize: Opus.frameSize) {
            onFrame?(frame)
        }
    }
}

/// Per-tap PCM accumulator synchronized against `stop()`, preventing data races between Core Audio's tap thread
/// and VoiceCall's control queue.
private final class TapBuffer: @unchecked Sendable {
    private struct State {
        var active = true
        var pending: [Float] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func invalidate() {
        state.withLock {
            $0.active = false
            $0.pending.removeAll()
        }
    }

    func push(_ samples: [Float], frameSize: Int) -> [[Float]] {
        state.withLock { s in
            guard s.active else { return [] }
            s.pending.append(contentsOf: samples)
            var frames: [[Float]] = []
            while s.pending.count >= frameSize {
                frames.append(Array(s.pending.prefix(frameSize)))
                s.pending.removeFirst(frameSize)
            }
            return frames
        }
    }
}

// The converter consumes this buffer once through its input callback.
private final class ConverterInput: @unchecked Sendable {
    private let buffer: AVAudioPCMBuffer
    private let supplied = OSAllocatedUnfairLock(initialState: false)

    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
        let shouldSupply = supplied.withLock { supplied in
            guard !supplied else { return false }
            supplied = true
            return true
        }
        status.pointee = shouldSupply ? .haveData : .noDataNow
        return shouldSupply ? buffer : nil
    }
}
