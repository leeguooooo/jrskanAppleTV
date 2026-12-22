import SwiftUI

/// Wide layout for iPad and Mac: categories in the sidebar, the schedule in
/// the middle, the selected match on the right. The middle column lays its
/// cards out in an adaptive grid, so a full-width iPad shows two per row and a
/// half-screen window falls back to one without a separate code path.
struct RegularMatchListScreen: View {
    #if targetEnvironment(macCatalyst)
    @AppStorage(TerminalLook.key) private var terminalLook = true
    #endif
    @EnvironmentObject private var model: MatchListModel
    @EnvironmentObject private var preferences: Preferences
    @ObservedObject private var appConfig = AppConfigStore.shared
    @ObservedObject private var handoff = LayoutHandoff.shared
    @ObservedObject private var replayLauncher = ReplayLauncher.shared

    @State private var now = Date()
    @State private var selection: LiveMatch?
    @State private var selectionAutoplay = false
    @State private var selectionToken = UUID()
    @State private var showsSettings = false
    @State private var showsRecordings = false
    @State private var showsReplays = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    #if DEBUG
    @State private var appliedDebugRoute = false
    #endif

    private let minuteTick = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } content: {
            schedule
        } detail: {
            detail
        }
        .navigationSplitViewStyle(.balanced)
        .onReceive(minuteTick) { now = $0 }
        .sheet(isPresented: $showsRecordings) {
            NavigationStack {
                RecordingsScreen()
                    .toolbar {
                        ToolbarItem(placement: donePlacement) {
                            Button("完成") { showsRecordings = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showsReplays, onDismiss: { replayLauncher.sheetDidDismiss() }) {
            NavigationStack {
                ReplaysScreen()
                    .onAppear { replayLauncher.sheetIsUp = true }
                    .toolbar {
                        ToolbarItem(placement: donePlacement) {
                            Button("完成") { showsReplays = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showsSettings) {
            NavigationStack {
                SettingsScreen()
                    .toolbar {
                        ToolbarItem(placement: donePlacement) {
                            Button("完成") { showsSettings = false }
                        }
                    }
            }
        }
        // Selecting a category should not leave the previous match on the
        // right: it usually is not in the new list, and the two panes then
        // disagree about what is selected.
        .onChange(of: model.filter) { _, _ in selection = nil }
        // A replay is ready to play: close 回看 so the player can come up.
        .onChange(of: replayLauncher.waitsForSheet) { _, waits in if waits { showsReplays = false } }
        #if DEBUG
        // `-route replays[:play]`: open 回看 the way the toolbar button does.
        .task { if DebugRoute.raw?.hasPrefix("replays") == true { showsReplays = true } }
        #endif
        .onChange(of: selection) { _, match in handoff.openMatch = match }
        // Unfolding iPhone Duo hands over the match the compact stack had open.
        .onAppear(perform: adoptHandoff)
        .onChange(of: handoff.pending) { _, _ in adoptHandoff() }
        #if DEBUG
        .onChange(of: model.isLoading) { _, loading in
            guard !loading, !model.matches.isEmpty, !appliedDebugRoute, selection == nil else { return }
            if DebugRoute.raw == "resume", let match = model.continueMatch {
                appliedDebugRoute = true
                select(match, autoplay: true)
            } else if let target = DebugRoute.target(in: model.filteredMatches) {
                appliedDebugRoute = true
                select(target)
            }
        }
        #endif
    }

    // MARK: - Sidebar

    /// `List(selection:)` on iOS only takes an optional binding, while the
    /// model's filter always has a value; tapping the selected row again hands
    /// back nil, which should keep the current category rather than clear it.
    private var filterSelection: Binding<SportFilter?> {
        Binding(get: { model.filter }, set: { value in if let value { model.filter = value } })
    }

    private var sidebar: some View {
        List(selection: filterSelection) {
            Section("分类") {
                ForEach(model.availableFilters) { filter in
                    Label {
                        Text(filter.rawValue)
                    } icon: {
                        Image(systemName: filter.systemImage ?? "sportscourt")
                    }
                    .badge(model.categoryCounts[filter] ?? 0)
                    .tag(filter)
                }
            }
        }
        .navigationTitle("leeguoo sports")
        .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
        .toolbar {
            #if targetEnvironment(macCatalyst)
            ToolbarItem {
                Button {
                    terminalLook = true
                } label: {
                    Label("终端外观", systemImage: "apple.terminal")
                }
                .help("切换到终端外观 ⇧⌘T")
            }
            #endif
            if appConfig.config.replay.enabled {
                ToolbarItem {
                    Button {
                        showsReplays = true
                    } label: {
                        Label("回看", systemImage: "play.rectangle.on.rectangle")
                    }
                }
            }
            ToolbarItem {
                Button {
                    showsRecordings = true
                } label: {
                    Label("录像", systemImage: "film.stack")
                }
            }
            ToolbarItem {
                Button {
                    showsSettings = true
                } label: {
                    Label("设置", systemImage: "gearshape.fill")
                }
            }
        }
    }

    // MARK: - Schedule

    private var schedule: some View {
        ZStack {
            TouchBackground()
            scheduleContent
        }
        .navigationTitle(model.filter == .all ? "今日比赛" : model.filter.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .navigationSplitViewColumnWidth(min: 300, ideal: 420, max: 620)
        .searchable(text: $model.searchText, placement: .navigationBarDrawer, prompt: "搜索球队或联赛")
        .searchSuggestions {
            if model.searchText.isEmpty {
                ForEach(model.leagueNames.prefix(12), id: \.self) { league in
                    Text(league).searchCompletion(league)
                }
            }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .disabled(model.isLoading)
            }
        }
    }

    @ViewBuilder
    private var scheduleContent: some View {
        if model.isLoading && model.matches.isEmpty {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(0..<8, id: \.self) { _ in TouchSkeletonRow() }
                }
                .padding(16)
            }
        } else if let errorMessage = model.errorMessage, model.matches.isEmpty {
            TouchStatusState(
                title: "暂时无法载入比赛",
                message: errorMessage,
                illustration: Illustration.offline,
                actionTitle: "重试",
                action: { Task { await model.refresh() } }
            )
        } else {
            list
        }
    }

    /// One card per row in a narrow pane, more as it widens. `.adaptive` does
    /// the counting, so multitasking and window resizing need no extra code.
    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: 320), spacing: 12, alignment: .top)]
    }

    private var isSearching: Bool { !model.searchText.isEmpty }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                summary.padding(.horizontal, 16)
                if !isSearching, let banner = appConfig.slot("home_banner") {
                    ConfigBanner(slot: banner).touchCard().padding(.horizontal, 16)
                }
                if !isSearching, model.filter != .recent, let match = model.continueMatch,
                   match.id != model.sections.heroMatch(now: now)?.id {
                    Button { select(match, autoplay: true) } label: { TouchContinueWatching(match: match) }
                        .buttonStyle(.plain).padding(.horizontal, 16)
                }

                if let errorMessage = model.errorMessage {
                    TouchNotice(
                        message: "赛程刷新失败：\(errorMessage) 下面仍是上次读取的赛程。",
                        actionTitle: "重试",
                        action: { Task { await model.refresh() } }
                    )
                    .padding(.horizontal, 16)
                }

                if isSearching {
                    grid(of: model.visibleMatches, emptyTitle: "没有匹配的比赛",
                         emptyMessage: "换个关键词试试，比如联赛名或球队简称。",
                         illustration: Illustration.search)
                } else if model.filteredMatches.isEmpty {
                    emptyFilterState
                } else {
                    let hero = SportFilter.tabs.contains(model.filter) ? model.sections.heroMatch(now: now) : nil
                    if let hero {
                        Button { select(hero) } label: { LiveHeroCard(match: hero, now: now) }
                            .buttonStyle(.plain)
                            .frame(maxWidth: 560)
                            .padding(.horizontal, 16)
                    }
                    ForEach(model.sections) { section in
                        let rows = section.matches.filter { $0.id != hero?.id }
                        if !rows.isEmpty {
                            Section {
                                grid(of: rows, emptyTitle: "", emptyMessage: nil, illustration: nil)
                            } header: {
                                sectionHeader(section)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 12)
        }
        .refreshable { await model.refresh() }
    }

    @ViewBuilder
    private func grid(of matches: [LiveMatch], emptyTitle: String,
                      emptyMessage: String?, illustration: String?) -> some View {
        if matches.isEmpty, !emptyTitle.isEmpty {
            TouchStatusState(title: emptyTitle, message: emptyMessage, illustration: illustration)
        } else {
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(matches) { match in
                    Button {
                        select(match)
                    } label: {
                        TouchMatchRow(match: match, now: now)
                            .overlay(
                                RoundedRectangle(cornerRadius: TouchMetrics.corner, style: .continuous)
                                    .strokeBorder(Palette.accent, lineWidth: selection?.id == match.id ? 2 : 0)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func sectionHeader(_ section: MatchSection) -> some View {
        TouchSectionHeader(section: section)
    }

    private var summary: some View {
        HStack {
            TouchListSummary(now: now)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var emptyFilterState: some View {
        switch model.filter {
        case .followed:
            TouchStatusState(
                title: "关注的球队今天没有比赛",
                message: "在比赛详情里点「关注」可以添加更多球队。",
                illustration: Illustration.noMatches
            )
        default:
            TouchStatusState(
                title: "这个分类今天没有比赛",
                message: "换一个分类，或下拉刷新看看最新赛程。",
                illustration: Illustration.noMatches
            )
        }
    }

    /// Pinned trailing keeps 完成 at the top of iPhone Duo's side bar, under
    /// the status bar, the way the system's own sheets place it.
    private var donePlacement: ToolbarItemPlacement {
        if #available(iOS 27.0, *) { return .topBarPinnedTrailing }
        return .confirmationAction
    }

    private func adoptHandoff() {
        guard handoff.pending != nil, let match = handoff.take() else { return }
        select(match, autoplay: false)
    }

    private func select(_ match: LiveMatch, autoplay: Bool = true) {
        selectionAutoplay = autoplay
        selectionToken = UUID()
        selection = match
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if let selection {
            MatchDetailScreen(match: selection, preferences: preferences, autoplay: selectionAutoplay)
                // Rebuild the screen (and its playback model) when the viewer
                // picks a different match; without an identity the pane keeps
                // the first match's channels.
                .id(selectionToken)
        } else {
            ZStack {
                TouchBackground()
                VStack(spacing: 16) {
                    Image("BrandMark")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 72)
                        .opacity(0.85)
                    Text("选择一场比赛")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Palette.primaryText)
                    Text("左侧选分类，中间选比赛，这里挑线路开播。")
                        .font(.subheadline)
                        .foregroundStyle(Palette.secondaryText)
                }
            }
        }
    }
}
