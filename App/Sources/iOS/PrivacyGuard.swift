#if targetEnvironment(macCatalyst)
import LocalAuthentication
import AVKit
import CoreAudio
import SwiftUI
import Vision

struct PrivacyGate {
    private var verifiedFace: (box: CGRect, time: Double)?
    private var singleViewer = false
    private var lastSample: Double?
    private(set) var covered = true

    // A partial observation may maintain an open window, never unlock one.
    // Anchor to the last positive match, not the prior frame, to bound drift.
    mutating func observeOwner(_ sample: CameraSample, template: OwnerTemplate?, at now: Double) {
        if sample.accepted(ownerOnly: true, template: template) {
            observe(1, at: now)
            verifiedFace = sample.faceBox.map { ($0, now) }
            return
        }
        if !covered, !stale(at: now), template != nil, sample.count == 1,
           sample.vector == nil, sample.pose == nil, let box = sample.faceBox,
           let anchor = verifiedFace, now >= anchor.time, now - anchor.time < 1.5 {
            let overlap = box.intersection(anchor.box)
            let intersection = overlap.width * overlap.height
            let union = box.width * box.height + anchor.box.width * anchor.box.height - intersection
            if !overlap.isNull && union > 0 && intersection / union >= 0.6 {
                lastSample = now
                return
            }
        }
        observe(0, at: now)
    }

    mutating func observe(_ count: Int, at now: Double) {
        verifiedFace = nil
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
        if let verifiedFace, now - verifiedFace.time >= 1.5 { return true }
        return lastSample.map { now - $0 >= 1 } ?? true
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
                Text("默认只检测人数，不保存画面。可在菜单栏「画面」中录入面容，启用「仅本人可见」。遮挡后点击「继续」恢复，耳机声音照常播放。")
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

    private static let ownerKey = "macOwnerOnly"
    @Published private(set) var ownerOnly = UserDefaults.standard.bool(forKey: ownerKey)
    @Published private(set) var hasTemplate = false
    @Published private(set) var enrolling = false
    @Published private(set) var instruction = ""
    @Published private(set) var issue: String?
    private var authorizing = false
    private var template: OwnerTemplate?
    private var enrollment = OwnerEnrollment(turnPositive: .random())
    private var challenge: OwnerChallenge?
    private var enrollmentStarted = 0.0
    private var previouslyEnabled = false

    private func authenticate(_ reason: String, then action: @escaping @MainActor () -> Void) {
        guard !authorizing, !enrolling else { return }
        authorizing = true
        issue = nil
        Task {
            defer { authorizing = false }
            do {
                if try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) {
                    action()
                }
            } catch {
                issue = "未通过系统验证，设置未更改"
            }
        }
    }

    func setEnabled(_ value: Bool) {
        guard !enrolling, !authorizing else { return }
        if !value && enabled {
            authenticate("关闭摄像头防窥") { self.configure(false) }
        } else if value != enabled || needsIntroduction {
            configure(value)
        }
    }

    func beginEnrollment() {
        authenticate("录入本人面容，特征将保存在本机钥匙串") {
            self.previouslyEnabled = self.enabled
            self.enrollment = OwnerEnrollment(turnPositive: .random())
            self.enrolling = true
            self.enrollmentStarted = ProcessInfo.processInfo.systemUptime
            self.instruction = self.enrollment.prompt
            self.configure(true)
        }
    }

    func cancelEnrollment() {
        guard enrolling else { return }
        enrolling = false
        enrollment.reset()
        configure(previouslyEnabled)
    }

    var ownerBinding: Binding<Bool> {
        Binding(get: { self.ownerOnly }, set: { self.selectOwnerMode($0) })
    }

    func selectOwnerMode(_ value: Bool) {
        if value && !hasTemplate { beginEnrollment(); return }
        authenticate(value ? "启用仅本人可见" : "改为仅检测人数") {
            self.ownerOnly = value
            UserDefaults.standard.set(value, forKey: Self.ownerKey)
            self.configure(true)
        }
    }

    func deleteOwner() {
        authenticate("删除本机面容并改为仅检测人数") {
            guard OwnerVault.remove() else { self.issue = "无法删除钥匙串中的面容"; return }
            self.hasTemplate = false
            self.ownerOnly = false
            UserDefaults.standard.set(false, forKey: Self.ownerKey)
            self.configure(self.enabled)
        }
    }

    private func collect(_ sample: CameraSample, at time: Double) {
        enrollment.observe(vector: sample.vector, pose: sample.pose, faceCount: sample.count, at: time)
        if instruction != enrollment.prompt { instruction = enrollment.prompt }
        guard let result = enrollment.template else { return }
        guard OwnerVault.save(result) else {
            issue = "面容保存失败，请检查钥匙串后重试"
            cancelEnrollment()
            return
        }
        enrolling = false
        enrollment.reset()
        hasTemplate = true
        ownerOnly = true
        UserDefaults.standard.set(true, forKey: Self.ownerKey)
        configure(true)
    }

    private func resetChallenge() {
        challenge = nil
        if !enrolling && !instruction.isEmpty { instruction = "" }
    }

    private init() {
        hasTemplate = OwnerVault.read() != nil
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateAudio() }
        }
        if preference.choice == true { configure(true) }
    }

    var binding: Binding<Bool> { Binding(get: { self.enabled }, set: { self.setEnabled($0) }) }

    func register(_ player: AVPlayer, controller: AVPlayerViewController? = nil) {
        players.add(player)
        if let controller { controllers.add(controller) }
        updatePlayback()
    }

    private func configure(_ value: Bool) {
        if !enrolling { preference.choice = value }
        resetChallenge()
        template = value && ownerOnly && !enrolling ? OwnerVault.read() : nil
        if value && ownerOnly && !enrolling && template == nil {
            issue = "面容不可用，请重新录入或切换到人数模式"
        }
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
                let source = FaceCamera(recognize: ownerOnly || enrolling)
                camera = source
                source.start { sample, time in
                    guard self.generation == id else { return }
                    self.receive(sample, at: time)
                }
            }
            if !allowed && enrolling {
                issue = "请在系统设置中允许摄像头访问后重试"
                cancelEnrollment()
                return
            }
            while !Task.isCancelled {
                if enrolling && ProcessInfo.processInfo.systemUptime - enrollmentStarted > 60 {
                    issue = "录入超时，请靠近摄像头并重试"
                    cancelEnrollment()
                    return
                }
                if allowed && gate.stale(at: ProcessInfo.processInfo.systemUptime) {
                    gate = PrivacyGate()
                    resetChallenge()
                    if enrolling { enrollment.reset() }
                }
                refreshWindows()
                updateAudio()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func receive(_ sample: CameraSample, at time: Double) {
        guard ProcessInfo.processInfo.systemUptime - time < 1 else { return }
        let previous = gate.covered
        if enrolling {
            if gate.stale(at: time) { enrollment.reset() }
            gate.observe(0, at: time)
            collect(sample, at: time)
            return
        }
        if gate.stale(at: time) { resetChallenge() }
        if ownerOnly {
            gate.observeOwner(sample, template: template, at: time)
        } else {
            gate.observe(sample.count, at: time)
        }
        if !gate.canResume(at: time) { resetChallenge() }
        if var active = challenge, let pose = sample.pose, let template {
            if active.observe(pose, openEyes: template.openEyes, at: time) {
                gate.resume(at: time)
                resetChallenge()
            } else {
                challenge = active
                if instruction != active.prompt { instruction = active.prompt }
            }
        }
        updateButton()
        if previous != gate.covered {
            refreshWindows()
            updateAudio()
        }
    }

    fileprivate func resume() {
        let now = ProcessInfo.processInfo.systemUptime
        guard enabled, !enrolling, !authorizing, gate.canResume(at: now) else { return }
        if ownerOnly {
            challenge = OwnerChallenge(turnPositive: .random())
            instruction = challenge?.prompt ?? ""
            return
        }
        gate.resume(at: now)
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
        VStack(spacing: 16) {
            if privacy.enrolling {
                Text("录入本人面容").font(.headline)
                Text(privacy.instruction)
                Text("请独自面对摄像头。完成后自动保存至本机钥匙串。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("取消") { privacy.cancelEnrollment() }
            } else if !privacy.instruction.isEmpty {
                Text(privacy.instruction)
            } else {
                Button("继续") { privacy.resume() }
                    .disabled(!privacy.canResume)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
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

struct CameraSample {
    let count: Int
    var vector: [Float]?
    var pose: OwnerPose?
    var faceBox: CGRect?

    func accepted(ownerOnly: Bool, template: OwnerTemplate?) -> Bool {
        guard count == 1 else { return false }
        guard ownerOnly else { return true }
        guard let vector, let pose, pose.isValid, let template else { return false }
        return template.matches(vector)
    }
}

// Adapted from ishmael07/SideEye, Sources/SideEye/CameraTracker.swift at e82605d.
// Copyright (c) 2026 SideEye contributors. MIT, see bundled SideEye-LICENSE.txt.
private final class FaceCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private static let queue = DispatchQueue(label: "sports.privacy.camera")
    private let session = AVCaptureSession()
    private let recognize: Bool
    private var model: OwnerFaceModel?
    init(recognize: Bool) { self.recognize = recognize }
    private var lastFrame = 0.0
    private var report: (@MainActor (CameraSample, Double) -> Void)?

    func start(_ report: @escaping @MainActor (CameraSample, Double) -> Void) {
        Self.queue.async { [self] in
            self.report = report
            if recognize { model = try? OwnerFaceModel() }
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
        let sample: CameraSample
        do {
            if recognize {
                let faces = try OwnerFaceDetector.observations(in: buffer)
                if faces.count == 1, let model {
                    let features = try model.features(buffer: buffer, face: faces[0])
                    sample = CameraSample(count: 1, vector: features?.vector, pose: features?.pose,
                                          faceBox: faces[0].boundingBox)
                } else {
                    sample = CameraSample(count: faces.count)
                }
            } else {
                let request = VNDetectFaceRectanglesRequest()
                request.revision = VNDetectFaceRectanglesRequestRevision3
                try VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up).perform([request])
                sample = CameraSample(count: request.results?.filter { $0.confidence >= 0.5 }.count ?? -1)
            }
        } catch { sample = CameraSample(count: -1) }
        DispatchQueue.main.async { report(sample, now) }
    }
}
#endif
