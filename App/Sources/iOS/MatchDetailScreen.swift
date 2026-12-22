import SwiftUI

struct MatchDetailScreen: View {
    @StateObject private var model: MatchPlaybackModel
    @EnvironmentObject private var preferences: Preferences
    @EnvironmentObject private var listModel: MatchListModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var now = Date()
    @State private var showsStatistics = false
    @State private var showsChannels = false
    @State private var openingPlayback = true
    @State private var didOpenMatch = false
    private let minuteTick = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    private let autoplay: Bool

    init(match: LiveMatch, preferences: Preferences, autoplay: Bool = true) {
        self.autoplay = autoplay
        // Folding iPhone Duo swaps layouts and rebuilds this screen. If its
        // match is the one playing, keep that model: a fresh one would reload
        // the channels and leave the screen out of step with the player.
        if let playing = PlayerSession.shared.model, playing.match.id == match.id {
            _model = StateObject(wrappedValue: playing)
        } else {
            _model = StateObject(wrappedValue: MatchPlaybackModel(match: match, preferences: preferences))
        }
    }

    private var match: LiveMatch {
        if let current = listModel.matches.first(where: { $0.id == model.match.id }) { return current }
        var fallback = model.match
        fallback.providerState = nil
        return fallback
    }
    private var status: MatchStatus { MatchSchedule.status(for: match, now: now) }
    /// On now, or close enough that the channels are already up. A finished
    /// game or one hours away opens its page instead of a dead stream.
    private var isWatchable: Bool {
        switch status {
        case .finished: return false
        case .upcoming(let minutes): return minutes <= 30
        case .live, .scheduled, .interrupted, .unknown: return true
        }
    }

    var body: some View {
        ZStack {
            TouchBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    hero
                    playbackEntry
                    DisclosureGroup(isExpanded: $showsChannels) { channelSection } label: {
                        Text("手动切换线路").font(.subheadline).foregroundStyle(Palette.secondaryText)
                    }
                    .tint(Palette.secondaryText)
                    .disabled(openingPlayback)
                    MatchReplaySection(match: match)
                    statistics
                }
                .padding(horizontalSizeClass == .compact ? 16 : 28)
                .padding(.bottom, 32)
                // A detail pane on a 13-inch iPad is far wider than the
                // content needs; letting the cards run edge to edge there
                // stretches every row into an unreadable band.
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(match.league)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .sheet(isPresented: $showsStatistics) { SportsStatsSheet(model: model.insights) }
        #if DEBUG
        .onAppear { if CommandLine.arguments.contains("-show-stats") { showsStatistics = true } }
        // `-resume-player <seconds>` taps 继续观看 that long after the player
        // first closes (or goes to the floating window), to check it comes back.
        .task {
            let args = CommandLine.arguments
            guard let index = args.firstIndex(of: "-resume-player"), index + 1 < args.count,
                  let seconds = Double(args[index + 1]) else { return }
            let session = PlayerSession.shared
            while !session.isPresented, !Task.isCancelled { try? await Task.sleep(nanoseconds: 20_000_000) }
            while session.isPresented, !Task.isCancelled { try? await Task.sleep(nanoseconds: 20_000_000) }
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await resume()
        }
        #endif
        .onReceive(minuteTick) { now = $0 }
        .modifier(SportsInsightsLifecycle(model: model.insights, match: match, channels: model.resolvedChannels))
        .task(id: match.id) {
            guard !didOpenMatch, model.channels == nil else { openingPlayback = false; return }
            openingPlayback = true
            await model.loadChannels()
            var shouldPlay = autoplay
            #if DEBUG
            shouldPlay = DebugRoute.raw?.hasPrefix("detail:") == true ? false : shouldPlay || DebugRoute.autoplay
            #endif
            guard !Task.isCancelled else { return }
            didOpenMatch = true
            if shouldPlay, isWatchable { await model.startSuggestedPlayback() }
            openingPlayback = false
        }
        // Resolve first, present second: the player appears once a channel
        // has a stream. Later channel switches go through the same session.
        .onChange(of: model.playback?.id) { _, _ in
            if model.playback != nil { PlayerSession.shared.show(model) }
        }
    }

    @ViewBuilder
    private var playbackEntry: some View {
        if openingPlayback || model.resolvingIndex != nil {
            HStack(spacing: 12) {
                ProgressView()
                Text(model.isLoadingChannels ? "正在寻找中文高清…" : "正在打开\(openingChannelName)…")
                    .font(.subheadline)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 18)
        } else if match.sources.isEmpty {
            Text("这场比赛还没有直播线路，开赛前后再试。")
                .font(.subheadline).foregroundStyle(Palette.secondaryText)
        } else if !isWatchable, !isPlayingHere {
            VStack(spacing: 10) {
                if let error = model.errorMessage { TouchNotice(message: error, tone: .error) }
                Button { Task { await resume() } } label: {
                    Label(status == .finished ? "比赛已结束，仍试试直播线路" : "还没开赛，先试试线路", systemImage: "play")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .tint(Palette.secondaryText)
            }
        } else {
            VStack(spacing: 10) {
                if let error = model.errorMessage { TouchNotice(message: error, tone: .error) }
                Button { Task { await resume() } } label: {
                    Label(playTitle, systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(AmberButtonStyle())
                #if targetEnvironment(macCatalyst)
                if CommentFeedModel.hasComments(match) {
                    CommentsWindowButton(match: match, channels: model.resolvedChannels)
                        .buttonStyle(.bordered)
                }
                #endif
                if let channel = model.playback?.sourceName ?? model.suggestedChannel?.name {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(Palette.healthy)
                        Text("自动选线 · \(channel)").lineLimit(1)
                        if model.automaticFallbackEnabled {
                            Text("· 失效自动换").foregroundStyle(Palette.tertiaryText).lineLimit(1)
                        }
                    }
                    .font(.footnote)
                    .foregroundStyle(Palette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var isPlayingHere: Bool { PlayerSession.shared.model === model && model.playback != nil }

    private var playTitle: String {
        if model.errorMessage != nil { return "重新播放" }
        return isPlayingHere ? "继续观看" : "播放比赛"
    }

    /// Back to the stream that is already up, or start the top-ranked channel.
    private func resume() async {
        if isPlayingHere, model.errorMessage == nil {
            PlayerSession.shared.show(model, userInitiated: true)
        } else {
            await model.startSuggestedPlayback()
        }
    }

    /// Team and player statistics, inline under the score for the leagues the
    /// sports providers cover; elsewhere the provider's own status line.
    private var statistics: some View {
        SportsStatsContent(model: model.insights, showsScoreboard: false, compactWhenEmpty: true)
            .padding(16)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: TouchMetrics.corner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: TouchMetrics.corner, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
    }

    private var openingChannelName: String {
        if let index = model.resolvingIndex, model.resolvedChannels.indices.contains(index) {
            return model.resolvedChannels[index].name
        }
        return model.suggestedChannel?.name ?? "直播"
    }

    // MARK: - Hero

    private var hero: some View {
        VStack(spacing: 16) {
            HStack(spacing: 8) {
                if match.isHot, !status.isLive {
                    MetaPill(text: "热门", systemImage: "flame.fill", tint: Palette.live)
                }
                StatusLabel(status: status)
                Spacer()
            }

            HStack(alignment: .top, spacing: 12) {
                teamBlock(name: match.homeTeam, logo: match.homeLogoURL)
                kickoffColumn
                teamBlock(name: match.awayTeam, logo: match.awayLogoURL)
            }
            MatchStatisticsView(match: match)
            if status.isLive {
                if match.providerState != nil {
                    ScoreFreshnessLine(now: now)
                } else {
                    Text("本场实时数据暂不可用").font(.caption).foregroundStyle(Palette.secondaryText)
                }
            }
        }
        .touchCard()
    }

    private var kickoffColumn: some View {
        let shown = MatchSchedule.displayTime(for: match.time, now: now)
        return VStack(spacing: 6) {
            DetailScore(match: match, insights: model.insights)
            Text(shown.day.isEmpty ? shown.clock : "\(shown.day) \(shown.clock)")
                .font(.footnote.monospacedDigit().weight(.medium))
                .foregroundStyle(Palette.secondaryText)
            if MatchSchedule.viewerIsOffFeedTime(now: now) {
                Text("北京 \(match.time)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Palette.tertiaryText)
            }
        }
        .frame(minWidth: 112)
        .padding(.top, 12)
    }

    private func teamBlock(name: String, logo: URL?) -> some View {
        VStack(spacing: 10) {
            TeamCrest(url: logo, teamName: name, size: 72, framed: false)
            Text(name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.primaryText)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.7)
            FollowButton(team: name)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Channels

    private var channelSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("选择线路")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(Palette.primaryText)
                if let channels = model.channels, !channels.isEmpty {
                    Text("\(channels.count) 条可用")
                        .font(.caption)
                        .foregroundStyle(Palette.secondaryText)
                }
                Spacer()
                if model.automaticFallbackEnabled {
                    Label("失效自动换", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption2)
                        .foregroundStyle(Palette.tertiaryText)
                }
            }

            if let channelNotice = model.channelNotice {
                TouchNotice(message: channelNotice, tone: .info)
            }
            if let notice = model.notice {
                TouchNotice(message: notice, tone: .info)
            }
            if let errorMessage = model.errorMessage {
                TouchNotice(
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
            TouchStatusState(
                title: "这场比赛还没有线路",
                message: "开赛前后线路才会陆续上线，稍后回来看看。",
                illustration: Illustration.noChannel
            )
        } else if model.isLoadingChannels {
            VStack(spacing: 10) {
                ForEach(0..<3, id: \.self) { _ in
                    Shimmer()
                        .frame(height: 68)
                        .clipShape(RoundedRectangle(cornerRadius: TouchMetrics.corner, style: .continuous))
                }
            }
        } else {
            let remembered = model.rememberedChannel
            VStack(spacing: 10) {
                ForEach(Array(model.resolvedChannels.enumerated()), id: \.element.id) { index, source in
                    Button {
                        Task { await model.startManualPlayback(at: index) }
                    } label: {
                        TouchChannelRow(
                            number: index + 1,
                            source: source,
                            subtitle: model.subtitle(for: source, index: index),
                            isBusy: model.resolvingIndex == index,
                            isLastWatched: remembered?.id == source.id
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(model.resolvingIndex != nil)
                }
            }
        }
    }
}

/// The score feed drops a game soon after it ends; the statistics still have
/// the final score.
private struct DetailScore: View {
    let match: LiveMatch
    @ObservedObject var insights: MatchInsightsModel

    var body: some View {
        if let score {
            HStack(spacing: 4) {
                LEDScore(text: score.0, size: 54)
                Text(":").font(BrandFont.score(54)).foregroundStyle(Palette.tertiaryText)
                LEDScore(text: score.1, size: 54)
            }
            .fixedSize()
        } else {
            Text(match.scoreText ?? "VS")
                .font(BrandFont.score(match.scoreText == nil ? 44 : 54))
                .foregroundStyle(match.scoreText == nil ? Palette.tertiaryText : Palette.accent)
        }
    }

    private var score: (String, String)? {
        if match.scoreText != nil, let home = match.providerState?.homeScore, let away = match.providerState?.awayScore {
            return ("\(home)", "\(away)")
        }
        let parts = (insights.snapshot?.score ?? "").components(separatedBy: ":").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let home = Int(parts[0]), let away = Int(parts[1]), home + away > 0 else { return nil }
        return (parts[0], parts[1])
    }
}

private struct FollowButton: View {
    let team: String
    @EnvironmentObject private var preferences: Preferences
    @EnvironmentObject private var listModel: MatchListModel

    var body: some View {
        let isFavorite = preferences.isFavorite(team)
        Button {
            preferences.toggleFavorite(team)
        } label: {
            Label(isFavorite ? "已关注" : "关注", systemImage: isFavorite ? "star.fill" : "star")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isFavorite ? Palette.accent : Palette.secondaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6).fill(isFavorite ? Palette.accent.opacity(0.14) : Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isFavorite ? Palette.accent.opacity(0.6) : Palette.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isFavorite ? "取消关注 \(team)" : "关注 \(team)")
    }
}
