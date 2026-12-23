import AppKit
import AVFoundation
import CoreImage
import DuhcordCore
import UniformTypeIdentifiers
import VideoToolbox
import os

/// Turns a video the user attached into what's sent:
/// - Only the picture and sound are copied, so location, camera details and other metadata stay behind.
/// - With "Compress videos" on (the default), a video that's too large is re-encoded with the Mac's hardware
///   encoder at a bitrate worked out from its length and the account's upload limit. Frame rate drops from 30
///   to 24 to 15 before the picture shrinks past 480, and nothing under 120 kbps of video is encoded. The
///   encoder is held to that bitrate for every second, so a busy picture cannot blow past the upload limit.
///   A video that already fits is only repackaged, which keeps its quality.
/// - A private reel can be encoded once and handed out as encrypted, on-disk chunks.
/// - H.264, which plays on every Discord app and on any operating system. A private video that already fits
///   and is HEVC is sent unchanged.
// Active reader and writer references are protected by the cancellation-state lock.
final class VideoPrep: @unchecked Sendable {
    struct Options: Sendable {
        /// What the file may come to.
        let limit: Int
        let compress: Bool
        /// Private: an already-small HEVC file can be sent unchanged. Anything re-encoded is H.264.
        let forPrivate: Bool
    }

    enum Failure: LocalizedError {
        case unreadable
        /// It would need a bitrate too low to watch; `maxMinutes` would fit.
        case tooLong(maxMinutes: Int)
        /// Larger than the limit, and compression is off.
        case tooLarge(limit: Int)
        case failed

        var errorDescription: String? {
            switch self {
            case .unreadable: return "It isn't a video Duhcord can read."
            case .tooLong(let minutes):
                return "It's too long to fit your upload limit at a watchable quality. Videos up to about "
                    + "\(max(1, minutes)) minute\(minutes == 1 ? "" : "s") fit."
            case .tooLarge(let limit):
                return "It's larger than your upload limit (\(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file))). "
                    + "Turn on Settings → Videos → Compress to fit, or send a shorter clip."
            case .failed: return "It couldn't be re-encoded."
            }
        }
    }

    /// Leaves room for the container and for the encoder landing a little over its target.
    private static let headroom = 0.92
    /// Upper bound on encoded video bitrate so very short clips never ask VideoToolbox for hundreds of Mbps.
    private static let maxVideoBitrate: Double = 12_000_000

    // The lock protects these active references while cancellation may arrive from another thread.
    private struct ActiveMedia: @unchecked Sendable {
        let reader: AVAssetReader
        let writer: AVAssetWriter?
        /// A clip reads its sound with a second reader. One reader drops it.
        var audioReader: AVAssetReader? = nil
        var abortPumps: (@Sendable () -> Void)? = nil
    }

    private struct State: Sendable {
        var isCancelled = false
        var activeMedia: ActiveMedia?
    }

    /// Balances `DispatchGroup` leaves across one or more `AVAssetWriterInput` pumps even when `cancelWriting()`
    /// prevents AVFoundation from invoking `requestMediaDataWhenReady` again.
    private final class PumpGroup: @unchecked Sendable {
        private let group = DispatchGroup()
        private let lock = OSAllocatedUnfairLock(initialState: [UUID: @Sendable () -> Void]())

        func register(_ finish: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
            let id = UUID()
            group.enter()
            let complete: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                let removed = self.lock.withLock { $0.removeValue(forKey: id) != nil }
                guard removed else { return }
                finish()
                self.group.leave()
            }
            lock.withLock { $0[id] = complete }
            return complete
        }

        func abortAll() {
            let pending = lock.withLock { Array($0.values) }
            for complete in pending { complete() }
        }

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                group.notify(queue: .global()) { continuation.resume() }
            }
        }
    }

    private struct StreamingPlan: @unchecked Sendable {
        let asset: AVAsset
        let video: AVAssetTrack
        let audio: [AVAssetTrack]
        let duration: Double
        let transform: CGAffineTransform
        let size: CGSize
        let picture: VideoEncode.Picture
        let bitrate: Double
    }

    struct ReelResult {
        let width: Int
        let height: Int
        let duration: Double
        let thumbnail: NSImage
        let posterJPEG: Data
        let hevc: Bool
        let seekTable: [(ptsMS: UInt32, byteOffset: UInt64)]
    }

    // AVFoundation cancellation state is read and changed only while holding this lock.
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Stops the work; `prepare` then throws CancellationError.
    func cancel() {
        let activeMedia = state.withLock { state in
            state.isCancelled = true
            return state.activeMedia
        }
        activeMedia?.reader.cancelReading()
        activeMedia?.audioReader?.cancelReading()
        activeMedia?.writer?.cancelWriting()
        activeMedia?.abortPumps?()
    }

    private var cancelled: Bool { state.withLock { $0.isCancelled } }
    /// Set once the user stops the job, including during the pause between chained messages.
    var isCancelled: Bool { cancelled }

    func sendsUnchanged(_ url: URL, limit: Int) async -> Bool {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit else { return false }
        let asset = AVURLAsset(url: url)
        guard let video = try? await asset.loadTracks(withMediaType: .video).first,
              let formats = try? await video.load(.formatDescriptions),
              let codec = formats.first.map(CMFormatDescriptionGetMediaSubType) else { return false }
        return codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC
    }

    /// Off the main thread. `progress` (0...1) is called from a background queue.
    /// `clip` encodes only that stretch, used when a private video is split into pieces.
    func prepare(_ url: URL, name: String, options: Options, clip: Range<Double>? = nil,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedAttachment {
        let asset = AVURLAsset(url: url)
        let fullDuration = try await asset.load(.duration).seconds
        let duration = clip.map { $0.upperBound - $0.lowerBound } ?? fullDuration
        guard fullDuration.isFinite, fullDuration > 0.1, duration.isFinite, duration > 0.05,
              let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.unreadable }
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let (natural, transform, frameRate, formats) = try await video.load(.naturalSize, .preferredTransform,
                                                                            .nominalFrameRate, .formatDescriptions)
        let shown = natural.applying(transform)
        let display = CGSize(width: abs(shown.width), height: abs(shown.height))
        guard display.width >= 2, display.height >= 2 else { throw Failure.unreadable }
        let fileSize = try checkSourceSize(url, options: options)
        let thumbnail = await Self.thumbnail(asset)

        func finish(_ data: Data, size: CGSize, length: Double) -> PreparedAttachment {
            PreparedAttachment(data: data, width: Int(size.width), height: Int(size.height), kind: .mp4,
                               thumbnail: thumbnail, name: name, duration: length)
        }

        // Already small enough, in a format the recipients can play: only repackaged. A clip has to be encoded.
        let codec = formats.first.map(CMFormatDescriptionGetMediaSubType)
        let playable = codec == kCMVideoCodecType_H264 || (options.forPrivate && codec == kCMVideoCodecType_HEVC)
        if clip == nil, playable, fileSize <= options.limit || !options.compress,
           let data = try? await remux(asset, video: video, audio: audio, transform: transform, progress: progress),
           data.count <= options.limit {
            return finish(data, size: display, length: duration)
        }
        guard options.compress else {
            if cancelled { throw CancellationError() }
            throw playable ? Failure.tooLarge(limit: options.limit) : Failure.unreadable
        }

        // Bits per second the file can afford, less the sound (capped so short clips don't request hundreds of Mbps).
        let budget = Double(options.limit) * Self.headroom * 8 / duration
        let audioBitrate = VideoEncode.audioBitrate(budget: budget, hasAudio: !audio.isEmpty)
        var videoBitrate = min(Self.maxVideoBitrate, budget - audioBitrate)
        guard videoBitrate >= VideoEncode.minVideoBitrate else {
            let floor = VideoEncode.minVideoBitrate + (audio.isEmpty ? 0 : VideoEncode.minAudioBitrate)
            let maxSeconds = Double(options.limit) * Self.headroom * 8 / floor
            throw Failure.tooLong(maxMinutes: Int(maxSeconds / 60))
        }
        // Up to three tries: if the encoder overshoots, the next aims lower by as much as it went over.
        // Each try picks size and frame rate again, so a lower target can drop to 15 fps instead of blocking.
        for attempt in 0..<3 {
            let plan = VideoEncode.picture(width: Double(display.width), height: Double(display.height), videoBitrate: videoBitrate,
                                           sourceFPS: Double(frameRate), hevc: false)
            let size = CGSize(width: plan.width, height: plan.height)
            let data = try await encode(asset, video: video, audio: audio, size: size, transform: transform,
                                        fps: Int32(plan.fps), videoBitrate: videoBitrate, audioBitrate: audioBitrate,
                                        duration: duration, clip: clip) { fraction in
                progress((Double(attempt) + fraction) / Double(attempt + 1))
            }
            if data.count <= options.limit {
                if clip != nil {
                    let played = await Self.playedDuration(data)
                    guard Self.durationMatches(played, span: duration) else {
                        throw Failure.tooLong(maxMinutes: max(1, Int(duration / 60)))
                    }
                    // The bar uses this length, so it is what the file actually plays, not the slice that was asked for.
                    return finish(data, size: size, length: played)
                }
                return finish(data, size: size, length: duration)
            }
            videoBitrate *= Double(options.limit) * Self.headroom / Double(data.count)
            guard videoBitrate >= VideoEncode.minVideoBitrate else { break }
        }
        throw Failure.tooLong(maxMinutes: Int(duration / 60 * 0.75))
    }

    func reelDimensions(_ url: URL) async throws -> (width: Int, height: Int) {
        let plan = try await streamingPlan(url)
        return (Int(plan.picture.width), Int(plan.picture.height))
    }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    func encodeReel(_ url: URL, preferHEVC: Bool = false, targetMaxBitrate: Double? = nil,
                    progress: @escaping @Sendable (Double) -> Void,
                    output: @escaping @Sendable (Data) throws -> Void) async throws
        -> ReelResult {
        let plan = try await streamingPlan(url, hevc: preferHEVC, targetMaxBitrate: targetMaxBitrate)
        let size = CGSize(width: plan.picture.width, height: plan.picture.height)
        let thumbnail = await Self.thumbnail(plan.asset)
        let posterJPEG = Self.compressedPosterJPEG(from: thumbnail, maxBytes: 8192)
        let naturalSize = try await plan.video.load(.naturalSize)
        let uprightBounds = CGRect(origin: .zero, size: naturalSize).applying(plan.transform)
        let translation = CGAffineTransform(translationX: -uprightBounds.minX, y: -uprightBounds.minY)
        let normalized = plan.transform.concatenating(translation)
        let scale = min(size.width / max(1, uprightBounds.width), size.height / max(1, uprightBounds.height))
        let transform = normalized.concatenating(CGAffineTransform(scaleX: scale, y: scale))
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: plan.video)
        layerInstruction.setTransform(transform, at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: plan.duration,
                                                                            preferredTimescale: 600))
        instruction.layerInstructions = [layerInstruction]
        let composition = AVMutableVideoComposition()
        composition.instructions = [instruction]
        composition.renderSize = size
        composition.frameDuration = CMTime(value: 1, timescale: Int32(plan.picture.fps))
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let reader = try AVAssetReader(asset: plan.asset)
        let videoOutput = AVAssetReaderVideoCompositionOutput(videoTracks: [plan.video], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        videoOutput.videoComposition = composition
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw Failure.failed }
        reader.add(videoOutput)

        var audioOutput: AVAssetReaderAudioMixOutput?
        if let primaryAudio = plan.audio.first {
            let output = Self.audioReader([primaryAudio])
            guard reader.canAdd(output) else { throw Failure.failed }
            reader.add(output)
            audioOutput = output
        }

        let writer = AVAssetWriter(contentType: UTType.mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 4, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero
        writer.shouldOptimizeForNetworkUse = true
        let failed = OSAllocatedUnfairLock(initialState: false)
        let pumpGroup = PumpGroup()
        let segmentOutput = SegmentOutput(output: output, reader: reader, writer: writer, failed: failed) {
            pumpGroup.abortAll()
        }
        writer.delegate = segmentOutput

        let videoCodec: AVVideoCodecType = preferHEVC ? .hevc : .h264
        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: Int(plan.bitrate.rounded()),
            AVVideoExpectedSourceFrameRateKey: plan.picture.fps,
            AVVideoMaxKeyFrameIntervalDurationKey: 2,
        ]
        if !preferHEVC {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: videoCodec,
            AVVideoWidthKey: Int(plan.picture.width),
            AVVideoHeightKey: Int(plan.picture.height),
            AVVideoCompressionPropertiesKey: compressionProps
        ])
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw Failure.failed }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let audioRate = Int(VideoEncode.audioBitrate(budget: plan.bitrate + 128_000, hasAudio: true))
            let channels = VideoEncode.audioChannels(for: Double(audioRate))
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: audioRate
            ])
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw Failure.failed }
            writer.add(input)
            audioInput = input
        }

        let activeMedia = ActiveMedia(reader: reader, writer: writer) { pumpGroup.abortAll() }
        guard state.withLock({ state in
            guard !state.isCancelled else { return false }
            state.activeMedia = activeMedia
            return true
        }) else { throw CancellationError() }
        defer { state.withLock { $0.activeMedia = nil } }

        guard reader.startReading(), writer.startWriting() else {
            reader.cancelReading()
            writer.cancelWriting()
            throw writer.error ?? reader.error ?? Failure.failed
        }
        writer.startSession(atSourceTime: .zero)

        func feed(_ input: AVAssetWriterInput, _ output: AVAssetReaderOutput, reportsProgress: Bool) {
            let queue = DispatchQueue(label: reportsProgress ? "duhcord.video.reel" : "duhcord.video.reel-audio",
                                      qos: .userInitiated)
            let wrappedInput = Handoff(value: input)
            let done = pumpGroup.register { wrappedInput.value.markAsFinished() }
            let pump = StreamingInputPump(input: input, output: output, duration: plan.duration,
                                          reportsProgress: reportsProgress, progress: progress, state: state,
                                          failed: failed)
            input.requestMediaDataWhenReady(on: queue) { pump.step(finish: done) }
        }
        feed(videoInput, videoOutput, reportsProgress: true)
        if let audioInput, let audioOutput { feed(audioInput, audioOutput, reportsProgress: false) }
        await pumpGroup.wait()

        if cancelled {
            reader.cancelReading()
            writer.cancelWriting()
            throw CancellationError()
        }
        if let error = segmentOutput.error {
            writer.cancelWriting()
            throw error
        }
        guard !failed.withLock({ $0 }), reader.status == .completed else {
            writer.cancelWriting()
            throw reader.error ?? writer.error ?? Failure.failed
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        if let error = segmentOutput.error { throw error }
        guard writer.status == .completed else { throw writer.error ?? Failure.failed }
        progress(1)
        return ReelResult(
            width: Int(plan.picture.width),
            height: Int(plan.picture.height),
            duration: plan.duration,
            thumbnail: thumbnail,
            posterJPEG: posterJPEG,
            hevc: preferHEVC,
            seekTable: segmentOutput.capturedSeekTable
        )
    }

    private func streamingPlan(_ url: URL, hevc: Bool = false, targetMaxBitrate: Double? = nil) async throws -> StreamingPlan {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0.1,
              let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.unreadable }
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let (natural, transform, frameRate, estimatedDataRate) = try await video.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate)
        let shown = natural.applying(transform)
        let display = CGSize(width: abs(shown.width), height: abs(shown.height))
        guard display.width >= 2, display.height >= 2 else { throw Failure.unreadable }
        let defaultCap: Double = hevc ? 1_800_000 : 2_500_000
        let ceiling = targetMaxBitrate.map { max(VideoEncode.minVideoBitrate, min(Self.maxVideoBitrate, $0)) } ?? defaultCap
        let sourceBitrate = Double(estimatedDataRate)
        let bitrate = sourceBitrate == 0
            ? ceiling
            : min(ceiling, max(VideoEncode.minVideoBitrate, sourceBitrate))
        let picture = VideoEncode.picture(width: display.width, height: display.height, videoBitrate: bitrate,
                                          sourceFPS: Double(frameRate), hevc: hevc)
        return StreamingPlan(asset: asset, video: video, audio: audio, duration: duration, transform: transform,
                            size: display, picture: picture, bitrate: bitrate)
    }

    private func checkSourceSize(_ url: URL, options: Options) throws -> Int {
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? .max
        guard options.compress || fileSize <= options.limit * 11 / 10 else {
            throw Failure.tooLarge(limit: options.limit)
        }
        return fileSize
    }

    /// Which way a track's transform turns it, tolerating floating-point drift from non-Apple encoders.
    private static func orientation(of transform: CGAffineTransform) -> CGImagePropertyOrientation {
        let angle = atan2(transform.b, transform.a)
        let tolerance = 0.05
        if abs(angle - .pi / 2) < tolerance { return .right }
        if abs(angle + .pi / 2) < tolerance { return .left }
        if abs(abs(angle) - CGFloat.pi) < tolerance { return .down }
        return .up
    }

    private static func thumbnail(_ asset: AVAsset) async -> NSImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 256, height: 256)
        if let image = try? await generator.image(at: .zero).image {
            return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        }
        return NSImage(systemSymbolName: "film", accessibilityDescription: nil) ?? NSImage()
    }

    /// Compresses a thumbnail into a <= 8 KiB JPEG embedded inside the encrypted Reel v2 manifest
    /// so recipients see an instant preview with zero CDN requests.
    private static func compressedPosterJPEG(from image: NSImage, maxBytes: Int) -> Data {
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return Data() }
        for quality in [0.65, 0.45, 0.30, 0.18] {
            if let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality]),
               jpeg.count <= maxBytes {
                return jpeg
            }
        }
        return Data()
    }

    // MARK: - Writing

    /// A writer that hands its output over in pieces (an MP4 header, then fragments), collected in memory.
    // The writer delegate appends and reads segments only while holding the lock.
    private final class MemoryOutput: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
        private let data = OSAllocatedUnfairLock(initialState: Data())

        func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data,
                         segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
            data.withLock { $0.append(segmentData) }
        }

        var collected: Data { data.withLock { $0 } }
    }

    // Each pair is accessed only by its dedicated media-data queue after setup.
    private struct TrackPair: @unchecked Sendable {
        let readerOutput: AVAssetReaderOutput
        let input: AVAssetWriterInput
    }

    /// `indefinite` keeps a one-shot remux's picture and sound in one file.
    private func makeWriter(_ output: AVAssetWriterDelegate,
                            segmentInterval: CMTime = CMTime(seconds: 4, preferredTimescale: 600)) -> AVAssetWriter {
        let writer = AVAssetWriter(contentType: UTType.mpeg4Movie)
        // Not CMAF: it allows only one track, so every video with sound failed.
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = segmentInterval
        if segmentInterval.isNumeric { writer.initialSegmentStartTime = .zero }
        writer.shouldOptimizeForNetworkUse = true
        writer.delegate = output
        return writer
    }

    /// The same picture and sound in a new file: nothing re-encoded, nothing else copied.
    private func remux(_ asset: AVAsset, video: AVAssetTrack, audio: [AVAssetTrack], transform: CGAffineTransform,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        let reader = try AVAssetReader(asset: asset)
        let output = MemoryOutput()
        let writer = makeWriter(output, segmentInterval: .indefinite)
        var pairs: [TrackPair] = []
        for track in [video] + audio.prefix(1) {
            let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            readerOutput.alwaysCopiesSampleData = false
            let hint = try await track.load(.formatDescriptions).first
            let input = AVAssetWriterInput(mediaType: track.mediaType, outputSettings: nil, sourceFormatHint: hint)
            input.expectsMediaDataInRealTime = false
            if track.mediaType == .video { input.transform = transform }
            guard reader.canAdd(readerOutput), writer.canAdd(input) else { throw Failure.failed }
            reader.add(readerOutput)
            writer.add(input)
            pairs.append(TrackPair(readerOutput: readerOutput, input: input))
        }
        let duration = try await asset.load(.duration).seconds
        return try await run(reader: reader, writer: writer, output: output, pairs: pairs, duration: duration, progress: progress)
    }

    /// Compressed pictures, in the order the encoder handed them over.
    private final class SampleBufferList: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [CMSampleBuffer] = []
        private var failure: OSStatus = noErr

        func add(_ sample: CMSampleBuffer) {
            lock.lock()
            stored.append(sample)
            lock.unlock()
        }

        func fail(_ status: OSStatus) {
            lock.lock()
            if failure == noErr { failure = status }
            lock.unlock()
        }

        var samples: [CMSampleBuffer] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        var status: OSStatus {
            lock.lock()
            defer { lock.unlock() }
            return failure
        }
    }

    /// Writes already-read samples. The ready-callback only sees this object, which is safe to pass across queues.
    private final class InputPump: @unchecked Sendable {
        let input: AVAssetWriterInput
        let samples: [CMSampleBuffer]
        let report: Bool
        let progress: @Sendable (Double) -> Void
        let state: OSAllocatedUnfairLock<State>
        let failed: OSAllocatedUnfairLock<Bool>
        private let done = OSAllocatedUnfairLock(initialState: false)
        private let index = OSAllocatedUnfairLock(initialState: 0)

        init(input: AVAssetWriterInput, samples: [CMSampleBuffer], report: Bool,
             progress: @escaping @Sendable (Double) -> Void, state: OSAllocatedUnfairLock<State>,
             failed: OSAllocatedUnfairLock<Bool>) {
            self.input = input
            self.samples = samples
            self.report = report
            self.progress = progress
            self.state = state
            self.failed = failed
        }

        func step(finish: @escaping @Sendable () -> Void) {
            while input.isReadyForMoreMediaData, !done.withLock({ $0 }) {
                let next = index.withLock { value -> Int? in
                    guard value < samples.count else { return nil }
                    let current = value
                    value += 1
                    return current
                }
                let stop: Bool
                if state.withLock({ $0.isCancelled }) || failed.withLock({ $0 }) || next == nil {
                    stop = true
                } else if let next {
                    if report, !samples.isEmpty {
                        progress(min(1, 0.9 + 0.1 * Double(next + 1) / Double(samples.count)))
                    }
                    let appended = input.append(samples[next])
                    if !appended { failed.withLock { $0 = true } }
                    stop = !appended
                } else {
                    stop = true
                }
                if stop {
                    let finished = done.withLock { finished in
                        guard !finished else { return false }
                        finished = true
                        return true
                    }
                    if finished {
                        finish()
                    }
                }
            }
        }
    }

    private final class SegmentOutput: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let output: @Sendable (Data) throws -> Void
        private weak var reader: AVAssetReader?
        private weak var writer: AVAssetWriter?
        private let failed: OSAllocatedUnfairLock<Bool>
        private let onAbort: @Sendable () -> Void
        private var storedError: Error?
        private var bytesWritten: UInt64 = 0
        private var seekPoints: [(ptsMS: UInt32, byteOffset: UInt64)] = []

        init(output: @escaping @Sendable (Data) throws -> Void, reader: AVAssetReader, writer: AVAssetWriter,
             failed: OSAllocatedUnfairLock<Bool>, onAbort: @escaping @Sendable () -> Void) {
            self.output = output
            self.reader = reader
            self.writer = writer
            self.failed = failed
            self.onAbort = onAbort
        }

        func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data,
                         segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
            lock.lock()
            defer { lock.unlock() }
            guard storedError == nil else { return }
            if segmentType == .separable, seekPoints.count < 4096 {
                let ptsSec = segmentReport?.trackReports
                    .first(where: { $0.mediaType == .video })?
                    .earliestPresentationTimeStamp.seconds
                    ?? segmentReport?.trackReports.first?.earliestPresentationTimeStamp.seconds
                if let ptsSec, ptsSec.isFinite, ptsSec >= 0 {
                    let ptsMS = UInt32(min(Double(UInt32.max), (ptsSec * 1000).rounded()))
                    seekPoints.append((ptsMS: ptsMS, byteOffset: bytesWritten))
                }
            }
            do {
                try output(segmentData)
                bytesWritten &+= UInt64(segmentData.count)
            } catch {
                storedError = error
                failed.withLock { $0 = true }
                reader?.cancelReading()
                self.writer?.cancelWriting()
                onAbort()
            }
        }

        var error: Error? {
            lock.lock()
            defer { lock.unlock() }
            return storedError
        }

        var capturedSeekTable: [(ptsMS: UInt32, byteOffset: UInt64)] {
            lock.lock()
            defer { lock.unlock() }
            return seekPoints
        }
    }

    private final class StreamingInputPump: @unchecked Sendable {
        let input: AVAssetWriterInput
        let output: AVAssetReaderOutput
        let duration: Double
        let reportsProgress: Bool
        let progress: @Sendable (Double) -> Void
        let state: OSAllocatedUnfairLock<State>
        let failed: OSAllocatedUnfairLock<Bool>
        private let done = OSAllocatedUnfairLock(initialState: false)

        init(input: AVAssetWriterInput, output: AVAssetReaderOutput, duration: Double, reportsProgress: Bool,
             progress: @escaping @Sendable (Double) -> Void, state: OSAllocatedUnfairLock<State>,
             failed: OSAllocatedUnfairLock<Bool>) {
            self.input = input
            self.output = output
            self.duration = duration
            self.reportsProgress = reportsProgress
            self.progress = progress
            self.state = state
            self.failed = failed
        }

        func step(finish: @escaping @Sendable () -> Void) {
            while input.isReadyForMoreMediaData, !done.withLock({ $0 }) {
                let shouldFinish = autoreleasepool {
                    if state.withLock({ $0.isCancelled }) || failed.withLock({ $0 }) {
                        return true
                    }
                    guard let sample = output.copyNextSampleBuffer() else { return true }
                    if reportsProgress, duration > 0 {
                        let fraction = CMSampleBufferGetPresentationTimeStamp(sample).seconds / duration
                        progress(min(1, max(0, fraction)))
                    }
                    let shouldFinish = !input.append(sample)
                    if shouldFinish { failed.withLock { $0 = true } }
                    return shouldFinish
                }
                if shouldFinish {
                    let finished = done.withLock { finished in
                        guard !finished else { return false }
                        finished = true
                        return true
                    }
                    if finished {
                        finish()
                    }
                }
            }
        }
    }

    /// Hardware H.264 / HEVC with a smooth 3-second VBV window so 2-second GOP keyframes don't pump quality.
    private static func compressionSession(size: CGSize, fps: Int32, bitrate: Double, hevc: Bool = false) throws -> VTCompressionSession {
        var session: VTCompressionSession?
        let codecType: CMVideoCodecType = hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let created = VTCompressionSessionCreate(allocator: nil, width: Int32(size.width), height: Int32(size.height),
                                                 codecType: codecType, encoderSpecification: nil,
                                                 imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                 outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard created == noErr, let session else { throw Failure.failed }
        func set(_ key: CFString, _ value: CFTypeRef) -> OSStatus {
            VTSessionSetProperty(session, key: key, value: value)
        }
        var rate = Int32(min(Double(Int32.max), max(1, bitrate.rounded())))
        var frameRate = fps
        var interval = fps * 2
        let profileLevel = hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
        guard set(kVTCompressionPropertyKey_AverageBitRate, CFNumberCreate(nil, .sInt32Type, &rate)) == noErr,
              set(kVTCompressionPropertyKey_ExpectedFrameRate, CFNumberCreate(nil, .sInt32Type, &frameRate)) == noErr,
              set(kVTCompressionPropertyKey_MaxKeyFrameInterval, CFNumberCreate(nil, .sInt32Type, &interval)) == noErr,
              set(kVTCompressionPropertyKey_ProfileLevel, profileLevel) == noErr else {
            VTCompressionSessionInvalidate(session)
            throw Failure.failed
        }
        _ = set(kVTCompressionPropertyKey_ColorPrimaries, AVVideoColorPrimaries_ITU_R_709_2 as CFString)
        _ = set(kVTCompressionPropertyKey_TransferFunction, AVVideoTransferFunction_ITU_R_709_2 as CFString)
        _ = set(kVTCompressionPropertyKey_YCbCrMatrix, AVVideoYCbCrMatrix_ITU_R_709_2 as CFString)
        guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
            VTCompressionSessionInvalidate(session)
            throw Failure.failed
        }
        // Smooth 3-second VBV cap (prevents 1s keyframe pumping while keeping total size predictable).
        let bytesPer3Seconds = max(1, Int((bitrate / 8 * 3.0).rounded()))
        let limits = [NSNumber(value: bytesPer3Seconds), NSNumber(value: 3)] as CFArray
        guard set(kVTCompressionPropertyKey_DataRateLimits, limits) == noErr else {
            VTCompressionSessionInvalidate(session)
            throw Failure.failed
        }
        return session
    }

    /// A clip keeps the source timeline, so every sample in the slice moves back by the same start.
    private static func shiftedTime(_ time: CMTime, from origin: CMTime) -> CMTime {
        guard origin.isNumeric, origin.seconds > 0.05, time.isNumeric else { return time }
        return CMTimeSubtract(time, origin)
    }

    /// How long the file that was just written actually plays.
    private static func playedDuration(_ data: Data) async -> Double {
        let loader = MemoryAssetLoader(data: data)
        let asset = loader.makeAsset()
        return (try? await asset.load(.duration).seconds) ?? 0
    }

    /// Close enough to the slice that was asked for. A file that starts at the wrong place fails this.
    private static func durationMatches(_ played: Double, span: Double) -> Bool {
        guard played.isFinite, span.isFinite, played > 0.2 else { return false }
        let slack = max(1.0, span * 0.02)
        return played >= span - slack && played <= span + slack
    }

    /// Moves a sample's timestamps back by `origin`, so a later piece of a film starts at zero.
    private static func shifted(_ sample: CMSampleBuffer, from origin: CMTime) -> CMSampleBuffer {
        guard origin.isNumeric, origin.seconds > 0 else { return sample }
        let count = CMSampleBufferGetNumSamples(sample)
        guard count > 0 else { return sample }
        var info = Array(repeating: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid,
                                                       decodeTimeStamp: .invalid), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &info, entriesNeededOut: nil) == noErr
        else { return sample }
        for index in info.indices {
            info[index].presentationTimeStamp = shiftedTime(info[index].presentationTimeStamp, from: origin)
            if info[index].decodeTimeStamp.isNumeric {
                info[index].decodeTimeStamp = shiftedTime(info[index].decodeTimeStamp, from: origin)
            }
        }
        var copy: CMSampleBuffer?
        let timingCount = info.count
        let made = info.withUnsafeMutableBufferPointer { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return kCMSampleBufferError_RequiredParameterMissing }
            return CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample,
                                                         sampleTimingEntryCount: timingCount, sampleTimingArray: base,
                                                         sampleBufferOut: &copy)
        }
        guard made == noErr, let copy else { return sample }
        return copy
    }

    private func encode(_ asset: AVAsset, video: AVAssetTrack, audio: [AVAssetTrack], size: CGSize,
                        transform: CGAffineTransform, fps: Int32,
                        videoBitrate: Double, audioBitrate: Double, duration: Double, clip: Range<Double>?,
                        progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        // Finished before the picture reader exists. The two readers together left a split piece with no sound.
        let origin = CMTime(seconds: clip?.lowerBound ?? 0, preferredTimescale: 600)
        let sound = try readSound(asset, tracks: Array(audio.prefix(1)), bitrate: audioBitrate, origin: origin, clip: clip)
        let reader = try AVAssetReader(asset: asset)
        // Turned upright, scaled down and brought to standard (SDR) colour by the composition, at most 30 fps.
        let turn = Self.orientation(of: transform)
        let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            var source = request.sourceImage
            // The composition hands frames over upright; if one still comes sideways (its width and height the
            // wrong way round for the picture), turn it here.
            let sideways = (source.extent.width > source.extent.height) != (size.width > size.height)
            if sideways, size.width != size.height, turn == .left || turn == .right { source = source.oriented(turn) }
            let moved = source.transformed(by: CGAffineTransform(translationX: -source.extent.minX, y: -source.extent.minY))
            let scale = min(size.width / max(1, moved.extent.width), size.height / max(1, moved.extent.height))
            request.finish(with: moved.transformed(by: CGAffineTransform(scaleX: scale, y: scale)), context: nil)
        }
        composition.renderSize = size
        composition.frameDuration = CMTime(value: 1, timescale: fps)
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let videoOutput = AVAssetReaderVideoCompositionOutput(videoTracks: [video], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        videoOutput.videoComposition = composition
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw Failure.failed }
        reader.add(videoOutput)

        let session = try Self.compressionSession(size: size, fps: fps, bitrate: videoBitrate)
        defer { VTCompressionSessionInvalidate(session) }
        let frames = SampleBufferList()
        let reading = ActiveMedia(reader: reader, writer: nil)
        guard state.withLock({ state in
            guard !state.isCancelled else { return false }
            state.activeMedia = reading
            return true
        }) else { throw CancellationError() }
        defer { state.withLock { $0.activeMedia = nil } }
        if let clip {
            reader.timeRange = CMTimeRange(start: origin, duration: CMTime(seconds: clip.upperBound - clip.lowerBound,
                                                                           preferredTimescale: 600))
        }
        guard reader.startReading() else { throw Failure.failed }

        let frameDuration = CMTime(value: 1, timescale: fps)
        var encodeFailed = false
        while !cancelled {
            let keepGoing = autoreleasepool { () -> Bool in
                guard let sample = videoOutput.copyNextSampleBuffer() else { return false }
                guard let image = CMSampleBufferGetImageBuffer(sample) else { return true }
                let raw = CMSampleBufferGetPresentationTimeStamp(sample)
                let pts = Self.shiftedTime(raw, from: origin)
                if duration > 0 { progress(min(0.9, max(0, pts.seconds / duration))) }
                var sampleDuration = CMSampleBufferGetDuration(sample)
                if !sampleDuration.isValid || sampleDuration.isIndefinite { sampleDuration = frameDuration }
                let status = VTCompressionSessionEncodeFrame(
                    session, imageBuffer: image, presentationTimeStamp: pts, duration: sampleDuration,
                    frameProperties: nil, infoFlagsOut: nil, outputHandler: { status, _, compressed in
                        if status != noErr {
                            frames.fail(status)
                            return
                        }
                        if let compressed { frames.add(compressed) }
                    })
                if status != noErr {
                    encodeFailed = true
                    return false
                }
                return true
            }
            if !keepGoing { break }
        }
        if cancelled || encodeFailed { reader.cancelReading() }
        let complete = cancelled || encodeFailed
            ? noErr
            : VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        if cancelled { throw CancellationError() }
        guard !encodeFailed, complete == noErr, frames.status == noErr, !frames.samples.isEmpty,
              reader.status == .completed else { throw Failure.failed }
        return try await mux(reader: reader, video: frames.samples, audio: sound, progress: progress)
    }

    /// AAC for this stretch, read to the end before the picture so the two readers never run together.
    private func readSound(_ asset: AVAsset, tracks: [AVAssetTrack], bitrate: Double, origin: CMTime,
                           clip: Range<Double>?) throws -> [CMSampleBuffer] {
        guard !tracks.isEmpty else { return [] }
        let reader = try AVAssetReader(asset: asset)
        let output = Self.audioReader(tracks)
        guard reader.canAdd(output) else { throw Failure.failed }
        reader.add(output)
        if let clip {
            reader.timeRange = CMTimeRange(start: origin, duration: CMTime(seconds: clip.upperBound - clip.lowerBound,
                                                                           preferredTimescale: 600))
        }
        let reading = ActiveMedia(reader: reader, writer: nil)
        guard state.withLock({ state in
            guard !state.isCancelled else { return false }
            state.activeMedia = reading
            return true
        }) else { throw CancellationError() }
        defer { state.withLock { $0.activeMedia = nil } }
        guard reader.startReading() else { throw Failure.failed }
        return try readSoundPackets(from: reader, output: output, bitrate: bitrate, origin: origin)
    }

    private func readSoundPackets(from reader: AVAssetReader, output: AVAssetReaderAudioMixOutput,
                                  bitrate: Double, origin: CMTime) throws -> [CMSampleBuffer] {
        guard let first = output.copyNextSampleBuffer() else {
            if cancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            // An empty/silent audio track shouldn't abort encoding the video.
            if reader.status == .completed { return [] }
            throw Failure.failed
        }
        let packets: [CMSampleBuffer]
        do {
            packets = try Self.aacPackets(
                output, first: Self.shifted(first, from: origin), bitrate: bitrate, origin: origin)
        } catch {
            if cancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            throw error
        }
        if cancelled {
            reader.cancelReading()
            throw CancellationError()
        }
        guard reader.status == .completed, !packets.isEmpty else { throw Failure.failed }
        return packets
    }

    /// Puts the already-capped H.264 pictures, and AAC for the sound, into the same fragmented MP4 as a remux.
    private func mux(reader: AVAssetReader, video: [CMSampleBuffer], audio: [CMSampleBuffer],
                     progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        guard let hint = CMSampleBufferGetFormatDescription(video[0]) else { throw Failure.failed }
        // `audio` is already AAC. The writer cannot encode the sound while the picture is already H.264.
        let sound = audio
        let collected = MemoryOutput()
        // A timed fragment cannot carry picture and sound together. One fragment at the end can.
        let writer = makeWriter(collected, segmentInterval: .indefinite)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: hint)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw Failure.failed }
        writer.add(videoInput)
        let includeAudio = !sound.isEmpty
        var audioInput: AVAssetWriterInput?
        if includeAudio {
            guard let audioHint = CMSampleBufferGetFormatDescription(sound[0]) else { throw Failure.failed }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioHint)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw Failure.failed }
            writer.add(input)
            audioInput = input
        }
        let pumpGroup = PumpGroup()
        let writing = ActiveMedia(reader: reader, writer: writer) { pumpGroup.abortAll() }
        guard state.withLock({ state -> Bool in
            guard !state.isCancelled else { return false }
            state.activeMedia = writing
            return true
        }) else { throw CancellationError() }
        guard writer.startWriting() else { throw Failure.failed }
        writer.startSession(atSourceTime: .zero)

        let failed = OSAllocatedUnfairLock(initialState: false)
        let state = self.state
        func feed(_ input: AVAssetWriterInput, _ samples: [CMSampleBuffer], report: Bool) {
            let queue = DispatchQueue(label: report ? "duhcord.video.mux" : "duhcord.video.mux-audio", qos: .userInitiated)
            let wrappedInput = Handoff(value: input)
            let done = pumpGroup.register { wrappedInput.value.markAsFinished() }
            let pump = InputPump(input: input, samples: samples, report: report, progress: progress, state: state, failed: failed)
            input.requestMediaDataWhenReady(on: queue) { pump.step(finish: done) }
        }
        feed(videoInput, video, report: true)
        if includeAudio, let audioInput { feed(audioInput, sound, report: false) }
        await pumpGroup.wait()
        if cancelled {
            writer.cancelWriting()
            throw CancellationError()
        }
        if failed.withLock({ $0 }) {
            writer.cancelWriting()
            throw Failure.failed
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else { throw Failure.failed }
        progress(1)
        return collected.collected
    }

    private static func wait(_ group: DispatchGroup) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global()) { continuation.resume() }
        }
    }

    /// Reads stereo PCM and makes AAC before the picture is read.
    /// Two channels even at the lowest bitrate: a mono mix came back with nothing to play.
    private static func audioReader(_ tracks: [AVAssetTrack]) -> AVAssetReaderAudioMixOutput {
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = true
        return output
    }

    /// AAC packets starting at the first sample's time. Empty when there is nothing to encode.
    private static func aacPackets(_ output: AVAssetReaderAudioMixOutput, first: CMSampleBuffer,
                                   bitrate: Double, origin: CMTime) throws -> [CMSampleBuffer] {
        guard let sourceDescription = CMSampleBufferGetFormatDescription(first),
              let basic = CMAudioFormatDescriptionGetStreamBasicDescription(sourceDescription) else {
            throw Failure.failed
        }
        let targetChannels = VideoEncode.audioChannels(for: bitrate)
        guard let source = AVAudioFormat(streamDescription: basic),
              let destination = AVAudioFormat(settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: basic.pointee.mSampleRate,
                AVNumberOfChannelsKey: targetChannels,
                AVEncoderBitRateKey: Int(bitrate),
              ]),
              let converter = AVAudioConverter(from: source, to: destination) else { throw Failure.failed }
        let sourceBuffers = PCMSource(output: output, first: first, format: source, origin: origin)
        var encoded: [CMSampleBuffer] = []
        var failure: NSError?
        let sampleRate = basic.pointee.mSampleRate
        var cursor = CMSampleBufferGetPresentationTimeStamp(first)
        while true {
            let packet = AVAudioCompressedBuffer(format: destination, packetCapacity: 8,
                                                 maximumPacketSize: converter.maximumOutputPacketSize)
            let status = converter.convert(to: packet, error: &failure) { requested, outStatus in
                sourceBuffers.next(outStatus, packets: requested)
            }
            // The AAC format leaves the packet size unset. Treating that as one sample runs the song about a
            // thousand times too fast.
            let packetDuration = Self.aacFrameDuration(packet, sampleRate: sampleRate)
            if packet.packetCount > 0, let sample = compressedAudioSample(packet, at: cursor, packetDuration: packetDuration) {
                cursor = CMTimeAdd(cursor, CMSampleBufferGetDuration(sample))
                encoded.append(sample)
            }
            if status == .endOfStream || status == .error || (status == .inputRanDry && packet.packetCount == 0) { break }
            if failure != nil { break }
        }
        if failure != nil || encoded.isEmpty { throw Failure.failed }
        return encoded
    }

    /// AAC-LC packets hold 1024 frames. A reported count of 0 or 1 is the unset format, not the real size.
    private static func aacFrameDuration(_ buffer: AVAudioCompressedBuffer, sampleRate: Float64) -> CMTime {
        let reported = buffer.format.streamDescription.pointee.mFramesPerPacket
        let frames: UInt32 = reported > 1 ? reported : 1024
        return CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(sampleRate.rounded()))
    }

    /// One compressed buffer may hold several AAC packets. Their times walk forward from `time`.
    private static func compressedAudioSample(_ buffer: AVAudioCompressedBuffer, at time: CMTime,
                                              packetDuration: CMTime) -> CMSampleBuffer? {
        let packetCount = CMItemCount(buffer.packetCount)
        guard packetCount > 0 else { return nil }
        let format = buffer.format.formatDescription
        let dataLength = Int(buffer.byteLength)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: dataLength,
                                                  blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                  dataLength: dataLength, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        guard CMBlockBufferReplaceDataBytes(with: buffer.data, blockBuffer: block, offsetIntoDestination: 0,
                                            dataLength: dataLength) == noErr else { return nil }
        var cursor = time
        var timings = [CMSampleTimingInfo]()
        var sizes = [Int]()
        let descriptions = buffer.packetDescriptions
        for index in 0..<packetCount {
            timings.append(CMSampleTimingInfo(duration: packetDuration, presentationTimeStamp: cursor, decodeTimeStamp: .invalid))
            cursor = CMTimeAdd(cursor, packetDuration)
            let size = descriptions.map { Int($0[index].mDataByteSize) } ?? dataLength / Int(packetCount)
            sizes.append(size)
        }
        var sample: CMSampleBuffer?
        let status = timings.withUnsafeMutableBufferPointer { timingBuffer in
            sizes.withUnsafeMutableBufferPointer { sizeBuffer in
                CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil,
                                     refcon: nil, formatDescription: format, sampleCount: packetCount,
                                     sampleTimingEntryCount: packetCount, sampleTimingArray: timingBuffer.baseAddress,
                                     sampleSizeEntryCount: packetCount, sampleSizeArray: sizeBuffer.baseAddress,
                                     sampleBufferOut: &sample)
            }
        }
        guard status == noErr else { return nil }
        return sample
    }

    /// Supplies converter-sized slices from the reader as samples arrive.
    private final class PCMSource: @unchecked Sendable {
        let output: AVAssetReaderAudioMixOutput
        let format: AVAudioFormat
        let origin: CMTime
        var sample: CMSampleBuffer?
        var offset = 0

        init(output: AVAssetReaderAudioMixOutput, first: CMSampleBuffer, format: AVAudioFormat, origin: CMTime) {
            self.output = output
            sample = first
            self.format = format
            self.origin = origin
        }

        func next(_ outStatus: UnsafeMutablePointer<AVAudioConverterInputStatus>, packets requested: AVAudioPacketCount) -> AVAudioBuffer? {
            let wanted = Int(requested)
            guard wanted > 0 else {
                outStatus.pointee = .noDataNow
                return nil
            }
            while true {
                guard let sample else {
                    guard let next = output.copyNextSampleBuffer() else {
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    self.sample = VideoPrep.shifted(next, from: origin)
                    continue
                }
                let available = CMSampleBufferGetNumSamples(sample) - offset
                if available <= 0 {
                    self.sample = nil
                    offset = 0
                    continue
                }
                let frames = min(wanted, available)
                guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                pcm.frameLength = AVAudioFrameCount(frames)
                guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: Int32(offset), frameCount: Int32(frames),
                                                                   into: pcm.mutableAudioBufferList) == noErr else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                offset += frames
                if offset >= CMSampleBufferGetNumSamples(sample) {
                    self.sample = nil
                    offset = 0
                }
                outStatus.pointee = .haveData
                return pcm
            }
        }
    }

    /// Moves every sample from the reader to the writer, each track on its own queue, then finishes the file.
    private func run(reader: AVAssetReader, writer: AVAssetWriter, output: MemoryOutput,
                     pairs: [TrackPair], duration: Double,
                     progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        let pumpGroup = PumpGroup()
        let activeMedia = ActiveMedia(reader: reader, writer: writer) { pumpGroup.abortAll() }
        guard state.withLock({ state in
            guard !state.isCancelled else { return false }
            state.activeMedia = activeMedia
            return true
        }) else { throw CancellationError() }
        defer {
            state.withLock { $0.activeMedia = nil }
        }

        guard reader.startReading(), writer.startWriting() else { throw Failure.failed }
        writer.startSession(atSourceTime: .zero)
        let state = self.state
        for (index, track) in pairs.enumerated() {
            let queue = DispatchQueue(label: "duhcord.video.\(index)", qos: .userInitiated)
            let complete = pumpGroup.register { track.input.markAsFinished() }
            let done = OSAllocatedUnfairLock(initialState: false)
            track.input.requestMediaDataWhenReady(on: queue) { [track, state, done, complete] in
                while track.input.isReadyForMoreMediaData, !done.withLock({ $0 }) {
                    let shouldFinish: Bool
                    if state.withLock({ $0.isCancelled }) {
                        shouldFinish = true
                    } else if let sample = track.readerOutput.copyNextSampleBuffer() {
                        if index == 0, duration > 0 {
                            progress(min(1, CMSampleBufferGetPresentationTimeStamp(sample).seconds / duration))
                        }
                        shouldFinish = !track.input.append(sample)
                    } else {
                        shouldFinish = true
                    }
                    if shouldFinish {
                        let finished = done.withLock { finished in
                            guard !finished else { return false }
                            finished = true
                            return true
                        }
                        if finished {
                            complete()
                        }
                    }
                }
            }
        }
        await pumpGroup.wait()
        if cancelled {
            reader.cancelReading()
            writer.cancelWriting()
            throw CancellationError()
        }
        guard reader.status == .completed else {
            writer.cancelWriting()
            throw Failure.failed
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else { throw Failure.failed }
        return output.collected
    }
}
