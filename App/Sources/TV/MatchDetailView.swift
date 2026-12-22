import SwiftUI

/// Match detail: a hero showing the fixture, then the channel list. Selecting a
/// channel opens the player as a full-screen cover rather than a push, so the
/// video genuinely fills the screen.
struct MatchDetailView: View {
    @StateObject private var model: MatchPlaybackModel
    @EnvironmentObject private var preferences: Preferences
    @EnvironmentObject private var listModel: MatchListModel

    @State private var now = Date()
    @State private var showsStatistics = false
    @State private var showsChannels = false
    @State private var openingPlayback = true
    @State private var didOpenMatch = false
    @FocusState private var focusedChannelID: String?
    @FocusState private var playFocused: Bool

    @Environment(\.dismiss) private var dismiss

    private let minuteTick = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    private let autoplay: Bool

    init(match: LiveMatch, preferences: Preferences, autoplay: Bool = true) {
        self.autoplay = autoplay
        _model = StateObject(wrappedValue: MatchPlaybackModel(match: match, preferences: preferences))
    }

    private var match: LiveMatch {
        if let current = listModel.matches.first(where: { $0.id == model.match.id }) { return current }
        var fallback = model.match
        fallback.providerState = nil
        return fallback
    }

    var body: some View {
        ZStack {
            AppBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: 40) {
                    hero
                    if openingPlayback {
                        HStack(spacing: 16) {
                            ProgressView()
                            Text(model.isLoadingChannels ? "正在寻找中文高清…" : "正在打开\(model.suggestedChannel?.name ?? "直播")…")
                        }
                    } else {
                        if let error = model.errorMessage { Text(error).foregroundStyle(Palette.live) }
                        Button { Task { await model.startSuggestedPlayback() } } label: {
                            Label(model.resolvedChannels.isEmpty ? "本场暂无直播线路" : isWatchable ? "播放比赛"
                                  : status == .finished ? "比赛已结束，仍试试直播线路" : "还没开赛，先试试线路", systemImage: "play.fill")
                        }
                        .disabled(model.resolvingIndex != nil || model.resolvedChannels.isEmpty)
                        .focused($playFocused)
                    }
                    HStack(spacing: 24) {
                        Button { showsStatistics = true } label: {
                            Label("比赛数据", systemImage: "chart.bar.xaxis")
                        }
                        Button { showsChannels.toggle() } label: { Label("手动切换线路", systemImage: "list.bullet") }
                    }.disabled(openingPlayback)
                    if showsChannels, !openingPlayback { channelSection }
                    MatchReplayRows(match: match)
                }
                .padding(.horizontal, Metrics.gutter)
                .padding(.vertical, 46)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showsStatistics) { SportsStatsSheet(model: model.insights) }
        // Hiding the navigation bar also takes away the stack's own Menu-to-pop
        // handling, so Menu fell through to the system and quit the app instead
        // of going back one level. Pop explicitly.
        .onExitCommand { dismiss() }
        .onReceive(minuteTick) { now = $0 }
        // Ready, or back from the player: the remote rests on 播放.
        .onChange(of: openingPlayback) { _, opening in if !opening, model.playback == nil { focusPlay() } }
        .onChange(of: model.playback == nil) { _, stopped in if stopped { focusPlay() } }
        .modifier(SportsInsightsLifecycle(model: model.insights, match: match, channels: model.resolvedChannels))
        .task(id: match.id) {
            guard !didOpenMatch else { openingPlayback = false; return }
            openingPlayback = true
            await model.loadChannels()
            guard !Task.isCancelled else { return }
            didOpenMatch = true
            if autoplay, isWatchable { await model.startSuggestedPlayback() }
            openingPlayback = false
        }
        .background(
            PlayerPresenter(
                request: $model.playback,
                match: match,
                insights: model.insights,
                channels: model.resolvedChannels,
                onSelectChannel: { index in
                    Task { await model.startManualPlayback(at: index) }
                },
                onStall: { id, message in model.handleStall(message, requestID: id) },
                onConfirmed: { id, startup in model.confirmPlayback(requestID: id, startupSeconds: startup) },
                onStop: { model.stopPlayback() }
            )
        )
    }

    private var status: MatchStatus {
        MatchSchedule.status(for: match, now: now)
    }

    /// On now, or close enough that the channels are already up. A finished
    /// game or one hours away opens its page instead of a dead stream.
    private var isWatchable: Bool {
        switch status {
        case .finished: return false
        case .upcoming(let minutes): return minutes <= 30
        case .live, .scheduled, .interrupted, .unknown: return true
        }
    }

    private func focusPlay() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            playFocused = true
        }
    }

    // MARK: - Hero

    private var hero: some View {
        VStack(alignment: .leading, spacing: 26) {
            HStack(spacing: 14) {
                Text(match.league)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(Palette.accent)

                if match.isHot {
                    MetaPill(text: "热门", systemImage: "flame.fill", tint: Palette.live)
                }

                StatusLabel(status: status)
            }

            HStack(spacing: 24) {
                teamBlock(name: match.homeTeam, logo: match.homeLogoURL)

                kickoffColumn
                    .frame(width: 380)

                teamBlock(name: match.awayTeam, logo: match.awayLogoURL)
            }
            .frame(maxWidth: .infinity)
            MatchStatisticsView(match: match)
            if status.isLive {
                if match.providerState != nil {
                    ScoreFreshnessLine(now: now)
                } else {
                    Text("本场实时数据暂不可用").font(.caption).foregroundStyle(Palette.secondaryText)
                }
            }
        }
    }

    private var kickoffColumn: some View {
        let shown = MatchSchedule.displayTime(for: match.time, now: now)
        return VStack(spacing: 10) {
            HeroScore(match: match, insights: model.insights)

            Text(shown.day.isEmpty ? shown.clock : "\(shown.day) \(shown.clock)")
                .font(.title3.monospacedDigit().weight(.medium))
                .foregroundStyle(Palette.secondaryText)
                .fixedSize()

            if MatchSchedule.viewerIsOffFeedTime(now: now) {
                Text("北京时间 \(match.time)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Palette.tertiaryText)
                    .fixedSize()
            }
        }
    }

    /// Team blocks share the leftover width equally, so the fixture stays
    /// symmetrical around the VS column no matter how long either club's name
    /// is — a fixed width made long Spanish club names wrap to three lines.
    private func teamBlock(name: String, logo: URL?) -> some View {
        VStack(spacing: 18) {
            TeamCrest(url: logo, teamName: name, size: 128)
            Text(name)
                .font(.title2.weight(.semibold))
                .foregroundStyle(Palette.primaryText)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.55)
            FollowButton(team: name)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Channels

    private var channelSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Text("选择线路")
                    .font(.title.weight(.bold))
                    .foregroundStyle(Palette.primaryText)

                if let channels = model.channels, !channels.isEmpty {
                    MetaPill(text: "\(channels.count) 条可用", tint: Palette.secondaryText)
                }

                if model.automaticFallbackEnabled {
                    MetaPill(text: "失效自动换下一条", systemImage: "arrow.triangle.2.circlepath", tint: Palette.tertiaryText)
                }
            }

            if let channelNotice = model.channelNotice {
                NoticeBanner(message: channelNotice, tone: .info)
            }

            if let notice = model.notice {
                NoticeBanner(message: notice, tone: .info)
            }

            if let errorMessage = model.errorMessage {
                NoticeBanner(
                    message: errorMessage,
                    tone: .error,
                    actionTitle: model.retryActionTitle,
                    action: { Task { await model.retryAfterError() } }
                )
            }

            channelList
        }
    }

    @ViewBuilder
    private var channelList: some View {
        if match.sources.isEmpty {
            StatusState(
                systemImage: "nosign",
                title: "这场比赛还没有线路",
                message: "开赛前后线路才会陆续上线，稍后回来看看。",
                illustration: Illustration.noChannel
            )
            .frame(height: 480)
        } else if model.isLoadingChannels {
            VStack(spacing: 16) {
                ForEach(0..<3, id: \.self) { _ in
                    Shimmer()
                        .frame(height: 116)
                        .clipShape(RoundedRectangle(cornerRadius: Metrics.cardCorner, style: .continuous))
                }
            }
        } else {
            let remembered = model.rememberedChannel
            LazyVStack(spacing: 16) {
                ForEach(Array(model.resolvedChannels.enumerated()), id: \.element.id) { index, source in
                    Button {
                        Task { await model.startManualPlayback(at: index) }
                    } label: {
                        ChannelCard(
                            number: index + 1,
                            source: source,
                            subtitle: model.subtitle(for: source, index: index),
                            isBusy: model.resolvingIndex == index,
                            isLastWatched: remembered?.id == source.id
                        )
                    }
                    .buttonStyle(FocusCardButtonStyle())
                    .focused($focusedChannelID, equals: source.id)
                    .disabled(model.resolvingIndex != nil)
                }
            }
            .focusSection()
        }
    }

    /// Land focus on the channel the viewer used last time, or the first one,
    /// so a returning viewer is one press from playback.
    private func focusSuggestedChannel() {
        guard let target = model.suggestedChannel else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            focusedChannelID = target.id
        }
    }
}

/// The score feed drops a game soon after it ends; the statistics still have
/// the final score.
private struct HeroScore: View {
    let match: LiveMatch
    @ObservedObject var insights: MatchInsightsModel

    var body: some View {
        let final = insights.snapshot.map(\.score).flatMap { score in
            score.contains { ("1"..."9").contains($0) } ? score.replacingOccurrences(of: ":", with: "-") : nil
        }
        let score = match.scoreText ?? final
        Text(score ?? "VS")
            .font(BrandFont.score(96))
            .foregroundStyle(score == nil ? Palette.tertiaryText : Palette.accent)
            .shadow(color: Palette.accent.opacity(score == nil ? 0 : 0.45), radius: 14)
            .lineLimit(1)
            .fixedSize()
    }
}

// MARK: - Follow

private struct FollowButton: View {
    let team: String
    @EnvironmentObject private var preferences: Preferences
    @EnvironmentObject private var listModel: MatchListModel

    var body: some View {
        let isFavorite = preferences.isFavorite(team)
        Button {
            preferences.toggleFavorite(team)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isFavorite ? "star.fill" : "star")
                Text(isFavorite ? "已关注" : "关注")
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(isFavorite ? Palette.accent : Palette.secondaryText)
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
        }
        .buttonStyle(FocusCardButtonStyle(corner: 24))
        .accessibilityLabel(isFavorite ? "取消关注 \(team)" : "关注 \(team)")
    }
}
