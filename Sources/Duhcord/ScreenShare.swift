import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import DuhcordCore
import DuhcordVoiceKit
import os
@preconcurrency import ScreenCaptureKit
import VideoToolbox

// MARK: - Screen Share Configuration & Hardware Encoder (`V-06`)

struct ScreenShareConfig {
    enum Source {
        case display(SCDisplay)
        case window(SCWindow)

        var label: String {
            switch self {
            case .display(let d): return "Display \(d.displayID) (\(d.width)×\(d.height))"
            case .window(let w):
                let app = w.owningApplication?.applicationName ?? "Window"
                let title = w.title?.isEmpty == false ? " — \(w.title!)" : ""
                return app + title
            }
        }
    }

    let source: Source
    let width: Int
    let height: Int
    let fps: Int
}

/// Captures a macOS display or window with `ScreenCaptureKit` and encodes real-time H.264 Annex-B frames
/// via Apple's hardware `VideoToolbox` (`VTCompressionSession`) (`V-06`).
final class ScreenCaptureEncoder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var onEncodedFrame: ((_ annexB: Data, _ timestamp90k: UInt32, _ isKeyframe: Bool) -> Void)?
    var onLocalPreviewBuffer: ((CMSampleBuffer) -> Void)?
    var onError: ((String) -> Void)?

    private let queue = DispatchQueue(label: "duhcord.screencapture", qos: .userInteractive)
    private let stateLock = OSAllocatedUnfairLock(initialState: false) // true once stopped
    private var stream: SCStream?
    private var compressionSession: VTCompressionSession?
    private var startPTS: Double?
    private var paused = false
    private var forceNextKeyframe = true

    deinit {
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
        }
    }

    private var isStopped: Bool {
        stateLock.withLock { $0 }
    }

    func start(config: ScreenShareConfig) async throws {
        guard !isStopped else { return }
        let filter: SCContentFilter
        switch config.source {
        case .display(let display):
            filter = SCContentFilter(display: display, excludingWindows: [])
        case .window(let window):
            filter = SCContentFilter(desktopIndependentWindow: window)
        }

        let scConfig = SCStreamConfiguration()
        scConfig.width = config.width
        scConfig.height = config.height
        scConfig.scalesToFit = true
        scConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, config.fps)))
        scConfig.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        scConfig.queueDepth = 4
        scConfig.showsCursor = true

        try setupEncoder(width: Int32(config.width), height: Int32(config.height), fps: config.fps)

        let scStream = SCStream(filter: filter, configuration: scConfig, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await scStream.startCapture()
        if isStopped {
            // Stop raced with startCapture(): immediately tear down so macOS doesn't keep recording.
            try? await scStream.stopCapture()
            return
        }
        stream = scStream
    }

    func setPaused(_ paused: Bool) {
        queue.async { self.paused = paused }
    }

    /// Forces the next encoded frame to be an IDR keyframe with SPS+PPS (called once DAVE E2EE goes live).
    func requestKeyframe() {
        queue.async { self.forceNextKeyframe = true }
    }

    func stop() {
        stateLock.withLock { $0 = true }
        let currentStream = stream
        stream = nil
        queue.async {
            if let session = self.compressionSession {
                VTCompressionSessionInvalidate(session)
                self.compressionSession = nil
            }
        }
        if let currentStream {
            Task { try? await currentStream.stopCapture() }
        }
    }

    private func setupEncoder(width: Int32, height: Int32, fps: Int) throws {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw NSError(domain: "DuhcordScreenShare", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "Couldn't create hardware H.264 encoder (OSStatus \(status))."])
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        let bitrate = width >= 1920 ? 4_000_000 : 2_200_000
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTCompressionSessionPrepareToEncodeFrames(session)
        compressionSession = session
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !isStopped, !paused, sampleBuffer.isValid else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let frameStatus = SCFrameStatus(rawValue: statusRaw),
           frameStatus != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let session = compressionSession else { return }
        onLocalPreviewBuffer?(sampleBuffer)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        var props: CFDictionary?
        if forceNextKeyframe {
            forceNextKeyframe = false
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }
        _ = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: props,
            infoFlagsOut: nil
        ) { [weak self] status, _, encodedSampleBuffer in
            guard status == noErr, let encodedSampleBuffer, let self, !self.isStopped,
                  let extracted = Self.extractAnnexBFrame(from: encodedSampleBuffer) else { return }
            self.queue.async {
                self.deliverEncodedFrame(extracted.annexB, ptsSec: extracted.ptsSec, isKeyframe: extracted.isKeyframe)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard !isStopped else { return }
        onError?(error.localizedDescription)
    }

    private static func extractAnnexBFrame(from sampleBuffer: CMSampleBuffer) -> (annexB: Data, ptsSec: Double, isKeyframe: Bool)? {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var annexB = Data()

        // Prepend SPS + PPS parameter sets on keyframes so viewers can join mid-stream.
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var paramCount = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &paramCount, nalUnitHeaderLengthOut: nil
            )
            for idx in 0..<paramCount {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc, parameterSetIndex: idx, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                ) == noErr, let ptr, size > 0 {
                    annexB.append(contentsOf: startCode)
                    annexB.append(ptr, count: size)
                }
            }
        }

        // Convert length-prefixed AVCC NALUs into Annex-B (handling discontiguous CMBlockBuffers safely).
        let totalLength = CMBlockBufferGetDataLength(dataBuffer)
        guard totalLength > 4 else { return nil }
        var contiguousCopy: [UInt8]?
        var rawBase: UnsafePointer<UInt8>?
        if CMBlockBufferIsRangeContiguous(dataBuffer, atOffset: 0, length: totalLength) {
            var ptr: UnsafeMutablePointer<Int8>?
            var len = 0
            if CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                           totalLengthOut: &len, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
               let ptr, len >= totalLength {
                rawBase = UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
            }
        }
        if rawBase == nil {
            var buf = [UInt8](repeating: 0, count: totalLength)
            let copyErr = buf.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: totalLength, destination: raw.baseAddress!)
            }
            guard copyErr == kCMBlockBufferNoErr else { return nil }
            contiguousCopy = buf
        }

        let appendNALUs: (UnsafePointer<UInt8>, Int) -> Void = { base, count in
            var offset = 0
            while offset + 4 <= count {
                var naluLenBE: UInt32 = 0
                memcpy(&naluLenBE, base.advanced(by: offset), 4)
                let naluLen = Int(UInt32(bigEndian: naluLenBE))
                offset += 4
                guard naluLen > 0, offset + naluLen <= count else { break }
                annexB.append(contentsOf: startCode)
                annexB.append(base.advanced(by: offset), count: naluLen)
                offset += naluLen
            }
        }
        if let rawBase {
            appendNALUs(rawBase, totalLength)
        } else if let copy = contiguousCopy {
            copy.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress { appendNALUs(base, copy.count) }
            }
        }

        guard !annexB.isEmpty else { return nil }
        let ptsSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        guard ptsSec.isFinite else { return nil }
        return (annexB, ptsSec, isKeyframe)
    }

    private func deliverEncodedFrame(_ annexB: Data, ptsSec: Double, isKeyframe: Bool) {
        guard !isStopped else { return }
        if startPTS == nil { startPTS = ptsSec }
        let elapsed = max(0, ptsSec - (startPTS ?? ptsSec))
        let ts90k = UInt32(truncatingIfNeeded: UInt64(elapsed * 90_000.0))
        onEncodedFrame?(annexB, ts90k, isKeyframe)
    }
}

// MARK: - H.264 Annex-B -> CMSampleBuffer Converter for Hardware AVSampleBufferDisplayLayer (`V-06`)

final class H264SampleBufferBuilder {
    private var sps: [UInt8]?
    private var pps: [UInt8]?
    private var formatDesc: CMVideoFormatDescription?
    private var awaitingIDR = true

    func reset() {
        sps = nil
        pps = nil
        formatDesc = nil
        awaitingIDR = true
    }

    func requireIDR() {
        awaitingIDR = true
    }

    func makeSampleBuffer(fromAnnexB data: Data, timestamp90k: UInt32) -> CMSampleBuffer? {
        let nalus = H264RTP.splitAnnexBNALUs([UInt8](data))
        var videoNALUs: [[UInt8]] = []
        var paramsChanged = false
        var hasIDR = false

        for nalu in nalus where !nalu.isEmpty {
            let nalType = nalu[0] & 0x1F
            if nalType == 7 {
                if sps != nalu { sps = nalu; paramsChanged = true }
            } else if nalType == 8 {
                if pps != nalu { pps = nalu; paramsChanged = true }
            } else if nalType == 1 || nalType == 5 {
                if nalType == 5 { hasIDR = true }
                videoNALUs.append(nalu)
            }
        }

        if paramsChanged, let sps, let pps {
            formatDesc = Self.createFormatDescription(sps: sps, pps: pps)
            awaitingIDR = true
        }
        guard let formatDesc, !videoNALUs.isEmpty else { return nil }
        if awaitingIDR {
            guard hasIDR else { return nil }
            awaitingIDR = false
        }

        // Pack into AVCC 4-byte big-endian length-prefixed buffer
        var avcc = Data()
        for nalu in videoNALUs {
            var lenBE = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &lenBE) { avcc.append(contentsOf: $0) }
            avcc.append(contentsOf: nalu)
        }

        var blockBuffer: CMBlockBuffer?
        let count = avcc.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: count, flags: 0, blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = avcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: count)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(timestamp90k), timescale: 90_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = count
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: formatDesc,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sampleBuffer
    }

    private static func createFormatDescription(sps: [UInt8], pps: [UInt8]) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBufferPointer { spsBuf in
            pps.withUnsafeBufferPointer { ppsBuf in
                var pointers: [UnsafePointer<UInt8>] = [spsBuf.baseAddress!, ppsBuf.baseAddress!]
                var sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: &pointers,
                    parameterSetSizes: &sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
            }
        }
        return status == noErr ? desc : nil
    }
}

// MARK: - Share Screen Picker Sheet (`V-06`)

@MainActor
final class ShareScreenPickerSheetController: NSViewController {
    var onStartShare: ((ScreenShareConfig) -> Void)?

    private let sourcePopup = NSPopUpButton()
    private let resolutionControl = NSSegmentedControl(labels: ["720p", "1080p"], trackingMode: .selectOne, target: nil, action: nil)
    private let fpsControl = NSSegmentedControl(labels: ["15 fps", "30 fps", "60 fps"], trackingMode: .selectOne, target: nil, action: nil)
    private let statusLabel = NSTextField(wrappingLabelWithString: "Loading displays & windows…")
    private let openPrefsButton = NSButton(title: "Open Screen Recording Settings…", target: nil, action: nil)
    private let startButton = NSButton(title: "Go Live", target: nil, action: nil)
    private var sources: [ScreenShareConfig.Source] = []

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 270))

        let title = NSTextField(labelWithString: "Share Your Screen (Go Live)")
        title.font = Theme.headingFont

        sourcePopup.translatesAutoresizingMaskIntoConstraints = false
        sourcePopup.widthAnchor.constraint(equalToConstant: 280).isActive = true

        resolutionControl.selectedSegment = 0
        fpsControl.selectedSegment = 1

        let grid = NSGridView(views: [
            [fieldLabel("Screen or Window:"), sourcePopup],
            [fieldLabel("Resolution:"), resolutionControl],
            [fieldLabel("Frame Rate:"), fpsControl],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10
        grid.columnSpacing = 10

        statusLabel.font = Theme.smallFont
        statusLabel.textColor = .secondaryLabelColor
        openPrefsButton.bezelStyle = .rounded
        openPrefsButton.controlSize = .small
        openPrefsButton.target = self
        openPrefsButton.action = #selector(openScreenRecordingPrefs)
        openPrefsButton.isHidden = true

        let refreshBtn = NSButton(title: "Refresh", target: self, action: #selector(refreshClicked))
        refreshBtn.bezelStyle = .rounded
        refreshBtn.controlSize = .small
        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        cancelBtn.keyEquivalent = "\u{1b}"
        startButton.bezelStyle = .rounded
        startButton.keyEquivalent = "\r"
        startButton.target = self
        startButton.action = #selector(startClicked)
        startButton.isEnabled = false

        let footer = NSStackView(views: [openPrefsButton, refreshBtn, NSView(), cancelBtn, startButton])
        footer.orientation = .horizontal
        footer.spacing = 8

        let stack = NSStackView(views: [title, grid, statusLabel, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
        ])
        view = root
        loadSources()
    }

    private func fieldLabel(_ text: String) -> NSTextField {
        let f = NSTextField(labelWithString: text)
        f.font = Theme.smallFont
        f.textColor = .secondaryLabelColor
        return f
    }

    private func loadSources() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                var list: [ScreenShareConfig.Source] = content.displays.map { .display($0) }
                let myBundle = Bundle.main.bundleIdentifier
                let usefulWindows = content.windows.filter { w in
                    guard w.isOnScreen, w.frame.width >= 200, w.frame.height >= 150 else { return false }
                    if let bid = myBundle, w.owningApplication?.bundleIdentifier == bid { return false }
                    return w.owningApplication?.applicationName.isEmpty == false
                }
                list += usefulWindows.prefix(20).map { .window($0) }
                self.sources = list
                self.sourcePopup.removeAllItems()
                for (index, src) in list.enumerated() {
                    let item = NSMenuItem(title: src.label, action: nil, keyEquivalent: "")
                    item.tag = index
                    self.sourcePopup.menu?.addItem(item)
                }
                if !list.isEmpty { self.sourcePopup.selectItem(at: 0) }
                self.startButton.isEnabled = !list.isEmpty
                self.statusLabel.textColor = .secondaryLabelColor
                self.openPrefsButton.isHidden = true
                self.statusLabel.stringValue = list.isEmpty
                    ? "No shareable displays or windows found."
                    : "Video is hardware-encoded with Apple VideoToolbox and encrypted end-to-end with DAVE."
            } catch {
                self.statusLabel.stringValue = "Screen Recording permission is needed to share your screen."
                self.statusLabel.textColor = .systemOrange
                self.openPrefsButton.isHidden = false
            }
        }
    }

    @objc private func openScreenRecordingPrefs() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func refreshClicked() {
        statusLabel.stringValue = "Refreshing displays & windows…"
        statusLabel.textColor = .secondaryLabelColor
        loadSources()
    }

    @objc private func cancelClicked() { dismiss(self) }

    @objc private func startClicked() {
        let idx = sourcePopup.indexOfSelectedItem
        guard idx >= 0, idx < sources.count else { return }
        let (w, h) = resolutionControl.selectedSegment == 1 ? (1920, 1080) : (1280, 720)
        let fps: Int
        switch fpsControl.selectedSegment {
        case 0: fps = 15
        case 2: fps = 60
        default: fps = 30
        }
        let cfg = ScreenShareConfig(source: sources[idx], width: w, height: h, fps: fps)
        dismiss(self)
        onStartShare?(cfg)
    }
}

// MARK: - Live Stream Viewer / Host Preview Window (`V-06`)

@MainActor
final class StreamViewerWindowController: NSWindowController, NSWindowDelegate {
    var onStop: (() -> Void)?
    var onTogglePause: ((Bool) -> Void)?

    private let displayLayer = AVSampleBufferDisplayLayer()
    private let videoHostView = NSView()
    private let hudBar = NSVisualEffectView()
    private let liveBadge = NSTextField(labelWithString: " LIVE ")
    private let e2eeBadge = NSTextField(labelWithString: " 🔒 DAVE E2EE ")
    private let titleLabel = NSTextField(labelWithString: "")
    private let statsLabel = NSTextField(labelWithString: "Connecting…")
    private let pauseButton = NSButton(title: "Pause", target: nil, action: nil)
    private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    private let decoder = H264SampleBufferBuilder()
    private let isHosting: Bool
    private var isPaused = false
    private var framesInSecond = 0
    private var lastFPSCheck = Date()

    init(title: String, isHosting: Bool) {
        self.isHosting = isHosting
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = isHosting ? "Sharing Screen — \(title)" : "Watching \(title)"
        window.minSize = NSSize(width: 480, height: 300)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        super.init(window: window)
        window.delegate = self
        buildUI(title: title)
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func windowWillClose(_ notification: Notification) {
        displayLayer.flushAndRemoveImage()
        onStop?()
    }

    private func buildUI(title: String) {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor

        // Layer-hosting rule: assign custom AVSampleBufferDisplayLayer BEFORE setting wantsLayer = true.
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        videoHostView.layer = displayLayer
        videoHostView.wantsLayer = true

        hudBar.material = .hudWindow
        hudBar.blendingMode = .withinWindow
        hudBar.state = .active
        hudBar.wantsLayer = true
        hudBar.layer?.cornerRadius = 10

        liveBadge.font = NSFont.systemFont(ofSize: 10, weight: .bold)
        liveBadge.textColor = .white
        liveBadge.wantsLayer = true
        liveBadge.layer?.cornerRadius = 4
        liveBadge.layer?.backgroundColor = NSColor.systemRed.cgColor

        e2eeBadge.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        e2eeBadge.textColor = .white
        e2eeBadge.wantsLayer = true
        e2eeBadge.layer?.cornerRadius = 4
        e2eeBadge.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.85).cgColor
        e2eeBadge.isHidden = true

        titleLabel.stringValue = title
        titleLabel.font = Theme.boldFont
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail

        statsLabel.font = Theme.captionFont
        statsLabel.textColor = .secondaryLabelColor

        pauseButton.bezelStyle = .rounded
        pauseButton.controlSize = .small
        pauseButton.target = self
        pauseButton.action = #selector(togglePause)
        pauseButton.isHidden = !isHosting

        stopButton.title = isHosting ? "Stop Sharing" : "Leave Stream"
        stopButton.bezelStyle = .rounded
        stopButton.controlSize = .small
        stopButton.contentTintColor = .systemRed
        stopButton.target = self
        stopButton.action = #selector(stopClicked)

        let hudStack = NSStackView(views: [liveBadge, e2eeBadge, titleLabel, statsLabel, NSView(), pauseButton, stopButton])
        hudStack.orientation = .horizontal
        hudStack.alignment = .centerY
        hudStack.spacing = 8
        hudStack.translatesAutoresizingMaskIntoConstraints = false
        hudBar.addSubview(hudStack)

        [videoHostView, hudBar].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            videoHostView.topAnchor.constraint(equalTo: root.topAnchor),
            videoHostView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            videoHostView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            videoHostView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            hudBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            hudBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            hudBar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            hudBar.heightAnchor.constraint(equalToConstant: 40),

            hudStack.leadingAnchor.constraint(equalTo: hudBar.leadingAnchor, constant: 12),
            hudStack.trailingAnchor.constraint(equalTo: hudBar.trailingAnchor, constant: -12),
            hudStack.centerYAnchor.constraint(equalTo: hudBar.centerYAnchor),
        ])
        window?.contentView = root
    }

    func updateConnection(connected: Bool, endToEndEncrypted: Bool) {
        e2eeBadge.isHidden = !endToEndEncrypted
        if !connected {
            statsLabel.stringValue = "Connecting…"
        } else if endToEndEncrypted {
            statsLabel.stringValue = isHosting ? "Streaming (Encrypted)" : "Live (Encrypted)"
        } else {
            statsLabel.stringValue = "Waiting for DAVE E2EE…"
        }
    }

    func enqueueRemoteAnnexB(_ annexB: Data, timestamp: UInt32) {
        guard let sampleBuffer = decoder.makeSampleBuffer(fromAnnexB: annexB, timestamp90k: timestamp) else { return }
        enqueueSampleBuffer(sampleBuffer)
    }

    func enqueueSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        if displayLayer.status == .failed {
            displayLayer.flush()
            decoder.requireIDR()
        }
        // ScreenCaptureKit local preview buffers carry host-clock PTS; display immediately without timebase skew.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        displayLayer.enqueue(sampleBuffer)
        framesInSecond += 1
        let now = Date()
        if now.timeIntervalSince(lastFPSCheck) >= 1.0 {
            let fps = framesInSecond
            framesInSecond = 0
            lastFPSCheck = now
            statsLabel.stringValue = "\(fps) fps"
        }
    }

    @objc private func togglePause() {
        isPaused.toggle()
        pauseButton.title = isPaused ? "Resume" : "Pause"
        onTogglePause?(isPaused)
    }

    @objc private func stopClicked() {
        close()
    }
}
