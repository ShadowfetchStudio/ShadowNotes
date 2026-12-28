import AppKit
import AVFoundation
import Combine

protocol MemoRecording: AnyObject {
    var isRecording: Bool { get }
    var currentTime: TimeInterval { get }
    func record() -> Bool
    func stop()
}

extension AVAudioRecorder: MemoRecording {}

/// A memo stays in the workspace until a note acknowledges it or the user cancels.
@MainActor
final class VoiceRecorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var elapsed: TimeInterval = 0
    @Published var denied = false
    @Published var errorMessage: String?
    @Published private(set) var pendingPermission: UUID?
    @Published private(set) var interrupted: URL?

    typealias Permission = (@escaping @MainActor (Bool) -> Void) -> Void
    private let authorization: () -> AVAuthorizationStatus
    private let request: Permission
    private let makeRecorder: (URL, [String: Any]) throws -> MemoRecording
    private let directory: URL

    init(directory: URL,
         authorization: @escaping () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) },
         request: @escaping Permission = { complete in
             AVCaptureDevice.requestAccess(for: .audio) { granted in Task { @MainActor in complete(granted) } }
         },
         makeRecorder: @escaping (URL, [String: Any]) throws -> MemoRecording = { try AVAudioRecorder(url: $0, settings: $1) }) {
        self.directory = directory
        self.authorization = authorization
        self.request = request
        self.makeRecorder = makeRecorder
    }

    private final class Resources {
        var recorder: MemoRecording?
        var timer: Timer?
        var url: URL?
        deinit {
            timer?.invalidate()
            recorder?.stop()
        }
    }
    private let resources = Resources()

    func refreshPermission() {
        let status = authorization()
        denied = (status == .denied || status == .restricted)
        if denied, isRecording { interrupted = stop() }
        if !denied { errorMessage = nil }
    }

    func start() {
        guard !isRecording, pendingPermission == nil else { return }
        errorMessage = nil
        switch authorization() {
        case .authorized:
            denied = false
            begin()
        case .notDetermined:
            let requestID = UUID()
            pendingPermission = requestID
            request { [weak self] granted in
                guard let self, self.pendingPermission == requestID else { return }
                self.pendingPermission = nil
                self.denied = !granted
                if granted { self.begin() }
            }
        default:
            denied = true
        }
    }

    private func begin() {
        let url = directory.appendingPathComponent("Voice Memo \(Self.stamp()) \(UUID().uuidString.prefix(12)).m4a")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let r = try makeRecorder(url, settings)
            guard r.record() else {
                try? FileManager.default.removeItem(at: url)
                errorMessage = "Could not start recording. Check that a microphone is connected and try again."
                return
            }
            resources.recorder = r; resources.url = url; isRecording = true; elapsed = 0
            resources.timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.updateClock()
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            errorMessage = "Could not start recording: \(error.localizedDescription)"
        }
    }

    func updateClock() {
        guard let current = resources.recorder else { return }
        elapsed = max(elapsed, current.currentTime)
        if !current.isRecording { interrupted = stop() }
    }

    /// Stops and returns the recorded file, or nil when nothing usable was recorded.
    func stop() -> URL? {
        pendingPermission = nil
        resources.timer?.invalidate(); resources.timer = nil
        elapsed = max(elapsed, resources.recorder?.currentTime ?? 0)
        resources.recorder?.stop(); resources.recorder = nil
        isRecording = false
        let url = resources.url
        resources.url = nil
        guard let url, elapsed > 0 else { if let url { try? FileManager.default.removeItem(at: url) }; return nil }
        return url
    }

    func cancel() { if let u = stop() { try? FileManager.default.removeItem(at: u) } }

    static func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f.string(from: Date())
    }
}
