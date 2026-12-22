#if targetEnvironment(macCatalyst)
import SwiftUI
import UIKit

/// 桌面弹幕: one match's live comments flying across the whole screen, over
/// every app (an editor or a terminal included), from a borderless,
/// transparent window that clicks fall through. Only NBA and CBA have
/// comments. Toggled from the 画面 menu (⇧⌘D) or the match's lines in the
/// terminal look.
@MainActor
final class DesktopDanmaku: ObservableObject {
    static let shared = DesktopDanmaku()
    static let sceneID = "danmaku"
    static let sizeKey = "desktopDanmakuSize"
    static let opacityKey = "desktopDanmakuOpacity"

    /// The match whose comments are flying; nil when off.
    @Published private(set) var matchID: String?
    /// Opens the window; set by the main window, which has the environment.
    var openWindow: OpenWindowAction?
    /// Danmaku scenes, which the privacy cover hides instead of covering
    /// (a cover over the whole screen would hide everything else too).
    var sceneIDs: Set<String> = []

    func isOn(_ match: LiveMatch) -> Bool { matchID == match.id }

    func toggle(_ match: LiveMatch) {
        if matchID == match.id { matchID = nil } else { start(match) }
    }

    func start(_ match: LiveMatch) {
        guard matchID != match.id, CommentFeedModel.hasComments(match), let openWindow else { return }
        matchID = match.id
        openWindow(id: Self.sceneID, value: match.id)
    }

    func stop() { matchID = nil }

    /// The match the menu item acts on: the one playing.
    var menuMatch: LiveMatch? {
        guard let match = PlayerSession.shared.model?.match, CommentFeedModel.hasComments(match) else { return nil }
        return match
    }

    static func adjustSize(by step: Double) {
        let current = UserDefaults.standard.object(forKey: sizeKey) as? Double ?? 24
        UserDefaults.standard.set(min(48, max(14, current + step)), forKey: sizeKey)
    }
}

struct DesktopDanmakuScreen: View {
    let matchID: String?
    @EnvironmentObject private var listModel: MatchListModel
    @ObservedObject private var session = PlayerSession.shared
    @ObservedObject private var danmaku = DesktopDanmaku.shared
    @StateObject private var feed = CommentFeedModel()
    @State private var channels: [MatchSource]?
    @State private var scene: UIWindowScene?
    @AppStorage(DesktopDanmaku.sizeKey) private var size = 24.0
    @AppStorage(DesktopDanmaku.opacityKey) private var opacity = 0.9

    private var match: LiveMatch? {
        guard let matchID else { return nil }
        if let current = listModel.matches.first(where: { $0.id == matchID }) { return current }
        if let playing = session.model?.match, playing.id == matchID { return playing }
        return nil
    }

    var body: some View {
        DesktopDanmakuCanvas(comments: feed.comments, size: size, opacity: opacity)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .background(WindowProbe { scene in
                guard self.scene !== scene else { return }
                self.scene = scene
                DesktopDanmaku.shared.sceneIDs.insert(scene.session.persistentIdentifier)
                DesktopDanmakuWindow.configure(scene)
                closeIfStale()
            })
            .onChange(of: danmaku.matchID) { _, _ in closeIfStale() }
            .task(id: "channels-\(matchID ?? "")-\(match != nil)") {
                guard let match, channels == nil else { return }
                if let known = CommentsWindow.channels[match.id],
                   TencentSportsClient.candidateMID(match: match, channels: known) != nil {
                    channels = known
                } else if let playing = session.model, playing.match.id == match.id, playing.channels != nil {
                    channels = playing.resolvedChannels
                } else {
                    let loader = MatchPlaybackModel(match: match, preferences: listModel.preferences)
                    await loader.loadChannels()
                    guard !Task.isCancelled else { return }
                    channels = loader.resolvedChannels
                    CommentsWindow.channels[match.id] = loader.resolvedChannels
                }
            }
            // Keeps polling while another app is in front: that is the point.
            .task(id: "\(matchID ?? "")-\(match != nil)-\(channels?.count ?? -1)") {
                guard let match, let channels else { return }
                await feed.run(match: match, channels: channels)
            }
    }

    /// A window restored at launch, or one for a match no longer chosen, goes.
    private func closeIfStale() {
        // The value can arrive a moment after the window: wait for it.
        guard let scene, danmaku.matchID == nil || (matchID != nil && danmaku.matchID != matchID) else { return }
        DesktopDanmaku.shared.sceneIDs.remove(scene.session.persistentIdentifier)
        UIApplication.shared.requestSceneSessionDestruction(scene.session, options: nil)
    }
}

/// The AppKit side, through public AppKit names only: borderless, clear,
/// click-through, above other apps (and full-screen ones) on every desktop,
/// out of the Window menu, ⌘-Tab cycling and Mission Control, sized to the
/// whole screen.
@MainActor
enum DesktopDanmakuWindow {
    static func configure(_ scene: UIWindowScene) {
        scene.sizeRestrictions?.minimumSize = CGSize(width: 200, height: 200)
        scene.sizeRestrictions?.maximumSize = CGSize(width: 20000, height: 20000)
        scene.titlebar?.titleVisibility = .hidden
        scene.titlebar?.toolbar = nil
        clear(scene)
        let token = "danmaku-" + UUID().uuidString
        scene.title = token
        Task { @MainActor in
            for _ in 0..<30 {
                if let window = appKitWindows().first(where: { ($0.value(forKey: "title") as? String) == token }) {
                    apply(window)
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            scene.title = ""
            clear(scene)
        }
    }

    private static func clear(_ scene: UIWindowScene) {
        for window in scene.windows {
            window.backgroundColor = .clear
            window.isOpaque = false
            window.rootViewController?.view.backgroundColor = .clear
            window.rootViewController?.view.isOpaque = false
        }
    }

    private static func apply(_ window: NSObject) {
        // NSWindowStyleMaskBorderless = 0: no title bar, no frame.
        window.setValue(0, forKey: "styleMask")
        window.setValue(false, forKey: "opaque")
        if let color = (NSClassFromString("NSColor") as? NSObject.Type)?.value(forKey: "clearColor") {
            window.setValue(color, forKey: "backgroundColor")
        }
        window.setValue(false, forKey: "hasShadow")
        window.setValue(true, forKey: "ignoresMouseEvents")
        window.setValue(true, forKey: "excludedFromWindowsMenu")
        // NSStatusWindowLevel = 25: over normal and floating windows.
        window.setValue(25, forKey: "level")
        // canJoinAllSpaces | stationary | ignoresCycle | fullScreenAuxiliary.
        window.setValue(1 << 0 | 1 << 4 | 1 << 6 | 1 << 8, forKey: "collectionBehavior")
        if let screen = window.value(forKey: "screen") as? NSObject,
           let frame = (screen.value(forKey: "frame") as? NSValue)?.cgRectValue {
            setFrame(window, frame)
        }
    }

    private static func setFrame(_ window: NSObject, _ frame: CGRect) {
        let selector = NSSelectorFromString("setFrame:display:")
        guard let method = class_getInstanceMethod(type(of: window), selector) else { return }
        typealias SetFrame = @convention(c) (AnyObject, Selector, CGRect, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: SetFrame.self)(window, selector, frame, true)
    }

    private static func appKitWindows() -> [NSObject] {
        guard let type = NSClassFromString("NSApplication") as? NSObject.Type,
              let app = type.value(forKey: "sharedApplication") as? NSObject else { return [] }
        return app.value(forKey: "windows") as? [NSObject] ?? []
    }
}

private struct DesktopDanmakuCanvas: UIViewRepresentable {
    let comments: [SportsComment]
    let size: Double
    let opacity: Double
    func makeUIView(context: Context) -> DesktopDanmakuView { DesktopDanmakuView() }
    func updateUIView(_ view: DesktopDanmakuView, context: Context) {
        view.fontSize = size
        view.alpha = opacity
        view.update(comments: comments)
    }
    static func dismantleUIView(_ view: DesktopDanmakuView, coordinator: ()) { view.stop() }
}

/// Lanes across the upper part of the screen; each comment takes the first
/// lane free of the one before it and crosses at a steady speed, so a busy
/// moment fills several lanes and a quiet one leaves the screen alone.
private final class DesktopDanmakuView: UIView {
    var fontSize = 24.0
    private var queue: [SportsComment] = []
    private var seen: Set<String> = []
    private var laneFree: [Date] = []
    private var timer: Timer?
    private var primed = false
    private static let speed: CGFloat = 170   // points per second

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    deinit { timer?.invalidate() }

    func update(comments: [SportsComment]) {
        let fresh = comments.filter { !seen.contains($0.id) }
        fresh.forEach { seen.insert($0.id) }
        // The first batch is the backlog: fly only its last few.
        queue.append(contentsOf: primed ? fresh : Array(fresh.suffix(6)))
        if !comments.isEmpty { primed = true }
        queue = Array(queue.suffix(40))
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in self?.emit() }
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil; queue = []
        subviews.forEach { $0.layer.removeAllAnimations(); $0.removeFromSuperview() }
    }

    /// White text with a dark edge that reads on any desktop. The edge is drawn
    /// first and the fill over it: the system font builds a glyph from
    /// overlapping strokes, and an edge drawn on top (a negative
    /// `strokeWidth`) outlines every one of them inside the character.
    static func outlined(_ text: String, size: Double) -> UIImage {
        let font = UIFont.systemFont(ofSize: size, weight: .semibold)
        let edge = NSAttributedString(string: text, attributes: [
            .font: font, .strokeWidth: 14, .strokeColor: UIColor.black.withAlphaComponent(0.8)])
        let fill = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.white])
        let bounds = fill.size()
        let margin = ceil(size * 0.2)
        let canvas = CGSize(width: ceil(bounds.width) + margin * 2, height: ceil(bounds.height) + margin * 2)
        return UIGraphicsImageRenderer(size: canvas).image { context in
            context.cgContext.setLineJoin(.round)
            let origin = CGPoint(x: margin, y: margin)
            edge.draw(at: origin)
            fill.draw(at: origin)
        }
    }

    private func emit() {
        guard window != nil, bounds.width > 200 else { return }
        queue.removeAll { Date().timeIntervalSince($0.postedAt) > 180 }
        guard let comment = queue.first else { return }
        let lineHeight = fontSize * 1.7
        let laneCount = max(3, Int(bounds.height * 0.45 / lineHeight))
        if laneFree.count != laneCount { laneFree = Array(repeating: .distantPast, count: laneCount) }
        let now = Date()
        guard let lane = laneFree.firstIndex(where: { $0 <= now }) else { return }
        queue.removeFirst()

        let label = UIImageView(image: Self.outlined(comment.text, size: fontSize))
        let top = max(40, bounds.height * 0.06)
        label.frame.origin = CGPoint(x: bounds.width, y: top + CGFloat(lane) * lineHeight)
        addSubview(label)
        let distance = bounds.width + label.bounds.width
        // The lane is free once this comment's tail is well clear of the edge.
        laneFree[lane] = now.addingTimeInterval(Double((label.bounds.width + fontSize * 3) / Self.speed))
        UIView.animate(withDuration: Double(distance / Self.speed), delay: 0, options: [.curveLinear]) {
            label.frame.origin.x = -label.bounds.width
        } completion: { _ in label.removeFromSuperview() }
    }
}

/// Player toolbar chip: comments fly across the whole desktop, over other apps.
struct DesktopDanmakuButton: View {
    let match: LiveMatch
    let channels: [MatchSource]
    @ObservedObject private var danmaku = DesktopDanmaku.shared

    var body: some View {
        let on = danmaku.isOn(match)
        Button {
            CommentsWindow.channels[match.id] = channels
            danmaku.toggle(match)
        } label: {
            Label(on ? "关闭桌面弹幕" : "桌面弹幕", systemImage: on ? "captions.bubble.fill" : "captions.bubble")
                .font(.footnote.weight(.semibold))
                .padding(8)
                .playerChip(highlighted: on)
        }
        .accessibilityLabel(on ? "关闭桌面弹幕" : "桌面弹幕")
        .help(on ? "关闭桌面弹幕 ⇧⌘D" : "桌面弹幕：评论在整个屏幕上飘，写代码时也能看 ⇧⌘D")
    }
}
#endif
