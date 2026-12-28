import AppKit
import Carbon.HIToolbox
import SwiftUI
import ShadowNotesCore
import ShadowNotesStorage

/// The text remains in the panel on failure. A second action on the now
/// empty draft is harmless even if the first command came from a key repeat.
struct CaptureDraft {
    var text = ""

    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    @MainActor
    mutating func commit(to store: Store) throws -> UUID? {
        guard !isEmpty else { return nil }
        let blocks = BlockTextConverter.blocks(fromPlainText: text)
        let item = try store.createNote(in: nil, blocks: blocks)
        text = ""
        return item.id
    }
}

/// Owned by the workspace so closing a panel or rebuilding a menu keeps its draft.
@MainActor
final class CaptureSession: ObservableObject {
    @Published var draft = CaptureDraft()
    @Published private(set) var failure: String?

    func discard() {
        draft = CaptureDraft()
        failure = nil
    }

    func save(to store: Store) -> Bool {
        do {
            guard try draft.commit(to: store) != nil else { return false }
            failure = nil
            return true
        } catch {
            failure = "Couldn’t save to Inbox. \(error.localizedDescription)"
            return false
        }
    }
}

@MainActor
final class QuickCaptureDrafts {
    let panel = CaptureSession()
    let menu = CaptureSession()
    var presentAlert: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }

    func prepareToQuit(store: Store) -> NSApplication.TerminateReply {
        let sessions = [panel, menu]
        let pending = sessions.filter { !$0.draft.isEmpty }
        guard !pending.isEmpty else { return .terminateNow }
        let snapshot = sessions.map { $0.draft.text }
        let alert = NSAlert()
        alert.messageText = "Save Quick Capture before quitting?"
        if pending.count == 2 {
            alert.informativeText = "The panel and menu bar each have a draft. Saving creates two separate notes in Inbox."
        } else {
            alert.informativeText = pending.first === panel
                ? "Your Quick Capture panel has an unsaved draft."
                : "Your menu bar has an unsaved draft. Reopen Quick Capture from the menu bar to edit it."
        }
        alert.addButton(withTitle: "Save to Inbox")
        alert.addButton(withTitle: "Keep Editing").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: pending.count == 2 ? "Discard Both" : "Discard").hasDestructiveAction = true
        let response = presentAlert(alert)
        // A modal event loop can receive another capture. Never apply a stale decision.
        guard sessions.map({ $0.draft.text }) == snapshot else { return .terminateCancel }
        switch response {
        case .alertFirstButtonReturn:
            // Each successful commit clears only its own draft, even if the next one fails.
            for session in pending {
                guard session.save(to: store) else {
                    let problem = NSAlert()
                    problem.messageText = "Quick Capture couldn’t finish saving"
                    let saved = pending.count == 2 && session === menu ? "The panel draft was saved to Inbox. " : ""
                    let location = session === panel ? "Quick Capture panel" : "menu bar"
                    problem.informativeText = saved + "Your unsaved text is still in the \(location). " + (session.failure ?? "")
                    problem.addButton(withTitle: "Keep Editing")
                    _ = presentAlert(problem)
                    return .terminateCancel
                }
            }
            return .terminateNow
        case .alertThirdButtonReturn:
            pending.forEach { $0.discard() }
            return .terminateNow
        default:
            return .terminateCancel
        }
    }
}

/// Register one accelerator with the system. No event tap, key logger or
/// accessibility authorization is needed to handle the registered command.
@MainActor
final class QuickCaptureController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = QuickCaptureController()
    @Published private(set) var shortcutFailure: String?
    private var handler: EventHandlerRef?
    private var shortcut: EventHotKeyRef?
    private var panel: NSPanel?
    private var previousApp: NSRunningApplication?
    private weak var previousWindow: NSWindow?
    private weak var previousResponder: NSResponder?

    func configure(enabled: Bool) {
        unregister()
        shortcutFailure = nil
        guard enabled else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr, id.signature == 0x534E5143, id.id == 1 else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated { QuickCaptureController.shared.show() }
            return noErr
        }, 1, &type, nil, &handler)
        let id = EventHotKeyID(signature: 0x534E5143, id: 1)
        guard installed == noErr,
              RegisterEventHotKey(UInt32(kVK_ANSI_N), UInt32(controlKey | cmdKey), id,
                                  GetApplicationEventTarget(), 0, &shortcut) == noErr else {
            unregister()
            shortcutFailure = "⌃⌘N is unavailable. Another app may be using it. Use File › Quick Capture or the menu bar."
            return
        }
    }

    private func unregister() {
        if let shortcut { UnregisterEventHotKey(shortcut) }
        if let handler { RemoveEventHandler(handler) }
        shortcut = nil
        handler = nil
    }

    func stop() {
        unregister()
        panel?.delegate = nil
        panel?.close()
        panel = nil
        clearReturnTarget()
    }

    func show() {
        guard let services = AppDelegate.activeServices else { return }
        if panel?.isKeyWindow == true { return }
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        previousWindow = NSApp.keyWindow
        previousResponder = previousWindow?.firstResponder
        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 244),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Quick Capture"
            window.identifier = NSUserInterfaceItemIdentifier("quick-capture")
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.isFloatingPanel = true
            window.hidesOnDeactivate = true
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            window.delegate = self
            let host = NSHostingView(rootView: QuickCaptureView { [weak self] in
                self?.panel?.close()
            }.environmentObject(services))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            window.initialFirstResponder = textView(in: host)
            window.center()
            panel = window
        }
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    // The hosting view can appear while the previous application still owns
    // keyboard focus. Resolve the single editor within this panel on activation.
    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSPanel, window === panel,
              let content = window.contentView, let editor = textView(in: content) else { return }
        window.makeFirstResponder(editor)
    }

    private func textView(in view: NSView) -> NSTextView? {
        if let editor = view as? NSTextView, editor.isEditable { return editor }
        for child in view.subviews {
            if let editor = textView(in: child) { return editor }
        }
        return nil
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        let target = previousApp, lastWindow = previousWindow, responder = previousResponder
        let shouldReturn = NSApp.isActive && (window.isKeyWindow || NSApp.keyWindow == nil)
        panel = nil
        clearReturnTarget()
        guard shouldReturn else { return }
        if let target, !target.isTerminated {
            NSApp.yieldActivation(to: target)
            target.activate(options: [])
        } else if let lastWindow, lastWindow.isVisible {
            lastWindow.makeKeyAndOrderFront(nil)
            if let responder { lastWindow.makeFirstResponder(responder) }
        }
    }

    private func clearReturnTarget() {
        previousApp = nil
        previousWindow = nil
        previousResponder = nil
    }
}

public struct QuickCaptureView: View {
    @EnvironmentObject private var services: AppServices
    let inMenuBar: Bool
    private let close: (() -> Void)?

    public init(inMenuBar: Bool = false, close: (() -> Void)? = nil) {
        self.inMenuBar = inMenuBar
        self.close = close
    }

    public var body: some View {
        QuickCaptureEditor(session: inMenuBar ? services.quickCapture.menu : services.quickCapture.panel,
                           inMenuBar: inMenuBar, close: close)
    }
}

private struct QuickCaptureEditor: View {
    @EnvironmentObject private var services: AppServices
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: CaptureSession
    @State private var menuReturnTarget: NSRunningApplication?
    @FocusState private var focused: Bool
    let inMenuBar: Bool
    let close: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if inMenuBar { Text("Quick Capture").font(.headline) }
            TextEditor(text: $session.draft.text)
                .font(.system(size: 15))
                .scrollContentBackground(.hidden)
                .overlay(alignment: .topLeading) {
                    if session.draft.text.isEmpty {
                        Text("Write a quick note…")
                            .font(.system(size: 15))
                            .foregroundStyle(Theme.tertiaryInk)
                            .padding(.horizontal, 5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.paper))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? Color.accentColor : Theme.separator))
                .frame(minHeight: 110)
                .focused($focused)
                .accessibilityLabel("Quick capture text")
                .accessibilityHint("Press Command-Return to save to Inbox.")
            if let error = session.failure {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Theme.danger).textSelection(.enabled)
            }
            HStack {
                if inMenuBar {
                    Button("Open ShadowNotes") { services.presentMain() }
                }
                Spacer()
                Button("Cancel") { session.discard(); finish() }.keyboardShortcut(.cancelAction)
                Button { save() } label: {
                    HStack(spacing: 6) {
                        Text("Save to Inbox")
                        if !inMenuBar {
                            Text("⌘↩").accessibilityHidden(true)
                        }
                    }
                }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(session.draft.isEmpty)
                    .help("Save to Inbox (⌘↩)")
            }
        }
        .padding(14)
        .frame(width: inMenuBar ? 380 : 400, height: inMenuBar ? 262 : 244)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            if inMenuBar {
                let front = NSWorkspace.shared.frontmostApplication
                menuReturnTarget = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
            }
            focused = true
        }
    }

    private func finish() {
        if let close { close(); return }
        let target = menuReturnTarget
        menuReturnTarget = nil
        dismiss()
        // A status panel can take keyboard input without activating its
        // application, then activate when the user clicks an editor/control.
        // Yield only if we own focus. Never pull it from a third app.
        if inMenuBar, let target, NSApp.isActive, !target.isTerminated {
            NSApp.yieldActivation(to: target)
            target.activate(options: [])
        }
    }

    private func save() {
        guard (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        if session.save(to: services.store) { finish() }
        else { focused = true }
    }
}
