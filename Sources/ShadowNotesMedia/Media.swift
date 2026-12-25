import Foundation
import AppKit
import AVFoundation
import PDFKit
import Vision
import ImageIO
import UniformTypeIdentifiers
import ShadowNotesCore
import ShadowNotesStorage

/// Builds AVFoundation assets for files kept in the notebook.
public enum MediaAsset {
    private static let playableMIMETypes = Set(AVURLAsset.audiovisualMIMETypes())

    /// AVFoundation works out a file's format from its name. Files copied into the notebook are stored under their content
    /// hash with no extension, so without help every copied recording or clip looks unplayable. The type recorded at import
    /// (or, failing that, the original file name) is passed along instead.
    public static func make(url: URL, contentType: String? = nil, filename: String? = nil) -> AVURLAsset {
        guard url.pathExtension.isEmpty else { return AVURLAsset(url: url) }
        var candidates: [String] = []
        if let contentType, let type = UTType(contentType) { candidates += type.tags[.mimeType] ?? [] }
        if let ext = filename.map({ ($0 as NSString).pathExtension }), !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            candidates += type.tags[.mimeType] ?? []
        }
        guard let mime = candidates.first(where: playableMIMETypes.contains) else { return AVURLAsset(url: url) }
        return AVURLAsset(url: url, options: [AVURLAssetOverrideMIMETypeKey: mime])
    }

    public static func make(for attachment: Attachment, at url: URL) -> AVURLAsset {
        make(url: url, contentType: attachment.contentType, filename: attachment.filename)
    }
}

/// Reads basic facts about a media file (pixel size, duration, playability) without loading it whole.
public enum MediaInspector {
    public struct Info: Sendable {
        public var pixelWidth: Int?
        public var pixelHeight: Int?
        public var duration: Double?
        /// False when AVFoundation cannot decode the file on this Mac (unsupported codec or damaged file).
        public var isPlayable: Bool = true
        public var hasCaptions: Bool = false
    }

    public static func inspect(_ attachment: Attachment, at url: URL) async -> Info {
        await inspect(url: url, category: attachment.category, contentType: attachment.contentType, filename: attachment.filename)
    }

    public static func inspect(url: URL, category: MediaCategory, contentType: String? = nil, filename: String? = nil) async -> Info {
        var info = Info()
        switch category {
        case .image:
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                var w = props[kCGImagePropertyPixelWidth] as? Int, h = props[kCGImagePropertyPixelHeight] as? Int
                if let orientation = props[kCGImagePropertyOrientation] as? Int, orientation >= 5 { swap(&w, &h) }
                info.pixelWidth = w; info.pixelHeight = h
            } else { info.isPlayable = false }
        case .video, .audio:
            let asset = MediaAsset.make(url: url, contentType: contentType, filename: filename)
            info.isPlayable = (try? await asset.load(.isPlayable)) ?? false
            if let d = try? await asset.load(.duration), d.isNumeric { info.duration = d.seconds }
            if category == .video, let track = try? await asset.loadTracks(withMediaType: .video).first,
               let size = try? await track.load(.naturalSize), let transform = try? await track.load(.preferredTransform) {
                let r = CGRect(origin: .zero, size: size).applying(transform)
                info.pixelWidth = Int(abs(r.width)); info.pixelHeight = Int(abs(r.height))
            }
            if let group = try? await asset.loadMediaSelectionGroup(for: .legible) { info.hasCaptions = !group.options.isEmpty }
        case .pdf:
            if let doc = PDFDocument(url: url), let page = doc.page(at: 0) {
                let b = page.bounds(for: .mediaBox)
                info.pixelWidth = Int(b.width); info.pixelHeight = Int(b.height)
            }
        default: break
        }
        return info
    }
}

/// Generates and caches bounded thumbnails. The cache is rebuildable and lives outside the authoritative data.
public final class ThumbnailService: @unchecked Sendable {
    private let store: Store
    private let memory = NSCache<NSString, NSImage>()
    private let queue = DispatchQueue(label: "shadownotes.thumbnails", qos: .utility, attributes: .concurrent)
    private let lock = NSLock()
    private var inFlight: [String: [CheckedContinuation<NSImage?, Never>]] = [:]
    private var generation: [UUID: UInt64] = [:]
    private var cachedKeys: [UUID: Set<String>] = [:]

    public init(store: Store) {
        self.store = store
        memory.countLimit = 400
        memory.totalCostLimit = 96 * 1024 * 1024
    }

    private func cacheURL(_ id: UUID, _ size: Int) -> URL {
        store.paths.thumbnails.appendingPathComponent("\(id.uuidString)-\(size).jpg")
    }

    public func cached(_ id: UUID, maxPixel: Int) -> NSImage? { memory.object(forKey: "\(id.uuidString)-\(maxPixel)" as NSString) }

    /// Purges cached thumbnails for one attachment from both memory and disk (for example after relinking).
    public func invalidate(_ attachmentID: UUID) {
        let keys: Set<String> = lock.withLock {
            generation[attachmentID, default: 0] &+= 1
            return cachedKeys.removeValue(forKey: attachmentID) ?? []
        }
        for key in keys { memory.removeObject(forKey: key as NSString) }
        let prefix = attachmentID.uuidString + "-"
        if let files = try? FileManager.default.contentsOfDirectory(at: store.paths.thumbnails, includingPropertiesForKeys: nil) {
            for url in files where url.lastPathComponent.hasPrefix(prefix) && url.pathExtension.lowercased() == "jpg" {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Returns a thumbnail no larger than `maxPixel` on its longest side, or nil when none can be made.
    public func thumbnail(for attachment: Attachment, maxPixel: Int = 640) async -> NSImage? {
        let key = "\(attachment.id.uuidString)-\(maxPixel)"
        if let hit = memory.object(forKey: key as NSString) { return hit }
        return await withCheckedContinuation { continuation in
            let startGen: UInt64? = lock.withLock {
                if let hit = memory.object(forKey: key as NSString) {
                    continuation.resume(returning: hit)
                    return nil
                }
                if var waiters = inFlight[key] {
                    waiters.append(continuation)
                    inFlight[key] = waiters
                    return nil
                }
                inFlight[key] = [continuation]
                return generation[attachment.id] ?? 0
            }
            guard let gen = startGen else { return }
            queue.async { [self] in
                var resultImage: NSImage?
                let disk = cacheURL(attachment.id, maxPixel)
                if let image = NSImage(contentsOf: disk) {
                    resultImage = image
                } else if let url = store.resolve(attachment).url,
                          let cg = Self.render(url: url, category: attachment.category, maxPixel: maxPixel,
                                               contentType: attachment.contentType, filename: attachment.filename) {
                    let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    resultImage = image
                    let tmp = store.paths.thumbnails.appendingPathComponent(".\(key)-\(UUID().uuidString).tmp")
                    var wrote = false
                    if let dest = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
                        wrote = CGImageDestinationFinalize(dest)
                    }
                    let stillFresh = lock.withLock { (generation[attachment.id] ?? 0) == gen }
                    if wrote && stillFresh {
                        if Darwin.rename(tmp.path, disk.path) != 0 {
                            try? FileManager.default.removeItem(at: tmp)
                        }
                    } else {
                        try? FileManager.default.removeItem(at: tmp)
                    }
                }
                let waiters: [CheckedContinuation<NSImage?, Never>] = lock.withLock {
                    if let img = resultImage, (generation[attachment.id] ?? 0) == gen {
                        let cost = max(1, Int(img.size.width * img.size.height) * 4)
                        memory.setObject(img, forKey: key as NSString, cost: cost)
                        cachedKeys[attachment.id, default: []].insert(key)
                    }
                    return inFlight.removeValue(forKey: key) ?? []
                }
                for waiter in waiters { waiter.resume(returning: resultImage) }
            }
        }
    }

    static func render(url: URL, category: MediaCategory, maxPixel: Int, contentType: String? = nil, filename: String? = nil) -> CGImage? {
        switch category {
        case .image:
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: maxPixel, kCGImageSourceShouldCacheImmediately: true]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        case .video:
            let generator = AVAssetImageGenerator(asset: MediaAsset.make(url: url, contentType: contentType, filename: filename))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
            final class ResultBox: @unchecked Sendable {
                let lock = NSLock()
                var image: CGImage?
            }
            let box = ResultBox()
            let semaphore = DispatchSemaphore(value: 0)
            generator.generateCGImageAsynchronously(for: CMTime(seconds: 0.5, preferredTimescale: 600)) { image, _, _ in
                box.lock.withLock { box.image = image }
                semaphore.signal()
            }
            if semaphore.wait(timeout: .now() + 10) == .timedOut {
                generator.cancelAllCGImageGeneration()
                return nil
            }
            return box.lock.withLock { box.image }
        case .pdf:
            guard let page = PDFDocument(url: url)?.page(at: 0) else { return nil }
            let image = page.thumbnail(of: CGSize(width: maxPixel, height: maxPixel), for: .mediaBox)
            return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        default:
            return nil
        }
    }

    public func purgeMemory() {
        lock.withLock { cachedKeys.removeAll() }
        memory.removeAllObjects()
    }
}

/// On-device text extraction: PDF text via PDFKit, image text via Apple Vision, plain text files directly.
/// Nothing here uses the network. Audio/video transcription is not performed by this release.
public enum TextExtractor {
    public static let maxCharacters = 400_000

    public static func extract(url: URL, category: MediaCategory) -> (text: String?, status: TextExtractionStatus) {
        switch category {
        case .pdf:
            guard let doc = PDFDocument(url: url) else { return (nil, .failed) }
            if doc.isLocked { return (nil, .unsupported) }
            var out = ""
            for i in 0..<min(doc.pageCount, 2_000) {
                autoreleasepool { if let s = doc.page(at: i)?.string { out += s + "\n" } }
                if out.count >= maxCharacters { break }
            }
            return (String(out.prefix(maxCharacters)), .done)
        case .text:
            guard let handle = try? FileHandle(forReadingFrom: url) else { return (nil, .failed) }
            defer { try? handle.close() }
            let data = (try? handle.read(upToCount: 2 * 1024 * 1024)) ?? Data()
            return (String(decoding: data, as: UTF8.self).prefix(maxCharacters).description, .done)
        case .image:
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return (nil, .failed) }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 3_000]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return (nil, .failed) }
            // Prefer fast local indexing. Loading the accurate model can stall the entire queue.
            for level in [VNRequestTextRecognitionLevel.fast, .accurate] {
                guard !Task.isCancelled else { return (nil, .failed) }
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = level
                request.usesLanguageCorrection = level == .accurate
                do {
                    try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                    let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                    return (String(lines.joined(separator: "\n").prefix(maxCharacters)), .done)
                } catch { continue }
            }
            return (nil, .failed)
        default:
            return (nil, .unsupported)
        }
    }
}

/// Background worker that fills in attachment metadata and searchable text. Cancellable; never blocks the UI.
public final class MediaIndexer: @unchecked Sendable {
    public struct Progress: Sendable { public var remaining: Int; public var isRunning: Bool }

    private let store: Store
    private var task: Task<Void, Never>?
    private let lock = NSLock()
    private var progressHandler: (@Sendable (Progress) -> Void)?
    public var onProgress: (@Sendable (Progress) -> Void)? {
        get { lock.withLock { progressHandler } }
        set { lock.withLock { progressHandler = newValue } }
    }
    /// When false, images are not OCR'd (the user can turn text recognition off in Settings → Privacy).
    private var ocrEnabled = true
    private var requested = false
    public var recognizesTextInImages: Bool {
        get { lock.withLock { ocrEnabled } }
        set { lock.withLock { ocrEnabled = newValue } }
    }

    public init(store: Store) { self.store = store }

    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return task != nil }

    public func kick() {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { requested = true; return }
        startLocked()
    }

    private func startLocked() {
        requested = false
        task = Task.detached(priority: .background) { [weak self] in
            await self?.run()
            self?.finish()
        }
    }

    public func cancel() {
        lock.withLock {
            requested = false
            task?.cancel()
        }
    }

    private func finish() {
        lock.lock()
        task = nil
        if requested {
            startLocked()
            lock.unlock()
            return
        }
        let handler = progressHandler
        lock.unlock()
        handler?(Progress(remaining: 0, isRunning: false))
    }

    private func run() async {
        while !Task.isCancelled {
            let batch = store.attachmentsNeedingText(limit: 20)
            if batch.isEmpty { return }
            for a in batch {
                if Task.isCancelled { return }
                onProgress?(Progress(remaining: store.attachmentsNeedingTextCount(), isRunning: true))
                guard let url = store.resolve(a).url else { store.setExtractedText(nil, status: .failed, for: a.id); continue }
                if a.pixelWidth == nil, a.category == .image || a.category == .pdf {
                    let info = await MediaInspector.inspect(a, at: url)
                    store.updateAttachmentMetadata(a.id, pixelWidth: info.pixelWidth, pixelHeight: info.pixelHeight, duration: info.duration)
                }
                if a.category == .image && !recognizesTextInImages { store.setExtractedText(nil, status: .unsupported, for: a.id); continue }
                let result = TextExtractor.extract(url: url, category: a.category)
                if Task.isCancelled { return }
                if a.category == .image && !recognizesTextInImages { continue }
                store.setExtractedText(result.text, status: result.status, for: a.id)
                await Task.yield()
            }
        }
    }
}

public enum ByteFormat {
    public static func string(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    public static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "–:––" }
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}
