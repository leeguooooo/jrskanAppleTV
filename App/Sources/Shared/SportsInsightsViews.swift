import AVKit
import Combine
import SwiftUI

extension ScenePhase {
    /// On the Mac the scene turns inactive as soon as another app is in front,
    /// with the match still on screen; only the background stops live data.
    var showsLiveData: Bool { self != .background }
}

/// Kept on the match route, independent of whether the data panel is open.
struct SportsInsightsLifecycle: ViewModifier {
    @ObservedObject var model: MatchInsightsModel
    let match: LiveMatch
    let channels: [MatchSource]
    @Environment(\.scenePhase) private var scenePhase
    func body(content: Content) -> some View {
        content.task(id: "\(scenePhase.showsLiveData)-\(channels.map(\.id).joined(separator: ","))") {
            guard scenePhase.showsLiveData else { return }
            await model.watch(match: match, channels: channels)
        }
    }
}

private enum SportsDataTab: String, CaseIterable {
    case overview = "本场概况"
    case players = "球员数据"
}

private enum SportsDataStyle {
    static let left = Palette.home
    static let right = Palette.away
    static let line = Palette.hairline
    #if os(tvOS)
    static let rowHeight: CGFloat = 50
    static let playerWidth: CGFloat = 196
    static let cellWidth: CGFloat = 63
    static let teamWidth: CGFloat = 130
    static let valueSize: CGFloat = 26
    static let tableSize: CGFloat = 22
    static let gap: CGFloat = 28
    #else
    static let rowHeight: CGFloat = 38
    static let playerWidth: CGFloat = 108
    static let cellWidth: CGFloat = 50
    static let teamWidth: CGFloat = 80
    static let valueSize: CGFloat = 15
    static let tableSize: CGFloat = 14
    static let gap: CGFloat = 18
    #endif
}

/// Values are parsed only for the comparison bars; the provider's original
/// strings remain the visible source of truth, including zero and missing data.
struct SportsStatComparison {
    let left: Double
    let right: Double
    init?(row: [String]) {
        func number(_ text: String?) -> Double? {
            guard let text, let match = text.regexCaptures(#"^\s*([0-9]+(?:\.[0-9]+)?)"#).first?[safe: 1],
                  let value = Double(match), value.isFinite else { return nil }
            return value
        }
        guard let left = number(row[safe: 1]), let right = number(row[safe: 2]) else { return nil }
        self.left = left; self.right = right
    }
    var leftShare: Double { left + right == 0 ? 0.5 : left / (left + right) }
}

struct SportsStatsContent: View {
    @ObservedObject var model: MatchInsightsModel
    /// Off where the screen already shows the score above the statistics.
    var showsScoreboard = true
    /// One quiet line instead of the large placeholder while there is no
    /// data, for screens where the statistics are not the main content.
    var compactWhenEmpty = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: SportsDataTab = .overview
    @State private var selectedTeam = 0
    /// How far the player table is scrolled sideways; its pinned header follows.
    @State private var tableOffset: CGFloat = 0
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        // The player table's header pins to the top of the enclosing scroll
        // view, so a column keeps its name however far down the list goes.
        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
            if let snapshot = model.snapshot {
                if showsScoreboard { scoreboard(snapshot).padding(.bottom, SportsDataStyle.gap) }
                tabBar.padding(.bottom, SportsDataStyle.gap)
                if tab == .overview {
                    if let periods = snapshot.periodTable { periodScores(periods).padding(.bottom, SportsDataStyle.gap) }
                    if let comparison = snapshot.comparisonTable { teamComparison(comparison, snapshot: snapshot) }
                    if snapshot.periodTable == nil && snapshot.comparisonTable == nil { noStatistics }
                } else {
                    playerStatistics(snapshot)
                }
                Text(footnote(snapshot))
                    .font(.caption).foregroundStyle(Palette.secondaryText)
                    .padding(.top, SportsDataStyle.gap)
            } else if compactWhenEmpty {
                Label(model.status, systemImage: "chart.bar.xaxis")
                    .font(.footnote).foregroundStyle(Palette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "chart.bar.xaxis").font(.largeTitle).foregroundStyle(Palette.accent)
                    Text(model.status).font(.subheadline).foregroundStyle(Palette.secondaryText)
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            }
        }
        #if DEBUG
        .onAppear { if CommandLine.arguments.contains("-stats-players") { tab = .players } }
        #endif
        .task(id: "\(scenePhase.showsLiveData)-\(model.mid ?? "")") {
            guard scenePhase.showsLiveData else { return }
            await model.refresh()
        }
        .foregroundStyle(Palette.primaryText)
        .frame(maxWidth: 1200)
        .frame(maxWidth: .infinity)
    }

    /// Where the numbers come from and how fresh they are; it updates itself
    /// every ten seconds, so there is no refresh button.
    private func footnote(_ snapshot: SportsSnapshot) -> String {
        let time = snapshot.updatedAt.formatted(date: .omitted, time: .standard)
        return model.status.isEmpty ? "\(snapshot.sourceName) · \(time) 更新" : "\(model.status) · \(time)"
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(SportsDataTab.allCases, id: \.self) { item in
                Button { tab = item } label: {
                    VStack(spacing: 12) {
                        Text(item.rawValue).font(.headline)
                        Rectangle().fill(tab == item ? Palette.accent : .clear).frame(width: 56, height: 3)
                    }
                    .foregroundStyle(tab == item ? Palette.primaryText : Palette.secondaryText)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                #if os(tvOS)
                .buttonStyle(PanelTabStyle())
                #else
                .buttonStyle(.plain)
                #endif
                .accessibilityAddTraits(tab == item ? [.isSelected] : [])
            }
        }
        .overlay(alignment: .bottom) { Rectangle().fill(SportsDataStyle.line).frame(height: 1) }
    }

    private func scoreboard(_ snapshot: SportsSnapshot) -> some View {
        let scores = snapshot.score.components(separatedBy: ":").map { $0.trimmingCharacters(in: .whitespaces) }
        return Group {
        if verticalSizeClass == .compact {
            // The side panel beside the picture is only ~360 pt wide: the
            // score stays on one line and the names shrink before it wraps.
            HStack(spacing: 8) {
                TeamCrest(url: snapshot.leftBadge, teamName: snapshot.left, size: 26)
                Text(snapshot.left).font(.subheadline).lineLimit(1).minimumScaleFactor(0.6)
                Spacer(minLength: 4)
                VStack(spacing: 2) {
                    HStack(spacing: 6) {
                        LEDScore(text: scores[safe: 0] ?? "—", size: 30)
                        Text(":").font(BrandFont.score(24)).foregroundStyle(Palette.tertiaryText)
                        LEDScore(text: scores[safe: 1] ?? "—", size: 30)
                    }
                    .lineLimit(1).fixedSize()
                    .accessibilityLabel("比分 \(snapshot.score)")
                    Text(snapshot.period).font(.caption).foregroundStyle(Palette.secondaryText)
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
                .layoutPriority(1)
                Spacer(minLength: 4)
                Text(snapshot.right).font(.subheadline).lineLimit(1).minimumScaleFactor(0.6)
                TeamCrest(url: snapshot.rightBadge, teamName: snapshot.right, size: 26)
            }
            .padding(10).background(Palette.card, in: RoundedRectangle(cornerRadius: 8))
        } else {
        VStack(spacing: 18) {
            Text(snapshot.period).font(.subheadline.weight(.semibold)).foregroundStyle(Palette.live)
            HStack(alignment: .center, spacing: 14) {
                scoreTeam(snapshot.left, badge: snapshot.leftBadge, tint: SportsDataStyle.left)
                HStack(spacing: 10) {
                    LEDScore(text: scores[safe: 0] ?? "—", size: scoreSize)
                    Text(":").font(BrandFont.score(scoreSize)).foregroundStyle(Palette.tertiaryText)
                    LEDScore(text: scores[safe: 1] ?? "—", size: scoreSize)
                }
                .lineLimit(1).fixedSize(horizontal: true, vertical: false).layoutPriority(1)
                .accessibilityLabel("比分 \(snapshot.score)")
                scoreTeam(snapshot.right, badge: snapshot.rightBadge, tint: SportsDataStyle.right)
            }
        }
        .padding(.vertical, 22).padding(.horizontal, 14)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 8))
        }
        }
    }

    private var scoreSize: CGFloat {
        #if os(tvOS)
        return 84
        #else
        return 48
        #endif
    }

    private func scoreTeam(_ name: String, badge: URL?, tint: Color) -> some View {
        VStack(spacing: 8) {
            TeamCrest(url: badge, teamName: name, size: crestSize)
            Text(name).font(.subheadline.weight(.semibold)).lineLimit(2).multilineTextAlignment(.center)
            Rectangle().fill(tint).frame(width: 24, height: 3)
        }
        .frame(maxWidth: .infinity)
    }
    private var crestSize: CGFloat {
        #if os(tvOS)
        return 72
        #else
        return 42
        #endif
    }

    private func sectionTitle(_ text: String) -> some View {
        HStack(spacing: 9) {
            Rectangle().fill(Palette.accent).frame(width: 3, height: 16)
            Text(text).font(.headline)
        }
    }

    private func periodScores(_ table: SportsTable) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("分节得分")
            GeometryReader { geometry in
                let width = max(34, (geometry.size.width - SportsDataStyle.teamWidth) / CGFloat(max(1, table.headers.count - 1)))
                ScrollView(.horizontal) {
                    VStack(spacing: 0) {
                        periodRow(table.headers, cellWidth: width, header: true)
                        let unplayed = Self.unplayedColumns(table)
                        ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                            periodRow(row.enumerated().map { unplayed.contains($0.offset) ? "–" : $0.element }, cellWidth: width, header: false)
                        }
                    }
                    .font(.subheadline.monospacedDigit())
                }
                #if os(tvOS)
                .focusable()
                #endif
            }
            .frame(height: SportsDataStyle.rowHeight * CGFloat(table.rows.count + 1))
        }
    }

    /// Quarters still to come arrive as 0 for both sides. Only trailing ones
    /// count: a scoreless half in football is a real 0.
    private static func unplayedColumns(_ table: SportsTable) -> Set<Int> {
        guard table.headers.count >= 6 else { return [] }
        var columns = Set<Int>()
        for column in stride(from: table.headers.count - 2, through: 2, by: -1) {
            guard table.rows.allSatisfy({ ["0", "", "-", "—"].contains($0[safe: column] ?? "0") }) else { break }
            columns.insert(column)
        }
        return columns
    }

    private func periodRow(_ row: [String], cellWidth: CGFloat, header: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(row.enumerated()), id: \.offset) { index, value in
                Text(value).fontWeight(header || index == row.count - 1 ? .semibold : .regular)
                    .foregroundStyle(header ? Palette.secondaryText : Palette.primaryText)
                    .frame(width: index == 0 ? SportsDataStyle.teamWidth : cellWidth, height: SportsDataStyle.rowHeight,
                           alignment: index == 0 ? .leading : .center)
                    .background(index == row.count - 1 ? Palette.accent.opacity(0.08) : .clear)
            }
        }
        .background(header ? Palette.surface : .clear)
        .overlay(alignment: .bottom) { Rectangle().fill(SportsDataStyle.line).frame(height: 0.5) }
    }

    private func teamComparison(_ table: SportsTable, snapshot: SportsSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("球队对比")
            HStack {
                Label(snapshot.left, systemImage: "circle.fill").foregroundStyle(SportsDataStyle.left)
                Spacer()
                Label(snapshot.right, systemImage: "circle.fill").foregroundStyle(SportsDataStyle.right)
            }.font(.caption.weight(.semibold))
            ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                VStack(spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(row[safe: 1] ?? "—").font(BrandFont.numeric(SportsDataStyle.valueSize, relativeTo: .subheadline)).foregroundStyle(Palette.primaryText)
                        Spacer(minLength: 4)
                        Text(row[safe: 0] ?? "").font(.caption).foregroundStyle(Palette.secondaryText)
                        Spacer(minLength: 4)
                        Text(row[safe: 2] ?? "—").font(BrandFont.numeric(SportsDataStyle.valueSize, relativeTo: .subheadline)).foregroundStyle(Palette.primaryText)
                    }
                    .font(.subheadline.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
                    if let metric = SportsStatComparison(row: row) {
                        GeometryReader { geometry in
                            HStack(spacing: 3) {
                                RoundedRectangle(cornerRadius: 2).fill(SportsDataStyle.left).frame(width: max(0, geometry.size.width - 3) * CGFloat(metric.leftShare))
                                RoundedRectangle(cornerRadius: 2).fill(SportsDataStyle.right)
                            }
                            // Nothing on either side is an empty bar, not a draw.
                            .opacity(metric.left + metric.right == 0 ? 0 : 1)
                            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 2))
                        }.frame(height: 5)
                    }
                }
                .accessibilityElement(children: .combine)
                #if os(tvOS)
                .padding(8).modifier(FocusRow())
                #endif
            }
        }
    }

    @ViewBuilder
    private func playerStatistics(_ snapshot: SportsSnapshot) -> some View {
        let tables = snapshot.playerTables
        if tables.isEmpty { noStatistics } else {
            HStack(spacing: 10) {
                ForEach(Array(tables.enumerated()), id: \.offset) { index, table in
                    Button { selectedTeam = index } label: {
                        Text(table.title.components(separatedBy: " · ").first ?? table.title)
                            .font(.subheadline.weight(.semibold))
                            .padding(.vertical, 8).padding(.horizontal, 16)
                            .background(selectedTeam == index ? Palette.accent.opacity(0.16) : Palette.surface,
                                        in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selectedTeam == index ? Palette.accent : .clear))
                    }
                    #if os(tvOS)
                    .buttonStyle(PanelTabStyle())
                    #else
                    .buttonStyle(.plain)
                    #endif
                    .accessibilityAddTraits(selectedTeam == index ? [.isSelected] : [])
                }
            }
            .padding(.bottom, SportsDataStyle.gap)
            let table = shownColumns(tables[min(selectedTeam, tables.count - 1)])
            let played = table.rows.filter(SportsTable.hasPlayed)
            let rows = played.isEmpty ? table.rows : played
            Section {
                playerRows(rows)
                let bench = played.isEmpty ? [] : table.rows.filter { !SportsTable.hasPlayed($0) }.compactMap(\.first)
                if !bench.isEmpty {
                    Text("未上场：" + bench.joined(separator: "、"))
                        .font(.caption).foregroundStyle(Palette.secondaryText).padding(.top, 12)
                }
            } header: { playerHeader(table) }
        }
    }

    /// The remote has no easy way to pan a table sideways: on the TV show the
    /// columns that matter, all at once.
    private func shownColumns(_ table: SportsTable) -> SportsTable {
        #if os(tvOS)
        let wanted = ["时间", "得分", "篮板", "助攻", "投篮", "三分", "+/-"]
        let columns = [0] + wanted.compactMap { table.headers.firstIndex(of: $0) }
        guard columns.count > 3 else { return table }
        return SportsTable(title: table.title, headers: columns.map { table.headers[$0] },
                           rows: table.rows.map { row in columns.map { row[safe: $0] ?? "—" } }, sourceName: table.sourceName)
        #else
        return table
        #endif
    }

    private func playerHeader(_ table: SportsTable) -> some View {
        HStack(spacing: 0) {
            playerCell(table.headers.first ?? "球员", column: 0, header: true, total: false)
            playerDataRow(Array(table.headers.dropFirst()), header: true, total: false)
                .fixedSize()
                .offset(x: -tableOffset)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .clipped()
        }
        .font(BrandFont.numeric(SportsDataStyle.tableSize, relativeTo: .subheadline))
        .background(Palette.card)
    }

    @ViewBuilder
    private func playerRows(_ rows: [[String]]) -> some View {
        #if os(tvOS)
        // Each row takes focus, which is what scrolls a list on the TV.
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                HStack(spacing: 0) {
                    playerCell(row.first ?? "—", column: 0, header: false, total: row.first == "统计")
                    playerDataRow(Array(row.dropFirst()), header: false, total: row.first == "统计")
                    Spacer(minLength: 0)
                }
                .background(index.isMultiple(of: 2) ? Color.clear : Palette.surface.opacity(0.5))
                .modifier(FocusRow())
            }
        }
        .font(BrandFont.numeric(SportsDataStyle.tableSize, relativeTo: .subheadline))
        #else
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    playerCell(row.first ?? "—", column: 0, header: false, total: row.first == "统计")
                        .background(index.isMultiple(of: 2) ? Color.clear : Palette.surface.opacity(0.5))
                }
            }
            .background(Palette.card)
            .overlay(alignment: .trailing) { Rectangle().fill(SportsDataStyle.line).frame(width: 1) }
            ScrollView(.horizontal) {
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        playerDataRow(Array(row.dropFirst()), header: false, total: row.first == "统计")
                            .background(index.isMultiple(of: 2) ? Color.clear : Palette.surface.opacity(0.5))
                    }
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    -proxy.frame(in: .scrollView(axis: .horizontal)).minX
                } action: { tableOffset = $0 }
            }
            .scrollIndicators(.hidden)
        }
        .font(BrandFont.numeric(SportsDataStyle.tableSize, relativeTo: .subheadline))
        #endif
    }

    private func playerDataRow(_ row: [String], header: Bool, total: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(row.enumerated()), id: \.offset) { index, value in
                playerCell(value, column: index + 1, header: header, total: total)
            }
        }
    }

    private func playerCell(_ value: String, column: Int, header: Bool, total: Bool) -> some View {
        Text(value).fontWeight(header || total || column == 2 ? .semibold : .regular)
            .foregroundStyle(header ? Palette.secondaryText : (column == 2 ? Palette.accent : Palette.primaryText))
            .lineLimit(column == 0 ? 2 : 1).minimumScaleFactor(0.75)
            .frame(width: column == 0 ? SportsDataStyle.playerWidth : SportsDataStyle.cellWidth,
                   height: SportsDataStyle.rowHeight, alignment: column == 0 ? .leading : .center)
            .padding(.leading, column == 0 ? 8 : 0)
            .background(header || total ? Palette.surface : Color.clear)
            .overlay(alignment: .bottom) { Rectangle().fill(SportsDataStyle.line).frame(height: 0.5) }
    }

    private var noStatistics: some View {
        Text("暂无本场技术统计").font(.subheadline).foregroundStyle(Palette.secondaryText)
            .frame(maxWidth: .infinity, minHeight: 100)
    }
}

#if os(tvOS)
/// The system's focused look is a white plate, unreadable under this panel's
/// light text; use the app's own amber.
private struct PanelTabStyle: ButtonStyle {
    private struct Plate: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var isFocused
        var body: some View {
            configuration.label
                .padding(.vertical, 8)
                .background(isFocused ? Palette.accent.opacity(0.28) : .clear, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(isFocused ? Palette.accent : .clear, lineWidth: 3))
        }
    }
    func makeBody(configuration: Configuration) -> some View { Plate(configuration: configuration) }
}

/// A line of text the remote can land on, so the list scrolls.
private struct FocusRow: ViewModifier {
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        content
            .background(focused ? Palette.accent.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .focusable()
            .focused($focused)
    }
}
#endif

/// The score on one line, for the head of a panel beside the picture.
struct SportsScoreLine: View {
    @ObservedObject var model: MatchInsightsModel
    /// Shown while there are no statistics.
    var title = "比赛数据"
    #if os(tvOS)
    private let crest: CGFloat = 48, digits: CGFloat = 48
    #else
    private let crest: CGFloat = 26, digits: CGFloat = 30
    #endif

    var body: some View {
        if let snapshot = model.snapshot {
            HStack(spacing: 8) {
                TeamCrest(url: snapshot.leftBadge, teamName: snapshot.left, size: crest)
                Text(snapshot.left).lineLimit(1).minimumScaleFactor(0.6)
                Spacer(minLength: 4)
                VStack(spacing: 0) {
                    LEDScore(text: snapshot.score, size: digits).fixedSize()
                        .accessibilityLabel("比分 \(snapshot.score)")
                    Text(snapshot.period).font(.caption2).foregroundStyle(Palette.live).lineLimit(1)
                }
                .layoutPriority(1)
                Spacer(minLength: 4)
                Text(snapshot.right).lineLimit(1).minimumScaleFactor(0.6)
                TeamCrest(url: snapshot.rightBadge, teamName: snapshot.right, size: crest)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Palette.primaryText)
        } else {
            // The heading face only has the characters of fixed titles.
            Text(title).font(title == "比赛数据" ? BrandFont.heading(19, relativeTo: .headline) : .headline)
                .lineLimit(1)
                .foregroundStyle(Palette.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SportsStatsSheet: View {
    @ObservedObject var model: MatchInsightsModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView { SportsStatsContent(model: model).padding(panelPadding) }
                .background(Palette.backgroundBottom)
                .navigationTitle("比赛数据")
                #if !os(tvOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        #if os(tvOS)
        .onExitCommand { dismiss() }
        #endif
    }
    private var panelPadding: CGFloat {
        #if os(tvOS)
        return 48
        #else
        return 16
        #endif
    }
}

/// Hosting controllers on a UIKit-presented player sit outside the SwiftUI
/// scene, where `scenePhase` stays `.background` forever. Feed it from the
/// application lifecycle so views inside behave as they do in a scene.
struct UIKitHostedScene<Content: View>: View {
    @State private var phase = Self.currentPhase
    @ViewBuilder var content: Content

    var body: some View {
        content
            .environment(\.scenePhase, phase)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in phase = .active }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in phase = .inactive }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in phase = .background }
    }

    private static var currentPhase: ScenePhase {
        switch UIApplication.shared.applicationState {
        case .active: return .active
        case .inactive: return .inactive
        default: return .background
        }
    }
}

struct SportsDanmakuOverlay: View {
    @ObservedObject var model: MatchInsightsModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        DanmakuCanvas(comments: model.comments, enabled: model.danmakuEnabled && scenePhase.showsLiveData)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: "\(model.mid ?? "")-\(model.danmakuEnabled)-\(scenePhase.showsLiveData)") {
                guard scenePhase.showsLiveData else { return }
                await model.watchComments()
            }
    }
}

private struct DanmakuCanvas: UIViewRepresentable {
    let comments: [SportsComment]
    let enabled: Bool
    func makeUIView(context: Context) -> DanmakuView { DanmakuView() }
    func updateUIView(_ view: DanmakuView, context: Context) { view.update(comments: comments, enabled: enabled) }
    static func dismantleUIView(_ uiView: DanmakuView, coordinator: ()) { uiView.stop() }
}

/// Three lanes, one new comment every 2.5 seconds, capped at 20 queued texts.
/// View animation is independent of AVPlayer and never receives remote input.
private final class DanmakuView: UIView {
    private var queue: [SportsComment] = []
    private var seen: [String] = []
    private var timer: Timer?
    private var lane = 0
    private var enabled = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    deinit { timer?.invalidate() }

    func update(comments: [SportsComment], enabled: Bool) {
        self.enabled = enabled
        guard enabled else { stop(); return }
        for comment in comments where !seen.contains(comment.id) && !Self.shown.contains(comment.id) {
            queue.append(comment); seen.append(comment.id)
        }
        queue = Array(queue.suffix(20)); seen = Array(seen.suffix(500))
        startTimer()
    }

    /// Comments already flown across any overlay. Opening the data panel or
    /// turning the phone builds a new overlay; without this it would replay
    /// the last few comments.
    private static var shown: [String] = []

    /// Covered by the data panel on tvOS, the overlay leaves the window and
    /// comes back when the panel closes; carry on from the same queue then
    /// instead of waiting silently for the next batch.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            timer?.invalidate(); timer = nil
            subviews.forEach { $0.layer.removeAllAnimations(); $0.removeFromSuperview() }
        } else if enabled {
            startTimer()
        }
    }

    private func startTimer() {
        guard timer == nil, window != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in self?.emit() }
    }

    func stop() {
        timer?.invalidate(); timer = nil; queue = []
        subviews.forEach { $0.layer.removeAllAnimations(); $0.removeFromSuperview() }
    }

    private func emit() {
        guard enabled, window != nil, bounds.width > 100, !queue.isEmpty else { return }
        queue.removeAll { Date().timeIntervalSince($0.postedAt) > 120 }
        guard !queue.isEmpty else { return }
        let comment = queue.removeFirst()
        Self.shown.append(comment.id); Self.shown = Array(Self.shown.suffix(500))
        let label = UILabel()
        label.text = comment.text
        #if os(tvOS)
        label.font = .systemFont(ofSize: 27, weight: .semibold)
        let lineHeight: CGFloat = 42
        #else
        label.font = .systemFont(ofSize: 17, weight: .semibold)
        let lineHeight: CGFloat = 29
        #endif
        label.textColor = .white.withAlphaComponent(0.88)
        label.shadowColor = .black; label.shadowOffset = CGSize(width: 1, height: 1)
        label.sizeToFit()
        // Keep each lane's occupancy under 7.5 seconds, including long texts.
        label.frame.origin = CGPoint(x: bounds.width, y: max(70, bounds.height * 0.17) + CGFloat(lane) * lineHeight)
        lane = (lane + 1) % 3
        addSubview(label)
        UIView.animate(withDuration: 7, delay: 0, options: [.curveLinear, .allowUserInteraction]) {
            label.frame.origin.x = -label.bounds.width
        } completion: { _ in label.removeFromSuperview() }
    }
}
