import AVFoundation
import SwiftUI

@main
struct JRKANiOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = MatchListModel()
    @StateObject private var account = AccountSession.launchDefault()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Without the playback category the ring/silent switch mutes the
        // stream and audio stops when the phone locks.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        Self.applyScoreboardChrome()
    }

    /// Large titles in the heading face and cream text on every bar; the
    /// titles are fixed strings, which is all the subset heading face covers.
    private static func applyScoreboardChrome() {
        let cream = UIColor(Palette.primaryText)
        let navigation = UINavigationBar.appearance()
        var large: [NSAttributedString.Key: Any] = [.foregroundColor: cream]
        if let heading = UIFont(name: "LeeguooHeading-Black", size: 32) {
            large[.font] = UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: heading)
        }
        navigation.largeTitleTextAttributes = large
        navigation.titleTextAttributes = [.foregroundColor: cream]
    }

    var body: some Scene {
        #if targetEnvironment(macCatalyst)
        mainWindow
            .commands {
                PictureCommands()
                // One main window only: a second one would share the single player.
                CommandGroup(replacing: .newItem) {}
            }

        WindowGroup("评论", id: CommentsWindow.sceneID, for: String.self) { $matchID in
            CommentsWindowScreen(matchID: matchID)
                .onAppear { PrivacyGuard.shared.refreshWindows() }
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(Palette.accent)
        }

        WindowGroup("数据", id: StatisticsWindow.sceneID, for: String.self) { $matchID in
            StatisticsWindowScreen(matchID: matchID)
                .onAppear { PrivacyGuard.shared.refreshWindows() }
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(Palette.accent)
        }

        WindowGroup("记录", id: PrivacyReview.sceneID, for: String.self) { _ in
            PrivacyReviewScreen()
                .onAppear { PrivacyGuard.shared.refreshWindows() }
                .preferredColorScheme(.dark)
                .tint(Palette.accent)
        }

        WindowGroup("", id: DesktopDanmaku.sceneID, for: String.self) { $matchID in
            DesktopDanmakuScreen(matchID: matchID)
                .environmentObject(model)
        }
        #else
        mainWindow
        #endif
    }

    private var mainWindow: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                if DebugRoute.raw == "account" {
                    NavigationStack { AccountScreen() }
                } else if DebugRoute.raw == "settings" {
                    NavigationStack { SettingsScreen() }
                } else if DebugRoute.raw?.hasPrefix("recordings") == true {
                    NavigationStack { RecordingsScreen() }
                } else {
                    RootScreen()
                }
                #else
                RootScreen()
                #endif
            }
                .environmentObject(model)
                .environmentObject(model.preferences)
                .environmentObject(account)
                .preferredColorScheme(.dark)
                .tint(Palette.accent)
                #if targetEnvironment(macCatalyst)
                .modifier(PrivacyIntroduction())
                // No app name across the top of the window on a work screen.
                .background(WindowProbe {
                    guard MainWindow.keep($0) else { return }
                    $0.titlebar?.titleVisibility = .hidden
                    PrivacyGuard.shared.refreshWindows()
                })
                #endif
                .task { await account.refreshIfStale() }
                .task { await AppConfigStore.shared.refreshIfStale() }
                // Loads the recordings and finishes any MP4 export cut short last time.
                .task { _ = RecordingCenter.shared }
                // Replay downloads carry on (and their offline copies play) from launch.
                .task { _ = ReplayDownloadCenter.shared }
                // @Published fires before the new value lands; read it on the next turn.
                .onReceive(account.$stored) { _ in
                    Task { @MainActor in AppConfigStore.shared.isMember = account.isMember }
                }
                .task {
                    model.startAutoRefresh()
                    await model.loadIfNeeded()
                }
                .onChange(of: scenePhase) { _, phase in
                    // Cover the app before the app switcher snapshots it.
                    if phase == .inactive { Disguise.shared.appWillResignActive() }
                    if phase == .active { Disguise.shared.appDidBecomeActive() }
                    if phase == .active {
                        RecordingCenter.shared.appWillEnterForeground()
                        model.startAutoRefresh()
                        Task { await model.refreshIfStale() }
                        Task { await account.refreshIfStale() }
                        Task { await AppConfigStore.shared.refreshIfStale() }
                    } else if phase == .background {
                        RecordingCenter.shared.appDidEnterBackground()
                        model.stopAutoRefresh()
                    }
                }
        }
    }
}

#if targetEnvironment(macCatalyst)
/// The 画面 menu in the Mac menu bar. Its shortcuts work whenever the app is
/// in front, including while the player has the keyboard; ⌘H still hides the
/// whole app and the stream keeps playing.
private struct PictureCommands: Commands {
    @ObservedObject private var privacy = PrivacyGuard.shared
    @ObservedObject private var review = PrivacyReview.shared
    @Environment(\.openWindow) private var openWindow
    @AppStorage(TerminalLook.key) private var terminalLook = true
    @ObservedObject private var danmaku = DesktopDanmaku.shared
    @ObservedObject private var session = PlayerSession.shared
    var body: some Commands {
        CommandMenu("画面") {
            Toggle("终端外观", isOn: $terminalLook)
                .keyboardShortcut("t", modifiers: [.command, .shift])
            Divider()
            Button(danmaku.matchID == nil ? "桌面弹幕（正在播的比赛）" : "关闭桌面弹幕") {
                if danmaku.matchID != nil { danmaku.stop() } else if let match = danmaku.menuMatch { danmaku.toggle(match) }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(danmaku.matchID == nil && danmaku.menuMatch == nil)
            Button("桌面弹幕 字大一点") { DesktopDanmaku.adjustSize(by: 2) }
                .disabled(danmaku.matchID == nil)
            Button("桌面弹幕 字小一点") { DesktopDanmaku.adjustSize(by: -2) }
                .disabled(danmaku.matchID == nil)
            Divider()
            Toggle("摄像头防窥", isOn: privacy.binding)
            Toggle("仅本人可见", isOn: privacy.ownerBinding)
            Button(privacy.hasTemplate ? "重新录入面容" : "录入面容并开启") { privacy.beginEnrollment() }
            if privacy.passing {
                Button("取消放行，重新警惕所有人") { privacy.stopLettingThrough() }
            } else {
                Button("放行旁边这位（他转头看过来还会遮）") { privacy.letThrough() }
                    .disabled(!privacy.canPass)
            }
            if let issue = privacy.issue { Text(issue) }
            if privacy.enabled && [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .video)) {
                Text("请在系统设置中允许摄像头访问后重新开启")
            }
            Toggle("记录防窥误判画面（只存本机）", isOn: Binding(get: { review.enabled }, set: { review.setEnabled($0) }))
            Button("刚才没遮住，记下来") { review.markMissed() }
                .disabled(!privacy.enabled || !review.enabled)
            Button("查看防窥记录") { openWindow(id: PrivacyReview.sceneID, value: "review") }
            Divider()
            Button("画面调暗") { PlayerSession.shared.adjustDimming(by: 0.1) }
                .keyboardShortcut("[", modifiers: .command)
            Button("画面调亮") { PlayerSession.shared.adjustDimming(by: -0.1) }
                .keyboardShortcut("]", modifiers: .command)
            Button("恢复原亮度") {
                PlayerSession.shared.isCovered = false
                PlayerSession.shared.dimming = 0
            }
            Button("代码伪装 开 / 关") {
                let session = PlayerSession.shared
                session.setCodeVeil(on: session.codeVeil == 0)
            }
            .keyboardShortcut("'", modifiers: .command)
            Divider()
            Button("字号放大") { TerminalStyle.adjustSize(by: 1); TerminalLook.adjustSize(by: 1) }
                .keyboardShortcut("=", modifiers: .command)
            Button("字号缩小") { TerminalStyle.adjustSize(by: -1); TerminalLook.adjustSize(by: -1) }
                .keyboardShortcut("-", modifiers: .command)
            Divider()
            Button("遮住 / 显示画面（声音继续）") { PlayerSession.shared.isCovered.toggle() }
                .keyboardShortcut("\\", modifiers: .command)
        }
    }
}
#endif

#if targetEnvironment(macCatalyst)
/// The system can restore several main windows after a forced quit. They share
/// the one player and each closes the other's stream, so only the first stays.
@MainActor
enum MainWindow {
    private static weak var scene: UIWindowScene?

    static func keep(_ candidate: UIWindowScene) -> Bool {
        if let scene, scene !== candidate, scene.activationState != .unattached {
            UIApplication.shared.requestSceneSessionDestruction(candidate.session, options: nil)
            return false
        }
        scene = candidate
        return true
    }
}
#endif
