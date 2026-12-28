import SwiftUI
import AppKit
import AVKit
import PDFKit
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia

/// Large preview for one attachment: zoomable image, PDF, player or text.
struct MediaPreviewView: View {
    @EnvironmentObject private var services: AppServices
    @Environment(\.dismiss) private var dismiss
    let attachmentID: UUID
    @State private var player: AVPlayer?
    @State private var text: String?
    @State private var textTruncated = false
    @State private var unavailable = false
    @State private var zoomRequest = ZoomRequest()

    private var attachment: Attachment? { services.store.attachment(attachmentID) }
    private var url: URL? { attachment.flatMap { services.store.resolve($0).url } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(attachment?.filename ?? "Attachment").font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    if let a = attachment {
                        let location = a.storage == .linked ? "Linked to original" : "Stored in notebook"
                        ViewThatFits(in: .horizontal) {
                            Text("\(detail(a)) · \(location)").fixedSize()
                            VStack(alignment: .leading, spacing: 0) {
                                Text(detail(a))
                                Text(location)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryInk)
                    }
                }
                Spacer()
                if attachment?.category == .image, url != nil, !unavailable {
                    Button { zoomRequest = ZoomRequest(factor: 1 / 1.25) } label: { Image(systemName: "minus.magnifyingglass") }.help("Zoom out").accessibilityLabel("Zoom out")
                    Button { zoomRequest = ZoomRequest(fit: true) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.help("Fit to window").accessibilityLabel("Fit to window")
                    Button { zoomRequest = ZoomRequest(factor: 1.25) } label: { Image(systemName: "plus.magnifyingglass") }.help("Zoom in").accessibilityLabel("Zoom in")
                }
                if let a = attachment, url != nil {
                    Button("Show in Finder") { services.reveal(a) }
                    Button("Save a Copy…") { services.export(a) }
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14).padding(.vertical, 9).frame(minHeight: 46)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.canvas)
        }
        .frame(minWidth: 640, idealWidth: 900, minHeight: 460, idealHeight: 640)
        .onDisappear { player?.pause(); player = nil }
    }

    private func detail(_ a: Attachment) -> String {
        var parts: [String] = []
        if let res = MediaInspector.resolutionBadge(width: a.pixelWidth, height: a.pixelHeight) { parts.append(res) }
        parts.append(MediaInspector.formatLabel(for: a))
        parts.append(ByteFormat.string(a.byteSize))
        if let w = a.pixelWidth, let h = a.pixelHeight { parts.append("\(w) × \(h)") }
        if let d = a.duration { parts.append(ByteFormat.duration(d)) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var content: some View {
        if unavailable {
            EmptyStateView(symbol: "eye.slash", title: "Preview unavailable", message: AttachmentProblem.previewUnavailable.message)
        } else if let a = attachment, let url {
            switch a.category {
            case .image:
                ZoomableImage(url: url, attachment: a, thumbnails: services.thumbnails, request: zoomRequest,
                              onFailure: { unavailable = true }).accessibilityLabel("Image preview")
            case .pdf:
                PreviewPDF(url: url, onFailure: { unavailable = true })
            case .video, .audio:
                Group {
                    if let player { PlayerViewRepresentable(player: player, isVideo: a.category == .video) }
                    else { ProgressView() }
                }
                .task(id: url) {
                    let info = await MediaInspector.inspect(a, at: url)
                    guard !Task.isCancelled else { return }
                    guard info.isPlayable else { unavailable = true; return }
                    player = AVPlayer(playerItem: AVPlayerItem(asset: MediaAsset.make(for: a, at: url)))
                }
            case .text:
                ScrollView {
                    if let text {
                        Text(text).font(.system(size: 12.5, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                        if textTruncated { Text("Preview shortened. Save a copy to read the whole file.").font(.callout).padding() }
                    } else { ProgressView("Opening text…") }
                }
                .task {
                    let loaded = await Task.detached { () -> (String, Bool)? in
                        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                        defer { try? handle.close() }
                        do {
                            let data = try handle.read(upToCount: 400_001) ?? Data()
                            return (String(decoding: data.prefix(400_000), as: UTF8.self), data.count > 400_000)
                        } catch { return nil }
                    }.value
                    guard !Task.isCancelled else { return }
                    guard let loaded else { unavailable = true; return }
                    (text, textTruncated) = loaded
                }
            case .other:
                EmptyStateView(symbol: "doc", title: a.filename, message: "ShadowNotes can’t preview this kind of file. It is kept safely as an attachment.",
                               actionTitle: "Show in Finder") { services.reveal(a) }
            }
        } else {
            EmptyStateView(symbol: "questionmark.folder", title: "File not found",
                           message: AttachmentProblem(attachment: attachment, hasFile: false).message)
        }
    }
}

struct ZoomRequest: Equatable {
    var id = UUID()
    var factor: CGFloat = 1
    var fit = false
}

/// Keep only the spare axis centered. Magnifying a picture must still let
/// the reader pan all the way to an edge.
final class PreviewClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        guard let frame = documentView?.frame else { return bounds }
        if frame.width < bounds.width { bounds.origin.x = frame.midX - bounds.width / 2 }
        if frame.height < bounds.height { bounds.origin.y = frame.midY - bounds.height / 2 }
        return bounds
    }
}

struct ZoomableImage: NSViewRepresentable {
    let url: URL
    let attachment: Attachment
    let thumbnails: ThumbnailService
    let request: ZoomRequest
    let onFailure: () -> Void

    final class Coordinator {
        var lastRequest: UUID?
        var didFit = false
        var loadedURL: URL?
        var loadTask: Task<Void, Never>?
        deinit { loadTask?.cancel() }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.contentView = PreviewClipView(frame: scroll.contentView.frame)
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.05
        scroll.maxMagnification = 16
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let imageView = NSImageView()
        imageView.imageScaling = .scaleNone
        imageView.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        scroll.documentView = imageView
        context.coordinator.lastRequest = request.id
        load(url, into: scroll, imageView: imageView, coordinator: context.coordinator)
        return scroll
    }

    private func load(_ url: URL, into scroll: NSScrollView, imageView: NSImageView, coordinator: Coordinator) {
        coordinator.loadedURL = url
        coordinator.loadTask?.cancel()
        let attachment = self.attachment
        let thumbnails = self.thumbnails
        coordinator.loadTask = Task.detached(priority: .userInitiated) {
            var image = NSImage(contentsOf: url)
            if image?.isValid != true || image?.representations.isEmpty == true {
                image = await thumbnails.thumbnail(for: attachment, maxPixel: 3840)?.copy() as? NSImage
            }
            if let image, let rep = image.representations.first, rep.pixelsWide > 0 {
                image.size = NSSize(width: rep.pixelsWide, height: rep.pixelsHigh)
            }
            guard !Task.isCancelled else { return }
            let finalImage = image
            await MainActor.run {
                guard !Task.isCancelled, coordinator.loadedURL == url else { return }
                guard finalImage != nil else { onFailure(); return }
                imageView.image = finalImage
                imageView.frame = NSRect(origin: .zero, size: finalImage?.size ?? .zero)
                coordinator.didFit = false
                if scroll.contentSize.width > 10 {
                    coordinator.didFit = true
                    fit(scroll)
                }
            }
        }
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if context.coordinator.loadedURL != url, let imageView = scroll.documentView as? NSImageView {
            load(url, into: scroll, imageView: imageView, coordinator: context.coordinator)
        }
        guard let doc = scroll.documentView, doc.frame.width > 0 else { return }
        if !context.coordinator.didFit, scroll.contentSize.width > 10 {
            context.coordinator.didFit = true
            DispatchQueue.main.async { fit(scroll) }
        }
        guard context.coordinator.lastRequest != request.id else { return }
        context.coordinator.lastRequest = request.id
        if request.fit { fit(scroll) } else {
            let target = min(scroll.maxMagnification, max(scroll.minMagnification, scroll.magnification * request.factor))
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                scroll.magnification = target
            } else {
                scroll.animator().magnification = target
            }
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.loadTask?.cancel()
        coordinator.loadedURL = nil
        scroll.documentView = nil
    }

    private func fit(_ scroll: NSScrollView) {
        guard let doc = scroll.documentView, doc.frame.width > 0, doc.frame.height > 0 else { return }
        let scale = min(scroll.bounds.width / doc.frame.width, scroll.bounds.height / doc.frame.height, 1)
        scroll.magnification = max(scroll.minMagnification, scale)
        let clip = scroll.contentView
        clip.scroll(to: clip.constrainBoundsRect(clip.bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }
}

struct PreviewPDF: NSViewRepresentable {
    let url: URL
    let onFailure: () -> Void
    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.backgroundColor = Theme.NS.canvas
        if let doc = PDFDocument(url: url), !doc.isLocked, doc.pageCount > 0 { view.document = doc }
        else { DispatchQueue.main.async { onFailure() } }
        return view
    }
    func updateNSView(_ nsView: PDFView, context: Context) {}
}

// MARK: - Detached item window

/// A single note or board in its own window.
public struct DetachedItemView: View {
    @EnvironmentObject private var services: AppServices
    let itemID: UUID?
    @State private var item: ItemSummary?
    @State private var window: NSWindow?
    @State private var previewAttachmentID: UUID?

    public init(itemID: UUID?) { self.itemID = itemID }

    public var body: some View {
        let current = item ?? itemID.flatMap { services.store.item($0) }
        Group {
            if let itemID, let current {
                Group {
                    if current.kind == .board { BoardWorkspaceView(boardID: itemID) } else { NoteEditorView(noteID: itemID) }
                }
                .navigationTitle(current.displayTitle)
            } else {
                EmptyStateView(symbol: "doc.questionmark", title: "This item is no longer here", message: "It may have been deleted.")
            }
        }
        .frame(minWidth: 480, minHeight: 360)
        .background(Theme.paper)
        .background(WindowAccessor(window: $window))
        .safeAreaInset(edge: .bottom, spacing: 0) { BannerView() }
        .overlay(alignment: .bottomTrailing) { VStack { ImportProgressView() }.padding(16) }
        .sheet(item: Binding(get: { previewAttachmentID.map(IdentifiedID.init) }, set: { previewAttachmentID = $0?.id })) { MediaPreviewView(attachmentID: $0.id) }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: Store.didChangeNotification, object: services.store).receive(on: DispatchQueue.main)) { note in
            guard let itemID, let change = note.userInfo?["change"] as? StoreChange,
                  change.itemIDs.contains(itemID) || change.scopes.contains(.items) else { return }
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openAttachmentPreview, object: services)) { note in
            guard let id = note.userInfo?["attachmentID"] as? UUID else { return }
            let target = note.userInfo?["window"] as? NSWindow
            if target === window || (target == nil && window?.isKeyWindow == true) { previewAttachmentID = id }
        }
        .focusedSceneValue(\.appServices, services)
        .focusedSceneValue(\.activeItemID, current?.id)
        .focusedSceneValue(\.activeItemKind, current?.kind)
        .focusedSceneValue(\.activeItemIsTrashed, current?.trashedAt != nil)
        .focusedSceneValue(\.itemCommands, current.flatMap { $0.trashedAt == nil ? SelectionCommands(rows: [$0]) : nil })
    }

    private func refresh() {
        item = itemID.flatMap { services.store.item($0) }
    }
}
