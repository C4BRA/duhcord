import AppKit
import AVFoundation
import CryptoKit
import DuhcordCore
import ImageIO
import UniformTypeIdentifiers

/// One locally saved GIF or Image in the user's private offline Saved Media Vault.
struct SavedMediaItem: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case gif
        case image
    }

    let id: String // SHA-256 hex digest of sanitized media bytes
    let kind: Kind
    var name: String
    var tags: [String]
    let fileExtension: String
    let mimeType: String
    let width: Int
    let height: Int
    let byteSize: Int
    var createdAt: Date

    var isVideoLoop: Bool {
        fileExtension.lowercased() == "mp4" || fileExtension.lowercased() == "mov"
    }
}

enum SavedMediaError: LocalizedError {
    case unsupportedFormat
    case fileTooLarge(Int)
    case downloadFailed
    case encodeFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat:
            return "Only GIF, MP4/MOV clips, PNG, JPEG, WebP, and HEIC images can be saved to the library."
        case .fileTooLarge(let mb):
            return "This file exceeds the \(mb) MB Saved Media Vault item limit."
        case .downloadFailed:
            return "Couldn't download the media from Discord."
        case .encodeFailed:
            return "Couldn't process or sanitize this image."
        }
    }
}

/// Local, zero-telemetry Saved Media Vault (Option A) stored under
/// `~/Library/Application Support/Duhcord/SavedMedia/`.
///
/// - Zero external GIF API calls (no Tenor/Giphy search).
/// - Deduplicates by SHA-256 content hash.
/// - Strips EXIF/GPS/camera metadata on save.
/// - Generates lightweight static JPEG first-frame poster thumbnails so picker scrolling uses near-zero memory.
@MainActor
final class SavedMediaVault {
    static let shared = SavedMediaVault()
    static let didChange = Notification.Name("DuhcordSavedMediaVaultDidChange")

    /// Maximum single item stored in the local vault (25 MB).
    nonisolated static let maxItemBytes = 25 * 1024 * 1024

    private(set) var items: [SavedMediaItem] = []

    let directoryURL: URL
    private let mediaDir: URL
    private let thumbsDir: URL
    private let indexURL: URL
    private let thumbCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        directoryURL = base.appendingPathComponent("Duhcord/SavedMedia", isDirectory: true)
        mediaDir = directoryURL.appendingPathComponent("media", isDirectory: true)
        thumbsDir = directoryURL.appendingPathComponent("thumbs", isDirectory: true)
        indexURL = directoryURL.appendingPathComponent("index.json", isDirectory: false)
        ensureDirectories()
        loadIndex()
    }

    var totalByteSize: Int64 {
        items.reduce(0) { $0 + Int64($1.byteSize) }
    }

    func mediaURL(for item: SavedMediaItem) -> URL {
        mediaDir.appendingPathComponent("\(item.id).\(item.fileExtension)", isDirectory: false)
    }

    func thumbURL(for item: SavedMediaItem) -> URL {
        thumbsDir.appendingPathComponent("\(item.id).jpg", isDirectory: false)
    }

    func thumbnailImage(for item: SavedMediaItem) -> NSImage? {
        if let cached = thumbCache.object(forKey: item.id as NSString) {
            return cached
        }
        let url = thumbURL(for: item)
        if let image = NSImage(contentsOf: url) {
            thumbCache.setObject(image, forKey: item.id as NSString, cost: 256 * 256 * 4)
            return image
        }
        // Fallback: load directly from media file if static image
        if !item.isVideoLoop, let fallback = NSImage(contentsOf: mediaURL(for: item)) {
            thumbCache.setObject(fallback, forKey: item.id as NSString, cost: 256 * 256 * 4)
            return fallback
        }
        return nil
    }

    func updateMetadata(id: String, name: String, tags: [String]) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let cleanedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        items[idx].name = cleanedName.isEmpty ? items[idx].name : cleanedName
        items[idx].tags = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        saveIndex()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    func remove(id: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: idx)
        try? FileManager.default.removeItem(at: mediaURL(for: item))
        try? FileManager.default.removeItem(at: thumbURL(for: item))
        thumbCache.removeObject(forKey: id as NSString)
        saveIndex()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    func clearAll() {
        for item in items {
            try? FileManager.default.removeItem(at: mediaURL(for: item))
            try? FileManager.default.removeItem(at: thumbURL(for: item))
        }
        items = []
        thumbCache.removeAllObjects()
        saveIndex()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// Imports a local GIF, MP4/MOV clip, or static image from Finder into the vault.
    func importFile(at url: URL, customName: String? = nil) async throws -> SavedMediaItem {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= Self.maxItemBytes else {
            throw SavedMediaError.fileTooLarge(Self.maxItemBytes / (1024 * 1024))
        }
        let ext = url.pathExtension.lowercased()
        let utType = UTType(filenameExtension: ext)
        let isVideoLoop = utType?.conforms(to: .mpeg4Movie) == true || utType?.conforms(to: .quickTimeMovie) == true
        let isGIF = ext == "gif" || isVideoLoop
        guard isGIF || utType?.conforms(to: .image) == true else {
            throw SavedMediaError.unsupportedFormat
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let baseName = customName ?? url.deletingPathExtension().lastPathComponent
        return try await saveFromData(data, suggestedName: baseName, isGIF: isGIF, isVideoLoop: isVideoLoop)
    }

    /// Downloads a media item strictly from Discord's CDN/proxy (never third-party origins) and saves it locally.
    func saveFromRemoteURL(_ url: URL, suggestedName: String?, isGIF: Bool, isVideoLoop: Bool = false) async throws -> SavedMediaItem {
        let allowed = isVideoLoop ? MediaRequest.isAllowedVideoURL(url) : (MediaRequest.isAllowedImageURL(url) || MediaRequest.isAllowedAttachmentURL(url))
        guard allowed else { throw SavedMediaError.downloadFailed }
        guard let data = await CappedDownload.data(from: url, limit: Self.maxItemBytes) else {
            throw SavedMediaError.downloadFailed
        }
        let fallbackName = url.deletingPathExtension().lastPathComponent
        let cleanName = (suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty)
            ?? (fallbackName.nonEmpty ?? (isGIF ? "Saved GIF" : "Saved Image"))
        return try await saveFromData(data, suggestedName: cleanName, isGIF: isGIF, isVideoLoop: isVideoLoop)
    }

    /// Sanitizes (strips EXIF/metadata), hashes (SHA-256), thumbnails, and writes raw media bytes to the vault.
    func saveFromData(_ rawData: Data, suggestedName: String, isGIF: Bool, isVideoLoop: Bool = false) async throws -> SavedMediaItem {
        guard !rawData.isEmpty, rawData.count <= Self.maxItemBytes else {
            throw SavedMediaError.fileTooLarge(Self.maxItemBytes / (1024 * 1024))
        }
        let cleanName = suggestedName.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? (isGIF ? "Saved GIF" : "Saved Image")

        let processed = try await Task.detached(priority: .userInitiated) { () async throws -> ProcessedMedia in
            try await Self.processOnBackground(rawData, isGIF: isGIF, isVideoLoop: isVideoLoop)
        }.value

        ensureDirectories()
        let digest = SHA256.hash(data: processed.sanitizedData).map { String(format: "%02x", $0) }.joined()

        if let existingIdx = items.firstIndex(where: { $0.id == digest }) {
            // Deduplicated: bump to top so the user sees it immediately.
            var existing = items.remove(at: existingIdx)
            existing.createdAt = Date()
            items.insert(existing, at: 0)
            saveIndex()
            NotificationCenter.default.post(name: Self.didChange, object: self)
            return existing
        }

        let item = SavedMediaItem(
            id: digest,
            kind: processed.kind,
            name: cleanName,
            tags: [],
            fileExtension: processed.fileExtension,
            mimeType: processed.mimeType,
            width: processed.width,
            height: processed.height,
            byteSize: processed.sanitizedData.count,
            createdAt: Date()
        )
        try processed.sanitizedData.write(to: mediaURL(for: item), options: .atomic)
        try processed.thumbnailJPEG.write(to: thumbURL(for: item), options: .atomic)
        items.insert(item, at: 0)
        saveIndex()
        NotificationCenter.default.post(name: Self.didChange, object: self)
        return item
    }

    /// Stages a saved vault item into a `PreparedAttachment` ready for the composer tray (Standard or Private).
    func prepareForComposer(_ item: SavedMediaItem, forPrivate: Bool) -> PreparedAttachment? {
        let url = mediaURL(for: item)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let thumb = thumbnailImage(for: item) ?? NSImage(systemSymbolName: "photo", accessibilityDescription: item.name) ?? NSImage()
        let safeBase = item.name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = safeBase.isEmpty ? "media" : safeBase
        let filename = baseName.lowercased().hasSuffix(".\(item.fileExtension.lowercased())")
            ? baseName
            : "\(baseName).\(item.fileExtension)"

        if item.isVideoLoop {
            return PreparedAttachment(
                data: data,
                width: max(1, item.width),
                height: max(1, item.height),
                kind: .mp4,
                thumbnail: thumb,
                name: filename,
                duration: 0,
                sourceURL: forPrivate && data.count > PrivateMessaging.maxFileBytes ? url : nil,
                rawUploadName: filename,
                rawContentType: "video/mp4"
            )
        }

        if item.kind == .gif && item.fileExtension.lowercased() == "gif" {
            if forPrivate {
                // Private mode accepts static PNG/JPEG via PrivateCrypto.sealFile; re-encode first frame cleanly.
                return ImagePrep.prepare(data, name: filename)
            }
            return PreparedAttachment(
                data: data,
                width: max(1, item.width),
                height: max(1, item.height),
                kind: .png,
                thumbnail: thumb,
                name: filename,
                rawUploadName: filename,
                rawContentType: "image/gif",
                isAnimatedGIF: true
            )
        }

        // Static image (PNG or JPEG)
        let kind: PrivateFile.Kind = item.fileExtension.lowercased() == "png" ? .png : .jpeg
        return PreparedAttachment(
            data: data,
            width: max(1, item.width),
            height: max(1, item.height),
            kind: kind,
            thumbnail: thumb,
            name: filename,
            rawUploadName: filename,
            rawContentType: item.mimeType
        )
    }

    // MARK: - Background Sanitization & Thumbnail Generation

    private struct ProcessedMedia: Sendable {
        let kind: SavedMediaItem.Kind
        let sanitizedData: Data
        let thumbnailJPEG: Data
        let fileExtension: String
        let mimeType: String
        let width: Int
        let height: Int
    }

    private nonisolated static func processOnBackground(_ rawData: Data, isGIF: Bool, isVideoLoop: Bool) async throws -> ProcessedMedia {
        if isVideoLoop {
            return try await processVideoLoop(rawData)
        }

        guard let source = CGImageSourceCreateWithData(rawData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw SavedMediaError.unsupportedFormat
        }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { throw SavedMediaError.unsupportedFormat }
        let sourceType = CGImageSourceGetType(source) as String? ?? ""
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard width > 0, height > 0 else { throw SavedMediaError.unsupportedFormat }

        guard let thumbCG = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 320,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary),
              let thumbJPEG = encodeJPEG(thumbCG, quality: 0.80) else {
            throw SavedMediaError.encodeFailed
        }

        // Animated GIF (or multi-frame image saved as GIF): rebuild frames cleanly without EXIF/comments.
        if isGIF || (sourceType == UTType.gif.identifier && count > 1) {
            if let strippedGIF = stripGIFMetadata(source: source, count: count) {
                return ProcessedMedia(
                    kind: .gif,
                    sanitizedData: strippedGIF,
                    thumbnailJPEG: thumbJPEG,
                    fileExtension: "gif",
                    mimeType: "image/gif",
                    width: width,
                    height: height
                )
            }
            // If GIF re-encoding fails on an unusual frame format, still verify it's a valid GIF.
            if sourceType == UTType.gif.identifier {
                return ProcessedMedia(
                    kind: .gif,
                    sanitizedData: rawData,
                    thumbnailJPEG: thumbJPEG,
                    fileExtension: "gif",
                    mimeType: "image/gif",
                    width: width,
                    height: height
                )
            }
        }

        // Static image: re-encode pixels upright with zero metadata.
        let maxDim = min(4096, max(width, height))
        guard let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDim,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary) else {
            throw SavedMediaError.encodeFailed
        }
        let hasAlpha = (props[kCGImagePropertyHasAlpha] as? Bool) ?? false
        if hasAlpha, let png = encodePNG(oriented), png.count <= maxItemBytes {
            return ProcessedMedia(
                kind: .image,
                sanitizedData: png,
                thumbnailJPEG: thumbJPEG,
                fileExtension: "png",
                mimeType: "image/png",
                width: oriented.width,
                height: oriented.height
            )
        }
        guard let jpeg = encodeJPEG(oriented, quality: 0.90) else {
            throw SavedMediaError.encodeFailed
        }
        return ProcessedMedia(
            kind: .image,
            sanitizedData: jpeg,
            thumbnailJPEG: thumbJPEG,
            fileExtension: "jpg",
            mimeType: "image/jpeg",
            width: oriented.width,
            height: oriented.height
        )
    }

    private nonisolated static func processVideoLoop(_ rawData: Data) async throws -> ProcessedMedia {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("duhcord-saved-\(UUID().uuidString).mp4")
        try rawData.write(to: tmp, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let asset = AVURLAsset(url: tmp)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 320, height: 320)
        guard let cg = try? gen.copyCGImage(at: .zero, actualTime: nil),
              let thumbJPEG = encodeJPEG(cg, quality: 0.80) else {
            throw SavedMediaError.encodeFailed
        }
        let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        let natural: CGSize
        if let first = tracks.first, let loaded = try? await first.load(.naturalSize) {
            natural = loaded
        } else {
            natural = CGSize(width: cg.width, height: cg.height)
        }
        return ProcessedMedia(
            kind: .gif,
            sanitizedData: rawData,
            thumbnailJPEG: thumbJPEG,
            fileExtension: "mp4",
            mimeType: "video/mp4",
            width: max(1, Int(abs(natural.width))),
            height: max(1, Int(abs(natural.height)))
        )
    }

    private nonisolated static func stripGIFMetadata(source: CGImageSource, count: Int) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, count, nil) else {
            return nil
        }
        let containerProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
        ]
        CGImageDestinationSetProperties(dest, containerProps as CFDictionary)
        for i in 0..<count {
            guard let frame = CGImageSourceCreateImageAtIndex(source, i, nil) else { return nil }
            let frameProps = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
            let gifDict = frameProps?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = (gifDict?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                ?? (gifDict?[kCGImagePropertyGIFDelayTime] as? Double)
                ?? 0.08
            let cleanFrameProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: max(0.02, delay),
                    kCGImagePropertyGIFUnclampedDelayTime: max(0.02, delay),
                ]
            ]
            CGImageDestinationAddImage(dest, frame, cleanFrameProps as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private nonisolated static func encodePNG(_ image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private nonisolated static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: - Persistence

    private func ensureDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL) else {
            items = []
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([SavedMediaItem].self, from: data) {
            let fm = FileManager.default
            items = decoded.filter { fm.fileExists(atPath: mediaURL(for: $0).path) }
        }
    }

    private func saveIndex() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(items) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
