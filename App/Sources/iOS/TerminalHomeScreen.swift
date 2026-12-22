#if targetEnvironment(macCatalyst)
import SwiftUI

/// 终端外观: the Mac main window dressed as a Rex terminal running a coding
/// agent, so opening the app at work looks like opening a terminal. The
/// schedule is the agent's command output; click a row to play it (the
/// suggested channel starts at once, the rest are listed under it), click the
/// filter flags to switch category, and type in the prompt to search. Slash
/// commands in the prompt (or the hints under it) open settings, recordings,
/// replays, refresh, or go back to the normal layout.
struct TerminalHomeScreen: View {
    @EnvironmentObject private var model: MatchListModel
    @EnvironmentObject private var preferences: Preferences
    @ObservedObject private var appConfig = AppConfigStore.shared
    @ObservedObject private var replayLauncher = ReplayLauncher.shared
    @AppStorage(TerminalLook.key) private var terminalLook = true
    @AppStorage(TerminalLook.sizeKey) private var size = TerminalLook.defaultSize

    @State private var now = Date()
    @State private var selection: LiveMatch?
    @State private var selectionToken = UUID()
    @State private var prompt = ""
    @State private var showsSettings = false
    @State private var showsReplayList = false
    @State private var showsConfig = false
    @State private var showsRecordingList = false
    @AppStorage("macTerminalSplit") private var showsSplit = true
    @ObservedObject private var session = PlayerSession.shared
    @FocusState private var promptFocused: Bool
    private let minuteTick = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    private typealias C = TerminalLook

    var body: some View {
        VStack(spacing: 0) {
            topBar
            GeometryReader { geometry in
                HStack(spacing: 8) {
                    block
                    if showsSplit, geometry.size.width > 900, let match = commentsMatch {
                        commentsBlock(match)
                            .frame(width: min(560, max(340, geometry.size.width * 0.38)))
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .background(C.window.ignoresSafeArea())
        .font(.system(size: size, design: .monospaced))
        .foregroundStyle(C.text)
        .onReceive(minuteTick) { now = $0 }
        #if DEBUG
        // -route detail:<n> or detail:team=<name> opens that match, as in the normal layout.
        .onAppear {
            if CommandLine.arguments.contains("-terminal-replays") { showsReplayList = true }
            if CommandLine.arguments.contains("-terminal-config") { showsConfig = true; showsRecordingList = true }
        }
        .onChange(of: model.isLoading) { _, loading in
            guard !loading, selection == nil, let target = DebugRoute.target(in: model.filteredMatches) else { return }
            select(target)
        }
        #endif
        .onChange(of: prompt) { _, text in model.searchText = text.hasPrefix("/") ? "" : text }
        .onChange(of: model.filter) { _, _ in selection = nil }
        // Signing in is the one page that stays graphical (the account center's own flow).
        .sheet(isPresented: $showsSettings) { sheet { AccountScreen() } close: { showsSettings = false } }
    }

    private func sheet<Content: View>(@ViewBuilder _ content: () -> Content, close: @escaping () -> Void) -> some View {
        NavigationStack {
            content().toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成", action: close) } }
        }
    }

    // MARK: - Rex chrome

    /// The session bar across the top. The window's traffic lights sit at
    /// its leading edge, hence the inset.
    private var topBar: some View {
        HStack(spacing: 14) {
            Image(systemName: "laptopcomputer").font(.system(size: size)).foregroundStyle(C.dim)
            VStack(alignment: .leading, spacing: 1) {
                Text("api-refactor").font(.system(size: size - 1, weight: .medium))
                Text("This Mac").font(.system(size: size - 3)).foregroundStyle(C.dim)
            }
            HStack(spacing: 7) {
                Text("✳").font(.system(size: size - 2, weight: .bold)).foregroundStyle(.white)
                    .frame(width: size + 5, height: size + 5)
                    .background(C.claude, in: RoundedRectangle(cornerRadius: 4))
                Text("Claude Code").font(.system(size: size - 1, weight: .medium))
                Text(C.path).font(.system(size: size - 1)).foregroundStyle(C.dim).lineLimit(1)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(C.tab, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(C.border))
            Spacer()
            HStack(spacing: 18) {
                // One click back to the normal window (⇧⌘T, /gui do the same).
                Button { terminalLook = false } label: { Image(systemName: "eye") }
                    .buttonStyle(.plain)
                    .help("切换到图形界面 ⇧⌘T")
                Image(systemName: "command"); Image(systemName: "plus")
            }
            .font(.system(size: size)).foregroundStyle(C.dim)
        }
        .padding(.leading, 84).padding(.trailing, 18)
        .frame(height: size * 3.4)
    }

    private var block: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("✳").foregroundStyle(C.claude)
                Text("Claude Code").font(.system(size: size - 1, weight: .semibold))
                Text(C.path).font(.system(size: size - 1)).foregroundStyle(C.dim)
                Spacer()
                HStack(spacing: 10) {
                    Button { showsSplit.toggle() } label: { Image(systemName: "rectangle.split.2x1") }
                        .buttonStyle(.plain)
                        .help("分屏看评论")
                    Image(systemName: "rectangle.split.1x2")
                    Image(systemName: "arrow.up.left.and.arrow.down.right"); Image(systemName: "xmark")
                }
                .font(.system(size: size - 3)).foregroundStyle(C.faint)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            transcript
            promptArea
        }
        .background(C.panel, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(C.border))
    }

    // MARK: - Transcript

    private var transcript: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let match = model.continueMatch, model.filter != .recent {
                    userLine("继续上次的任务")
                    toolCall("Resume", "\(match.homeTeam) vs \(match.awayTeam)") { select(match) }
                    if selection?.id == match.id, !model.visibleMatches.contains(where: { $0.id == match.id }) {
                        channelLines(match)
                    }
                }
                userLine(command)
                toolCall("Bash", command) { Task { await model.refresh() } }
                filterLine
                schedule
                doneLine
                if appConfig.config.replay.enabled {
                    userLine("看一下回看录像")
                    toolCall("Bash", "make replays --recent") { showsReplayList.toggle() }
                    if showsReplayList { TerminalReplayLibrary() }
                }
                if showsRecordingList {
                    userLine("/recordings").id("recordings")
                    toolCall("Bash", "ls -lh ./recordings") { showsRecordingList = false }
                    TerminalRecordings()
                }
                if showsConfig {
                    userLine("/config").id("config")
                    toolCall("Read", "~/.config/api-server/settings.toml") { showsConfig = false }
                    TerminalSettings(openAccount: { showsSettings = true })
                }
            }
            .padding(.horizontal, 14).padding(.top, 4).padding(.bottom, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.top)
        .onChange(of: showsConfig) { _, on in if on { withAnimation { proxy.scrollTo("config", anchor: .top) } } }
        .onChange(of: showsRecordingList) { _, on in
            if on { withAnimation { proxy.scrollTo("recordings", anchor: .top) } }
        }
        }
    }

    private var command: String {
        var parts = ["make status --today"]
        if model.filter != .all { parts.append("--filter " + C.flag(model.filter)) }
        if !model.searchText.isEmpty { parts.append("--grep \"\(model.searchText)\"") }
        return parts.joined(separator: " ")
    }

    private func userLine(_ text: String) -> some View {
        HStack(spacing: 8) {
            Text("❯").foregroundStyle(C.dim)
            Text(text)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3).padding(.horizontal, 6)
        .background(C.userBar)
        .padding(.horizontal, -6)
    }

    private func toolCall(_ tool: String, _ argument: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text("●").foregroundStyle(C.green)
                (Text(tool).bold() + Text("(\(argument))").foregroundStyle(C.text))
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var filterLine: some View {
        HStack(spacing: 14) {
            Text("  ⎿ ").foregroundStyle(C.faint)
            ForEach(model.availableFilters) { filter in
                Button { model.filter = filter } label: {
                    Text("--\(C.flag(filter)) \(model.categoryCounts[filter] ?? 0)")
                        .foregroundStyle(model.filter == filter ? C.blue : C.dim)
                        .underline(model.filter == filter)
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var schedule: some View {
        let rows = model.filter == .recent || !model.searchText.isEmpty
            ? model.visibleMatches : model.sections.flatMap(\.matches)
        if model.isLoading && model.matches.isEmpty {
            Text("     fetching…").foregroundStyle(C.dim)
        } else if let error = model.errorMessage, model.matches.isEmpty {
            Text("     error: \(error)").foregroundStyle(C.red)
        } else if rows.isEmpty {
            Text("     0 rows").foregroundStyle(C.dim)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                if let error = model.errorMessage {
                    Text("     warning: \(error)（下面是上次的结果）").foregroundStyle(C.yellow)
                }
                ForEach(rows) { match in
                    row(match)
                    if selection?.id == match.id { channelLines(match) }
                }
            }
        }
    }

    private func row(_ match: LiveMatch) -> some View {
        let status = MatchSchedule.status(for: match, now: now)
        let selected = selection?.id == match.id
        return Button { select(match) } label: {
            HStack(spacing: 0) {
                Text(status.isLive ? "  ● " : "    ").foregroundStyle(C.green).fixedSize()
                Text(C.clock(match.time)).foregroundStyle(C.dim).lineLimit(1).fixedSize().frame(width: size * 4.2, alignment: .leading)
                Text(match.league).lineLimit(1).foregroundStyle(C.purple).frame(width: size * 7, alignment: .leading)
                Text(match.homeTeam).lineLimit(1).truncationMode(.head)
                    .frame(minWidth: size * 4, idealWidth: size * 10, maxWidth: size * 10, alignment: .trailing)
                Text(match.scoreText.map { " \($0) " } ?? "  vs  ")
                    .foregroundStyle(match.scoreText == nil ? C.faint : C.bright)
                    .lineLimit(1).fixedSize()
                Text(match.awayTeam).lineLimit(1)
                    .frame(minWidth: size * 4, idealWidth: size * 10, maxWidth: size * 10, alignment: .leading)
                Text(C.state(status)).foregroundStyle(status.isLive ? C.green : C.dim).lineLimit(1).fixedSize()
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .background(selected ? C.userBar : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func channelLines(_ match: LiveMatch) -> some View {
        TerminalChannels(match: match, preferences: preferences).id(selectionToken)
    }

    private var doneLine: some View {
        Button { Task { await model.refresh() } } label: {
            Text(model.isLoading ? "✻ Running… (esc to interrupt)" : "✻ Churned for 4s · done \(C.doneTime(model.lastUpdated))")
                .foregroundStyle(C.dim)
        }
        .buttonStyle(.plain)
        .disabled(model.isLoading)
    }

    /// The match whose comments fill the right-hand block: the one picked in
    /// the list, else the one playing. Only NBA and CBA have comments.
    private var commentsMatch: LiveMatch? {
        if let selection, CommentFeedModel.hasComments(selection) { return selection }
        if let playing = session.model?.match, !playing.id.isEmpty, CommentFeedModel.hasComments(playing) { return playing }
        return nil
    }

    /// A second Rex block beside the first, like a split pane.
    private func commentsBlock(_ match: LiveMatch) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("✳").foregroundStyle(C.claude)
                Text("Claude Code").font(.system(size: size - 1, weight: .semibold))
                Text(C.path + "/logs").font(.system(size: size - 1)).foregroundStyle(C.dim).lineLimit(1)
                Spacer()
                Button { showsSplit = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .font(.system(size: size - 3)).foregroundStyle(C.faint)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            TerminalCommentsPane(match: match).id(match.id)
        }
        .background(C.panel, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(C.border))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func select(_ match: LiveMatch) {
        selectionToken = UUID()
        selection = match
    }

    // MARK: - Prompt and status line

    private var promptArea: some View {
        VStack(alignment: .leading, spacing: 4) {
            Rectangle().fill(C.border).frame(height: 1)
            HStack(spacing: 8) {
                Text("❯").foregroundStyle(C.dim)
                TextField("", text: $prompt)
                    .textFieldStyle(.plain)
                    .focused($promptFocused)
                    .onSubmit(runPrompt)
            }
            .padding(.vertical, 4)
            Rectangle().fill(C.border).frame(height: 1)
            statusLine
        }
        .padding(.horizontal, 14).padding(.bottom, 10)
        .contentShape(Rectangle())
        .onTapGesture { promptFocused = true }
    }

    private var statusLine: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("7d").foregroundStyle(C.dim)
                meter(0.59, C.green)
                Text("59%").foregroundStyle(C.yellow)
                Text("|").foregroundStyle(C.faint)
                Text("Opus 5.5").foregroundStyle(C.claude)
                Text("|").foregroundStyle(C.faint)
                Text("ctx 41%").foregroundStyle(C.dim)
            }
            HStack(spacing: 6) {
                Text("⎇ main ●").foregroundStyle(C.dim)
                Text("· api-server").foregroundStyle(C.dim)
                Text("+128 -46").foregroundStyle(C.green)
            }
            HStack(spacing: 10) {
                Text("▸▸ accept edits on").foregroundStyle(C.purple)
                ForEach(slashCommands, id: \.0) { name, action in
                    Button(name, action: action).buttonStyle(.plain).foregroundStyle(C.faint)
                }
            }
        }
        .font(.system(size: size - 1.5, design: .monospaced))
    }

    private func meter(_ value: Double, _ color: Color) -> some View {
        ZStack(alignment: .leading) {
            Rectangle().fill(C.faint.opacity(0.5))
            Rectangle().fill(color).frame(width: 80 * value)
        }
        .frame(width: 80, height: 6)
    }

    private var slashCommands: [(String, () -> Void)] {
        var commands: [(String, () -> Void)] = [
            ("/refresh", { Task { await model.refresh() } }),
            ("/recordings", { showsRecordingList = true }),
        ]
        if appConfig.config.replay.enabled { commands.append(("/replays", { showsReplayList = true })) }
        commands.append(("/split", { showsSplit.toggle() }))
        commands.append(("/config", { showsConfig = true }))
        commands.append(("/gui", { terminalLook = false }))
        return commands
    }

    private func runPrompt() {
        let text = prompt.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("/") else { return }
        if let command = slashCommands.first(where: { $0.0 == text }) { command.1() }
        prompt = ""
    }
}

/// The selected match's channels, listed under its row as the tool's output.
/// Opening it starts the suggested channel, as the normal layout does.
private struct TerminalChannels: View {
    @StateObject private var model: MatchPlaybackModel
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var danmaku = DesktopDanmaku.shared
    private typealias C = TerminalLook

    init(match: LiveMatch, preferences: Preferences) {
        if let playing = PlayerSession.shared.model, playing.match.id == match.id {
            _model = StateObject(wrappedValue: playing)
        } else {
            _model = StateObject(wrappedValue: MatchPlaybackModel(match: match, preferences: preferences))
        }
    }

    private var isPlayingHere: Bool { PlayerSession.shared.model === model && model.playback != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if model.match.sources.isEmpty {
                line("no channels yet", C.dim)
            } else if model.isLoadingChannels {
                line("resolving channels…", C.dim)
            } else {
                if let error = model.errorMessage { line("error: \(error)", C.red) }
                if isPlayingHere {
                    Button { PlayerSession.shared.show(model, userInitiated: true) } label: {
                        line("attach  (\(model.playback?.sourceName ?? ""))", C.green)
                    }
                    .buttonStyle(.plain)
                }
                if CommentFeedModel.hasComments(model.match) {
                    Button {
                        CommentsWindow.channels[model.match.id] = model.resolvedChannels
                        openWindow(id: CommentsWindow.sceneID, value: model.match.id)
                    } label: { line("comments  # 评论小窗", C.blue) }
                    .buttonStyle(.plain)
                    Button {
                        CommentsWindow.channels[model.match.id] = model.resolvedChannels
                        danmaku.toggle(model.match)
                    } label: {
                        line(danmaku.isOn(model.match) ? "danmaku   # 桌面弹幕：开（再点关，⇧⌘D 也行）" : "danmaku   # 桌面弹幕：全屏飘过，鼠标点不到",
                             danmaku.isOn(model.match) ? C.green : C.blue)
                    }
                    .buttonStyle(.plain)
                }
                let channels = model.resolvedChannels
                ForEach(channels.indices, id: \.self) { index in
                    Button { Task { await model.startManualPlayback(at: index) } } label: {
                        HStack(spacing: 0) {
                            Text("        \(index + 1)) ").foregroundStyle(C.faint)
                            // ⑤ is a smudge at this size.
                            Text(channels[index].name.applyingTransform(.init("[①-⑳] NFKC"), reverse: false) ?? channels[index].name)
                                .foregroundStyle(model.playback?.sourceName == channels[index].name ? C.green : C.text)
                            Text("  # " + model.subtitle(for: channels[index], index: index)).foregroundStyle(C.faint)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .modifier(ReplayFooter(match: model.match))
        // Feeds 数据 and the comments over the picture; the player only shows them.
        .modifier(SportsInsightsLifecycle(model: model.insights, match: model.match, channels: model.resolvedChannels))
        .task {
            guard model.channels == nil else { return }
            await model.loadChannels()
            guard !Task.isCancelled else { return }
            CommentsWindow.channels[model.match.id] = model.resolvedChannels
            #if DEBUG
            if DebugRoute.raw?.hasPrefix("detail:") == true { return }
            #endif
            // A finished match opens on its replays, not a dead live channel.
            guard MatchSchedule.status(for: model.match) != .finished else { return }
            await model.startSuggestedPlayback()
        }
        .onChange(of: model.playback?.id) { _, _ in
            if model.playback != nil { PlayerSession.shared.show(model) }
        }
    }

    private func line(_ text: String, _ color: Color) -> some View {
        Text("      ⎿  " + text).foregroundStyle(color)
    }
}

/// Puts a finished match's replays under its channel lines.
private struct ReplayFooter: ViewModifier {
    let match: LiveMatch
    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            content
            if MatchReplays.isEligible(match) { TerminalReplays(match: match) }
        }
    }
}

/// 回放 for one finished match, as more tool output under its row.
private struct TerminalReplays: View {
    @StateObject private var replays: MatchReplays
    @ObservedObject private var launcher = ReplayLauncher.shared
    @EnvironmentObject private var preferences: Preferences
    @AppStorage(ReplayDisclaimer.storageKey) private var accepted = false
    @State private var pendingIndex: Int?
    private typealias C = TerminalLook

    init(match: LiveMatch) { _replays = StateObject(wrappedValue: MatchReplays(match: match)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
        VStack(alignment: .leading, spacing: 2) {
            switch replays.state {
            case .idle, .loading:
                Text("      ⎿  replays: searching…").foregroundStyle(C.dim)
            case .failed(let message):
                Button { Task { await replays.load() } } label: {
                    Text("      ⎿  replays: \(message)  (retry)").foregroundStyle(C.red)
                }
                .buttonStyle(.plain)
            case .loaded where replays.videos.isEmpty:
                Text("      ⎿  replays: none yet").foregroundStyle(C.dim)
            case .loaded:
                Text("      ⎿  replays:").foregroundStyle(C.dim)
                if let error = launcher.errorMessage { Text("        error: \(error)").foregroundStyle(C.red) }
                ForEach(Array(replays.videos.enumerated()), id: \.element.id) { index, video in
                    Button { play(index) } label: {
                        HStack(spacing: 0) {
                            Text("        r\(index + 1)) ").foregroundStyle(C.faint)
                            Text(video.part.label).foregroundStyle(launcher.openingID == video.id ? C.green : C.text)
                            Text("  " + ReplayVideo.durationText(video.duration)).foregroundStyle(C.dim)
                            Text("  # " + video.title).foregroundStyle(C.faint).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(launcher.openingID != nil)
                }
            }
        }
        .task { if replays.state == .idle { await replays.load() } }
        if pendingIndex != nil {
            TerminalDisclaimer {
                if let index = pendingIndex { play(index) }
                pendingIndex = nil
            } decline: { pendingIndex = nil }
        }
        }
    }

    private func play(_ index: Int) {
        guard accepted else { pendingIndex = index; return }
        launcher.play(replays.videos, at: index, fixture: replays.match, preferences: preferences)
    }
}

/// 回看 as command output: recent games, each opening to its uploads.
private struct TerminalReplayLibrary: View {
    @ObservedObject private var library = ReplayLibrary.shared
    @ObservedObject private var launcher = ReplayLauncher.shared
    @EnvironmentObject private var preferences: Preferences
    @AppStorage(ReplayDisclaimer.storageKey) private var accepted = false
    @State private var openGroup: ReplayGroup.ID?
    private typealias C = TerminalLook

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !accepted {
                TerminalDisclaimer(agree: {}, decline: nil)
            } else if library.groups.isEmpty {
                if library.isLoading {
                    Text("  ⎿  fetching…").foregroundStyle(C.dim)
                } else if let error = library.errorMessage {
                    Button { Task { await library.refresh() } } label: {
                        Text("  ⎿  error: \(error)  (retry)").foregroundStyle(C.red)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("  ⎿  0 rows").foregroundStyle(C.dim)
                }
            } else {
                if let error = launcher.errorMessage { Text("  ⎿  error: \(error)").foregroundStyle(C.red) }
                ForEach(library.groups) { group in
                    Button { openGroup = openGroup == group.id ? nil : group.id } label: {
                        HStack(spacing: 0) {
                            Text(openGroup == group.id ? "  ▾ " : "  ▸ ").foregroundStyle(C.faint)
                            Text(group.dayText()).foregroundStyle(C.dim).lineLimit(1).fixedSize()
                            Text("  " + group.title).lineLimit(1)
                            Text("  # " + group.partsSummary).foregroundStyle(C.faint).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if openGroup == group.id {
                        ForEach(Array(group.videos.enumerated()), id: \.element.id) { index, video in
                            Button {
                                launcher.play(group.videos, at: index, fixture: nil, preferences: preferences)
                            } label: {
                                HStack(spacing: 0) {
                                    Text("        r\(index + 1)) ").foregroundStyle(C.faint)
                                    Text(video.part.label)
                                        .foregroundStyle(launcher.openingID == video.id ? C.green : C.text)
                                    Text("  " + ReplayVideo.durationText(video.duration)).foregroundStyle(C.dim)
                                    Text("  @" + video.author).foregroundStyle(C.purple).lineLimit(1)
                                    Text(launcher.openingID == video.id ? "  resolving…" : "").foregroundStyle(C.dim)
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(launcher.openingID != nil)
                        }
                    }
                }
            }
        }
        .task { await library.refreshIfStale() }
    }
}

/// The 回看 terms as a confirmation prompt in the terminal.
private struct TerminalDisclaimer: View {
    let agree: () -> Void
    let decline: (() -> Void)?
    @AppStorage(ReplayDisclaimer.storageKey) private var accepted = false
    private typealias C = TerminalLook

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("  ⎿  " + ReplayDisclaimer.title).foregroundStyle(C.yellow)
            ForEach(Array(ReplayDisclaimer.points.enumerated()), id: \.offset) { index, point in
                Text("     \(index + 1). " + point).foregroundStyle(C.dim).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 16) {
                Text("     Proceed?").foregroundStyle(C.text)
                Button { accepted = true; agree() } label: { Text("[y] " + ReplayDisclaimer.agree).foregroundStyle(C.green) }
                    .buttonStyle(.plain)
                if let decline {
                    Button(action: decline) { Text("[n] " + ReplayDisclaimer.decline).foregroundStyle(C.dim) }
                        .buttonStyle(.plain)
                }
            }
        }
    }
}

/// Live comments in the right-hand block: the comments window's terminal
/// view, fed the same way, without a window of its own.
private struct TerminalCommentsPane: View {
    let match: LiveMatch
    @EnvironmentObject private var listModel: MatchListModel
    @ObservedObject private var session = PlayerSession.shared
    @StateObject private var feed = CommentFeedModel()
    @StateObject private var insights = MatchInsightsModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var channels: [MatchSource]?

    private var current: LiveMatch { listModel.matches.first { $0.id == match.id } ?? match }

    var body: some View {
        TerminalCommentsView(match: current, feed: feed, insights: insights, paneKey: "splitCommentsPane") { EmptyView() }
            // Channels carrying Tencent's event ID find the comments; the
            // listing's own entries usually lack it.
            .task {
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
            .task(id: "\(channels?.count ?? -1)-\(scenePhase == .background)") {
                guard scenePhase != .background, let channels else { return }
                await feed.run(match: current, channels: channels)
            }
            .task(id: "stats-\(channels?.count ?? -1)-\(scenePhase == .background)") {
                guard scenePhase != .background, let channels else { return }
                await insights.watch(match: current, channels: channels)
            }
    }
}

/// 设置 as a config file being read: click a value to flip it, click an
/// action to run it.
private struct TerminalSettings: View {
    let openAccount: () -> Void
    @EnvironmentObject private var model: MatchListModel
    @EnvironmentObject private var preferences: Preferences
    @EnvironmentObject private var account: AccountSession
    @ObservedObject private var privacy = PrivacyGuard.shared
    @ObservedObject private var review = PrivacyReview.shared
    @Environment(\.openWindow) private var openWindow
    @AppStorage(TerminalLook.key) private var terminalLook = true
    @State private var clearedHistory = false
    private typealias C = TerminalLook

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            section("privacy", "摄像头防窥")
            flag("camera_guard", privacy.enabled, "旁边有人时换成终端画面") { privacy.setEnabled(!privacy.enabled) }
            flag("owner_only", privacy.ownerOnly, "只认你本人的脸") { privacy.selectOwnerMode(!privacy.ownerOnly) }
            action(privacy.hasTemplate ? "re_enroll_face" : "enroll_face", "录入面容") { privacy.beginEnrollment() }
            if privacy.hasTemplate { action("delete_face", "删除面容，改回只数人", C.red) { privacy.deleteOwner() } }
            flag("log_frames", review.enabled, "记录误判：每次遮挡存下当时画面，只存本机") { review.setEnabled(!review.enabled) }
            action("review_frames", "查看防窥记录") { openWindow(id: PrivacyReview.sceneID, value: "review") }
            if let issue = privacy.issue { comment(issue, C.yellow) }

            section("playback", "播放与刷新")
            flag("auto_next_channel", preferences.autoNextChannel, "线路失效时自动换线") { preferences.autoNextChannel.toggle() }
            flag("auto_refresh", preferences.autoRefresh, "赛程 5 分钟、比分 30 秒刷新") { preferences.autoRefresh.toggle() }
            flag("terminal_look", terminalLook, "关掉就回到图形界面") { terminalLook.toggle() }

            section("account", "账号")
            Button(action: openAccount) {
                HStack(spacing: 0) {
                    Text("     user = ").foregroundStyle(C.text)
                    Text("\"\(account.stored?.profile?.displayName ?? (account.stored == nil ? "guest" : "member"))\"").foregroundStyle(C.green)
                    Text("   # 点开登录或管理账号").foregroundStyle(C.faint)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            section("favorites", "关注与记录")
            if preferences.favoriteTeams.isEmpty {
                comment("还没有关注球队")
            } else {
                ForEach(preferences.favoriteTeams.sorted(), id: \.self) { team in
                    Button { preferences.toggleFavorite(team) } label: {
                        HStack(spacing: 0) {
                            Text("     team = ").foregroundStyle(C.text)
                            Text("\"\(team)\"").foregroundStyle(C.green)
                            Text("   # 点一下取消关注").foregroundStyle(C.faint)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            if preferences.hasHistory || clearedHistory {
                action(clearedHistory ? "clear_history  # done" : "clear_history", "清除关注与观看记录", C.red) {
                    preferences.clearHistory()
                    model.filter = .all
                    clearedHistory = true
                }
            }
            comment("version \(Self.versionText)")
        }
    }

    private func section(_ name: String, _ note: String) -> some View {
        HStack(spacing: 0) {
            Text("  ⎿  [\(name)]").foregroundStyle(C.purple)
            Text("   # " + note).foregroundStyle(C.faint)
        }
        .padding(.top, 4)
    }

    private func flag(_ key: String, _ value: Bool, _ note: String, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack(spacing: 0) {
                Text("     \(key) = ").foregroundStyle(C.text)
                Text(value ? "true" : "false").foregroundStyle(value ? C.green : C.red)
                Text("   # " + note).foregroundStyle(C.faint)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func action(_ name: String, _ note: String, _ color: Color = C.blue, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 0) {
                Text("     ").foregroundStyle(C.text)
                Text("▶ \(name)").foregroundStyle(color)
                Text("   # " + note).foregroundStyle(C.faint)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func comment(_ text: String, _ color: Color = C.faint) -> some View {
        Text("     # " + text).foregroundStyle(color)
    }

    private static var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? version : "\(version) (\(build))"
    }
}

/// 录像 as a directory listing: running recordings first, then finished
/// ones. Click a name to play it; stop, reveal and rm sit at the line's end.
private struct TerminalRecordings: View {
    @ObservedObject private var center = RecordingCenter.shared
    @State private var playing: RecordingInfo?
    @State private var confirmDelete: String?
    private typealias C = TerminalLook

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            let running = center.recordings.filter { center.active[$0.id] != nil }
            let finished = center.recordings.filter { center.active[$0.id] == nil }
            if center.recordings.isEmpty {
                Text("  ⎿  total 0   # 播放时在播放器顶部点「录像」开始录").foregroundStyle(C.dim)
            } else {
                Text("  ⎿  total \(center.recordings.count) · \(RecordingsScreen.byteText(center.totalBytes))")
                    .foregroundStyle(C.dim)
            }
            ForEach(running) { info in
                if let recorder = center.active[info.id] {
                    TerminalActiveRecording(recorder: recorder, play: { playing = info }, stop: { center.stop(info.id) })
                }
            }
            ForEach(finished) { info in
                HStack(spacing: 0) {
                    Button { playing = info } label: {
                        HStack(spacing: 0) {
                            Text("     " + info.startedAt.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()))
                                .foregroundStyle(C.dim).lineLimit(1).fixedSize()
                            Text("  " + info.title).lineLimit(1)
                            Text("  " + detail(info)).foregroundStyle(C.faint).lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 8)
                    if center.videoURL(info) != nil {
                        Button("open") { RecordingsScreen.reveal(center.videosDirectory) }
                            .buttonStyle(.plain).foregroundStyle(C.blue)
                    } else if center.exportErrors[info.id] != nil {
                        Button("retry") { center.export(info.id) }.buttonStyle(.plain).foregroundStyle(C.yellow)
                    }
                    Button(confirmDelete == info.id ? "  rm? y" : "  rm") {
                        if confirmDelete == info.id { center.delete(info.id); confirmDelete = nil } else { confirmDelete = info.id }
                    }
                    .buttonStyle(.plain).foregroundStyle(C.red)
                }
            }
        }
        .fullScreenCover(item: $playing) { info in RecordingPlayerScreen(info: info) }
    }

    private func detail(_ info: RecordingInfo) -> String {
        var parts = [RecordingsScreen.durationText(info.duration)]
        if let progress = center.exporting[info.id] {
            parts.append("mp4 \(Int(progress * 100))%")
        } else if let error = center.exportErrors[info.id] {
            parts.append(error)
        } else if let video = center.videoURL(info) {
            let size = (try? video.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init) ?? 0
            parts.append("mp4 " + RecordingsScreen.byteText(size))
        } else {
            parts.append(RecordingsScreen.byteText(info.bytes))
        }
        if info.gapCount > 0 { parts.append("\(info.gapCount) gaps") }
        return "# " + parts.joined(separator: " · ")
    }
}

private struct TerminalActiveRecording: View {
    @ObservedObject var recorder: HLSRecorder
    let play: () -> Void
    let stop: () -> Void
    private typealias C = TerminalLook

    var body: some View {
        HStack(spacing: 0) {
            Button(action: play) {
                HStack(spacing: 0) {
                    Text("     ● ").foregroundStyle(C.red)
                    Text(recorder.info.title).lineLimit(1)
                    Text("  # \(RecordingsScreen.durationText(recorder.info.duration)) · \(RecordingsScreen.byteText(recorder.info.bytes))"
                         + (recorder.phase == .reconnecting ? " · reconnecting…" : " · recording"))
                        .foregroundStyle(recorder.phase == .reconnecting ? C.yellow : C.faint).lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer(minLength: 8)
            Button("  stop", action: stop).buttonStyle(.plain).foregroundStyle(C.red)
        }
    }
}

/// Colours and helpers for 终端外观, matched to Rex's dark theme.
enum TerminalLook {
    static let key = "macTerminalLook"
    static let path = "~/github.com/api-server"
    /// Text size, ⌘= / ⌘- in the 画面 menu.
    static let sizeKey = "macTerminalFontSize"
    static let defaultSize = 15.0
    static func adjustSize(by step: Double) {
        let current = UserDefaults.standard.object(forKey: sizeKey) as? Double ?? defaultSize
        UserDefaults.standard.set(min(24, max(11, current + step)), forKey: sizeKey)
    }

    static let window = Color(red: 0.055, green: 0.055, blue: 0.063)
    static let panel = Color(red: 0.07, green: 0.07, blue: 0.078)
    static let tab = Color(red: 0.12, green: 0.12, blue: 0.13)
    static let border = Color(red: 0.17, green: 0.17, blue: 0.19)
    static let userBar = Color(red: 0.16, green: 0.16, blue: 0.17)
    static let text = Color(red: 0.84, green: 0.84, blue: 0.84)
    static let bright = Color.white
    static let dim = Color(red: 0.52, green: 0.52, blue: 0.54)
    static let faint = Color(red: 0.36, green: 0.36, blue: 0.38)
    static let claude = Color(red: 0.85, green: 0.47, blue: 0.34)
    static let green = Color(red: 0.42, green: 0.75, blue: 0.45)
    static let blue = Color(red: 0.49, green: 0.62, blue: 0.92)
    static let purple = Color(red: 0.69, green: 0.58, blue: 0.86)
    static let yellow = Color(red: 0.87, green: 0.74, blue: 0.38)
    static let red = Color(red: 0.89, green: 0.42, blue: 0.40)

    static func flag(_ filter: SportFilter) -> String {
        switch filter {
        case .all: return "all"
        case .basketball: return "nba"
        case .badminton: return "bwf"
        case .football: return "fifa"
        case .hot: return "hot"
        case .followed: return "starred"
        case .recent: return "recent"
        }
    }

    /// "12-17 10:30" → "10:30".
    static func clock(_ raw: String) -> String {
        raw.split(separator: " ").last.map(String.init) ?? raw
    }

    static func state(_ status: MatchStatus) -> String {
        switch status {
        case .live(let label): return "  running " + label
        case .upcoming(let minutes): return minutes <= 60 ? "  queued · \(minutes)m" : "  queued"
        case .scheduled: return "  queued"
        case .interrupted(let label): return "  paused " + label
        case .finished: return "  exited 0"
        case .unknown: return ""
        }
    }

    static func doneTime(_ date: Date?) -> String {
        guard let date else { return "—" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "h:mm a"
        return formatter.string(from: date)
    }
}
#endif
