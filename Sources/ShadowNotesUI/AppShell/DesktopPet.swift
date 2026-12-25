import SwiftUI
import AppKit
import CoreGraphics

// MARK: - Pet Configuration

public enum PetSpecies: String, CaseIterable, Identifiable, Sendable {
    case cat, fox, owl, dragon, robot
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .cat: "Shadow Cat"
        case .fox: "Ember Fox"
        case .owl: "Night Owl"
        case .dragon: "Pocket Dragon"
        case .robot: "Bit Bot"
        }
    }
}

public enum PetPalette: String, CaseIterable, Identifiable, Sendable {
    case obsidian, snow, ember, sage, sky, rose
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .obsidian: "Obsidian & Gold"
        case .snow: "Snow & Slate"
        case .ember: "Ember & Cream"
        case .sage: "Sage & Moss"
        case .sky: "Sky & Mist"
        case .rose: "Rose & Berry"
        }
    }

    public struct RGBA: Sendable {
        public let r: UInt8, g: UInt8, b: UInt8, a: UInt8
        public init(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8 = 255) {
            self.r = r; self.g = g; self.b = b; self.a = a
        }
    }

    public struct Colors: Sendable {
        public let outline: RGBA
        public let body: RGBA
        public let belly: RGBA
        public let eye: RGBA
        public let accent: RGBA
        public let highlight: RGBA
    }

    public var colors: Colors {
        switch self {
        case .obsidian:
            Colors(outline: RGBA(18, 18, 22), body: RGBA(44, 46, 56), belly: RGBA(92, 95, 112),
                   eye: RGBA(238, 192, 74), accent: RGBA(214, 152, 68), highlight: RGBA(255, 250, 232))
        case .snow:
            Colors(outline: RGBA(34, 40, 52), body: RGBA(236, 240, 246), belly: RGBA(194, 204, 220),
                   eye: RGBA(52, 120, 246), accent: RGBA(234, 138, 154), highlight: RGBA(255, 255, 255))
        case .ember:
            Colors(outline: RGBA(42, 22, 16), body: RGBA(214, 96, 48), belly: RGBA(248, 226, 194),
                   eye: RGBA(255, 214, 72), accent: RGBA(242, 146, 86), highlight: RGBA(255, 248, 235))
        case .sage:
            Colors(outline: RGBA(20, 38, 28), body: RGBA(76, 142, 102), belly: RGBA(186, 224, 196),
                   eye: RGBA(244, 216, 98), accent: RGBA(126, 190, 144), highlight: RGBA(245, 255, 248))
        case .sky:
            Colors(outline: RGBA(22, 34, 54), body: RGBA(72, 138, 214), belly: RGBA(198, 224, 250),
                   eye: RGBA(255, 224, 102), accent: RGBA(122, 182, 244), highlight: RGBA(246, 252, 255))
        case .rose:
            Colors(outline: RGBA(48, 20, 34), body: RGBA(196, 84, 132), belly: RGBA(248, 204, 224),
                   eye: RGBA(255, 226, 116), accent: RGBA(236, 132, 174), highlight: RGBA(255, 246, 250))
        }
    }

    public var swatchColor: Color {
        let c = colors.body
        return Color(red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
    }
}

public enum PetSize: String, CaseIterable, Identifiable, Sendable {
    case small, medium, large
    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
    public var points: CGFloat {
        switch self {
        case .small: 48
        case .medium: 64
        case .large: 84
        }
    }
}

public enum PetSpeed: String, CaseIterable, Identifiable, Sendable {
    case calm, normal, playful
    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
    public var pointsPerSecond: CGFloat {
        switch self {
        case .calm: 24
        case .normal: 46
        case .playful: 76
        }
    }
}

public enum PetState: String, CaseIterable, Sendable {
    case idle, walk, hop, sleep
}

public struct PetConfig: Equatable, Sendable {
    public var enabled: Bool
    public var species: PetSpecies
    public var palette: PetPalette
    public var size: PetSize
    public var speed: PetSpeed
    public var name: String

    public init(enabled: Bool = true, species: PetSpecies = .cat, palette: PetPalette = .obsidian,
                size: PetSize = .medium, speed: PetSpeed = .normal, name: String = "Shadow") {
        self.enabled = enabled
        self.species = species
        self.palette = palette
        self.size = size
        self.speed = speed
        self.name = name
    }

    public static func fromPreferences() -> PetConfig {
        let trimmed = Preferences.petName.trimmingCharacters(in: .whitespacesAndNewlines)
        return PetConfig(
            enabled: Preferences.petEnabled,
            species: PetSpecies(rawValue: Preferences.petSpecies) ?? .cat,
            palette: PetPalette(rawValue: Preferences.petColor) ?? .obsidian,
            size: PetSize(rawValue: Preferences.petSize) ?? .medium,
            speed: PetSpeed(rawValue: Preferences.petSpeed) ?? .normal,
            name: trimmed.isEmpty ? "Shadow" : trimmed
        )
    }
}

// MARK: - Pixel-Art Sprite Renderer (16×16 Crisp Sprite Atlas)

/// Generates crisp 16×16 pixel-art sprite frames for every pet species, palette, and animation state.
public enum PetSpriteRenderer {
    public static let gridSize = 16

    public static func renderCGImage(species: PetSpecies, palette: PetPalette, state: PetState, frame: Int, facingRight: Bool) -> CGImage? {
        let rows = spriteRows(species: species, state: state, frame: frame)
        let c = palette.colors
        var pixels = [UInt8](repeating: 0, count: gridSize * gridSize * 4)

        for y in 0..<gridSize {
            let row = rows[y]
            for x in 0..<gridSize {
                let srcX = facingRight ? x : (gridSize - 1 - x)
                let ch = row[srcX]
                let rgba: PetPalette.RGBA? = switch ch {
                case "O": c.outline
                case "B": c.body
                case "S": c.belly
                case "E": c.eye
                case "N": c.accent
                case "W": c.highlight
                default: nil
                }
                if let rgba {
                    let idx = (y * gridSize + x) * 4
                    pixels[idx] = rgba.r
                    pixels[idx + 1] = rgba.g
                    pixels[idx + 2] = rgba.b
                    pixels[idx + 3] = rgba.a
                }
            }
        }

        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: gridSize,
            height: gridSize,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: gridSize * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    public static func renderNSImage(species: PetSpecies, palette: PetPalette, state: PetState, frame: Int, facingRight: Bool) -> NSImage? {
        guard let cg = renderCGImage(species: species, palette: palette, state: state, frame: frame, facingRight: facingRight) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: gridSize, height: gridSize))
    }

    private static func parse(_ lines: [String]) -> [[Character]] {
        lines.map { line in
            let chars = Array(line)
            if chars.count >= gridSize { return Array(chars.prefix(gridSize)) }
            return chars + Array(repeating: Character("."), count: gridSize - chars.count)
        }
    }

    private static func spriteRows(species: PetSpecies, state: PetState, frame: Int) -> [[Character]] {
        let base: [String]
        switch species {
        case .cat:
            base = [
                "................",
                ".......OO...OO..",
                "......OBO..OBO..",
                "......OBBOOBBO..",
                "......OBBBBBBO..",
                ".....OBBWEBBWEO.",
                ".....OBBBBBBBBO.",
                "..OO..OBBNNBBO..",
                ".OBO..OBBBBBBO..",
                ".OBO.OBBSSSSBBO.",
                "..OBOOBBSSSSBBO.",
                "...OOBBBBBBBBBO.",
                ".....OBBBBBBBBO.",
                "......OOB..OOB..",
                "......OO....OO..",
                "................"
            ]
        case .fox:
            base = [
                "................",
                "......OO....OO..",
                ".....OBO...OBO..",
                ".....OBNO.ONBO..",
                ".....OBBBOOBBO..",
                ".....OBBWEBBWEO.",
                "....OBBBBBBBBBO.",
                ".OOO.OBBSSSSBBO.",
                "OWWBO.OBBNNBBO..",
                "OWBBBOOBBBBBBO..",
                ".OBBBOOBSSSSBBO.",
                "..OO.OBBBBBBBBO.",
                ".....OBBBBBBBBO.",
                "......OOB..OOB..",
                "......OO....OO..",
                "................"
            ]
        case .owl:
            base = [
                "................",
                ".....OO....OO...",
                "....OBO....OBO..",
                "....OBBOOOOBBO..",
                "...OBBBBBBBBBBO.",
                "...OBBWWBBWWBBO.",
                "...OBBWEBBWEBBO.",
                "...OBBBBBBBBBBO.",
                "..OBBBOONNOOBBBO",
                "..OBBOBSSSSBOBBO",
                "..OBBOBSSSSBOBBO",
                "...OOBBBBBBBBOO.",
                "....OBBBBBBBBO..",
                ".....ONN..ONN...",
                ".....OO....OO...",
                "................"
            ]
        case .dragon:
            base = [
                "................",
                "......NO...NO...",
                "......OBO.OBO...",
                ".....OBBBBBBO...",
                "..OO.OBBWEBBWEO.",
                ".ONBOOBBBBBBBBO.",
                ".ONBBOOBBBBBBO..",
                "..ONBOOBSSSSBBO.",
                "...OOBBBSSSSBBO.",
                ".OO.OBBBSSSSBBO.",
                "ONBOOBBBBBBBBBO.",
                ".OO..OBBBBBBBBO.",
                ".....OBBBBBBBBO.",
                "......OOB..OOB..",
                "......OO....OO..",
                "................"
            ]
        case .robot:
            base = [
                "................",
                "........EE......",
                "........OO......",
                "....OOOOOOOOOO..",
                "....OBBBBBBBBO..",
                "....OBBEEEEBBO..",
                "....OBBEWWEBBBO.",
                "....OBBBBBBBBO..",
                ".....OOOOOOOO...",
                "...OOBBSSSSBBOO.",
                "...OBBBSSSSBBBO.",
                "...OBBBNNNNBBBO.",
                "....OOOOOOOOOO..",
                "......OO..OO....",
                ".....OOO..OOO...",
                "................"
            ]
        }

        var grid = parse(base)
        let f = abs(frame) % 4

        switch state {
        case .idle:
            // Gentle blink on frame 1
            if f == 1 || f == 3 {
                for y in 4...7 {
                    for x in 0..<gridSize where grid[y][x] == "E" || grid[y][x] == "W" {
                        grid[y][x] = "O"
                    }
                }
            }
        case .walk:
            // Alternate feet rows (13..14) and subtle 1px vertical bounce on odd frames
            if f == 1 || f == 3 {
                let top = grid.removeFirst()
                grid.append(top)
            }
            if f == 0 || f == 2 {
                // Shift feet slightly outward for stride
                for y in [13, 14] where y < gridSize {
                    var row = grid[y]
                    if f == 0 {
                        let first = row.removeFirst()
                        row.append(first)
                    } else {
                        let last = row.removeLast()
                        row.insert(last, at: 0)
                    }
                    grid[y] = row
                }
            }
        case .hop:
            // Joyful 2px upward hop on frame 0/2
            if f == 0 || f == 2 {
                let r0 = grid.removeFirst()
                let r1 = grid.removeFirst()
                grid.append(r0)
                grid.append(r1)
            }
        case .sleep:
            // Close eyes + float tiny "z" highlight pixels in top-right
            for y in 4...7 {
                for x in 0..<gridSize where grid[y][x] == "E" || grid[y][x] == "W" {
                    grid[y][x] = "O"
                }
            }
            let zShift = (f % 2 == 0) ? 0 : 1
            if 1 + zShift < gridSize {
                grid[1 + zShift][13] = "W"
                grid[1 + zShift][14] = "W"
            }
            if 2 + zShift < gridSize {
                grid[2 + zShift][13] = "W"
            }
        }
        return grid
    }
}

// MARK: - Notifications

public extension Notification.Name {
    static let desktopPetConfigDidChange = Notification.Name("ShadowNotesDesktopPetConfigDidChange")
    static let desktopPetOpenMainWindow = Notification.Name("ShadowNotesDesktopPetOpenMainWindow")
    static let desktopPetNewNote = Notification.Name("ShadowNotesDesktopPetNewNote")
    static let desktopPetQuickCapture = Notification.Name("ShadowNotesDesktopPetQuickCapture")
    static let desktopPetOpenSettings = Notification.Name("ShadowNotesDesktopPetOpenSettings")
}

// MARK: - Floating Sprite Window Controller

@MainActor
public final class DesktopPetController: ObservableObject {
    public static let shared = DesktopPetController()

    @Published public private(set) var config: PetConfig
    @Published public private(set) var state: PetState = .walk
    @Published public private(set) var frameIndex: Int = 0
    @Published public private(set) var facingRight: Bool = true
    @Published public private(set) var isHovered: Bool = false
    @Published public private(set) var isRunning: Bool = false

    /// Horizontal position in screen coordinates (exposed for deterministic testing).
    public private(set) var xPosition: CGFloat = 140
    public private(set) var yPosition: CGFloat = 4

    /// Hook called when the user clicks the pet to open ShadowNotes.
    public var onActivateApp: (() -> Void)?

    private var panel: NSPanel?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var animAccumulator: Double = 0
    private var stateTicksRemaining: Int = 90
    private var isDragging = false

    public init(config: PetConfig = .fromPreferences()) {
        self.config = config
    }

    deinit {
        timer?.invalidate()
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    public func reloadFromPreferences() {
        apply(config: .fromPreferences())
    }

    public func apply(config newConfig: PetConfig) {
        self.config = newConfig
        if newConfig.enabled {
            if !isRunning {
                start()
            } else {
                resizePanel()
                clampToScreen()
            }
        } else {
            stop()
        }
    }

    public func start() {
        guard config.enabled else { stop(); return }
        if isRunning, panel != nil {
            resizePanel()
            return
        }
        let bounds = activeScreenFrame()
        let size = panelSize()
        xPosition = min(max(bounds.minX + 120, xPosition), max(bounds.minX, bounds.maxX - size.width))
        yPosition = bounds.minY + 2

        let p = NSPanel(
            contentRect: NSRect(x: xPosition, y: yPosition, width: size.width, height: size.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isMovable = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.contentView = NSHostingView(rootView: DesktopPetView(controller: self))
        p.orderFrontRegardless()
        self.panel = p
        self.isRunning = true

        if observers.isEmpty {
            observers.append(NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.clampToScreen() }
            })
            observers.append(NotificationCenter.default.addObserver(
                forName: .desktopPetConfigDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.reloadFromPreferences() }
            })
        }

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick(dt: 1.0 / 30.0) }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        isRunning = false
    }

    public func handleClick() {
        state = .hop
        frameIndex = 0
        stateTicksRemaining = 24
        if let onActivateApp {
            onActivateApp()
        } else {
            NSApp.activate(ignoringOtherApps: true)
            let visibleMain = NSApp.windows.first { $0.isVisible && $0.identifier?.rawValue.hasPrefix("main") == true }
            if let visibleMain {
                visibleMain.makeKeyAndOrderFront(nil)
            } else {
                NotificationCenter.default.post(name: .desktopPetOpenMainWindow, object: nil)
            }
        }
    }

    public func setHovered(_ hovered: Bool) {
        if isHovered != hovered { isHovered = hovered }
    }

    public func drag(deltaX: CGFloat) {
        isDragging = true
        let bounds = activeScreenFrame()
        let width = panelSize().width
        xPosition = min(max(bounds.minX, xPosition + deltaX), max(bounds.minX, bounds.maxX - width))
        yPosition = bounds.minY + 2
        panel?.setFrameOrigin(NSPoint(x: xPosition, y: yPosition))
    }

    public func endDrag() {
        isDragging = false
    }

    /// Pure deterministic step for movement & animation (also used directly by stress tests).
    public func stepMovement(dt: Double, bounds: CGRect, reduceMotion: Bool) {
        let width = panelSize().width
        let minX = bounds.minX
        let maxX = max(minX, bounds.maxX - width)

        if reduceMotion {
            if state == .walk { state = .idle }
            xPosition = min(max(minX, xPosition), maxX)
            yPosition = bounds.minY + 2
            animAccumulator += dt
            if animAccumulator >= 0.45 {
                animAccumulator = 0
                frameIndex = (frameIndex + 1) % 4
                if state == .hop {
                    stateTicksRemaining -= 1
                    if stateTicksRemaining <= 0 { state = .idle }
                }
            }
            return
        }

        animAccumulator += dt
        let frameInterval: Double = (state == .walk || state == .hop) ? 0.14 : 0.42
        if animAccumulator >= frameInterval {
            animAccumulator = 0
            frameIndex = (frameIndex + 1) % 4
        }

        if !isDragging {
            stateTicksRemaining -= 1
            if stateTicksRemaining <= 0 {
                switch state {
                case .walk:
                    state = (frameIndex % 2 == 0) ? .idle : .sleep
                    stateTicksRemaining = 55
                case .idle, .sleep, .hop:
                    state = .walk
                    stateTicksRemaining = 140
                }
            }

            if state == .walk {
                let delta = config.speed.pointsPerSecond * CGFloat(dt) * (facingRight ? 1 : -1)
                xPosition += delta
                if xPosition <= minX {
                    xPosition = minX
                    facingRight = true
                } else if xPosition >= maxX {
                    xPosition = maxX
                    facingRight = false
                }
            } else {
                xPosition = min(max(minX, xPosition), maxX)
            }
        }
        yPosition = bounds.minY + 2
    }

    private func tick(dt: Double) {
        guard isRunning else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        stepMovement(dt: dt, bounds: activeScreenFrame(), reduceMotion: reduceMotion)
        panel?.setFrameOrigin(NSPoint(x: xPosition, y: yPosition))
    }

    private func panelSize() -> CGSize {
        let s = config.size.points
        return CGSize(width: max(s + 24, 120), height: s + 28)
    }

    private func resizePanel() {
        guard let panel else { return }
        let size = panelSize()
        panel.setFrame(NSRect(x: xPosition, y: yPosition, width: size.width, height: size.height), display: true)
    }

    private func clampToScreen() {
        let bounds = activeScreenFrame()
        let size = panelSize()
        xPosition = min(max(bounds.minX, xPosition), max(bounds.minX, bounds.maxX - size.width))
        yPosition = bounds.minY + 2
        panel?.setFrameOrigin(NSPoint(x: xPosition, y: yPosition))
    }

    private func activeScreenFrame() -> CGRect {
        NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

// MARK: - SwiftUI Sprite View

public struct PetSpriteView: View {
    public var species: PetSpecies
    public var palette: PetPalette
    public var state: PetState
    public var frame: Int
    public var facingRight: Bool
    public var size: CGFloat

    public init(species: PetSpecies, palette: PetPalette, state: PetState, frame: Int, facingRight: Bool = true, size: CGFloat = 64) {
        self.species = species
        self.palette = palette
        self.state = state
        self.frame = frame
        self.facingRight = facingRight
        self.size = size
    }

    public var body: some View {
        if let cg = PetSpriteRenderer.renderCGImage(species: species, palette: palette, state: state, frame: frame, facingRight: facingRight) {
            Image(decorative: cg, scale: 1.0)
                .interpolation(.none)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        }
    }
}

private struct DesktopPetView: View {
    @ObservedObject var controller: DesktopPetController
    @State private var dragStartX: CGFloat?

    var body: some View {
        VStack(spacing: 2) {
            if controller.isHovered {
                Text(controller.config.name)
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.black.opacity(0.72)))
                    .transition(.opacity)
            } else {
                Spacer().frame(height: 18)
            }

            PetSpriteView(
                species: controller.config.species,
                palette: controller.config.palette,
                state: controller.state,
                frame: controller.frameIndex,
                facingRight: controller.facingRight,
                size: controller.config.size.points
            )
            .shadow(color: Color.black.opacity(0.28), radius: 2, y: 1)
            .contentShape(Rectangle())
            .onTapGesture {
                controller.handleClick()
            }
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        let prev = dragStartX ?? 0
                        let delta = value.translation.width - prev
                        dragStartX = value.translation.width
                        controller.drag(deltaX: delta)
                    }
                    .onEnded { _ in
                        dragStartX = nil
                        controller.endDrag()
                    }
            )
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.14)) {
                    controller.setHovered(hovering)
                }
            }
            .contextMenu {
                Button("Open ShadowNotes") { controller.handleClick() }
                Button("New Note") {
                    controller.handleClick()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        NotificationCenter.default.post(name: .desktopPetNewNote, object: nil)
                    }
                }
                Button("Quick Capture") {
                    NSApp.activate(ignoringOtherApps: true)
                    NotificationCenter.default.post(name: .desktopPetQuickCapture, object: nil)
                }
                Divider()
                Button("Customize Pet…") {
                    SettingsView.select(.pet)
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                }
                Button("Hide Pet") {
                    Preferences.petEnabled = false
                    NotificationCenter.default.post(name: .desktopPetConfigDidChange, object: nil)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(controller.config.name), open ShadowNotes")
            .accessibilityAddTraits(.isButton)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}
