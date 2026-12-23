import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Native macOS popover displaying the user's offline local Saved Media Vault (GIFs & Images).
/// - Tabs: All | GIFs | Images
/// - Search by name or tags
/// - Import local GIFs / Images via NSOpenPanel
/// - Poster thumbnails by default; GIFs & looping clips animate ONLY on hover
/// - Single click stages into the composer attachment tray
@MainActor
final class SavedMediaPopoverController: NSViewController, NSSearchFieldDelegate {
    var onSelect: ((SavedMediaItem) -> Void)?

    private enum Filter: Int {
        case all = 0
        case gifs = 1
        case images = 2
    }

    private let vault = SavedMediaVault.shared
    private let segmented = NSSegmentedControl(labels: ["All", "GIFs", "Images"], trackingMode: .selectOne, target: nil, action: nil)
    private let importButton = NSButton(title: "Import…", target: nil, action: nil)
    private let searchField = NSSearchField()
    private let scrollView = NSScrollView()
    private let gridContainer = FlippedClipContainer()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let footerLabel = NSTextField(labelWithString: "")

    private var tiles: [SavedMediaTileView] = []
    private var filter: Filter = .all
    private var query = ""

    private static let popoverWidth: CGFloat = 356
    private static let popoverHeight: CGFloat = 410
    private static let columns = 3
    private static let tileGap: CGFloat = 8
    private static let sideInset: CGFloat = 12

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: Self.popoverWidth, height: Self.popoverHeight))

        segmented.selectedSegment = 0
        segmented.controlSize = .small
        segmented.target = self
        segmented.action = #selector(filterChanged)

        importButton.bezelStyle = .rounded
        importButton.controlSize = .small
        importButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Import")
        importButton.imagePosition = .imageLeading
        importButton.target = self
        importButton.action = #selector(importClicked)
        importButton.toolTip = "Import local GIFs or images into your library"

        searchField.controlSize = .small
        searchField.placeholderString = "Search saved GIFs & images by name or tag"
        searchField.delegate = self

        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.documentView = gridContainer

        emptyLabel.font = Theme.smallFont
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        let footerDivider = NSBox()
        footerDivider.boxType = .separator
        footerLabel.font = Theme.captionFont
        footerLabel.textColor = .secondaryLabelColor

        let topBar = NSStackView(views: [segmented, NSView(), importButton])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 8

        [topBar, searchField, scrollView, emptyLabel, footerDivider, footerLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.sideInset),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Self.sideInset),

            searchField.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.sideInset),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Self.sideInset),

            scrollView.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: scrollView.widthAnchor, constant: -36),

            footerDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: footerLabel.topAnchor, constant: -6),

            footerLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.sideInset),
            footerLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Self.sideInset),
            footerLabel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
        ])

        view = root
        preferredContentSize = NSSize(width: Self.popoverWidth, height: Self.popoverHeight)
        NotificationCenter.default.addObserver(self, selector: #selector(vaultChanged),
                                               name: SavedMediaVault.didChange, object: nil)
        rebuildGrid()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        tiles.forEach { $0.stopHoverAnimation() }
    }

    @objc private func vaultChanged() {
        rebuildGrid()
    }

    @objc private func filterChanged() {
        filter = Filter(rawValue: segmented.selectedSegment) ?? .all
        rebuildGrid()
    }

    func controlTextDidChange(_ obj: Notification) {
        query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        rebuildGrid()
    }

    @objc private func importClicked() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.gif, .png, .jpeg, .webP, .heic, .mpeg4Movie, .quickTimeMovie]
        panel.message = "Import GIFs or images into your local Duhcord library (stored offline with metadata stripped)."
        let response = panel.runModal()
        guard response == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        Task { @MainActor [weak self] in
            var lastError: Error?
            for url in urls {
                do {
                    _ = try await SavedMediaVault.shared.importFile(at: url)
                } catch {
                    lastError = error
                }
            }
            if let lastError, let window = self?.view.window {
                let alert = NSAlert()
                alert.messageText = "Some items couldn't be imported"
                alert.informativeText = lastError.localizedDescription
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }

    private func filteredItems() -> [SavedMediaItem] {
        vault.items.filter { item in
            switch filter {
            case .all: break
            case .gifs: if item.kind != .gif { return false }
            case .images: if item.kind != .image { return false }
            }
            guard !query.isEmpty else { return true }
            if item.name.lowercased().contains(query) { return true }
            return item.tags.contains { $0.lowercased().contains(query) }
        }
    }

    private func rebuildGrid() {
        tiles.forEach {
            $0.stopHoverAnimation()
            $0.removeFromSuperview()
        }
        tiles = []

        let shown = filteredItems()
        let contentWidth = Self.popoverWidth - 2 * Self.sideInset
        let tileWidth = floor((contentWidth - CGFloat(Self.columns - 1) * Self.tileGap) / CGFloat(Self.columns))
        let tileHeight = tileWidth

        for (index, item) in shown.enumerated() {
            let row = index / Self.columns
            let col = index % Self.columns
            let x = Self.sideInset + CGFloat(col) * (tileWidth + Self.tileGap)
            let y = 4 + CGFloat(row) * (tileHeight + Self.tileGap)

            let tile = SavedMediaTileView(frame: NSRect(x: x, y: y, width: tileWidth, height: tileHeight))
            tile.configure(item: item, thumbnail: vault.thumbnailImage(for: item))
            tile.onClick = { [weak self] in
                self?.onSelect?(item)
            }
            tile.onRename = { [weak self] in
                self?.promptRename(item)
            }
            tile.onReveal = { [weak self] in
                guard let self else { return }
                NSWorkspace.shared.activateFileViewerSelecting([self.vault.mediaURL(for: item)])
            }
            tile.onDelete = { [weak self] in
                self?.vault.remove(id: item.id)
            }
            gridContainer.addSubview(tile)
            tiles.append(tile)
        }

        let rows = (shown.count + Self.columns - 1) / Self.columns
        let totalHeight = max(120, CGFloat(rows) * (tileHeight + Self.tileGap) + 12)
        gridContainer.frame = NSRect(x: 0, y: 0, width: Self.popoverWidth, height: totalHeight)

        if shown.isEmpty {
            emptyLabel.isHidden = false
            if vault.items.isEmpty {
                emptyLabel.stringValue = "No saved GIFs or images yet.\nRight-click any image or GIF in chat and choose “Save to Library”, or click Import… above."
            } else {
                emptyLabel.stringValue = "No matches for your filter."
            }
        } else {
            emptyLabel.isHidden = true
        }

        let sizeStr = ByteCountFormatter.string(fromByteCount: vault.totalByteSize, countStyle: .file)
        let total = vault.items.count
        footerLabel.stringValue = "\(total) saved item\(total == 1 ? "" : "s") · \(sizeStr) · Stored locally"
    }

    private func promptRename(_ item: SavedMediaItem) {
        let alert = NSAlert()
        alert.messageText = "Edit Saved Media"
        alert.informativeText = "Give this \(item.kind == .gif ? "GIF" : "image") a name and comma-separated tags for instant search."

        let nameField = NSTextField(frame: NSRect(x: 0, y: 32, width: 260, height: 24))
        nameField.stringValue = item.name
        nameField.placeholderString = "Name"

        let tagsField = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        tagsField.stringValue = item.tags.joined(separator: ", ")
        tagsField.placeholderString = "Tags (e.g. reaction, laugh, cat)"

        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 62))
        box.addSubview(nameField)
        box.addSubview(tagsField)
        alert.accessoryView = box
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            let tags = tagsField.stringValue.split(separator: ",").map(String.init)
            vault.updateMetadata(id: item.id, name: nameField.stringValue, tags: tags)
        }
    }
}

@MainActor
private final class FlippedClipContainer: NSView {
    override var isFlipped: Bool { true }
}

/// One rounded tile in the Saved Media grid: displays static poster thumbnail at rest and animates ONLY on hover.
@MainActor
private final class SavedMediaTileView: NSView {
    var onClick: (() -> Void)?
    var onRename: (() -> Void)?
    var onReveal: (() -> Void)?
    var onDelete: (() -> Void)?

    private let imageView = NSImageView()
    private let badge = NSTextField(labelWithString: "")
    private let captionLabel = NSTextField(labelWithString: "")

    private var item: SavedMediaItem?
    private var poster: NSImage?
    private var tracking: NSTrackingArea?
    private var hovered = false { didSet { refreshHighlight() } }

    // Hover-only animation state (freed immediately on mouseExited)
    private var gifTimer: Timer?
    private var gifFrames: [CGImage] = []
    private var gifDelays: [Double] = []
    private var gifIndex = 0
    private var decodeTask: Task<Void, Never>?
    private var playerLayer: AVPlayerLayer?
    private var queuePlayer: AVQueuePlayer?
    private var looper: AVPlayerLooper?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.borderWidth = 1

        imageView.wantsLayer = true
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.frame = bounds
        imageView.autoresizingMask = [.width, .height]
        addSubview(imageView)

        badge.font = .systemFont(ofSize: 9, weight: .bold)
        badge.textColor = .white
        badge.drawsBackground = true
        badge.backgroundColor = NSColor.black.withAlphaComponent(0.60)
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 3
        badge.layer?.masksToBounds = true
        badge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badge)

        captionLabel.font = .systemFont(ofSize: 10, weight: .medium)
        captionLabel.textColor = .white
        captionLabel.drawsBackground = true
        captionLabel.backgroundColor = NSColor.black.withAlphaComponent(0.55)
        captionLabel.lineBreakMode = .byTruncatingTail
        captionLabel.isHidden = true
        captionLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(captionLabel)

        NSLayoutConstraint.activate([
            badge.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            captionLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            captionLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            captionLabel.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        refreshHighlight()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(item: SavedMediaItem, thumbnail: NSImage?) {
        stopHoverAnimation()
        self.item = item
        self.poster = thumbnail
        imageView.image = thumbnail
        badge.stringValue = item.kind == .gif ? " GIF " : " IMG "
        captionLabel.stringValue = " " + item.name
        let tagSuffix = item.tags.isEmpty ? "" : " · " + item.tags.joined(separator: ", ")
        toolTip = "\(item.name)\(tagSuffix) (click to attach)"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(item.kind == .gif ? "Saved GIF" : "Saved image"): \(item.name)")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        captionLabel.isHidden = false
        startHoverAnimation()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        captionLabel.isHidden = true
        stopHoverAnimation()
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(ActionMenuItem("Stage in Composer", symbol: "paperclip") { [weak self] in self?.onClick?() })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Rename / Edit Tags…", symbol: "pencil") { [weak self] in self?.onRename?() })
        menu.addItem(ActionMenuItem("Reveal in Finder", symbol: "folder") { [weak self] in self?.onReveal?() })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Remove from Library", symbol: "trash") { [weak self] in self?.onDelete?() })
        return menu
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func layout() {
        super.layout()
        playerLayer?.frame = bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshHighlight()
    }

    private func refreshHighlight() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
            layer?.borderColor = hovered
                ? NSColor.controlAccentColor.cgColor
                : NSColor.separatorColor.withAlphaComponent(0.35).cgColor
            layer?.borderWidth = hovered ? 2 : 1
        }
    }

    private func startHoverAnimation() {
        guard let item, item.kind == .gif, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let url = SavedMediaVault.shared.mediaURL(for: item)
        if item.isVideoLoop {
            let asset = AVURLAsset(url: url)
            let playerItem = AVPlayerItem(asset: asset)
            let qp = AVQueuePlayer()
            qp.isMuted = true
            let loop = AVPlayerLooper(player: qp, templateItem: playerItem)
            let pl = AVPlayerLayer(player: qp)
            pl.videoGravity = .resizeAspectFill
            pl.frame = bounds
            layer?.insertSublayer(pl, above: imageView.layer)
            self.queuePlayer = qp
            self.looper = loop
            self.playerLayer = pl
            qp.play()
            return
        }

        decodeTask?.cancel()
        decodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return }
            let count = min(CGImageSourceGetCount(source), 90)
            guard count > 1 else { return }
            var decodedFrames: [CGImage] = []
            var decodedDelays: [Double] = []
            decodedFrames.reserveCapacity(count)
            decodedDelays.reserveCapacity(count)
            for i in 0..<count {
                if Task.isCancelled { return }
                guard let cg = CGImageSourceCreateThumbnailAtIndex(source, i, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 220,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                ] as CFDictionary) else { continue }
                let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
                let gifDict = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                let delay = (gifDict?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                    ?? (gifDict?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.08
                decodedFrames.append(cg)
                decodedDelays.append(max(0.02, delay))
            }
            let payload = Handoff(value: (decodedFrames, decodedDelays))
            await MainActor.run { [weak self] in
                guard let self, self.hovered, !payload.value.0.isEmpty else { return }
                self.gifFrames = payload.value.0
                self.gifDelays = payload.value.1
                self.gifIndex = 0
                self.advanceGIFFrame()
            }
        }
    }

    private func advanceGIFFrame() {
        guard hovered, !gifFrames.isEmpty else { return }
        let frame = gifFrames[gifIndex]
        imageView.image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
        let delay = gifDelays[gifIndex]
        gifIndex = (gifIndex + 1) % gifFrames.count
        gifTimer?.invalidate()
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.advanceGIFFrame() }
        }
        gifTimer = t
        RunLoop.main.add(t, forMode: .common)
    }

    func stopHoverAnimation() {
        decodeTask?.cancel()
        decodeTask = nil
        gifTimer?.invalidate()
        gifTimer = nil
        gifFrames = []
        gifDelays = []
        queuePlayer?.pause()
        looper?.disableLooping()
        playerLayer?.removeFromSuperlayer()
        queuePlayer = nil
        looper = nil
        playerLayer = nil
        imageView.image = poster
    }
}
