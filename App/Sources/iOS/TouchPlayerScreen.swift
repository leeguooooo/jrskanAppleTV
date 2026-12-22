import AVFoundation
import AVKit
import SwiftUI

/// Full-screen player for the phone. `AVPlayerViewController` supplies the
/// native controls, close button, Picture in Picture and AirPlay; a small
/// overlay at the top centre adds what the iOS controller has no slot for:
/// channel switching and an aspect-fill toggle. The overlay stays clear of
/// the controller's own corners (close top-left, PiP and AirPlay top-right).
///
/// The screen only shows the stream; `PlayerSession` owns it, so closing the
/// screen during Picture in Picture keeps the floating window playing.
///
/// On a phone-shaped screen the player follows the phone. Upright, the
/// picture is pinned to the top with the score and match statistics under
/// it; sideways (or after the full-screen button) the picture fills the
/// screen, and 数据 shrinks it to the left with the statistics beside it.
/// Either way the stream keeps playing.
/// The open iPhone Duo is left in whatever shape the viewer holds it.
struct TouchPlayerScreen: View {
    @ObservedObject var session: PlayerSession
    @ObservedObject var model: MatchPlaybackModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @EnvironmentObject private var listModel: MatchListModel
    @State private var showsStatistics = false
    /// Replays hide the statistics (and so the final score) until asked.
    @State private var revealsReplayStatistics = false
    @State private var visibleNotice: String?
    /// The button row over the picture comes and goes with AVKit's own
    /// controls: a tap on the picture toggles it, and it fades after a while.
    @State private var controlsVisible = true
    @State private var controlsTouch = 0
    /// Mac: the pointer is over the button row, so it must not fade away.
    @State private var controlsHovered = false
    /// 更多 is open: the row (its anchor) stays until it closes.
    @State private var moreOpen = false
    @State private var cameraOnLeft = false
    /// The stage is taller than wide.
    @State private var isTall = false
    @AppStorage(PlayerStatusCorner.key) private var showsClock = true
    @ObservedObject private var recordings = RecordingCenter.shared
    #if targetEnvironment(macCatalyst)
    @Environment(\.openWindow) private var openWindow
    #endif
    var body: some View {
        stage
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { isTall = proxy.size.height > proxy.size.width }
                .onChange(of: proxy.size) { _, size in isTall = size.height > size.width }
        })
        .task(id: model.notice) {
            visibleNotice = model.notice
            guard visibleNotice != nil else { return }
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            visibleNotice = nil
        }
        .statusBarHidden(!isUpright)
        .persistentSystemOverlays(.hidden)
        .task(id: controlsTouch) {
            guard controlsVisible else { return }
            #if targetEnvironment(macCatalyst)
            // The pointer brings the row up; resting for a few seconds hides
            // it, never while it is over the row (or a menu opened from it).
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, !controlsHovered, !moreOpen else { return }
            #else
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            // AVKit keeps its controls up while paused.
            while !Task.isCancelled, session.isPaused { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            guard !Task.isCancelled, !moreOpen else { return }
            #endif
            withAnimation(.easeOut(duration: 0.25)) { controlsVisible = false }
        }
        #if targetEnvironment(macCatalyst)
        .background(WindowProbe { session.mainWindow.attach($0, title: "") })
        #endif
        .onAppear {
            session.screenDidAppear()
            Orientation.enterPlayer()
        }
        .onChange(of: horizontalSizeClass) { _, _ in Orientation.fitPlayer() }
        .onChange(of: showsStatistics) { _, _ in cameraOnLeft = Self.isCameraOnLeft }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            findCamera()
        }
        // Closing 更多 starts the fade timer again.
        .onChange(of: moreOpen) { _, open in if !open { controlsTouch += 1 } }
        .onChange(of: verticalSizeClass) { _, _ in
            Orientation.fitPlayer()
            findCamera()
        }
        // A new layout brings the row back for a moment, the way a tap does.
        .onChange(of: isUpright) { _, upright in
            controlsVisible = true
            controlsTouch += 1
            // The upright box has no 铺满 button to undo a crop with.
            if upright { session.fillsScreen = false }
        }
        #if DEBUG
        // `-close-player <seconds>` closes the player on its own, to check the
        // screen it returns to without synthesising a tap.
        .task {
            let args = CommandLine.arguments
            // `-disguise <seconds>` turns the disguise on that long after playing starts.
            if let index = args.firstIndex(of: "-disguise"), index + 1 < args.count,
               let seconds = Double(args[index + 1]) {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                Disguise.shared.set(true)
            }
            #if targetEnvironment(macCatalyst)
            // `-comments-window` opens the comments window once playing (Mac).
            // `-player-pin` floats the main window, to check 置顶 without a click.
            if args.contains("-player-pin") {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                session.pinsWindow = session.mainWindow.setFloating(true)
            }
            if args.contains("-comments-window") {
                CommentsWindow.channels[model.match.id] = model.resolvedChannels
                openWindow(id: CommentsWindow.sceneID, value: model.match.id)
            }
            #endif
            // `-player-fullscreen` / `-stats-panel` reach the landscape layouts without rotating by hand.
            // Both wait a few seconds so the turn happens mid-stream, like a real one.
            if args.contains("-player-fullscreen") || args.contains("-stats-panel") {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if args.contains("-player-fullscreen") { Orientation.enterFullScreen() }
                if args.contains("-stats-panel") {
                    #if targetEnvironment(macCatalyst)
                    StatisticsWindow.open(model, with: openWindow)
                    #else
                    showsStatistics = true
                    #endif
                }
            }
            guard let index = args.firstIndex(of: "-close-player"), index + 1 < args.count,
                  let seconds = Double(args[index + 1]) else { return }
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            session.isPresented = false
        }
        #endif
        .onDisappear {
            Orientation.restoreDefault()
            session.screenDidDisappear()
        }
    }

    /// Normally the screen follows the phone (see `floatingStage`). On a
    /// half-folded iPhone Duo the overlay arrangement puts the picture on one
    /// half and the controls on the other, clear of the fold, and that half
    /// has room for the match statistics as well.
    /// Mac Catalyst has no fold and no ArrangementView.
    @ViewBuilder
    private var stage: some View {
        #if targetEnvironment(macCatalyst)
        floatingStage
        #else
        if #available(iOS 27.1, *) {
            GeometryReader { proxy in
                if proxy.reservedRegions(kind: .division).contains(where: \.isActive) {
                    ArrangementView {
                        controls(showsStatistics: true)
                    } secondary: {
                        picture
                    }
                    .arrangementViewStyle(.overlay)
                    .background(Color.black.ignoresSafeArea())
                } else {
                    floatingStage
                }
            }
        } else {
            floatingStage
        }
        #endif
    }

    /// Sideways, iOS keeps the camera's margin clear on both sides. With the
    /// camera on the left the panel can have the empty strip on the right.
    private var usesTrailingInset: Bool { isPhoneSideways && showsStatistics && cameraOnLeft }

    /// The interface finishes turning a moment after either sign of it.
    private func findCamera() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { cameraOnLeft = Self.isCameraOnLeft }
    }

    private static var isCameraOnLeft: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.interfaceOrientation == .landscapeRight
    }

    /// A phone on its side: compact tall.
    private var isPhoneSideways: Bool { verticalSizeClass == .compact }

    /// A phone or an iPad held upright: the picture on top, statistics under
    /// it. A panel beside the picture there leaves neither enough width.
    private var isUpright: Bool {
        #if targetEnvironment(macCatalyst)
        return horizontalSizeClass == .compact && verticalSizeClass == .regular
        #else
        return verticalSizeClass == .regular && (horizontalSizeClass == .compact || isTall)
        #endif
    }

    @ViewBuilder
    private var floatingStage: some View {
        if isUpright {
            uprightStage
        } else {
            // One tree with or without the panel: two branches would rebuild
            // the picture and its danmaku every time 数据 is opened or closed.
            HStack(spacing: 0) {
                ZStack(alignment: .top) {
                    picture
                    controls(showsStatistics: false)
                }
                if showsStatistics {
                    statisticsPanel
                        .frame(width: isPhoneSideways ? 340 : horizontalSizeClass == .regular ? 420 : 360)
                        .transition(.move(edge: .trailing))
                }
            }
            .background((showsStatistics ? Palette.backgroundBottom : Color.black).ignoresSafeArea())
            .ignoresSafeArea(.container, edges: usesTrailingInset ? .trailing : [])
        }
    }

    /// Statistics beside the picture; the picture keeps playing, smaller.
    private var statisticsPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                SportsScoreLine(model: model.insights)
                Button { withAnimation(.snappy) { showsStatistics = false } } label: {
                    Image(systemName: "xmark").font(.footnote.weight(.bold))
                        .foregroundStyle(Palette.primaryText)
                        .frame(width: 32, height: 32)
                        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起数据")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            ScrollView {
                SportsStatsContent(model: model.insights, showsScoreboard: false)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
        }
        // The rounded corner of a sideways phone.
        .padding(.trailing, usesTrailingInset ? 10 : 0)
        .background(TouchBackground())
        .overlay(alignment: .leading) { Rectangle().fill(Palette.hairline).frame(width: 1) }
    }

    /// Upright phone: picture pinned on top, score strip, statistics below.
    private var uprightStage: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                Color.black
                PlayerContainer(controller: session.controller, onTap: togglePictureControls)
                SportsDanmakuOverlay(model: model.insights)
                    .opacity(session.pictureVisibility)
                codeVeil
                #if !targetEnvironment(macCatalyst)
                PictureLevelIndicator().padding(.top, 44)
                #endif
                controls(showsStatistics: false)
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            scoreStrip
            ScrollView {
                if model.isReplay && !revealsReplayStatistics {
                    replayStatisticsGate.padding(16)
                } else {
                    SportsStatsContent(model: model.insights, showsScoreboard: false, compactWhenEmpty: true)
                        .padding(16)
                }
            }
            .scrollIndicators(.hidden)
        }
        .background(TouchBackground())
    }

    /// The statistics give the result away, so a replay asks first.
    @ViewBuilder
    private var replayStatisticsGate: some View {
        VStack(spacing: 12) {
            if model.replay?.fixture == nil {
                Text("这场录像没有对上比赛数据（目前只有 NBA 能按日期找到）。")
                    .font(.footnote).foregroundStyle(Palette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("比赛数据里有终场比分，看完再打开不剧透。")
                    .font(.footnote).foregroundStyle(Palette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { withAnimation(.snappy) { revealsReplayStatistics = true } } label: {
                    Label("显示比赛数据", systemImage: "chart.bar.xaxis").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var currentMatch: LiveMatch {
        listModel.matches.first { $0.id == model.match.id } ?? model.match
    }

    private var scoreStrip: some View {
        ScoreStrip(session: session, insights: model.insights, match: currentMatch, isReplay: model.isReplay)
    }

    private var picture: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PlayerContainer(controller: session.controller, onTap: togglePictureControls)
                .ignoresSafeArea(edges: showsStatistics ? [.vertical, .leading] : .all)
                #if targetEnvironment(macCatalyst)
                .onContinuousHover { phase in
                    if case .active = phase { showControls() }
                }
                #endif
            SportsDanmakuOverlay(model: model.insights)
                .opacity(session.pictureVisibility)
                .ignoresSafeArea()
            codeVeil
            #if !targetEnvironment(macCatalyst)
            PictureLevelIndicator()
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 58)
            // Sideways the system status bar is gone; keep the time and the
            // battery in a quiet corner so a long game does not hide them.
            if !isUpright && showsClock && !session.isCovered {
                PlayerStatusCorner(emphasized: controlsVisible)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.top, 6)
                    .padding(.trailing, 14)
                    .allowsHitTesting(false)
            }
            #endif
        }
    }

    @ViewBuilder
    private var codeVeil: some View {
        if session.codeVeil > 0 && !session.isCovered {
            CodeVeil(strength: session.codeVeil).transition(.opacity)
        }
    }

    private func showControls() {
        if !controlsVisible { withAnimation(.easeOut(duration: 0.15)) { controlsVisible = true } }
        controlsTouch += 1
    }

    #if targetEnvironment(macCatalyst)
    private func togglePictureControls(_ spot: PictureTap) {
        withAnimation(.easeOut(duration: 0.2)) { controlsVisible.toggle() }
        controlsTouch += 1
    }
    #else
    /// Keeps the row in step with AVKit's controls, which take the same tap.
    private func togglePictureControls(_ spot: PictureTap) {
        if controlsVisible {
            // The middle holds AVKit's play and skip buttons: using them
            // leaves its controls up, so leave the row up as well.
            if spot == .elsewhere { withAnimation(.easeOut(duration: 0.2)) { controlsVisible = false } }
        } else {
            withAnimation(.easeOut(duration: 0.2)) { controlsVisible = true }
            // AVKit's play button answers in the middle even while hidden, so
            // a tap to see the controls would stop the match.
            if spot == .playButton { session.ignorePauseFromTap() }
        }
        controlsTouch += 1
    }
    #endif

    /// Only the controls themselves take touches; the empty space around them
    /// passes through to the player's own controls.
    private func controls(showsStatistics: Bool) -> some View {
        VStack(spacing: 8) {
            if controlsVisible {
                overlay
                    .transition(.opacity)
                    // Using a control keeps the row up.
                    .simultaneousGesture(TapGesture().onEnded { controlsTouch += 1 })
            }
            if let notice = visibleNotice {
                Text(notice).font(.caption).foregroundStyle(Palette.primaryText)
                    .padding(8).playerChip()
            }
            if session.isCovered {
                Button { session.isCovered = false } label: {
                    Label("画面已遮住，点这里显示", systemImage: "eye.slash")
                        .font(.footnote.weight(.semibold)).foregroundStyle(Palette.primaryText)
                        .padding(8).playerChip()
                }
            }
            if session.isConnecting && model.resolvingIndex == nil {
                Label("正在缓冲…", systemImage: "arrow.down.circle")
                    .font(.footnote).foregroundStyle(Palette.primaryText)
                    .padding(8).playerChip()
            }
            if model.resolvingIndex != nil {
                Label("正在恢复播放…", systemImage: "arrow.clockwise")
                    .font(.footnote).foregroundStyle(Palette.primaryText)
                    .padding(8).playerChip()
            }
            if showsStatistics {
                ScrollView {
                    SportsStatsContent(model: model.insights)
                        .padding(16)
                        .frame(maxWidth: 720)
                        .frame(maxWidth: .infinity)
                }
                .scrollIndicators(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// The full row when it fits; on a narrow screen (an upright phone) an
    /// idle 录像 moves into 更多 so nothing is pushed off screen.
    private var overlay: some View {
        ViewThatFits(in: .horizontal) {
            overlayRow(compact: false)
            overlayRow(compact: true)
            overlayRow(compact: true).labelStyle(.iconOnly)
            // Beside the open 数据 panel even that can be too wide. A row wider
            // than the picture would push the whole layout out of the window.
            ScrollView(.horizontal) { overlayRow(compact: true).labelStyle(.iconOnly) }
                .scrollIndicators(.hidden)
                .fixedSize(horizontal: false, vertical: true)
        }
        .labelStyle(.titleAndIcon)
        .foregroundStyle(Palette.primaryText)
        #if targetEnvironment(macCatalyst)
        // Below AVKit's own top bar (close, picture in picture, volume).
        .padding(.top, 56)
        .onHover { controlsHovered = $0; if $0 { showControls() } }
        #else
        // AVKit keeps close and AirPlay in the top left corner and mute in the
        // right: stay between them, or under them beside the statistics.
        .padding(.horizontal, isPhoneSideways && !self.showsStatistics ? 104 : 0)
        .padding(.top, isPhoneSideways && self.showsStatistics ? 60 : 10)
        #endif
    }

    private func overlayRow(compact: Bool) -> some View {
        HStack(spacing: 8) {
            if !isUpright {
                // Upright, 关闭 sits in the score strip under the picture.
                // Full screen on a phone goes back to the upright player first.
                Button {
                    if isPhoneSideways {
                        withAnimation(.snappy) { showsStatistics = false }
                        Orientation.leaveFullScreen()
                    } else {
                        session.isPresented = false
                    }
                } label: {
                    Image(systemName: isPhoneSideways ? "chevron.left" : "xmark").font(.footnote.weight(.bold))
                        .padding(8)
                        .playerChip()
                }
                .accessibilityLabel(isPhoneSideways ? "返回竖屏" : "关闭播放器")
                .help("关闭播放器")
            }
            if !model.resolvedChannels.isEmpty {
                ChannelMenu(model: model)
            }
            if !model.isReplay {
                DanmakuChip(insights: model.insights)
            }
            // The everyday controls stay out, each with a word; the rest is in 更多.
            if !isUpright {
                #if targetEnvironment(macCatalyst)
                Button { StatisticsWindow.open(model, with: openWindow) } label: {
                    Label("数据", systemImage: "chart.bar.xaxis").textChip()
                }
                .help("在单独的窗口里看比分和技术统计")
                #else
                Button { withAnimation(.snappy) { showsStatistics.toggle() } } label: {
                    Label("数据", systemImage: "chart.bar.xaxis").textChip(on: showsStatistics)
                }
                #endif
                Button { session.fillsScreen.toggle() } label: {
                    Label("铺满", systemImage: "crop").textChip(on: session.fillsScreen)
                }
                .help(session.fillsScreen ? "恢复完整画面" : "铺满窗口，裁掉黑边")
            }
            #if targetEnvironment(macCatalyst)
            Button { session.pinsWindow = session.mainWindow.setFloating(!session.pinsWindow) } label: {
                Label("置顶", systemImage: session.pinsWindow ? "pin.fill" : "pin").textChip(on: session.pinsWindow)
            }
            .help(session.pinsWindow ? "取消置顶" : "窗口盖在其他窗口上面")
            if !model.isReplay && CommentFeedModel.hasComments(model.match) {
                DesktopDanmakuButton(match: model.match, channels: model.resolvedChannels)
            }
            #endif
            if !model.isReplay && (!compact || recordings.recorder(forMatch: model.match.id) != nil) {
                RecordControl(model: model)
            }
            PlayerMoreMenu(session: session, model: model, compact: compact, open: $moreOpen)
        }
        .fixedSize()
    }
}

/// Under the upright picture: the teams and the score. The score is the
/// statistics' own when there is one, so the two never disagree.
private struct ScoreStrip: View {
    let session: PlayerSession
    @ObservedObject var insights: MatchInsightsModel
    let match: LiveMatch
    let isReplay: Bool

    var body: some View {
        let snapshot = isReplay ? nil : insights.snapshot
        let score = snapshot?.score ?? match.scoreText.flatMap { _ -> String? in
            guard let home = match.providerState?.homeScore, let away = match.providerState?.awayScore else { return nil }
            return "\(home) : \(away)"
        }
        let status = MatchSchedule.status(for: match, now: Date())
        return HStack(spacing: 10) {
            Button { session.isPresented = false } label: {
                Image(systemName: "chevron.down").font(.footnote.weight(.bold))
                    .frame(width: 32, height: 32)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
            }
            .accessibilityLabel("关闭播放器")
            TeamCrest(url: match.homeLogoURL, teamName: match.homeTeam, size: 28, framed: false)
            Text(match.homeTeam).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
            Spacer(minLength: 4)
            VStack(spacing: 0) {
                if let score {
                    LEDScore(text: score, size: 32)
                } else {
                    Text("VS").font(BrandFont.score(28)).foregroundStyle(Palette.tertiaryText)
                }
                if case .live(let label) = status {
                    Text(snapshot.flatMap { $0.period.isEmpty ? nil : $0.period } ?? label).font(BrandFont.numeric(11, bold: true, relativeTo: .caption2)).foregroundStyle(Palette.live)
                }
            }
            .fixedSize()
            Spacer(minLength: 4)
            Text(match.awayTeam).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
            TeamCrest(url: match.awayLogoURL, teamName: match.awayTeam, size: 28, framed: false)
            // An iPad turns by hand; only a phone can be turned for the viewer.
            if UIDevice.current.userInterfaceIdiom == .phone {
                Button { Orientation.enterFullScreen() } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.footnote.weight(.bold))
                        .frame(width: 32, height: 32)
                        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
                }
                .accessibilityLabel("横屏全屏")
            }
        }
        .foregroundStyle(Palette.primaryText)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Palette.card)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairline).frame(height: 1) }
    }
}

/// Time and battery over the picture, small and faint; brighter while the
/// controls are up. Phones only: the Mac has its menu bar.
struct PlayerStatusCorner: View {
    static let key = "playerShowsClock"
    var emphasized = false
    @State private var level: Float = -1
    @State private var charging = false

    var body: some View {
        TimelineView(.everyMinute) { context in
            HStack(spacing: 8) {
                Text(context.date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                if level >= 0 {
                    HStack(spacing: 3) {
                        Image(systemName: charging ? "battery.100percent.bolt" : symbol)
                        Text("\(Int((level * 100).rounded()))%")
                    }
                    .foregroundStyle(level <= 0.2 && !charging ? Color(red: 1, green: 0.42, blue: 0.36) : .white)
                }
            }
        }
        .font(.caption.weight(.semibold).monospacedDigit())
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
        .opacity(emphasized ? 0.95 : 0.55)
        .animation(.easeOut(duration: 0.2), value: emphasized)
        .onAppear {
            UIDevice.current.isBatteryMonitoringEnabled = true
            read()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in read() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in read() }
    }

    private var symbol: String {
        switch level {
        case 0.88...: return "battery.100percent"
        case 0.63...: return "battery.75percent"
        case 0.38...: return "battery.50percent"
        case 0.13...: return "battery.25percent"
        default: return "battery.0percent"
        }
    }

    private func read() {
        level = UIDevice.current.batteryLevel
        charging = [.charging, .full].contains(UIDevice.current.batteryState)
    }
}

/// 弹幕 on the picture, with a word so it is not a mystery glyph.
private struct DanmakuChip: View {
    @ObservedObject var insights: MatchInsightsModel

    var body: some View {
        if insights.mid != nil {
            Button { insights.danmakuEnabled.toggle() } label: {
                Label("弹幕", systemImage: insights.danmakuEnabled ? "captions.bubble.fill" : "captions.bubble")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .playerChip(highlighted: insights.danmakuEnabled)
            }
            .foregroundStyle(insights.danmakuEnabled ? Palette.onAccent : Palette.primaryText)
            .accessibilityLabel(insights.danmakuEnabled ? "关闭画面弹幕" : "开启画面弹幕")
            .help(insights.danmakuEnabled ? "关闭画面上的弹幕" : "开启画面上的弹幕")
        }
    }
}

/// Everything that is not used every minute, each with words, not a bare
/// icon nobody can read. A popover rather than a Menu, so brightness is a
/// slider and each switch shows whether it is on.
private struct PlayerMoreMenu: View {
    @ObservedObject var session: PlayerSession
    @ObservedObject var model: MatchPlaybackModel
    /// The row is short of room: 录像 is in the panel instead.
    let compact: Bool
    /// Owned by the screen, which keeps the row up while the panel is open.
    @Binding var open: Bool

    var body: some View {
        Button { open.toggle() } label: {
            Label("更多", systemImage: "ellipsis.circle")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 8)
                .playerChip(highlighted: open)
        }
        .foregroundStyle(open ? Palette.onAccent : Palette.primaryText)
        .accessibilityLabel("更多操作")
        .help("评论小窗、代码伪装、遮住画面")
        .popover(isPresented: $open) {
            PlayerMorePanel(session: session, model: model, compact: compact, close: { open = false })
                .presentationCompactAdaptation(.popover)
                .presentationBackground(Color(hex: 0x1A1714))
        }
    }
}

private struct PlayerMorePanel: View {
    @ObservedObject var session: PlayerSession
    @ObservedObject var model: MatchPlaybackModel
    let compact: Bool
    let close: () -> Void
    @AppStorage(PlayerStatusCorner.key) private var showsClock = true
    @ObservedObject private var center = RecordingCenter.shared
    #if targetEnvironment(macCatalyst)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            #if targetEnvironment(macCatalyst)
            if !model.isReplay && CommentFeedModel.hasComments(model.match) {
                row("评论小窗", detail: "单独一个窗口看评论，可置顶", icon: "text.bubble", on: nil) {
                    CommentsWindow.channels[model.match.id] = model.resolvedChannels
                    openWindow(id: CommentsWindow.sceneID, value: model.match.id)
                    close()
                }
            }
            #endif
            #if targetEnvironment(macCatalyst)
            // Phones set the brightness by sliding on the picture.
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label("画面亮度", systemImage: "sun.max")
                    Text("⌘[ ⌘]").font(.caption).foregroundStyle(Palette.secondaryText)
                    Spacer()
                    Text("\(Int(((1 - session.dimming) * 100).rounded()))%").monospacedDigit()
                        .foregroundStyle(Palette.secondaryText)
                }
                Slider(value: Binding(get: { 1 - session.dimming },
                                      set: { session.isCovered = false; session.dimming = 1 - $0 }),
                       in: (1 - PlayerSession.maxDimming)...1)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            #endif
            row("代码伪装", detail: "画面上滚动改代码的 diff", icon: "chevron.left.forwardslash.chevron.right",
                on: session.codeVeil > 0) {
                session.setCodeVeil(on: session.codeVeil == 0)
            }
            if session.codeVeil > 0 {
                HStack {
                    Text("浓度").foregroundStyle(Palette.secondaryText)
                    Slider(value: $session.codeVeil, in: PlayerSession.codeVeilRange)
                    Text("\(Int((session.codeVeil * 100).rounded()))%").monospacedDigit()
                        .foregroundStyle(Palette.secondaryText)
                }
                .padding(.leading, 40).padding(.trailing, 10)
            }
            row("遮住画面", detail: "声音继续", icon: "eye.slash", on: session.isCovered) {
                session.isCovered.toggle()
            }
            #if !targetEnvironment(macCatalyst)
            row("角落显示时间和电量", detail: "横屏看球时右上角淡淡显示", icon: "clock", on: showsClock) {
                showsClock.toggle()
            }
            row("一键伪装成终端", detail: nil, icon: "terminal", on: nil) {
                close()
                Disguise.shared.set(true)
            }
            #endif
            if compact && !model.isReplay && center.recorder(forMatch: model.match.id) == nil {
                divider
                row("录像", detail: "边看边录，录完在「录像」里", icon: "record.circle", on: nil) {
                    guard let playback = model.playback else { return }
                    center.start(match: model.match, sources: model.resolvedChannels,
                                 index: playback.index, streamURL: playback.url)
                    close()
                }
                .disabled(model.playback == nil)
            }
            if model.isReplay {
                if let video = model.currentReplay {
                    divider
                    ShareLink(item: video.shareURL, subject: Text(video.displayTitle),
                              message: Text("\(video.displayTitle) 回放")) {
                        Label("分享这段回放", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                    }
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(Palette.primaryText)
        .padding(8)
        .frame(width: 320)
    }

    private var divider: some View {
        Rectangle().fill(Palette.hairline).frame(height: 1).padding(.vertical, 4)
    }

    /// One line: icon, name, a short note, and 开/关 for the toggles.
    private func row(_ title: String, detail: String?, icon: String, on: Bool?,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 20)
                    .foregroundStyle(on == true ? Palette.accent : Palette.secondaryText)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(Palette.secondaryText)
                    }
                }
                Spacer(minLength: 8)
                if let on {
                    Text(on ? "开" : "关")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(on ? Palette.onAccent : Palette.secondaryText)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(on ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(Color.clear), in: Capsule())
                        .overlay(Capsule().strokeBorder(on ? Color.clear : Palette.secondaryText.opacity(0.5), lineWidth: 1))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Hosts the session's long-lived controller. SwiftUI may tear this wrapper
/// down and rebuild it; the controller, and any Picture in Picture it owns,
/// stays with the session.
///
/// Turning the phone moves the picture into a different layout, so a new
/// container appears while the old one is still being torn down. Each
/// container therefore wraps the controller instead of being it: the newest
/// one adopts it, and an old one only lets go if it still holds it.
private struct PlayerContainer: UIViewControllerRepresentable {
    let controller: AVPlayerViewController
    /// A tap on the picture, which also toggles AVKit's own controls.
    var onTap: (PictureTap) -> Void = { _ in }

    func makeUIViewController(context: Context) -> PlayerHost { PlayerHost(player: controller) }
    func updateUIViewController(_ host: PlayerHost, context: Context) {
        host.onTap = onTap
        host.adoptAfterUpdate()
    }
    static func dismantleUIViewController(_ host: PlayerHost, coordinator: ()) { host.release() }
}

/// Which of AVKit's controls, shown or not, a tap on the picture landed on.
private enum PictureTap { case playButton, skipButtons, elsewhere }

private final class PlayerHost: UIViewController, UIGestureRecognizerDelegate {
    let player: AVPlayerViewController
    var onTap: (PictureTap) -> Void = { _ in }
    /// Torn down: must not take the player back from its successor.
    private var isReleased = false

    init(player: AVPlayerViewController) {
        self.player = player
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        // Watch taps alongside AVKit's own recogniser rather than taking them.
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
        #if !targetEnvironment(macCatalyst)
        PictureLevels.shared.attach(to: view)
        #endif
        adopt()
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        let point = tap.location(in: view), bounds = view.bounds
        guard abs(point.y - bounds.midY) < 60 else { return onTap(.elsewhere) }
        let side = abs(point.x - bounds.midX)
        onTap(side < 70 ? .playButton : side < 220 ? .skipButtons : .elsewhere)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        adopt()
    }

    /// SwiftUI is in the middle of an update here. On the Mac, adding AVKit's
    /// controls to the window under the pointer hit-tests at once, which asks
    /// SwiftUI for that same update again and hangs the app; wait for it to end.
    func adoptAfterUpdate() {
        guard player.parent !== self else { return }
        DispatchQueue.main.async { [weak self] in self?.adopt() }
    }

    func adopt() {
        guard !isReleased, isViewLoaded, player.parent !== self else { return }
        if player.parent != nil {
            player.willMove(toParent: nil)
            player.view.removeFromSuperview()
            player.removeFromParent()
        }
        addChild(player)
        player.view.frame = view.bounds
        player.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(player.view)
        player.didMove(toParent: self)
    }

    func release() {
        isReleased = true
        guard player.parent === self else { return }
        player.willMove(toParent: nil)
        player.view.removeFromSuperview()
        player.removeFromParent()
    }
}

/// Which channel is playing and whether priority picked it. Opening it lists
/// the channels best-first, as a manual override; automatic fallback keeps
/// working either way.
private struct ChannelMenu: View {
    @ObservedObject var model: MatchPlaybackModel

    var body: some View {
        Menu {
            Section(model.isReplay ? "这场的其他视频（各自从头或上次的位置播）" : "按优先级自动选择，失效会自动换下一条") {
                ForEach(model.rankedChannelIndices, id: \.self) { index in
                    let source = model.resolvedChannels[index]
                    Button {
                        guard index != model.playback?.index else { return }
                        Task { await model.startManualPlayback(at: index) }
                    } label: {
                        if index == model.playback?.index {
                            Label {
                                Text(source.name)
                                Text(model.isReplay ? "播放中" : model.choseManually ? "手动 · 播放中" : "自动 · 播放中")
                            } icon: { Image(systemName: "checkmark") }
                        } else {
                            Text(source.name)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: model.isReplay ? "film" : model.choseManually ? "hand.tap" : "checkmark")
                    .foregroundStyle(model.isReplay || model.choseManually ? Palette.accent : Palette.healthy)
                Text(model.isReplay ? (model.playback?.sourceName ?? "视频")
                     : "\(model.choseManually ? "手动" : "自动") · \(model.playback?.sourceName ?? "线路")")
                Image(systemName: "chevron.down").font(.caption2.weight(.bold))
            }
            .font(.footnote.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .playerChip()
        }
        .accessibilityLabel("线路：\(model.playback?.sourceName ?? "未选择")")
    }
}

extension View {
    /// A control over the picture with its name spelled out.
    func textChip(on: Bool = false) -> some View {
        font(.footnote.weight(.semibold))
            .padding(.horizontal, 10).padding(.vertical, 8)
            .foregroundStyle(on ? Palette.onAccent : Palette.primaryText)
            .playerChip(highlighted: on)
    }

    /// Warm smoked-glass chip for controls over the picture.
    func playerChip(highlighted: Bool = false) -> some View {
        background(highlighted ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(Color(hex: 0x1A1714).opacity(0.72)),
                   in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(hex: 0xFFECD2).opacity(0.16), lineWidth: 0.5))
    }
}
