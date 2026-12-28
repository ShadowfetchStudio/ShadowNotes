import SwiftUI
import AppKit
import AVKit
import PDFKit
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia

/// State for one embedded block. Changes flow back into the text view as undoable edits.
@MainActor
final class EmbedModel: ObservableObject {
    @Published var block: ContentBlock
    weak var textView: NoteTextView?
    let services: AppServices
    private var observer: NSObjectProtocol?

    init(block: ContentBlock, textView: NoteTextView, services: AppServices) {
        self.block = block
        self.textView = textView
        self.services = services
        observer = NotificationCenter.default.addObserver(forName: .embedBlockDidChange, object: textView, queue: .main) { [weak self] note in
            guard let updated = note.userInfo?["block"] as? ContentBlock else { return }
            MainActor.assumeIsolated { if updated.id == self?.block.id, self?.block != updated { self?.block = updated } }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    func update(_ actionName: String, _ mutate: (inout ContentBlock) -> Void) {
        guard textView?.isEditable == true else { return }
        var copy = block
        mutate(&copy)
        guard copy != block else { return }
        block = copy
        textView?.updateEmbed(copy, actionName: actionName)
    }

    func remove() { textView?.removeEmbed(block.id) }
    func select() { textView?.selectEmbed(block.id) }

    var attachment: Attachment? { block.attachmentID.flatMap { services.store.attachment($0) } }
}

struct EmbedContainerView: View {
    @ObservedObject var model: EmbedModel

    var body: some View {
        Group {
            switch model.block.kind {
            case .image: ImageEmbed(model: model)
            case .video, .audio: PlayerEmbed(model: model)
            case .pdf: PDFEmbed(model: model)
            case .file: FileEmbed(model: model)
            case .link: LinkEmbed(model: model)
            case .table: TableEmbed(model: model)
            case .code: CodeEmbed(model: model)
            case .divider:
                Rectangle().fill(Theme.separator).frame(height: 1).frame(maxHeight: .infinity).padding(.horizontal, 2)
                    .accessibilityLabel("Divider")
            default: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contextMenu { EmbedMenuItems(model: model) }
    }
}

/// Menu shared by the "more" button and the context menu of every embedded block.
struct EmbedMenuItems: View {
    @ObservedObject var model: EmbedModel
    private var canEdit: Bool { model.textView?.isEditable ?? true }

    var body: some View {
        if let a = model.attachment {
            if canEdit, model.block.kind == .image || model.block.kind == .video {
                Menu("Size") {
                    ForEach(AttachmentSize.allCases) { size in
                        Button(size.rawValue) { model.update("Resize") { $0.widthFraction = size.fraction } }
                    }
                }
            }
            Button("Preview") { model.services.openPreview(a.id, from: model.textView?.window) }
            if a.category != .other { Button("Open in Default App") { model.services.openExternally(a) } }
            Button("Show in Finder") { model.services.reveal(a) }
            Button("Export a Copy…") { model.services.export(a) }
            if canEdit, a.storage == .linked {
                Divider()
                Button("Relink…") { model.services.relink(a) }
                Button("Copy into Notebook") { model.services.convertLinkedToCopied(a) }
            }
            if canEdit { Divider() }
        }
        if canEdit {
            Button("Remove from Note", role: .destructive) { model.remove() }
        }
    }
}

struct EmbedMoreButton: View {
    @ObservedObject var model: EmbedModel
    var body: some View {
        Menu { EmbedMenuItems(model: model) } label: { Label("Options", systemImage: "ellipsis.circle").labelStyle(.iconOnly).foregroundStyle(Theme.secondaryInk) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Options for this item").accessibilityLabel("Options")
    }
}

/// Caption line under media: editable text on the left, options on the right.
struct CaptionRow: View {
    @ObservedObject var model: EmbedModel
    @State private var caption = ""
    @State private var showAlt = false
    @State private var alt = ""

    var body: some View {
        HStack(spacing: 8) {
            TextField("Add a caption", text: $caption)
                .textFieldStyle(.plain).font(.system(size: 12.5)).foregroundStyle(Theme.secondaryInk)
                .disabled(model.textView?.isEditable != true)
                .onSubmit { commit() }
                .onChange(of: caption) { _, new in if new != model.block.caption { model.update("Edit Caption") { $0.caption = new } } }
            if model.attachment?.storage == .linked { StatusPill(symbol: "link", text: "Linked") }
            if model.block.kind == .image {
                Button { alt = model.block.altText; showAlt = true } label: {
                    Text("Alt").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondaryInk)
                        .frame(minWidth: 24, minHeight: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Describe this image for VoiceOver").accessibilityLabel("Image description")
                .disabled(model.textView?.isEditable != true)
                .popover(isPresented: $showAlt) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Description for VoiceOver").font(.headline)
                        TextField("What does this image show?", text: $alt, axis: .vertical).lineLimit(3...6).frame(width: 280)
                        HStack { Spacer(); Button("Done") { model.update("Edit Description") { $0.altText = alt }; showAlt = false }.keyboardShortcut(.defaultAction) }
                    }.padding(14)
                }
            }
            EmbedMoreButton(model: model)
        }
        .frame(height: 26)
        .onAppear { caption = model.block.caption }
        .onChange(of: model.block.caption) { _, new in if new != caption { caption = new } }
    }

    private func commit() { model.update("Edit Caption") { $0.caption = caption } }
}

enum AttachmentProblem: Equatable {
    case removed, missingOriginal, missingCopy, previewUnavailable

    init(attachment: Attachment?, hasFile: Bool) {
        guard let attachment else { self = .removed; return }
        if hasFile { self = .previewUnavailable }
        else { self = attachment.storage == .linked ? .missingOriginal : .missingCopy }
    }

    var message: String {
        switch self {
        case .removed: return "This attachment is no longer in the notebook."
        case .missingOriginal: return "The linked original isn’t available. Reconnect its drive or choose Relink."
        case .missingCopy: return "The stored copy is missing. Restore it from a backup."
        case .previewUnavailable: return "This Mac can’t preview the file. Check its format or open it in another app."
        }
    }
}

struct MissingFileView: View {
    @ObservedObject var model: EmbedModel
    var body: some View {
        let a = model.attachment
        let located = a.flatMap { model.services.store.resolve($0).url } != nil
        let problem = AttachmentProblem(attachment: a, hasFile: located)
        HStack(spacing: 12) {
            Image(systemName: located ? "eye.slash" : "questionmark.folder").font(.system(size: 24)).foregroundStyle(Theme.tertiaryInk)
            VStack(alignment: .leading, spacing: 2) {
                Text(a?.filename ?? "Missing file").font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Text(problem.message)
                    .font(.system(size: 12)).foregroundStyle(Theme.secondaryInk)
            }
            Spacer()
            if let a, !located, a.storage == .linked, model.textView?.isEditable == true {
                Button("Relink…") { model.services.relink(a) }
            }
            EmbedMoreButton(model: model)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).strokeBorder(Theme.separator, style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
    }
}

// MARK: - Media Hover Bar & Badges

struct MediaControlAppearance {
    let opaque: Bool
    init(reduceTransparency: Bool, contrast: ColorSchemeContrast) {
        opaque = reduceTransparency || contrast == .increased
    }
    var playButtonOpacity: Double { opaque ? 1 : 0.68 }
}

struct MediaHoverToolbar: View {
    @ObservedObject var model: EmbedModel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let attachmentID: UUID
    private var canEdit: Bool { model.textView?.isEditable ?? true }

    var body: some View {
        bar(appearance: MediaControlAppearance(reduceTransparency: reduceTransparency, contrast: contrast))
    }

    func bar(appearance: MediaControlAppearance) -> some View {
        HStack(spacing: 2) {
            if canEdit {
                ForEach(AttachmentSize.allCases) { size in
                    let active = size.matches(model.block.widthFraction)
                    Button {
                        model.update("Resize") { $0.widthFraction = size.fraction }
                    } label: {
                        Text(size.abbreviation)
                            .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? Theme.accent : Theme.ink)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(Capsule().fill(active ? Theme.selection : .clear))
                    }
                    .buttonStyle(.plain)
                    .help("Set width to \(size.rawValue)")
                    .accessibilityLabel("Attachment size, \(size.rawValue)")
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
                Divider().frame(height: 12).padding(.horizontal, 2)
            }
            Button {
                model.services.openPreview(attachmentID, from: model.textView?.window)
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 5).padding(.vertical, 3)
            }
            .buttonStyle(.plain)
            .help("Open in full preview")
            .accessibilityLabel("Open in full preview")
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background {
            if appearance.opaque {
                Capsule().fill(Theme.card)
            } else {
                Capsule().fill(.regularMaterial)
            }
        }
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.16), radius: 8, y: 2)
    }
}

private struct MediaBadgePill: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(.black.opacity(0.62), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
    }
}

// MARK: - Image

struct ImageEmbed: View {
    @ObservedObject var model: EmbedModel
    @State private var image: NSImage?
    @State private var missing = false
    @State private var fileRev = 0
    @State private var hovering = false

    private var badgeText: String? {
        guard let a = model.attachment else { return nil }
        let res = MediaInspector.resolutionBadge(width: a.pixelWidth, height: a.pixelHeight)
        let fmt = MediaInspector.formatLabel(for: a)
        return [res, fmt].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            GeometryReader { geo in
                let targetWidth = geo.size.width * model.block.widthFraction
                Group {
                    if missing { MissingFileView(model: model) }
                    else if let image {
                        ZStack {
                            Image(nsImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
                                .shadow(color: .black.opacity(0.09), radius: 10, y: 3)
                                .onTapGesture(count: 2) { if let id = model.block.attachmentID { model.services.openPreview(id, from: model.textView?.window) } }
                                .onTapGesture { model.select() }
                                .accessibilityLabel(model.block.altText.isEmpty ? (model.block.caption.isEmpty ? "Image" : model.block.caption) : model.block.altText)
                                .accessibilityAddTraits(.isImage)
                                .help("Double-click to expand")
                        }
                        .overlay(alignment: .topTrailing) {
                            if hovering, let id = model.block.attachmentID {
                                MediaHoverToolbar(model: model, attachmentID: id).padding(10)
                            }
                        }
                        .overlay(alignment: .bottomLeading) {
                            if hovering, let badgeText, !badgeText.isEmpty {
                                MediaBadgePill(text: badgeText).padding(10).allowsHitTesting(false)
                            }
                        }
                        .frame(width: targetWidth, height: geo.size.height, alignment: .topLeading)
                        .onHover { hovering = $0 }
                    } else {
                        RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.codeBackground)
                            .frame(width: targetWidth)
                            .overlay(ProgressView().controlSize(.small))
                    }
                }
            }
            CaptionRow(model: model)
        }
        .onReceive(model.services.$attachmentRevisions) { revs in
            guard let id = model.block.attachmentID else { return }
            let next = revs[id] ?? 0
            if next != fileRev { fileRev = next }
        }
        .task(id: "\(model.block.attachmentID?.uuidString ?? "")-\(fileRev)") { await load() }
    }

    private func load() async {
        image = nil
        guard let a = model.attachment, model.services.store.resolve(a).url != nil else { missing = true; image = nil; return }
        missing = false
        let thumb = await model.services.thumbnails.thumbnail(for: a, maxPixel: 2400)
        guard !Task.isCancelled else { return }
        image = thumb
        missing = thumb == nil
    }
}

// MARK: - Video and audio

/// Hosts AVPlayerView. The player is created only when the user presses play; nothing ever autoplays.
struct PlayerEmbed: View {
    @ObservedObject var model: EmbedModel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var player: AVPlayer?
    @State private var poster: NSImage?
    @State private var state: LoadState = .loading
    @State private var fileRev = 0
    @State private var hovering = false
    enum LoadState { case loading, idle, unplayable, missing }

    private var videoBadgeText: String? {
        guard let a = model.attachment else { return nil }
        let res = MediaInspector.resolutionBadge(width: a.pixelWidth, height: a.pixelHeight)
        let fmt = MediaInspector.formatLabel(for: a)
        return [res, fmt].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        let isVideo = model.block.kind == .video
        VStack(alignment: .leading, spacing: 5) {
            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(isVideo ? Color.black : Theme.codeBackground)
                    switch state {
                    case .loading: ProgressView().controlSize(.small).accessibilityLabel("Checking media")
                    case .missing: MissingFileView(model: model)
                    case .unplayable:
                        let layout = isVideo ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
                        layout {
                            Image(systemName: "exclamationmark.triangle").font(isVideo ? .title2 : .body).accessibilityHidden(true)
                            Text("This \(isVideo ? "video" : "audio") uses a format this Mac can't play.").font(.system(size: 12.5)).lineLimit(2)
                            if !isVideo { Spacer(minLength: 8) }
                            if let a = model.attachment { Button("Show in Finder") { model.services.reveal(a) } }
                        }.foregroundStyle(isVideo ? Color.white : Theme.ink).padding(.horizontal, 14).padding(.vertical, isVideo ? 14 : 0)
                    case .idle:
                        if let player {
                            PlayerViewRepresentable(player: player, isVideo: isVideo)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .accessibilityElement(children: .contain)
                                .accessibilityLabel(isVideo ? "Video player" : "Audio player")
                                .accessibilityValue(model.attachment?.filename ?? "")
                        } else {
                            if let poster, isVideo {
                                Image(nsImage: poster).resizable().aspectRatio(contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            Button(action: start) {
                                if isVideo {
                                    ZStack {
                                        Circle()
                                            .fill(Color.black.opacity(MediaControlAppearance(reduceTransparency: reduceTransparency, contrast: contrast).playButtonOpacity))
                                            .frame(width: 62, height: 62)
                                            .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                                            .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 24, weight: .semibold))
                                            .foregroundStyle(.white)
                                            .offset(x: 2)
                                    }
                                } else {
                                    HStack(spacing: 10) {
                                        Image(systemName: "play.circle.fill").font(.system(size: 32)).symbolRenderingMode(.palette)
                                            .foregroundStyle(Theme.paper, Theme.accent)
                                        if let a = model.attachment {
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(a.filename).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink).lineLimit(1)
                                                Text([a.duration.map(ByteFormat.duration), ByteFormat.string(a.byteSize)].compactMap { $0 }.joined(separator: " · "))
                                                    .font(.system(size: 11.5)).foregroundStyle(Theme.secondaryInk)
                                            }
                                            Spacer()
                                        }
                                    }.padding(.horizontal, 14)
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Play \(model.attachment?.filename ?? (isVideo ? "video" : "audio"))")
                            .keyboardShortcut(.none)
                            if isVideo {
                                VStack {
                                    Spacer()
                                    HStack {
                                        if let videoBadgeText, !videoBadgeText.isEmpty {
                                            MediaBadgePill(text: videoBadgeText)
                                        }
                                        Spacer()
                                        if let d = model.attachment?.duration {
                                            MediaBadgePill(text: ByteFormat.duration(d))
                                        }
                                    }
                                    .padding(10)
                                }
                                .allowsHitTesting(false)
                            }
                        }
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75).allowsHitTesting(false))
                .shadow(color: .black.opacity(isVideo ? 0.14 : 0.05), radius: isVideo ? 10 : 4, y: 3)
                .overlay(alignment: .topTrailing) {
                    if isVideo, hovering, player == nil, let id = model.block.attachmentID {
                        MediaHoverToolbar(model: model, attachmentID: id).padding(10)
                    }
                }
                .frame(width: geo.size.width * (isVideo ? model.block.widthFraction : 1), height: geo.size.height, alignment: .topLeading)
                .onHover { hovering = $0 }
            }
            CaptionRow(model: model)
        }
        .onReceive(model.services.$attachmentRevisions) { revs in
            guard let id = model.block.attachmentID else { return }
            let next = revs[id] ?? 0
            if next != fileRev {
                player?.pause(); player = nil
                fileRev = next
            }
        }
        .task(id: "\(model.block.attachmentID?.uuidString ?? "")-\(fileRev)") { await prepare() }
        .onDisappear { player?.pause(); player = nil }
    }

    private func prepare() async {
        poster = nil
        state = .loading
        guard let a = model.attachment, let url = model.services.store.resolve(a).url else { state = .missing; return }
        let info = await MediaInspector.inspect(a, at: url)
        guard !Task.isCancelled else { return }
        if !info.isPlayable { state = .unplayable; return }
        state = .idle
        if a.category == .video {
            let image = await model.services.thumbnails.thumbnail(for: a, maxPixel: 1920)
            guard !Task.isCancelled else { return }
            poster = image
        }
    }

    private func start() {
        guard let a = model.attachment, let url = model.services.store.resolve(a).url else { state = .missing; return }
        let p = AVPlayer(playerItem: AVPlayerItem(asset: MediaAsset.make(for: a, at: url)))
        player = p
        p.play()
    }
}

struct PlayerViewRepresentable: NSViewRepresentable {
    let player: AVPlayer
    let isVideo: Bool
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = isVideo
        view.allowsPictureInPicturePlayback = isVideo
        view.player = player
        view.setAccessibilityLabel(isVideo ? "Video player" : "Audio player")
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { if view.player !== player { view.player = player } }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player?.pause(); view.player = nil }
}

// MARK: - PDF

struct PDFEmbed: View {
    @ObservedObject var model: EmbedModel
    @StateObject private var controller = PDFController()
    @State private var fileRev = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.richtext").foregroundStyle(Theme.accent)
                Text(model.attachment?.filename ?? "PDF").font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                Spacer()
                if controller.pageCount > 0 {
                    Button { controller.go(-1) } label: { Label("Previous page", systemImage: "chevron.up").labelStyle(.iconOnly) }.help("Previous page").disabled(controller.page <= 1)
                    Text("\(controller.page) of \(controller.pageCount)").font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Theme.secondaryInk)
                        .accessibilityLabel("Page \(controller.page) of \(controller.pageCount)")
                    Button { controller.go(1) } label: { Label("Next page", systemImage: "chevron.down").labelStyle(.iconOnly) }.help("Next page").disabled(controller.page >= controller.pageCount)
                    Button { controller.zoom(1 / 1.2) } label: { Label("Zoom out", systemImage: "minus.magnifyingglass").labelStyle(.iconOnly) }.help("Zoom out")
                    Button { controller.zoom(1.2) } label: { Label("Zoom in", systemImage: "plus.magnifyingglass").labelStyle(.iconOnly) }.help("Zoom in")
                }
                EmbedMoreButton(model: model)
            }
            .buttonStyle(.borderless).padding(.horizontal, 10).frame(height: 34)
            Divider()
            if controller.failed { MissingFileView(model: model) } else { PDFViewRepresentable(controller: controller) }
        }
        .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius).strokeBorder(Theme.separator))
        .clipShape(RoundedRectangle(cornerRadius: Theme.cornerRadius))
        .padding(.bottom, 6)
        .onReceive(model.services.$attachmentRevisions) { revs in
            guard let id = model.block.attachmentID else { return }
            let next = revs[id] ?? 0
            if next != fileRev { fileRev = next }
        }
        .task(id: "\(model.block.attachmentID?.uuidString ?? "")-\(fileRev)") {
            guard let a = model.attachment, let url = model.services.store.resolve(a).url else { controller.clear(); return }
            controller.load(url)
        }
    }
}

@MainActor
final class PDFController: ObservableObject {
    @Published var page = 1
    @Published var pageCount = 0
    @Published var failed = false
    let view = PDFView()
    private var observer: NSObjectProtocol?

    func clear() {
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        view.document = nil
        pageCount = 0
        page = 1
        failed = true
    }

    func load(_ url: URL) {
        clear()
        guard let doc = PDFDocument(url: url), !doc.isLocked, doc.pageCount > 0 else { return }
        failed = false
        view.document = doc
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.backgroundColor = Theme.NS.codeBackground
        pageCount = doc.pageCount
        page = 1
        observer = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let current = self.view.currentPage, let doc = self.view.document else { return }
                self.page = doc.index(for: current) + 1
            }
        }
    }
    func go(_ delta: Int) { if delta > 0 { view.goToNextPage(nil) } else { view.goToPreviousPage(nil) } }
    func zoom(_ factor: CGFloat) { view.autoScales = false; view.scaleFactor = min(max(view.scaleFactor * factor, 0.25), 6) }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}

struct PDFViewRepresentable: NSViewRepresentable {
    let controller: PDFController
    func makeNSView(context: Context) -> PDFView { controller.view }
    func updateNSView(_ nsView: PDFView, context: Context) {}
}

// MARK: - File

struct FileEmbed: View {
    @ObservedObject var model: EmbedModel
    @State private var fileRev = 0

    var body: some View {
        let _ = fileRev
        Group {
            if let a = model.attachment, model.services.store.resolve(a).url != nil {
                HStack(spacing: 12) {
                    Image(nsImage: NSWorkspace.shared.icon(for: .init(a.contentType) ?? .data)).resizable().frame(width: 36, height: 36).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(a.filename).font(.system(size: 13.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        Text("\(ByteFormat.string(a.byteSize)) · \(UTType(a.contentType)?.localizedDescription ?? "File")\(a.storage == .linked ? " · Linked" : "")")
                            .font(.system(size: 11.5)).foregroundStyle(Theme.secondaryInk)
                    }
                    Spacer()
                    if a.category == .other { Button("Show in Finder") { model.services.reveal(a) } } else { Button("Open") { model.services.openExternally(a) } }
                    EmbedMoreButton(model: model)
                }
                .padding(.horizontal, 12).frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).fill(Theme.card))
                .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius).strokeBorder(Theme.separator))
                .padding(.bottom, 6)
                .onTapGesture { model.select() }
                .accessibilityElement(children: .contain).accessibilityLabel("File \(a.filename), \(ByteFormat.string(a.byteSize))")
            } else {
                MissingFileView(model: model).padding(.bottom, 6)
            }
        }
        .onReceive(model.services.$attachmentRevisions) { revs in
            guard let id = model.block.attachmentID else { return }
            let next = revs[id] ?? 0
            if next != fileRev { fileRev = next }
        }
    }
}

import UniformTypeIdentifiers

// MARK: - Link card

struct LinkEmbed: View {
    @ObservedObject var model: EmbedModel
    @State private var fetching = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "link").font(.system(size: 18)).foregroundStyle(Theme.accent).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.block.linkTitle.isEmpty ? (URL(string: model.block.url)?.host ?? model.block.url) : model.block.linkTitle)
                    .font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                if !model.block.linkSummary.isEmpty { Text(model.block.linkSummary).font(.system(size: 12)).foregroundStyle(Theme.secondaryInk).lineLimit(1) }
                Text(model.block.url).font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryInk).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if fetching { ProgressView().controlSize(.small) }
            else if model.block.linkTitle.isEmpty, model.textView?.isEditable == true {
                Button("Get Title") { fetch() }.help("Contacts \(URL(string: model.block.url)?.host ?? "the website") once to read the page title. Nothing is fetched unless you ask.")
            }
            Button("Open") { if let url = URL(string: model.block.url), Validation.safeLink(model.block.url) != nil { NSWorkspace.shared.open(url) } }
            EmbedMoreButton(model: model)
        }
        .padding(.horizontal, 12).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius).strokeBorder(Theme.separator))
        .padding(.bottom, 6)
        .accessibilityElement(children: .contain).accessibilityLabel("Link to \(model.block.url)")
    }

    private func fetch() {
        guard let url = URL(string: model.block.url) else { return }
        fetching = true
        Task {
            let meta = await LinkMetadataFetcher.fetch(url)
            fetching = false
            if let meta { model.update("Get Link Title") { $0.linkTitle = meta.title; $0.linkSummary = meta.summary } }
            else { model.services.notice("The page title could not be read. You may be offline, or the site did not respond.") }
        }
    }
}

/// Explicit, user-initiated fetch of a page's title and description. Bounded, http(s) only, no cookies, nothing executed.
enum LinkMetadataFetcher {
    private static let byteLimit = 262_144

    static func fetch(_ url: URL, configuration config: URLSessionConfiguration = .ephemeral) async -> (title: String, summary: String)? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        config.timeoutIntervalForRequest = 8
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        var request = URLRequest(url: url)
        request.setValue("bytes=0-\(byteLimit - 1)", forHTTPHeaderField: "Range")
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            // Range is advisory. Stop even when the server sends an open-ended 200 response.
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count == byteLimit {
                    bytes.task.cancel()
                    break
                }
            }
            return parse(String(decoding: data, as: UTF8.self))
        } catch {
            return nil
        }
    }

    static func parse(_ html: String) -> (title: String, summary: String)? {
        func first(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)), match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: html) else { return nil }
            return decode(String(html[range]))
        }
        let title = first("<title[^>]*>(.*?)</title>") ?? first("<meta[^>]+property=[\"']og:title[\"'][^>]+content=[\"'](.*?)[\"']")
        let summary = first("<meta[^>]+name=[\"']description[\"'][^>]+content=[\"'](.*?)[\"']") ?? first("<meta[^>]+property=[\"']og:description[\"'][^>]+content=[\"'](.*?)[\"']")
        guard let title, !title.isEmpty else { return nil }
        return (String(title.prefix(200)), String((summary ?? "").prefix(300)))
    }

    private static func decode(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, value) in ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&nbsp;": " "] { out = out.replacingOccurrences(of: entity, with: value) }
        return out.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }
}

// MARK: - Table

struct TableEmbed: View {
    @ObservedObject var model: EmbedModel

    var body: some View {
        let table = model.block.table.isEmpty ? [[""]] : model.block.table
        let columns = table.map(\.count).max() ?? 1
        let editable = model.textView?.isEditable ?? true
        VStack(alignment: .leading, spacing: 6) {
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(table.indices, id: \.self) { r in
                    GridRow {
                        ForEach(0..<columns, id: \.self) { c in
                            TableCell(text: c < table[r].count ? table[r][c] : "", isHeader: r == 0, editable: editable, label: "Row \(r + 1), column \(c + 1)") { new in
                                model.update("Edit Table") { block in
                                    var t = block.table.isEmpty ? [[""]] : block.table
                                    guard r < t.count else { return }
                                    while t[r].count <= c { t[r].append("") }
                                    t[r][c] = new
                                    block.table = t
                                }
                            }
                        }
                    }
                }
            }
            .overlay(Rectangle().strokeBorder(Theme.separator))
            if editable {
                HStack(spacing: 12) {
                    Button { model.update("Add Row") { $0.table.append(Array(repeating: "", count: columns)) } } label: { Label("Row", systemImage: "plus") }
                    Button { model.update("Add Column") { b in b.table = (b.table.isEmpty ? [[""]] : b.table).map { $0 + [""] } } } label: { Label("Column", systemImage: "plus") }
                    Menu {
                        Button("Remove Last Row") { model.update("Remove Row") { if $0.table.count > 1 { $0.table.removeLast() } } }.disabled(table.count <= 1)
                        Button("Remove Last Column") { model.update("Remove Column") { b in if columns > 1 { b.table = b.table.map { Array($0.dropLast()) } } } }.disabled(columns <= 1)
                        Divider()
                        Button("Remove Table", role: .destructive) { model.remove() }
                    } label: { Label("Table options", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Table options")
                    Spacer()
                }
                .buttonStyle(.borderless).font(.system(size: 11.5)).foregroundStyle(Theme.secondaryInk).frame(height: 22)
            }
        }
        .padding(.bottom, 6)
    }
}

struct TableCell: View {
    let text: String
    let isHeader: Bool
    let editable: Bool
    let label: String
    let commit: (String) -> Void
    @State private var value = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $value)
            .textFieldStyle(.plain).font(.system(size: 13, weight: isHeader ? .semibold : .regular))
            .padding(.horizontal, 8).frame(height: 30)
            .background(isHeader ? Theme.codeBackground : Theme.card)
            .overlay(Rectangle().strokeBorder(Theme.separator, lineWidth: 0.5))
            .disabled(!editable)
            .focused($focused)
            .onAppear { value = text }
            .onChange(of: text) { _, new in if new != value { value = new } }
            .onChange(of: focused) { _, isFocused in if !isFocused { flush() } }
            .onSubmit { flush() }
            .onReceive(NotificationCenter.default.publisher(for: .flushEditors)) { _ in flush() }
            .onDisappear { flush() }
            .accessibilityLabel(label)
    }

    private func flush() {
        guard editable, value != text else { return }
        commit(value)
    }
}

// MARK: - Code

struct CodeEmbed: View {
    @ObservedObject var model: EmbedModel
    @State private var code = ""
    @State private var language = ""
    @State private var copied = false
    @State private var pending: DispatchWorkItem?
    @FocusState private var languageFocused: Bool

    private var editable: Bool { model.textView?.isEditable ?? true }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("Language", text: $language)
                    .textFieldStyle(.plain).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.secondaryInk).frame(width: 120)
                    .disabled(!editable)
                    .focused($languageFocused)
                    .onSubmit { flushLanguage() }
                    .onChange(of: languageFocused) { _, isFocused in if !isFocused { flushLanguage() } }
                    .accessibilityLabel("Code language")
                Spacer()
                Button {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc").font(.system(size: 11.5)) }
                    .buttonStyle(.borderless)
                EmbedMoreButton(model: model)
            }
            .padding(.horizontal, 10).frame(height: 30)
            TextEditor(text: $code)
                .font(.system(size: 13, design: .monospaced)).scrollContentBackground(.hidden)
                .autocorrectionDisabled()
                .disabled(!editable)
                .padding(.horizontal, 6).padding(.bottom, 6)
                .accessibilityLabel("Code")
                .onChange(of: code) { _, new in
                    updateHeight(for: new)
                    guard editable, new != model.block.code else { return }
                    pending?.cancel()
                    let work = DispatchWorkItem {
                        pending = nil
                        if new != model.block.code {
                            model.update("Edit Code") { $0.code = new }
                        }
                    }
                    pending = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
                }
        }
        .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).fill(Theme.codeBackground))
        .padding(.bottom, 6)
        .onAppear {
            code = model.block.code
            language = model.block.language
            updateHeight(for: code)
        }
        .onChange(of: model.block.code) { _, new in
            pending?.cancel()
            pending = nil
            if new != code { code = new }
            updateHeight(for: new)
        }
        .onChange(of: model.block.language) { _, new in if new != language { language = new } }
        .onReceive(NotificationCenter.default.publisher(for: .flushEditors)) { _ in flushAll() }
        .onDisappear { flushAll() }
    }

    private func updateHeight(for text: String) {
        let lines = max(text.components(separatedBy: "\n").count, 1)
        let target = min(600, max(77, CGFloat(lines) * 19 + 58))
        model.textView?.setEmbedHeight(target, for: model.block.id)
    }

    private func flushLanguage() {
        guard editable, language != model.block.language else { return }
        model.update("Edit Language") { $0.language = language }
    }

    private func flushAll() {
        pending?.cancel()
        pending = nil
        flushLanguage()
        if editable, code != model.block.code {
            model.update("Edit Code") { $0.code = code }
        }
    }
}
