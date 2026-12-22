#if targetEnvironment(macCatalyst)
import CoreImage
import SwiftUI
import Vision

/// One face the detector reported, below the counting threshold included, so
/// a review shows what was nearly counted as well as what was.
struct FaceMark: Codable, Equatable {
    /// Vision's normalized box, origin at the lower left.
    let box: CGRect
    let confidence: Float
    /// Radians from straight at the camera.
    let yaw: Double?

    init(box: CGRect, confidence: Float, yaw: Double? = nil) { self.box = box; self.confidence = confidence; self.yaw = yaw }
    init(_ face: VNFaceObservation) {
        self.init(box: face.boundingBox, confidence: face.confidence, yaw: face.yaw?.doubleValue)
    }

    /// The detector can box one bowed or half-hidden head twice (the cap's brim
    /// and the lower face), and is then unsure of both: only two unsure boxes of
    /// similar size may merge on a fifth of overlap. Next to a clearly seen face
    /// an overlapping one can be someone looking over the shoulder, so it has to
    /// lie mostly inside to be dropped.
    static func isSameFace(_ a: FaceMark, _ b: FaceMark) -> Bool {
        let shared = a.box.intersection(b.box)
        let areas = [a.box.width * a.box.height, b.box.width * b.box.height]
        let small = areas.min()!, large = areas.max()!
        guard !shared.isNull, small > 0 else { return false }
        let split = max(a.confidence, b.confidence) < clearConfidence && small / large >= 0.5
        return shared.width * shared.height / small >= (split ? 0.2 : 0.6)
    }

    /// From here up the detector plainly sees a face. The recorded double boxes
    /// were at 0.60 to 0.64, the owner facing the screen mostly above 0.8.
    static let clearConfidence: Float = 0.7

    /// Indices of the faces that count: sure enough, and one per head, the
    /// surest box of each.
    static func counted(_ marks: [FaceMark]) -> [Int] {
        var kept: [Int] = []
        for index in marks.indices.sorted(by: { marks[$0].confidence > marks[$1].confidence })
        where marks[index].confidence >= OwnerFaceDetector.minimumConfidence
            && !kept.contains(where: { isSameFace(marks[$0], marks[index]) }) {
            kept.append(index)
        }
        return kept.sorted()
    }
}

/// Why the window was covered, or a moment the viewer says it should have been.
struct PrivacyEvent: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case covered, missed }
    enum Verdict: String, Codable { case right, wrong }
    struct Frame: Codable, Equatable {
        let file: String
        /// Seconds from the moment of the event.
        let offset: Double
        let sighting: String
        let faces: [FaceMark]
        /// Similarity to each enrolled owner vector, lowest first.
        let scores: [Float]?
        let yaw: Double?
    }
    let id: String
    let date: Date
    let kind: Kind
    let ownerOnly: Bool
    let build: String
    var frames: [Frame]
    var verdict: Verdict?

    var keyFrame: Frame? { frames.min { abs($0.offset) < abs($1.offset) } }

    var reason: String {
        guard kind == .covered else { return "你标记的漏判" }
        guard let frame = keyFrame else { return "" }
        if frame.sighting == "stranger" {
            guard let scores = frame.scores, !scores.isEmpty else { return "认为不是本人" }
            return "认为不是本人，相似度 " + String(format: "%.2f", scores[scores.count / 2]) + "（要到 0.50）"
        }
        let counted = FaceMark.counted(frame.faces).map { frame.faces[$0] }
        // Recorded before overlapping boxes were merged.
        if counted.count < 2 { return "同一张脸被框了两次（新版已合并）" }
        return "看到 \(counted.count) 张脸，把握 " + counted.map { "\(Int($0.confidence * 100))%" }.joined(separator: "、")
    }
}

/// The last few seconds of camera frames, in memory, and the event being
/// gathered. Nothing is written until an event completes.
struct PrivacyClip {
    struct Shot { let time: Double, jpeg: Data, sighting: String, faces: [FaceMark], scores: [Float]?, yaw: Double? }
    static let memory = 5.0, before = 1.0, after = 1.0

    private(set) var shots: [Shot] = []
    private var trigger: Double?

    /// Returns the finished event's frames once the time after it has passed.
    mutating func add(_ shot: Shot, covers: Bool) -> (trigger: Double, shots: [Shot])? {
        // A gap means the camera stopped: older frames are another moment.
        if let last = shots.last, shot.time - last.time > 2 { shots = []; trigger = nil }
        shots.append(shot)
        shots.removeAll { shot.time - $0.time > Self.memory }
        if covers, trigger == nil { trigger = shot.time }
        guard let start = trigger, shot.time - start >= Self.after else { return nil }
        trigger = nil
        return (start, shots.filter { $0.time >= start - Self.before })
    }

    mutating func clear() { shots = []; trigger = nil }
}

/// 误判记录: keeps the camera frames around each cover so wrong calls can be
/// looked at later. Off by default; pictures stay in this Mac's app folder,
/// are left out of backups, and go after a week.
@MainActor
final class PrivacyReview: ObservableObject {
    static let shared = PrivacyReview()
    static let sceneID = "privacy-review"
    private static let key = "macPrivacyReview"
    nonisolated static let keepDays = 7, keepEvents = 100

    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: key)
    @Published private(set) var events: [PrivacyEvent] = []
    @Published private(set) var issue: String?
    let folder: URL
    private var clip = PrivacyClip()

    init(folder: URL? = nil) {
        #if DEBUG
        // `-privacy-review` shows the window with made-up events, away from real ones.
        let folder = folder ?? (CommandLine.arguments.contains("-privacy-review")
            ? FileManager.default.temporaryDirectory.appendingPathComponent("privacy-review-demo") : nil)
        #endif
        self.folder = folder ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("防窥误判记录", isDirectory: true)
        reload()
    }

    var hasRecentFrames: Bool { !clip.shots.isEmpty }

    func setEnabled(_ value: Bool) {
        enabled = value
        UserDefaults.standard.set(value, forKey: Self.key)
        if !value { clip.clear() }
        PrivacyGuard.shared.updateReview()
    }

    func add(_ sample: CameraSample, sighting: PrivacyGate.Sighting, scores: [Float]?, ownerOnly: Bool, covers: Bool, at time: Double) {
        guard enabled, let jpeg = sample.jpeg else { return }
        let shot = PrivacyClip.Shot(time: time, jpeg: jpeg, sighting: "\(sighting)", faces: sample.faces,
                                    scores: scores, yaw: sample.pose?.yaw)
        if let done = clip.add(shot, covers: covers) {
            save(done.shots, trigger: done.trigger, kind: .covered, ownerOnly: ownerOnly)
        }
    }

    /// Someone was there and nothing covered: keep the seconds just gone.
    func markMissed() {
        guard let last = clip.shots.last else { return }
        save(clip.shots, trigger: last.time, kind: .missed, ownerOnly: PrivacyGuard.shared.ownerOnly)
    }

    func clearFrames() { clip.clear() }

    func save(_ shots: [PrivacyClip.Shot], trigger: Double, kind: PrivacyEvent.Kind, ownerOnly: Bool) {
        let date = Date(timeIntervalSinceNow: trigger - ProcessInfo.processInfo.systemUptime)
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let frames = shots.enumerated().map { index, shot in
            PrivacyEvent.Frame(file: String(format: "%03d.jpg", index), offset: shot.time - trigger,
                               sighting: shot.sighting, faces: shot.faces, scores: shot.scores, yaw: shot.yaw)
        }
        let event = PrivacyEvent(id: stamp.string(from: date), date: date, kind: kind, ownerOnly: ownerOnly,
                                 build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
                                 frames: frames, verdict: kind == .missed ? .wrong : nil)
        let home = folder.appendingPathComponent(event.id, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            var root = folder, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? root.setResourceValues(values)
            for (frame, shot) in zip(frames, shots) {
                try shot.jpeg.write(to: home.appendingPathComponent(frame.file))
            }
            try write(event)
            issue = nil
        } catch {
            try? FileManager.default.removeItem(at: home)
            issue = "没存上：\(error.localizedDescription)"
        }
        reload()
    }

    #if DEBUG
    func addDemoEvents() {
        deleteAll()
        let now = ProcessInfo.processInfo.systemUptime
        let size = CGSize(width: 640, height: 480)
        let faces = [FaceMark(box: CGRect(x: 0.35, y: 0.3, width: 0.25, height: 0.4), confidence: 0.97),
                     FaceMark(box: CGRect(x: 0.75, y: 0.55, width: 0.1, height: 0.16), confidence: 0.56)]
        let jpeg = UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.darkGray.setFill(); context.fill(CGRect(origin: .zero, size: size))
            UIColor.brown.setFill()
            for face in faces {
                context.cgContext.fillEllipse(in: CGRect(x: face.box.minX * 640, y: (1 - face.box.maxY) * 480,
                                                         width: face.box.width * 640, height: face.box.height * 480))
            }
        }
        save((-5...5).map { .init(time: now + Double($0) / 15, jpeg: jpeg, sighting: "others", faces: faces, scores: nil, yaw: nil) },
             trigger: now, kind: .covered, ownerOnly: false)
        save([.init(time: now - 60, jpeg: jpeg, sighting: "stranger", faces: [faces[0]], scores: [0.31, 0.44, 0.52], yaw: 0.2)],
             trigger: now - 60, kind: .covered, ownerOnly: true)
    }
    #endif

    func judge(_ event: PrivacyEvent, _ verdict: PrivacyEvent.Verdict) {
        var changed = event
        changed.verdict = event.verdict == verdict ? nil : verdict
        do { try write(changed) } catch { issue = "没存上：\(error.localizedDescription)" }
        reload()
    }

    func delete(_ event: PrivacyEvent) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(event.id))
        reload()
    }

    func deleteAll() {
        try? FileManager.default.removeItem(at: folder)
        clip.clear()
        reload()
    }

    func image(_ event: PrivacyEvent, _ frame: PrivacyEvent.Frame) -> UIImage? {
        UIImage(contentsOfFile: folder.appendingPathComponent(event.id).appendingPathComponent(frame.file).path)
    }

    private func write(_ event: PrivacyEvent) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(event).write(to: folder.appendingPathComponent(event.id).appendingPathComponent("event.json"),
                                        options: .atomic)
    }

    /// Reads what is on disk, dropping what is too old or over the limit.
    func reload() {
        let fm = FileManager.default
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let homes = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let found = homes.compactMap { home in
            (try? Data(contentsOf: home.appendingPathComponent("event.json")))
                .flatMap { try? decoder.decode(PrivacyEvent.self, from: $0) }
        }.sorted { $0.id > $1.id }
        let oldest = Date(timeIntervalSinceNow: -Double(Self.keepDays) * 86_400)
        let kept = found.prefix(Self.keepEvents).filter { $0.date > oldest }
        for event in found where !kept.contains(where: { $0.id == event.id }) {
            try? fm.removeItem(at: folder.appendingPathComponent(event.id))
        }
        events = kept
    }
}

/// The recorded events, newest first, each with its frames to step through.
struct PrivacyReviewScreen: View {
    @ObservedObject private var review = PrivacyReview.shared
    @State private var confirmsDelete = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("防窥误判记录").font(.headline)
                Toggle("记录", isOn: Binding(get: { review.enabled }, set: { review.setEnabled($0) }))
                    .fixedSize()
                Spacer()
                Button("在访达中显示") {
                    try? FileManager.default.createDirectory(at: review.folder, withIntermediateDirectories: true)
                    UIApplication.shared.open(review.folder)
                }
                Button("全部删除", role: .destructive) { confirmsDelete = true }
                    .disabled(review.events.isEmpty)
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 16)
            .padding(.top, 34)
            .padding(.bottom, 8)
            Text("画面只存在这台 Mac 上，不上传，\(PrivacyReview.keepDays) 天后自动删除。会拍到旁边的人，查完就关掉。漏判时用菜单「画面 › 刚才没遮住，记下来」。")
                .font(.caption).foregroundStyle(Palette.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            if let issue = review.issue { Text(issue).font(.footnote).foregroundStyle(.red).padding(.bottom, 8) }
            if review.events.isEmpty {
                Text(review.enabled ? "还没有记录，下次遮挡时会自动存" : "打开「记录」后，每次遮挡都会存下当时的画面")
                    .font(.subheadline).foregroundStyle(Palette.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 16) {
                        ForEach(review.events) { PrivacyEventCard(event: $0) }
                    }
                    .padding(16)
                }
            }
        }
        .foregroundStyle(Palette.primaryText)
        .background(Palette.backgroundBottom.ignoresSafeArea())
        .confirmationDialog("删除全部记录？", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("全部删除", role: .destructive) { review.deleteAll() }
        }
        .background(WindowProbe { scene in
            scene.sizeRestrictions?.minimumSize = CGSize(width: 520, height: 420)
            scene.titlebar?.titleVisibility = .hidden
            scene.titlebar?.toolbar = nil
            scene.title = "记录"
        })
    }
}

private struct PrivacyEventCard: View {
    let event: PrivacyEvent
    @ObservedObject private var review = PrivacyReview.shared
    @State private var position: Double?

    private var keyIndex: Int { event.frames.firstIndex { $0 == event.keyFrame } ?? 0 }
    private var index: Int { min(max(0, Int(position ?? Double(keyIndex))), max(0, event.frames.count - 1)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if event.frames.indices.contains(index) {
                let frame = event.frames[index]
                picture(frame)
                if event.frames.count > 1 {
                    Slider(value: Binding(get: { Double(index) }, set: { position = $0.rounded() }),
                           in: 0...Double(event.frames.count - 1))
                }
                Text(detail(frame)).font(.caption.monospacedDigit()).foregroundStyle(Palette.secondaryText)
            }
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(event.date, format: .dateTime.month().day().hour().minute().second())
                        .font(.subheadline.weight(.semibold))
                    Text(event.reason).font(.footnote).foregroundStyle(Palette.secondaryText)
                }
                Spacer()
                if event.kind == .covered {
                    verdict("判对了", .right)
                    verdict("误判", .wrong)
                }
                Button(role: .destructive) { review.delete(event) } label: { Image(systemName: "trash") }
                    .accessibilityLabel("删除这条")
            }
            .buttonStyle(.bordered)
        }
        .padding(12)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
    }

    private func verdict(_ title: String, _ value: PrivacyEvent.Verdict) -> some View {
        Button(title) { review.judge(event, value) }
            .tint(event.verdict == value ? Palette.accent : Palette.secondaryText)
    }

    private func picture(_ frame: PrivacyEvent.Frame) -> some View {
        Group {
            if let image = review.image(event, frame) {
                Image(uiImage: image).resizable().scaledToFit()
                    .overlay {
                        GeometryReader { proxy in
                            ForEach(frame.faces.indices, id: \.self) { i in
                                let face = frame.faces[i], size = proxy.size
                                let counted = FaceMark.counted(frame.faces).contains(i)
                                Rectangle()
                                    .stroke(counted ? Palette.accent : .gray, lineWidth: 2)
                                    .overlay(alignment: .topLeading) {
                                        Text("\(Int(face.confidence * 100))%" + (face.yaw.map { String(format: " %.0f°", abs($0) * 180 / .pi) } ?? "")).font(.caption2.bold())
                                            .padding(2).background(.black.opacity(0.6))
                                    }
                                    .frame(width: face.box.width * size.width, height: face.box.height * size.height)
                                    .position(x: face.box.midX * size.width, y: (1 - face.box.midY) * size.height)
                            }
                        }
                    }
            } else {
                Text("这一帧读不出来").frame(maxWidth: .infinity, minHeight: 160)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: 420)
    }

    private func detail(_ frame: PrivacyEvent.Frame) -> String {
        let names = ["viewer": "本人/单人", "nobody": "没有人", "others": "有其他人", "excused": "旁边是放行的人", "stranger": "不是本人", "unknown": "看不清"]
        var parts = [String(format: "%+.2f 秒", frame.offset), "判断：" + (names[frame.sighting] ?? frame.sighting)]
        if let scores = frame.scores, !scores.isEmpty {
            parts.append(String(format: "相似度 %.2f，最低 %.2f", scores[scores.count / 2], scores[0]))
        }
        if let yaw = frame.yaw { parts.append(String(format: "转头 %.0f°", yaw * 180 / .pi)) }
        return parts.joined(separator: " · ")
    }
}
#endif
