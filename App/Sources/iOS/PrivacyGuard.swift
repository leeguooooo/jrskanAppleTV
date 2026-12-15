#if targetEnvironment(macCatalyst)
import AVKit
import CoreAudio
import SwiftUI
import Vision

struct PrivacyGate {
    private var singleViewer = false
    private var lastSample: Double?
    private(set) var covered = true

    mutating func observe(_ count: Int, at now: Double) {
        singleViewer = count == 1
        if !singleViewer || stale(at: now) { covered = true }
        lastSample = now
    }

    func canResume(at now: Double) -> Bool {
        covered && singleViewer && !stale(at: now)
    }

    mutating func resume(at now: Double) {
        if canResume(at: now) { covered = false }
    }

    func stale(at now: Double) -> Bool {
        lastSample.map { now - $0 >= 1 } ?? true
    }
}

struct PrivacyPreference {
    let defaults: UserDefaults
    private let key = "macCameraPrivacy"

    // Keep the original key. An explicit false is a decision, even on older builds.
    var choice: Bool? {
        get { defaults.object(forKey: key) as? Bool }
        nonmutating set { defaults.set(newValue, forKey: key) }
    }
}

struct PrivacyIntroduction: ViewModifier {
    @State private var showPrompt = false

    func body(content: Content) -> some View {
        content
            .onAppear { showPrompt = PrivacyGuard.shared.needsIntroduction }
            .alert("要开启防偷窥吗？", isPresented: $showPrompt) {
                Button("开启") { PrivacyGuard.shared.setEnabled(true) }
                Button("暂不开启", role: .cancel) { PrivacyGuard.shared.setEnabled(false) }
            } message: {
                Text("摄像头仅在本机检测，不保存画面。遮挡后需单人观看并点击「继续」恢复，耳机声音照常播放。可随时在菜单栏「画面」中关闭。")
            }
    }
}

@MainActor
final class PrivacyGuard: ObservableObject {
    static let shared = PrivacyGuard()
    private let preference = PrivacyPreference(defaults: .standard)
    var needsIntroduction: Bool { preference.choice == nil }
    @Published private(set) var enabled = false
    @Published private(set) var canResume = false
    private var gate = PrivacyGate()
    private var camera: FaceCamera?
    private var monitor: Task<Void, Never>?
    private var covers: [String: UIWindow] = [:]
    private let controllers = NSHashTable<AVPlayerViewController>.weakObjects()
    private let players = NSHashTable<AVPlayer>.weakObjects()
    private let muted = NSHashTable<AVPlayer>.weakObjects()
    private var routeObserver: NSObjectProtocol?
    private var generation = 0

    private init() {
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateAudio() }
        }
        if preference.choice == true { setEnabled(true) }
    }

    var binding: Binding<Bool> { Binding(get: { self.enabled }, set: { self.setEnabled($0) }) }

    func register(_ player: AVPlayer, controller: AVPlayerViewController? = nil) {
        players.add(player)
        if let controller { controllers.add(controller) }
        updatePlayback()
    }

    func setEnabled(_ value: Bool) {
        preference.choice = value
        guard enabled != value else { return }
        generation += 1
        let id = generation
        enabled = value
        gate = PrivacyGate()
        updatePlayback()
        refreshWindows()
        monitor?.cancel()
        camera?.stop()
        camera = nil
        guard value else { return }
        monitor = Task {
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            guard generation == id else { return }
            if allowed {
                let source = FaceCamera()
                camera = source
                source.start { count, time in
                    guard self.generation == id else { return }
                    self.receive(count, at: time)
                }
            }
            while !Task.isCancelled {
                if allowed && gate.stale(at: ProcessInfo.processInfo.systemUptime) {
                    gate = PrivacyGate()
                }
                refreshWindows()
                updateAudio()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func receive(_ count: Int, at time: Double) {
        guard ProcessInfo.processInfo.systemUptime - time < 1 else { return }
        let previous = gate.covered
        gate.observe(count, at: time)
        updateButton()
        if previous != gate.covered {
            refreshWindows()
            updateAudio()
        }
    }

    fileprivate func resume() {
        guard enabled else { return }
        gate.resume(at: ProcessInfo.processInfo.systemUptime)
        refreshWindows()
        updateAudio()
    }

    private func updateButton() {
        let ready = enabled && gate.canResume(at: ProcessInfo.processInfo.systemUptime)
        if ready != canResume { canResume = ready }
    }

    func refreshWindows() {
        updateButton()
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let ids = Set(scenes.map { $0.session.persistentIdentifier })
        for (id, window) in covers where !enabled || !gate.covered || !ids.contains(id) {
            window.isHidden = true
            covers[id] = nil
        }
        guard enabled && gate.covered else { return }
        for scene in scenes {
            let id = scene.session.persistentIdentifier
            guard covers[id] == nil else { continue }
            let window = UIWindow(windowScene: scene)
            window.windowLevel = .alert + 10
            let host = UIHostingController(rootView: PrivacyResumeButton(privacy: self))
            host.view.backgroundColor = UIColor(white: 0.075, alpha: 1)
            window.rootViewController = host
            covers[id] = window
            window.isHidden = false
        }
    }

    private func updatePlayback() {
        for controller in controllers.allObjects {
            controller.allowsPictureInPicturePlayback = !enabled
        }
        for player in players.allObjects { player.allowsExternalPlayback = !enabled }
        updateAudio()
    }

    private func updateAudio() {
        let silence = enabled && gate.covered && !HeadphoneRoute.active
        for player in players.allObjects {
            if silence && !player.isMuted {
                player.isMuted = true
                muted.add(player)
            } else if !silence && muted.contains(player) {
                player.isMuted = false
                muted.remove(player)
            }
        }
    }
}

private struct PrivacyResumeButton: View {
    @ObservedObject var privacy: PrivacyGuard

    var body: some View {
        Button("继续") { privacy.resume() }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(!privacy.canResume)
            .preferredColorScheme(.dark)
    }
}

private enum HeadphoneRoute {
    static var active: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let privatePorts: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE]
        let headphones = !outputs.isEmpty && outputs.allSatisfy { privatePorts.contains($0.portType) }
        // Catalyst may expose a generic port. Check the Mac output stream terminal too.
        guard let device = property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
              let stream = property(device, kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput)
        else { return headphones }
        switch property(stream, kAudioStreamPropertyTerminalType) {
        case kAudioStreamTerminalTypeHeadphones: return true
        case kAudioStreamTerminalTypeSpeaker, kAudioStreamTerminalTypeLFESpeaker,
             kAudioStreamTerminalTypeReceiverSpeaker: return false
        default: return headphones
        }
    }

    private static func property(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                 _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
        var value: UInt32 = 0
        var size: UInt32 = 4
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, size == 4 else { return nil }
        return value
    }
}

// Adapted from ishmael07/SideEye, Sources/SideEye/CameraTracker.swift at e82605d.
// Copyright (c) 2026 SideEye contributors. MIT, see bundled SideEye-LICENSE.txt.
private final class FaceCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private static let queue = DispatchQueue(label: "sports.privacy.camera")
    private let session = AVCaptureSession()
    private var lastFrame = 0.0
    private var report: (@MainActor (Int, Double) -> Void)?

    func start(_ report: @escaping @MainActor (Int, Double) -> Void) {
        Self.queue.async { [self] in
            self.report = report
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                    ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input)
            else { return }
            if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
            session.addInput(input)
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: Self.queue)
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            session.startRunning()
        }
    }

    func stop() {
        Self.queue.async { [self] in
            report = nil
            session.stopRunning()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFrame >= 0.125, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let report else { return }
        lastFrame = now
        let request = VNDetectFaceRectanglesRequest()
        request.revision = VNDetectFaceRectanglesRequestRevision3
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)
        let count: Int
        do {
            try handler.perform([request])
            count = request.results?.filter { $0.confidence >= 0.5 }.count ?? -1
        } catch { count = -1 }
        DispatchQueue.main.async { report(count, now) }
    }
}
#endif
