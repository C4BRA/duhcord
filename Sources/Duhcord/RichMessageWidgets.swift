import AppKit
import AVFoundation
import DuhcordCore
import UniformTypeIdentifiers

// MARK: - Native Standard Image Lightbox Preview (`M-13` + Saved Media Vault)

/// Native macOS zoomable preview window when clicking a standard image or GIF in chat.
/// Supports zoom (+/-), Copy Image (⌘C), Save Image… (⌘S), Save to Library (SavedMediaVault), and Open in Browser.
@MainActor
final class StandardImagePreviewWindow: NSWindowController, NSWindowDelegate {
    private static var openWindows: [StandardImagePreviewWindow] = []

    private let scrollView = NSScrollView()
    private let imageView = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let sourceURL: URL?
    private let openURL: URL?
    private let suggestedName: String
    private let isGIF: Bool
    private var rawData: Data?
    private var zoomScale: CGFloat = 1.0

    static func show(still: NSImage?, proxyURL: URL?, openURL: URL?, name: String?, isGIF: Bool, from parent: NSWindow?) {
        let controller = StandardImagePreviewWindow(
            still: still, proxyURL: proxyURL, openURL: openURL,
            name: name ?? (isGIF ? "Saved GIF" : "Image"), isGIF: isGIF, parent: parent
        )
        openWindows.append(controller)
        controller.showWindow(nil)
    }

    static func closeAll() {
        openWindows.forEach { $0.close() }
        openWindows = []
    }

    private init(still: NSImage?, proxyURL: URL?, openURL: URL?, name: String, isGIF: Bool, parent: NSWindow?) {
        self.sourceURL = proxyURL ?? openURL
        self.openURL = openURL
        self.suggestedName = name
        self.isGIF = isGIF

        let screen = (parent?.screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 1200, height: 800)
        let imgSize = still?.size ?? NSSize(width: 640, height: 480)
        let maxW = screen.width * 0.78
        let maxH = screen.height * 0.78
        let fit = MediaRequest.fit(width: max(1, Int(imgSize.width * 2)), height: max(1, Int(imgSize.height * 2)),
                                   maxWidth: Double(maxW), maxHeight: Double(maxH))
        let winSize = NSSize(width: max(460, fit.width + 24), height: max(360, fit.height + 64))

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: winSize),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = name
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        let root = NSView()
        let bar = NSVisualEffectView()
        bar.material = .headerView
        bar.blendingMode = .withinWindow

        let zoomOutBtn = makeBarButton(symbol: "minus.magnifyingglass", title: nil, tip: "Zoom Out", action: #selector(zoomOut))
        let zoomResetBtn = makeBarButton(symbol: "1.magnifyingglass", title: nil, tip: "Actual / Fit", action: #selector(zoomReset))
        let zoomInBtn = makeBarButton(symbol: "plus.magnifyingglass", title: nil, tip: "Zoom In", action: #selector(zoomIn))
        let copyBtn = makeBarButton(symbol: "doc.on.doc", title: "Copy", tip: "Copy Image (⌘C)", action: #selector(copyImage))
        let saveDiskBtn = makeBarButton(symbol: "square.and.arrow.down", title: "Save…", tip: "Save to Disk (⌘S)", action: #selector(saveToDisk))
        let saveVaultBtn = makeBarButton(symbol: "star.square.on.square", title: "Save to Library", tip: "Save to local Duhcord Library", action: #selector(saveToLibrary))
        let openBrowserBtn = makeBarButton(symbol: "arrow.up.right.square", title: "Browser", tip: "Open in Browser", action: #selector(openInBrowser))
        openBrowserBtn.isHidden = openURL == nil

        statusLabel.font = Theme.captionFont
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail

        let row = NSStackView(views: [zoomOutBtn, zoomResetBtn, zoomInBtn, statusLabel, NSView(), saveVaultBtn, copyBtn, saveDiskBtn, openBrowserBtn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(row)

        imageView.image = still
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.animates = true

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.25
        scrollView.maxMagnification = 5.0
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .windowBackgroundColor
        scrollView.documentView = imageView

        [bar, scrollView].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: bar.topAnchor),
            row.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: bar.trailingAnchor),

            bar.topAnchor.constraint(equalTo: root.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 38),

            scrollView.topAnchor.constraint(equalTo: bar.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        window.contentView = root
        window.center()

        updateImageFrame()
        fetchFullResolution()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func makeBarButton(symbol: String, title: String?, tip: String, action: Selector) -> NSButton {
        let b = NSButton(title: title ?? "", target: self, action: action)
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        b.imagePosition = title == nil ? .imageOnly : .imageLeading
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.toolTip = tip
        return b
    }

    private func fetchFullResolution() {
        let candidate = [openURL, sourceURL].compactMap { $0 }.first {
            MediaRequest.isAllowedImageURL($0) || MediaRequest.isAllowedAttachmentURL($0)
        }
        guard let url = candidate else { return }
        statusLabel.stringValue = "Loading full resolution…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let data = await CappedDownload.data(from: url, limit: SavedMediaVault.maxItemBytes) {
                self.rawData = data
                let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
                self.statusLabel.stringValue = sizeStr
                if self.isGIF {
                    if let img = NSImage(data: data) {
                        self.imageView.image = img
                        self.updateImageFrame()
                    }
                } else {
                    let allowed = [UTType.png.identifier, UTType.jpeg.identifier, UTType.webP.identifier, UTType.gif.identifier, UTType.heic.identifier]
                    MediaDecoderClient.shared.decode(data, maxPixel: 4096, allowedTypes: allowed,
                                                     maxSourcePixels: 8192, pointSize: self.imageView.image?.size ?? NSSize(width: 1024, height: 1024)) { [weak self] decoded in
                        guard let self, let decoded else { return }
                        self.imageView.image = decoded
                        self.updateImageFrame()
                    }
                }
            } else {
                self.statusLabel.stringValue = ""
            }
        }
    }

    private func updateImageFrame() {
        let baseSize = imageView.image?.size ?? NSSize(width: 480, height: 320)
        let contentW = max(320, scrollView.contentSize.width)
        let contentH = max(240, scrollView.contentSize.height)
        let fit = MediaRequest.fit(width: max(1, Int(baseSize.width)), height: max(1, Int(baseSize.height)),
                                   maxWidth: Double(contentW), maxHeight: Double(contentH))
        let w = max(fit.width * zoomScale, 80)
        let h = max(fit.height * zoomScale, 80)
        imageView.frame = NSRect(x: max(0, (contentW - w) / 2), y: max(0, (contentH - h) / 2), width: w, height: h)
    }

    @objc private func zoomIn() {
        zoomScale = min(4.0, zoomScale * 1.25)
        updateImageFrame()
    }

    @objc private func zoomOut() {
        zoomScale = max(0.25, zoomScale / 1.25)
        updateImageFrame()
    }

    @objc private func zoomReset() {
        zoomScale = 1.0
        scrollView.magnification = 1.0
        updateImageFrame()
    }

    @objc func copy(_ sender: Any?) { copyImage() }

    @objc private func copyImage() {
        NSPasteboard.general.clearContents()
        if let rawData, isGIF {
            NSPasteboard.general.setData(rawData, forType: NSPasteboard.PasteboardType(UTType.gif.identifier))
        } else if let img = imageView.image, let tiff = img.tiffRepresentation {
            NSPasteboard.general.setData(tiff, forType: .tiff)
        }
    }

    @objc private func saveToDisk() {
        guard let window else { return }
        let fallbackPNG: Data? = {
            guard let tiff = imageView.image?.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff) else { return nil }
            return rep.representation(using: .png, properties: [:])
        }()
        guard let data = rawData ?? fallbackPNG else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName.contains(".") ? suggestedName : "\(suggestedName).\(isGIF ? "gif" : "png")"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    @objc private func saveToLibrary() {
        statusLabel.stringValue = "Saving to Library…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if let data = self.rawData {
                    _ = try await SavedMediaVault.shared.saveFromData(data, suggestedName: self.suggestedName, isGIF: self.isGIF)
                } else if let url = [self.openURL, self.sourceURL].compactMap({ $0 }).first(where: {
                    MediaRequest.isAllowedImageURL($0) || MediaRequest.isAllowedAttachmentURL($0)
                }) {
                    _ = try await SavedMediaVault.shared.saveFromRemoteURL(url, suggestedName: self.suggestedName, isGIF: self.isGIF)
                } else {
                    throw SavedMediaError.downloadFailed
                }
                self.statusLabel.stringValue = "Saved to Library ✓"
            } catch {
                self.statusLabel.stringValue = error.localizedDescription
            }
        }
    }

    @objc private func openInBrowser() {
        guard let openURL else { return }
        LinkOpener.open(openURL, shownText: nil, from: window)
    }

    func windowDidResize(_ notification: Notification) {
        updateImageFrame()
    }

    func windowWillClose(_ notification: Notification) {
        Self.openWindows.removeAll { $0 === self }
    }
}

// MARK: - Native File Attachment Card (`M-04`)

@MainActor
final class FileAttachmentCardView: NSView {
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let sizeLabel = NSTextField(labelWithString: "")
    private let downloadButton = NSButton(title: "Download", target: nil, action: nil)
    private var attachment: Attachment?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1

        iconView.imageScaling = .scaleProportionallyUpOrDown
        nameLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        sizeLabel.font = Theme.captionFont
        sizeLabel.textColor = .secondaryLabelColor

        downloadButton.bezelStyle = .rounded
        downloadButton.controlSize = .small
        downloadButton.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "Download")
        downloadButton.imagePosition = .imageLeading
        downloadButton.target = self
        downloadButton.action = #selector(downloadClicked)

        let textStack = NSStackView(views: [nameLabel, sizeLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        let row = NSStackView(views: [iconView, textStack, NSView(), downloadButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 32),
            iconView.heightAnchor.constraint(equalToConstant: 32),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ attachment: Attachment) {
        self.attachment = attachment
        let ext = URL(fileURLWithPath: attachment.filename).pathExtension
        iconView.image = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        nameLabel.stringValue = attachment.filename
        let bytes = attachment.size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "File"
        sizeLabel.stringValue = bytes
        downloadButton.title = "Download"
        downloadButton.isEnabled = true
        refreshColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.045).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        }
    }

    @objc private func downloadClicked() {
        guard let attachment, let url = URL(string: attachment.url) else { return }
        if !MediaRequest.isAllowedAttachmentURL(url) {
            LinkOpener.open(url, shownText: attachment.filename, from: window)
            return
        }
        guard let window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = attachment.filename
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let dest = panel.url, let self else { return }
            self.downloadButton.title = "Saving…"
            self.downloadButton.isEnabled = false
            Task { @MainActor [weak self] in
                let maxLimit = max(50 * 1024 * 1024, (attachment.size ?? 0) + 1024)
                if let data = await CappedDownload.data(from: url, limit: min(maxLimit, 150 * 1024 * 1024)) {
                    do {
                        try data.write(to: dest, options: .atomic)
                        self?.downloadButton.title = "Saved ✓"
                    } catch {
                        self?.downloadButton.title = "Failed"
                    }
                } else {
                    self?.downloadButton.title = "Failed"
                }
                self?.downloadButton.isEnabled = true
            }
        }
    }
}

// MARK: - Inline Audio & Voice Message Player (`M-13`)

@MainActor
final class AudioAttachmentView: NSView, Playable {
    private let playButton = NSButton(title: "", target: nil, action: nil)
    private let titleLabel = NSTextField(labelWithString: "")
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let timeLabel = NSTextField(labelWithString: "0:00")

    private var attachment: Attachment?
    private var player: AVPlayer?
    private var loader: StreamingLoader?
    private var timeObserver: Any?
    nonisolated(unsafe) private var endObserver: NSObjectProtocol?
    private var totalSeconds: Double = 0

    deinit {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1

        playButton.bezelStyle = .circular
        playButton.imagePosition = .imageOnly
        playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Play")
        playButton.target = self
        playButton.action = #selector(togglePlay)

        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingMiddle

        slider.controlSize = .small
        slider.target = self
        slider.action = #selector(scrubbed)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timeLabel.textColor = .secondaryLabelColor

        let rightTop = NSStackView(views: [titleLabel, NSView(), timeLabel])
        rightTop.orientation = .horizontal
        rightTop.alignment = .centerY

        let rightCol = NSStackView(views: [rightTop, slider])
        rightCol.orientation = .vertical
        rightCol.alignment = .leading
        rightCol.spacing = 4

        let row = NSStackView(views: [playButton, rightCol])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            playButton.widthAnchor.constraint(equalToConstant: 28),
            playButton.heightAnchor.constraint(equalToConstant: 28),
            rightTop.widthAnchor.constraint(equalTo: rightCol.widthAnchor),
            slider.widthAnchor.constraint(equalTo: rightCol.widthAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ attachment: Attachment) {
        if self.attachment?.id == attachment.id && player != nil {
            refreshColors()
            return
        }
        stopPlayback()
        self.attachment = attachment
        totalSeconds = attachment.durationSecs ?? 0
        titleLabel.stringValue = attachment.isVoiceMessage ? "🎤 Voice Message" : "🎵 \(attachment.filename)"
        timeLabel.stringValue = totalSeconds > 0 ? Self.clock(totalSeconds) : "0:00"
        slider.minValue = 0
        slider.maxValue = max(1, totalSeconds)
        slider.doubleValue = 0
        refreshColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.06).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        }
    }

    @objc private func togglePlay() {
        if let player {
            if player.timeControlStatus == .paused {
                PlaybackCoordinator.shared.startVideo(self)
                player.play()
                playButton.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "Pause")
            } else {
                player.pause()
                playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Play")
            }
            return
        }
        guard let attachment else { return }
        let urls = [attachment.proxyUrl, attachment.url].compactMap { $0.flatMap(URL.init(string:)) }
        let loader = StreamingLoader(sources: urls)
        guard let asset = loader.makeAsset() else { return }
        self.loader = loader
        let item = AVPlayerItem(asset: asset)
        let p = AVPlayer(playerItem: item)
        self.player = p
        PlaybackCoordinator.shared.startVideo(self)
        timeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main) { [weak self] t in
            let sec = t.seconds
            Task { @MainActor [weak self] in
                guard let self, sec.isFinite else { return }
                let dur = self.player?.currentItem?.duration.seconds ?? self.totalSeconds
                if dur.isFinite && dur > 0 {
                    self.totalSeconds = dur
                    self.slider.maxValue = dur
                }
                self.slider.doubleValue = min(self.slider.maxValue, max(0, sec))
                self.timeLabel.stringValue = "\(Self.clock(sec)) / \(Self.clock(self.totalSeconds))"
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.stopPlayback() }
        }
        p.play()
        playButton.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "Pause")
    }

    @objc private func scrubbed() {
        guard let player else { return }
        let t = CMTime(seconds: slider.doubleValue, preferredTimescale: 600)
        player.seek(to: t)
    }

    func stopPlayback() {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        loader?.cancelAll()
        loader = nil
        playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Play")
        slider.doubleValue = 0
        timeLabel.stringValue = totalSeconds > 0 ? Self.clock(totalSeconds) : "0:00"
        PlaybackCoordinator.shared.stopped(self)
    }

    private static func clock(_ sec: Double) -> String {
        let s = max(0, Int(sec.rounded(.down)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - Interactive Poll Card (`M-16`)

@MainActor
final class PollCardView: NSView {
    var onVoteAnswer: ((_ answerID: Int, _ currentlyVoted: Bool) -> Void)?

    private let stack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    static func estimatedHeight(for poll: Poll) -> CGFloat {
        let qText = "📊 " + (poll.question.text ?? "Poll")
        let qRect = (qText as NSString).boundingRect(
            with: NSSize(width: 376, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: Theme.boldFont]
        )
        let qHeight = max(24, ceil(qRect.height) + 4)
        return qHeight + CGFloat(poll.answers.count) * 40 + 22 + 28
    }

    func configure(_ poll: Poll) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let title = NSTextField(wrappingLabelWithString: "📊 " + (poll.question.text ?? "Poll"))
        title.font = Theme.boldFont
        stack.addArrangedSubview(title)

        let countsByID = Dictionary((poll.results?.answerCounts ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let totalVotes = (poll.results?.answerCounts ?? []).reduce(0) { $0 + $1.count }
        let finalized = poll.results?.isFinalized == true

        for answer in poll.answers {
            let result = countsByID[answer.answerId]
            let count = result?.count ?? 0
            let meVoted = result?.meVoted == true
            let fraction = totalVotes > 0 ? CGFloat(count) / CGFloat(totalVotes) : 0
            let prefix = answer.pollMedia.emoji.map { "\($0.displayLabel) " } ?? ""
            let labelText = prefix + (answer.pollMedia.text ?? "Option \(answer.answerId)")
            let row = PollAnswerRowView(
                text: labelText,
                count: count,
                fraction: fraction,
                voted: meVoted,
                enabled: !finalized
            ) { [weak self] in
                self?.onVoteAnswer?(answer.answerId, meVoted)
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        }

        let footerText: String
        if finalized {
            footerText = "\(totalVotes) vote\(totalVotes == 1 ? "" : "s") · Poll ended"
        } else {
            let mode = poll.allowMultiselect == true ? "Multiple choice" : "Select one"
            footerText = "\(totalVotes) vote\(totalVotes == 1 ? "" : "s") · \(mode)"
        }
        let footer = NSTextField(labelWithString: footerText)
        footer.font = Theme.captionFont
        footer.textColor = .secondaryLabelColor
        stack.addArrangedSubview(footer)
        refreshColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.04).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        }
    }
}

@MainActor
private final class PollAnswerRowView: NSView {
    private let fillView = NSView()
    private let label = NSTextField(labelWithString: "")
    private let pctLabel = NSTextField(labelWithString: "")
    private let fraction: CGFloat
    private let voted: Bool
    private let enabled: Bool
    private let onClick: () -> Void
    private var hovered = false { didSet { refreshColors() } }
    private var tracking: NSTrackingArea?

    init(text: String, count: Int, fraction: CGFloat, voted: Bool, enabled: Bool, onClick: @escaping () -> Void) {
        self.fraction = fraction
        self.voted = voted
        self.enabled = enabled
        self.onClick = onClick
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderWidth = 1

        fillView.wantsLayer = true
        addSubview(fillView)

        label.stringValue = (voted ? "✓ " : "") + text
        label.font = NSFont.systemFont(ofSize: 12.5, weight: voted ? .semibold : .regular)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let pct = Int((fraction * 100).rounded())
        pctLabel.stringValue = count > 0 ? "\(count) (\(pct)%)" : ""
        pctLabel.font = Theme.captionFont
        pctLabel.textColor = .secondaryLabelColor

        [label, pctLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            pctLabel.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
            pctLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            pctLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        fillView.frame = NSRect(x: 0, y: 0, width: bounds.width * min(1, max(0, fraction)), height: bounds.height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseUp(with event: NSEvent) {
        if enabled, bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick()
        }
    }
    override func resetCursorRects() { if enabled { addCursorRect(bounds, cursor: .pointingHand) } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(hovered && enabled ? 0.08 : 0.03).cgColor
            layer?.borderColor = (voted ? NSColor.controlAccentColor : NSColor.separatorColor).withAlphaComponent(voted ? 0.8 : 0.4).cgColor
            fillView.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(voted ? 0.22 : 0.10).cgColor
        }
    }
}

// MARK: - Interactive Server Invite Card (`M-14`)

@MainActor
final class InviteCardView: NSView {
    private static var cache: [String: InvitePreview] = [:]

    private let headerLabel = NSTextField(labelWithString: "SERVER INVITE")
    private let iconView = RemoteImageView()
    private let monogram = NSTextField(labelWithString: "")
    private let nameLabel = NSTextField(labelWithString: "Loading invite…")
    private let statsLabel = NSTextField(labelWithString: "")
    private let joinButton = NSButton(title: "Join", target: nil, action: nil)

    private var code = ""
    private weak var session: DiscordSession?
    private var loadedGuildID: Snowflake?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1

        headerLabel.font = NSFont.systemFont(ofSize: 10, weight: .bold)
        headerLabel.textColor = .secondaryLabelColor

        iconView.cornerRadius = 10
        monogram.font = NSFont.systemFont(ofSize: 14, weight: .bold)
        monogram.alignment = .center
        monogram.wantsLayer = true
        monogram.layer?.cornerRadius = 10

        nameLabel.font = Theme.boldFont
        nameLabel.lineBreakMode = .byTruncatingTail
        statsLabel.font = Theme.captionFont
        statsLabel.textColor = .secondaryLabelColor

        joinButton.bezelStyle = .rounded
        joinButton.controlSize = .regular
        joinButton.target = self
        joinButton.action = #selector(joinClicked)

        let infoCol = NSStackView(views: [nameLabel, statsLabel])
        infoCol.orientation = .vertical
        infoCol.alignment = .leading
        infoCol.spacing = 2

        let bodyRow = NSStackView(views: [iconView, infoCol, NSView(), joinButton])
        bodyRow.orientation = .horizontal
        bodyRow.alignment = .centerY
        bodyRow.spacing = 10

        let outer = NSStackView(views: [headerLabel, bodyRow])
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 6
        outer.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 10, right: 12)
        outer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outer)

        monogram.translatesAutoresizingMaskIntoConstraints = false
        addSubview(monogram)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 40),
            iconView.heightAnchor.constraint(equalToConstant: 40),
            monogram.centerXAnchor.constraint(equalTo: iconView.centerXAnchor),
            monogram.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),
            monogram.widthAnchor.constraint(equalTo: iconView.widthAnchor),
            monogram.heightAnchor.constraint(equalTo: iconView.heightAnchor),
            bodyRow.widthAnchor.constraint(equalTo: outer.widthAnchor, constant: -24),
            outer.topAnchor.constraint(equalTo: topAnchor),
            outer.bottomAnchor.constraint(equalTo: bottomAnchor),
            outer.leadingAnchor.constraint(equalTo: leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(code: String, session: DiscordSession) {
        self.code = code
        self.session = session
        if let cached = Self.cache[code] {
            apply(cached)
            return
        }
        nameLabel.stringValue = "discord.gg/\(code)"
        statsLabel.stringValue = "Checking invite…"
        joinButton.isEnabled = false
        monogram.stringValue = "?"
        monogram.isHidden = false
        iconView.cancel()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let preview = try await session.rest.fetchInvite(code: code)
                Self.cache[code] = preview
                guard self.code == code else { return }
                self.apply(preview)
            } catch {
                guard self.code == code else { return }
                self.nameLabel.stringValue = "Invalid or expired invite"
                self.statsLabel.stringValue = "discord.gg/\(code)"
                self.joinButton.title = "Expired"
                self.joinButton.isEnabled = false
            }
        }
    }

    private func apply(_ preview: InvitePreview) {
        let name = preview.guild?.name ?? preview.channel?.name ?? "Discord Server"
        loadedGuildID = preview.guild?.id
        nameLabel.stringValue = name
        var parts: [String] = []
        if let online = preview.approximatePresenceCount { parts.append("🟢 \(online) Online") }
        if let total = preview.approximateMemberCount { parts.append("\(total) Members") }
        statsLabel.stringValue = parts.isEmpty ? "discord.gg/\(preview.code)" : parts.joined(separator: "  ·  ")

        monogram.stringValue = Theme.initials(name)
        monogram.isHidden = false
        if let gid = preview.guild?.id, let hash = preview.guild?.icon, !hash.isEmpty {
            let url = URL(string: "https://cdn.discordapp.com/icons/\(gid)/\(hash).webp?size=128")
            iconView.setImage(url, pointSize: NSSize(width: 40, height: 40)) { [weak self] loaded in
                self?.monogram.isHidden = loaded
            }
        }

        let alreadyIn = loadedGuildID.flatMap { session?.store.guilds[$0] } != nil
        joinButton.title = alreadyIn ? "Joined" : "Join"
        joinButton.isEnabled = !alreadyIn
    }

    @objc private func joinClicked() {
        guard let session, !code.isEmpty else { return }
        joinButton.isEnabled = false
        joinButton.title = "Joining…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await session.rest.acceptInvite(code: self.code)
                self.joinButton.title = "Joined ✓"
            } catch {
                self.joinButton.title = "Join"
                self.joinButton.isEnabled = true
                if let window = self.window {
                    let alert = NSAlert()
                    alert.messageText = "Couldn't join server"
                    alert.informativeText = error.localizedDescription
                    alert.beginSheetModal(for: window, completionHandler: nil)
                }
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.045).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
            monogram.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        }
    }

    /// Extracts the first Discord invite code (`discord.gg/<code>` or `discord.com/invite/<code>`) in a message.
    static func extractInviteCode(from text: String) -> String? {
        let patterns = ["discord.gg/", "discord.com/invite/", "discordapp.com/invite/"]
        let lower = text.lowercased()
        for pat in patterns {
            guard let range = lower.range(of: pat) else { continue }
            let start = range.upperBound
            var end = start
            while end < text.endIndex {
                let c = text[end]
                if c.isLetter || c.isNumber || c == "-" || c == "_" {
                    end = text.index(after: end)
                } else {
                    break
                }
            }
            let code = String(text[start..<end])
            if code.count >= 2 && code.count <= 32 { return code }
        }
        return nil
    }
}

// MARK: - Forward Message Sheet (`M-16`)

@MainActor
final class ForwardMessageSheetController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private struct Target {
        let channelID: Snowflake
        let title: String
        let subtitle: String
        let symbol: String
    }

    private let message: Message
    private let session: DiscordSession
    private let searchField = NSSearchField()
    private let table = NSTableView()
    private let commentField = NSTextField()
    private let sendButton = NSButton(title: "Forward", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")

    private var allTargets: [Target] = []
    private var filtered: [Target] = []

    init(message: Message, session: DiscordSession, privateV4: PrivateV4Controller? = nil) {
        self.message = message
        self.session = session
        super.init(nibName: nil, bundle: nil)
        let store = session.store
        func isAllowedPlaintextTarget(_ channelID: Snowflake) -> Bool {
            guard let privateV4 else { return true }
            return !privateV4.isChannelPrivate(channelID) && !privateV4.mustBlockPlaintext(in: channelID)
        }
        var targets: [Target] = store.privateChannels
            .filter { isAllowedPlaintextTarget($0.id) }
            .map {
                Target(channelID: $0.id, title: $0.displayName, subtitle: "Direct Message", symbol: "person.fill")
            }
        for guild in store.orderedGuilds {
            for case .channel(let c) in store.channelList(guildID: guild.id)
                where !c.isForumOrMedia && store.canSendMessages(in: c.id) && isAllowedPlaintextTarget(c.id) {
                targets.append(Target(channelID: c.id, title: "#\(c.displayName)", subtitle: guild.name, symbol: "number"))
            }
        }
        allTargets = targets
        filtered = targets
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 420))
        let heading = NSTextField(labelWithString: "Forward Message")
        heading.font = Theme.headingFont

        searchField.placeholderString = "Filter channels or Direct Messages…"
        searchField.delegate = self

        table.addTableColumn(NSTableColumn(identifier: .init("target")))
        table.fitColumnToWidth()
        table.headerView = nil
        table.style = .sourceList
        table.rowHeight = 32
        table.dataSource = self
        table.delegate = self

        let scroll = VerticalScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        commentField.placeholderString = "Add an optional message…"
        statusLabel.font = Theme.captionFont
        statusLabel.textColor = .systemRed

        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        cancelBtn.keyEquivalent = "\u{1b}"
        sendButton.bezelStyle = .rounded
        sendButton.keyEquivalent = "\r"
        sendButton.target = self
        sendButton.action = #selector(forwardClicked)
        sendButton.isEnabled = !filtered.isEmpty

        let buttons = NSStackView(views: [statusLabel, NSView(), cancelBtn, sendButton])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 8

        [heading, searchField, scroll, commentField, buttons].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),

            searchField.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: commentField.topAnchor, constant: -10),

            commentField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            commentField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            commentField.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -12),

            buttons.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            buttons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])
        view = root
        if !filtered.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
    }

    func controlTextDidChange(_ obj: Notification) {
        let q = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        filtered = q.isEmpty ? allTargets : allTargets.filter {
            $0.title.lowercased().contains(q) || $0.subtitle.lowercased().contains(q)
        }
        table.reloadData()
        if !filtered.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
        sendButton.isEnabled = table.selectedRow >= 0
    }

    @objc private func cancelClicked() { dismiss(self) }

    @objc private func forwardClicked() {
        let row = table.selectedRow
        guard row >= 0, row < filtered.count else { return }
        let dest = filtered[row].channelID
        let note = commentField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        sendButton.isEnabled = false
        statusLabel.stringValue = ""
        session.forwardMessage(message, to: dest) { [weak self] error in
            guard let self else { return }
            if let error {
                self.statusLabel.stringValue = error.localizedDescription
                self.sendButton.isEnabled = true
            } else {
                if !note.isEmpty {
                    self.session.send(note, to: dest) { _ in }
                }
                self.dismiss(self)
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let t = filtered[row]
        let cell = NSTableCellView()
        let img = NSImageView(image: NSImage(systemSymbolName: t.symbol, accessibilityDescription: nil) ?? NSImage())
        img.contentTintColor = .secondaryLabelColor
        let title = NSTextField(labelWithString: t.title)
        title.font = Theme.bodyFont
        let sub = NSTextField(labelWithString: t.subtitle)
        sub.font = Theme.captionFont
        sub.textColor = .secondaryLabelColor
        let s = NSStackView(views: [img, title, NSView(), sub])
        s.orientation = .horizontal
        s.alignment = .centerY
        s.spacing = 8
        s.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(s)
        NSLayoutConstraint.activate([
            s.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            s.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            s.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        sendButton.isEnabled = table.selectedRow >= 0
    }
}

// MARK: - Create or Join Server Sheet (`C-03`)

@MainActor
final class CreateOrJoinServerSheetController: NSViewController {
    private let session: DiscordSession
    private let tabs = NSSegmentedControl(labels: ["Join a Server", "Create a Server"],
                                          trackingMode: .selectOne, target: nil, action: nil)
    private let inviteField = NSTextField()
    private let previewLabel = NSTextField(wrappingLabelWithString: "Paste an invite link (discord.gg/…) or code.")
    private let nameField = NSTextField()
    private let createNote = NSTextField(wrappingLabelWithString: "Creates a new Discord server with default text and voice channels.")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let primaryButton = NSButton(title: "Join Server", target: nil, action: nil)
    private let joinBox = NSStackView()
    private let createBox = NSStackView()

    init(session: DiscordSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 260))

        let title = NSTextField(labelWithString: "Add a Server")
        title.font = Theme.headingFont

        tabs.selectedSegment = 0
        tabs.target = self
        tabs.action = #selector(tabChanged)

        inviteField.placeholderString = "https://discord.gg/example or invite code"
        let checkBtn = NSButton(title: "Preview", target: self, action: #selector(previewInvite))
        checkBtn.bezelStyle = .rounded
        checkBtn.controlSize = .small
        let inviteRow = NSStackView(views: [inviteField, checkBtn])
        inviteRow.orientation = .horizontal
        inviteRow.spacing = 8

        previewLabel.font = Theme.smallFont
        previewLabel.textColor = .secondaryLabelColor
        joinBox.orientation = .vertical
        joinBox.alignment = .leading
        joinBox.spacing = 8
        joinBox.addArrangedSubview(inviteRow)
        joinBox.addArrangedSubview(previewLabel)

        nameField.placeholderString = "Server Name"
        createNote.font = Theme.smallFont
        createNote.textColor = .secondaryLabelColor
        createBox.orientation = .vertical
        createBox.alignment = .leading
        createBox.spacing = 8
        createBox.addArrangedSubview(nameField)
        createBox.addArrangedSubview(createNote)
        createBox.isHidden = true

        statusLabel.font = Theme.captionFont
        statusLabel.textColor = .systemRed

        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        cancelBtn.keyEquivalent = "\u{1b}"
        primaryButton.bezelStyle = .rounded
        primaryButton.keyEquivalent = "\r"
        primaryButton.target = self
        primaryButton.action = #selector(submitClicked)

        let actions = NSStackView(views: [NSView(), cancelBtn, primaryButton])
        actions.orientation = .horizontal
        actions.spacing = 8

        [title, tabs, joinBox, createBox, statusLabel, actions].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),

            tabs.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 12),
            tabs.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            tabs.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            joinBox.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 16),
            joinBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            joinBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            inviteRow.widthAnchor.constraint(equalTo: joinBox.widthAnchor),

            createBox.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 16),
            createBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            createBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            nameField.widthAnchor.constraint(equalTo: createBox.widthAnchor),

            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            statusLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            statusLabel.bottomAnchor.constraint(equalTo: actions.topAnchor, constant: -8),

            actions.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            actions.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            actions.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])
        view = root
    }

    @objc private func tabChanged() {
        let isJoin = tabs.selectedSegment == 0
        joinBox.isHidden = !isJoin
        createBox.isHidden = isJoin
        primaryButton.title = isJoin ? "Join Server" : "Create Server"
        statusLabel.stringValue = ""
    }

    @objc private func cancelClicked() { dismiss(self) }

    private func normalizedInviteCode() -> String {
        let raw = inviteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let extracted = InviteCardView.extractInviteCode(from: raw) { return extracted }
        return raw.split(separator: "/").last.map(String.init) ?? raw
    }

    @objc private func previewInvite() {
        let code = normalizedInviteCode()
        guard !code.isEmpty else { return }
        previewLabel.stringValue = "Checking invite…"
        statusLabel.stringValue = ""
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let p = try await self.session.rest.fetchInvite(code: code)
                let name = p.guild?.name ?? p.channel?.name ?? "Server"
                let count = p.approximateMemberCount.map { " · \($0) members" } ?? ""
                self.previewLabel.stringValue = "✓ Ready to join “\(name)”\(count)"
            } catch {
                self.previewLabel.stringValue = "Invite not found or expired."
            }
        }
    }

    @objc private func submitClicked() {
        primaryButton.isEnabled = false
        statusLabel.stringValue = ""
        if tabs.selectedSegment == 0 {
            let code = normalizedInviteCode()
            guard !code.isEmpty else {
                statusLabel.stringValue = "Enter an invite link or code."
                primaryButton.isEnabled = true
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.session.rest.acceptInvite(code: code)
                    self.dismiss(self)
                } catch {
                    self.statusLabel.stringValue = error.localizedDescription
                    self.primaryButton.isEnabled = true
                }
            }
        } else {
            let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                statusLabel.stringValue = "Enter a server name."
                primaryButton.isEnabled = true
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.session.rest.createGuild(name: name)
                    self.dismiss(self)
                } catch {
                    self.statusLabel.stringValue = error.localizedDescription
                    self.primaryButton.isEnabled = true
                }
            }
        }
    }
}
