#if targetEnvironment(macCatalyst)
import LocalAuthentication
import AVKit
import CoreAudio
import SwiftUI
import Vision

/// Covers the window only when someone else can see it: a second face, or
/// (in owner mode) one face that is clearly not the owner. The owner turning
/// away, leaving or blocking the camera never covers; the cover stays until
/// the owner alone asks to resume.
struct PrivacyGate {
    /// What one camera frame says about who can see the screen.
    enum Sighting: Equatable { case viewer, nobody, others, stranger, unknown, excused }

    static func sighting(_ sample: CameraSample, ownerOnly: Bool, template: OwnerTemplate?) -> Sighting {
        switch sample.count {
        case ..<0: return .unknown
        case 0: return .nobody
        case 1: break
        default: return .others
        }
        guard ownerOnly else { return .viewer }
        if sample.accepted(ownerOnly: true, template: template) { return .viewer }
        // Only a clean frontal read that fails the match counts as a stranger;
        // a turned or half-hidden owner is merely unknown.
        guard let template, template.isValid, let pose = sample.pose, pose.isValid,
              let vector = sample.vector, vector.count == OwnerTemplate.dimensions,
              vector.allSatisfy(\.isFinite)
        else { return .unknown }
        return template.matches(vector) ? .viewer : .stranger
    }

    /// Consecutive frames (15 per second) needed before covering, so a single
    /// misdetection does not flash the cover.
    static func framesToCover(_ sighting: Sighting) -> Int { sighting == .stranger ? 3 : 2 }

    private var streak = 0
    private var latest: Sighting = .unknown
    private var lastSample: Double?
    private(set) var covered = false

    mutating func observe(_ sighting: Sighting, at now: Double) {
        if stale(at: now) { streak = 0 }
        switch sighting {
        case .others, .stranger:
            streak += 1
            if streak >= Self.framesToCover(sighting) { covered = true }
        case .viewer, .nobody, .excused: streak = 0
        case .unknown: break
        }
        latest = sighting
        lastSample = now
    }

    /// One click anywhere on the cover. If someone else is still in view the
    /// next frames cover it again, so there is no condition to wait for.
    mutating func resume() {
        covered = false
        streak = 0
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
                Text("检测到旁边有其他人时，窗口换成终端画面；你自己转头、离开不会遮挡。默认不保存画面。可在菜单栏「画面」中录入面容，启用「仅本人可见」。遮挡后点一下画面就恢复，耳机声音照常播放。")
            }
    }
}

@MainActor
final class PrivacyGuard: ObservableObject {
    static let shared = PrivacyGuard()
    private let preference = PrivacyPreference(defaults: .standard)
    var needsIntroduction: Bool { preference.choice == nil }
    @Published private(set) var enabled = false
    private var gate = PrivacyGate()
    private var pass = PrivacyPass()
    /// A neighbour is let through / one was seen who could be.
    @Published private(set) var passing = false
    @Published private(set) var canPass = false
    private var ownCamera = false
    private var offer: UIWindow?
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
        if !enrolling { instruction = "" }
        template = value && ownerOnly && !enrolling ? OwnerVault.read() : nil
        if value && ownerOnly && !enrolling && template == nil {
            issue = "面容不可用，请重新录入或切换到人数模式"
        }
        generation += 1
        let id = generation
        enabled = value
        gate = PrivacyGate()
        pass.clear()
        updatePass()
        updatePlayback()
        refreshWindows()
        monitor?.cancel()
        camera?.stop()
        camera = nil
        updateReview()
        guard value else { return }
        monitor = Task {
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            guard generation == id else { return }
            if allowed {
                let source = FaceCamera(recognize: ownerOnly || enrolling)
                camera = source
                updateReview()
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
                // No frames: keep whatever is showing. A covered window stays
                // covered; an open one is not covered just because the camera paused.
                if allowed && enrolling && gate.stale(at: ProcessInfo.processInfo.systemUptime) {
                    enrollment.reset()
                }
                refreshWindows()
                updatePass()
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
            gate.observe(.unknown, at: time)
            collect(sample, at: time)
            return
        }
        var sighting = PrivacyGate.sighting(sample, ownerOnly: ownerOnly, template: template)
        ownCamera = sample.ownCamera
        if sighting == .others { pass.note(sample.faces, at: time) }
        if pass.allowed != nil {
            let excused = pass.excuses(sample.faces, bodies: sample.bodies, at: time)
            if excused, sighting == .others { sighting = .excused }
            if pass.allowed == nil { updatePass() }
        }
        gate.observe(sighting, at: time)
        if sample.jpeg != nil {
            let scores = sample.vector.flatMap { vector in template.map { $0.scores(vector) } }
            PrivacyReview.shared.add(sample, sighting: sighting, scores: scores, ownerOnly: ownerOnly,
                                     covers: gate.covered && !previous, at: time)
        }
        if previous != gate.covered {
            refreshWindows()
            updateAudio()
        }
    }

    /// Frames are kept for 误判记录 only while it is on, never during enrollment.
    func updateReview() {
        if !enabled || enrolling { PrivacyReview.shared.clearFrames() }
        camera?.keepPictures(PrivacyReview.shared.enabled && !enrolling)
    }

    fileprivate func resume(in scene: UIWindowScene? = nil) {
        guard enabled, !enrolling else { return }
        gate.resume()
        refreshWindows()
        updateAudio()
        updatePass()
        if canPass, !passing, let scene { showOffer(in: scene) }
    }

    /// 仅本人可见 asks for the owner alone, so nobody is let through there.
    private var passAllowed: Bool {
        enabled && !enrolling && !ownerOnly && ownCamera && BuiltInScreen.hasAllWindows
    }

    private func updatePass() {
        let now = ProcessInfo.processInfo.systemUptime
        let possible = pass.allowed != nil || pass.canAllow(at: now)
        let allowed = possible && passAllowed
        if possible, !allowed { pass.clear() }
        let active = pass.allowed != nil
        if passing != active { passing = active; camera?.trackBodies(active) }
        let offered = allowed && !active
        if canPass != offered { canPass = offered }
        if !offered { hideOffer() }
    }

    /// From the prompt or the 画面 menu; the menu also works while covered, for
    /// a neighbour whose face stays in view.
    func letThrough() {
        updatePass()
        guard canPass else { return }
        pass.allow(at: ProcessInfo.processInfo.systemUptime)
        updatePass()
        if gate.covered { resume() }
    }

    func stopLettingThrough() {
        pass.clear()
        updatePass()
    }

    private func hideOffer() {
        offer?.isHidden = true
        offer = nil
    }

    private func showOffer(in scene: UIWindowScene) {
        hideOffer()
        // Only as big as the prompt, so clicks beside it reach the app.
        let bounds = scene.coordinateSpace.bounds, size = CGSize(width: 290, height: 52)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: bounds.maxX - size.width - 20, y: bounds.maxY - size.height - 20,
                              width: size.width, height: size.height)
        window.autoresizingMask = [.flexibleLeftMargin, .flexibleTopMargin]
        window.windowLevel = .alert + 5
        window.overrideUserInterfaceStyle = .dark
        window.layer.cornerRadius = 12
        window.clipsToBounds = true
        window.rootViewController = UIHostingController(rootView: PrivacyPassOffer(
            allow: { [weak self] in self?.letThrough() }, dismiss: { [weak self] in self?.hideOffer() }).tint(Palette.accent))
        window.isHidden = false
        offer = window
        Task { [weak self, weak window] in
            try? await Task.sleep(for: .seconds(8))
            if let self, let window, self.offer === window { self.hideOffer() }
        }
    }

    #if DEBUG
    /// `-privacy-offer`: the prompt alone, to look at.
    func showDemoOffer() {
        Task {
            try? await Task.sleep(for: .seconds(3))
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
            showOffer(in: scene)
            NSLog("privacy-offer: scene %@ frame %@ built-in %d", NSCoder.string(for: scene.coordinateSpace.bounds),
                  NSCoder.string(for: offer?.frame ?? .zero), BuiltInScreen.hasAllWindows ? 1 : 0)
        }
    }
    #endif

    /// The cover is up: someone else was seen, or the owner is enrolling.
    private var shielded: Bool { enabled && (gate.covered || enrolling) }

    func refreshWindows() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let ids = Set(scenes.map { $0.session.persistentIdentifier })
        for (id, window) in covers where !shielded || !ids.contains(id) {
            window.isHidden = true
            covers[id] = nil
        }
        // 桌面弹幕 spans the whole screen: hide it rather than cover it.
        for scene in scenes where DesktopDanmaku.shared.sceneIDs.contains(scene.session.persistentIdentifier) {
            scene.windows.forEach { $0.isHidden = shielded }
        }
        guard shielded else { return }
        hideOffer()
        for scene in scenes {
            let id = scene.session.persistentIdentifier
            guard covers[id] == nil, !DesktopDanmaku.shared.sceneIDs.contains(id) else { continue }
            let window = UIWindow(windowScene: scene)
            window.windowLevel = .alert + 10
            window.overrideUserInterfaceStyle = .dark
            let host = UIHostingController(rootView: PrivacyCover(privacy: self, scene: scene))
            host.view.backgroundColor = UIColor(TerminalStyle.background)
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
        let silence = shielded && !HeadphoneRoute.active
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

/// What a bystander sees: the same coding-agent terminal as the iPhone
/// disguise, so the window looks like work rather than a blacked-out screen.
/// One click anywhere brings the match back.
private struct PrivacyCover: View {
    @ObservedObject var privacy: PrivacyGuard
    weak var scene: UIWindowScene?

    var body: some View {
        if privacy.enrolling {
            VStack(spacing: 16) {
                Text("录入本人面容").font(.headline)
                Text(privacy.instruction)
                Text("请独自面对摄像头。完成后自动保存至本机钥匙串。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("取消") { privacy.cancelEnrollment() }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(white: 0.075).ignoresSafeArea())
        } else {
            DisguiseScreen()
                // Above the terminal so a click never lands on its controls.
                .overlay {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { privacy.resume(in: scene) }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel("恢复画面")
                }
        }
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
    var faces: [FaceMark] = []
    /// Upper bodies, looked for only while a neighbour is let through.
    var bodies: [CGRect] = []
    /// The Mac's own camera, not a phone or one on another screen.
    var ownCamera = false
    /// Only for 误判记录.
    var jpeg: Data?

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
    private var keepsPictures = false
    private var ownCamera = false
    private var tracksBodies = false
    private var lastBodies = 0.0
    private lazy var pictures = CIContext(options: [.cacheIntermediates: false])

    func keepPictures(_ value: Bool) { Self.queue.async { [self] in keepsPictures = value } }

    func trackBodies(_ value: Bool) { Self.queue.async { [self] in tracksBodies = value; lastBodies = 0 } }

    /// 15 frames a second: two frames (the cover threshold) take about 0.13 s.
    static let frameInterval = 1.0 / 15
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
            ownCamera = device.deviceType == .builtInWideAngleCamera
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
        guard now - lastFrame >= Self.frameInterval, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let report else { return }
        lastFrame = now
        var sample: CameraSample
        var marks: [FaceMark] = []
        do {
            if recognize {
                let faces = try OwnerFaceDetector.observations(in: buffer, marks: &marks)
                if faces.count == 1, let model {
                    let features = try model.features(buffer: buffer, face: faces[0])
                    sample = CameraSample(count: 1, vector: features?.vector, pose: features?.pose)
                } else {
                    sample = CameraSample(count: faces.count)
                }
            } else {
                let request = VNDetectFaceRectanglesRequest()
                request.revision = VNDetectFaceRectanglesRequestRevision3
                try VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up).perform([request])
                marks = (request.results ?? []).map(FaceMark.init)
                sample = CameraSample(count: request.results == nil ? -1 : FaceMark.counted(marks).count)
            }
        } catch { sample = CameraSample(count: -1) }
        sample.faces = marks
        sample.ownCamera = ownCamera
        if tracksBodies, now - lastBodies >= 0.5 {
            lastBodies = now
            let request = VNDetectHumanRectanglesRequest()
            request.revision = VNDetectHumanRectanglesRequestRevision2
            request.upperBodyOnly = true
            // Failing to find a body only lets the pass run out sooner.
            try? VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up).perform([request])
            sample.bodies = (request.results ?? []).map(\.boundingBox)
        }
        if keepsPictures {
            sample.jpeg = pictures.jpegRepresentation(of: CIImage(cvPixelBuffer: buffer),
                                                      colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        let result = sample
        DispatchQueue.main.async { report(result, now) }
    }
}
#endif
