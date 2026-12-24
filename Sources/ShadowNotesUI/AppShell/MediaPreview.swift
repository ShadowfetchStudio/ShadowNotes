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
    @State private var zoomRequest = ZoomRequest()

    private var attachment: Attachment? { services.store.attachment(attachmentID) }
    private var url: URL? { attachment.flatMap { services.store.resolve($0).url } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(attachment?.filename ?? "Attachment").font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    if let a = attachment {
                        Text(detail(a)).font(.system(size: 11)).foregroundStyle(Theme.tertiaryInk)
                    }
                }
                Spacer()
                if attachment?.category == .image {
                    Button { zoomRequest = ZoomRequest(factor: 1 / 1.25) } label: { Image(systemName: "minus.magnifyingglass") }.help("Zoom out").accessibilityLabel("Zoom out")
                    Button { zoomRequest = ZoomRequest(fit: true) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.help("Fit to window").accessibilityLabel("Fit to window")
                    Button { zoomRequest = ZoomRequest(factor: 1.25) } label: { Image(systemName: "plus.magnifyingglass") }.help("Zoom in").accessibilityLabel("Zoom in")
                }
                if let a = attachment {
                    Button("Show in Finder") { services.reveal(a) }
                    Button("Save a Copy…") { services.export(a) }
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14).frame(height: 46)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.canvas)
        }
        .frame(minWidth: 640, idealWidth: 900, minHeight: 460, idealHeight: 640)
        .onDisappear { player?.pause(); player = nil }
    }

    private func detail(_ a: Attachment) -> String {
        var parts = [ByteFormat.string(a.byteSize)]
        if let w = a.pixelWidth, let h = a.pixelHeight { parts.append("\(w) × \(h)") }
        if let d = a.duration { parts.append(ByteFormat.duration(d)) }
        parts.append(a.storage == .linked ? "Linked to original" : "Stored in notebook")
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var content: some View {
        if let a = attachment, let url {
            switch a.category {
            case .image:
                ZoomableImage(url: url, request: zoomRequest).accessibilityLabel("Image preview")
            case .pdf:
                PreviewPDF(url: url)
            case .video, .audio:
                Group {
                    if let player { PlayerViewRepresentable(player: player, isVideo: a.category == .video) }
                    else { ProgressView() }
                }
                .onAppear {   // not started until the user presses play
                    if player == nil { player = AVPlayer(playerItem: AVPlayerItem(asset: MediaAsset.make(for: a, at: url))) }
                }
            case .text:
                ScrollView {
                    Text(text ?? "").font(.system(size: 12.5, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
                .task {
                    let loaded = await Task.detached { () -> String in
                        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
                        defer { try? handle.close() }
                        let data = (try? handle.read(upToCount: 400_000)) ?? Data()
                        return String(decoding: data, as: UTF8.self)
                    }.value
                    text = loaded
                }
            case .other:
                EmptyStateView(symbol: "doc", title: a.filename, message: "ShadowNotes can’t preview this kind of file. It is kept safely as an attachment.",
                               actionTitle: "Show in Finder") { services.reveal(a) }
            }
        } else {
            EmptyStateView(symbol: "questionmark.folder", title: "File not found",
                           message: "The original file was moved or deleted. Use “Locate File…” on the attachment to reconnect it.")
        }
    }
}

struct ZoomRequest: Equatable {
    var id = UUID()
    var factor: CGFloat = 1
    var fit = false
}

struct ZoomableImage: NSViewRepresentable {
    let url: URL
    let request: ZoomRequest

    final class Coordinator { var lastRequest: UUID?; var didFit = false }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.05
        scroll.maxMagnification = 16
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.drawsBackground = false
        let imageView = NSImageView()
        imageView.imageScaling = .scaleNone
        imageView.animates = true
        if let image = NSImage(contentsOf: url) {
            // Use pixel dimensions so 1× zoom means actual size.
            if let rep = image.representations.first, rep.pixelsWide > 0 { image.size = NSSize(width: rep.pixelsWide, height: rep.pixelsHigh) }
            imageView.image = image
            imageView.frame = NSRect(origin: .zero, size: image.size)
        }
        scroll.documentView = imageView
        context.coordinator.lastRequest = request.id
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let doc = scroll.documentView, doc.frame.width > 0 else { return }
        if !context.coordinator.didFit, scroll.contentSize.width > 10 {
            context.coordinator.didFit = true
            DispatchQueue.main.async { fit(scroll) }
        }
        guard context.coordinator.lastRequest != request.id else { return }
        context.coordinator.lastRequest = request.id
        if request.fit { fit(scroll) } else {
            scroll.animator().magnification = min(scroll.maxMagnification, max(scroll.minMagnification, scroll.magnification * request.factor))
        }
    }

    private func fit(_ scroll: NSScrollView) {
        guard let doc = scroll.documentView, doc.frame.width > 0, doc.frame.height > 0 else { return }
        let scale = min(scroll.contentSize.width / doc.frame.width, scroll.contentSize.height / doc.frame.height, 1)
        scroll.magnification = max(scroll.minMagnification, scale)
    }
}

struct PreviewPDF: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.backgroundColor = Theme.NS.canvas
        view.document = PDFDocument(url: url)
        return view
    }
    func updateNSView(_ nsView: PDFView, context: Context) {}
}

// MARK: - Quick capture

/// A small capture box: whatever is typed becomes a note in the Inbox.
public struct QuickCaptureView: View {
    @EnvironmentObject private var services: AppServices
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var savedAt: Date?
    @FocusState private var focused: Bool
    let inMenuBar: Bool

    public init(inMenuBar: Bool = false) { self.inMenuBar = inMenuBar }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Quick Capture").font(.system(size: 14, weight: .semibold, design: .serif))
                Spacer()
                if savedAt != nil { Label("Saved to Inbox", systemImage: "checkmark.circle.fill").font(.system(size: 11.5)).foregroundStyle(Theme.success) }
            }
            TextEditor(text: $text)
                .font(.system(size: 13.5))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.paper))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.separator))
                .frame(minHeight: 120)
                .focused($focused)
                .accessibilityLabel("Quick capture text")
            HStack {
                if inMenuBar {
                    Button("Open ShadowNotes") { openMain() }
                }
                Spacer()
                Button("Save to Inbox") { save() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Save (⌘↩)")
            }
        }
        .padding(14)
        .frame(width: 340)
        .frame(minHeight: 220)
        .onAppear { focused = true }
    }

    private func openMain() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) { window.makeKeyAndOrderFront(nil) }
        else { openWindow(id: "main") }
    }

    private func save() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            _ = try services.store.createNote(in: nil, title: "", blocks: BlockTextConverter.blocks(fromPlainText: trimmed))
            text = ""
            savedAt = Date()
            let stamp = savedAt
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { if savedAt == stamp { savedAt = nil } }
            if !inMenuBar { dismiss() }
        } catch { services.report(error) }
    }
}

// MARK: - Detached item window

/// A single note or board in its own window.
public struct DetachedItemView: View {
    @EnvironmentObject private var services: AppServices
    let itemID: UUID?
    public init(itemID: UUID?) { self.itemID = itemID }

    public var body: some View {
        Group {
            if let itemID, let item = services.store.item(itemID) {
                Group {
                    if item.kind == .board { BoardWorkspaceView(boardID: itemID) } else { NoteEditorView(noteID: itemID) }
                }
                .navigationTitle(item.displayTitle)
            } else {
                EmptyStateView(symbol: "doc.questionmark", title: "This item is no longer here", message: "It may have been deleted.")
            }
        }
        .frame(minWidth: 480, minHeight: 360)
        .background(Theme.paper)
        .overlay(alignment: .top) { BannerView().padding(.top, 8) }
        .sheet(item: Binding(get: { services.previewAttachmentID.map(IdentifiedID.init) }, set: { services.previewAttachmentID = $0?.id })) { MediaPreviewView(attachmentID: $0.id) }
    }
}
