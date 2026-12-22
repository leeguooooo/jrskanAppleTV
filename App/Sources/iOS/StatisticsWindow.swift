#if targetEnvironment(macCatalyst)
import SwiftUI
import UIKit

/// Mac only: score, team and player statistics of one match in a window of
/// their own, so the picture keeps its full size. It polls on its own and
/// carries on with the player closed or covered, like the comments window.
enum StatisticsWindow {
    static let sceneID = "statistics"

    /// A replay's statistics belong to the fixture it was matched with, which
    /// only its player knows.
    @MainActor static var replays: [String: MatchInsightsModel] = [:]

    /// Opens the window, or brings the one already open to the front.
    @MainActor static func open(_ model: MatchPlaybackModel, with openWindow: OpenWindowAction) {
        if model.isReplay {
            replays[model.match.id] = model.insights
        } else if model.channels != nil {
            CommentsWindow.channels[model.match.id] = model.resolvedChannels
        }
        openWindow(id: sceneID, value: model.match.id)
    }
}

struct StatisticsWindowScreen: View {
    let matchID: String?
    @EnvironmentObject private var listModel: MatchListModel
    @ObservedObject private var session = PlayerSession.shared
    @StateObject private var insights = MatchInsightsModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var window = MacWindowHandle()
    @State private var pinned = false
    @State private var channels: [MatchSource]?

    private var replay: MatchInsightsModel? { matchID.flatMap { StatisticsWindow.replays[$0] } }

    private var match: LiveMatch? {
        guard let matchID else { return nil }
        if let current = listModel.matches.first(where: { $0.id == matchID }) { return current }
        if let playing = session.model?.match, playing.id == matchID { return playing }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                SportsScoreLine(model: replay ?? insights,
                                title: match.map { "\($0.homeTeam) vs \($0.awayTeam)" } ?? "比赛数据")
                Button { pinned = window.setFloating(!pinned) } label: {
                    Image(systemName: pinned ? "pin.fill" : "pin")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(pinned ? Palette.accent : Palette.secondaryText)
                        .frame(width: 28, height: 28)
                        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(pinned ? "取消置顶" : "置顶")
                .help(pinned ? "取消置顶" : "盖在其他窗口上面")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            ScrollView {
                if replay == nil, match == nil {
                    Text(listModel.isLoading ? "正在读取赛程…" : "这场比赛已不在赛程里")
                        .font(.subheadline).foregroundStyle(Palette.secondaryText)
                        .frame(maxWidth: .infinity, minHeight: 180)
                } else {
                    SportsStatsContent(model: replay ?? insights, showsScoreboard: false)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                }
            }
        }
        .background(TouchBackground())
        .background(WindowProbe { scene in
            scene.sizeRestrictions?.minimumSize = CGSize(width: 380, height: 320)
            scene.sizeRestrictions?.maximumSize = CGSize(width: 900, height: 1600)
            // The system otherwise opens it at whatever size it last guessed.
            let frame = scene.effectiveGeometry.systemFrame
            scene.requestGeometryUpdate(.Mac(systemFrame: CGRect(origin: frame.origin, size: CGSize(width: 460, height: 720)))) { _ in }
            scene.titlebar?.titleVisibility = .hidden
            scene.titlebar?.toolbar = nil
            window.attach(scene, title: "数据")
        })
        // A window restored at launch, or opened before the match screen has
        // its channels, looks them up itself: they carry the provider's event ID.
        .task(id: "\(matchID ?? "")-\(match != nil)") {
            guard replay == nil, let match, channels == nil else { return }
            if let known = CommentsWindow.channels[match.id] { channels = known; return }
            let loader = MatchPlaybackModel(match: match, preferences: listModel.preferences)
            await loader.loadChannels()
            guard !Task.isCancelled else { return }
            channels = loader.resolvedChannels
            CommentsWindow.channels[match.id] = loader.resolvedChannels
        }
        .task(id: "\(matchID ?? "")-\(match != nil)-\(channels?.count ?? -1)-\(scenePhase.showsLiveData)") {
            guard replay == nil, scenePhase.showsLiveData, let match, let channels else { return }
            await insights.watch(match: match, channels: channels)
        }
    }
}
#endif
