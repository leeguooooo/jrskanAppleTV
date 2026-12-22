import AVFoundation
import AVKit
import SwiftUI

/// Presents `AVPlayerViewController` modally from the enclosing screen's own
/// view controller.
///
/// The modal part is load-bearing. Embedded as a child controller — inside a
/// `fullScreenCover`, say — it eats the Menu button without acting on it:
/// SwiftUI's `onExitCommand` never fires, a press gesture recogniser on its view
/// never fires, and Menu falls through to the system, which quits the app
/// instead of going back. Presented properly, tvOS gives Menu its standard
/// dismissal behaviour and reports it through the delegate.
struct PlayerPresenter: UIViewControllerRepresentable {
    @Binding var request: PlaybackRequest?
    let match: LiveMatch
    @ObservedObject var insights: MatchInsightsModel
    let channels: [MatchSource]
    let onSelectChannel: (Int) -> Void
    let onStall: (UUID, String) -> Void
    let onConfirmed: (UUID, TimeInterval) -> Void
    let onStop: () -> Void
    /// Replays: the "channels" are uploads, there is no danmaku, the position
    /// is reported for resuming and reaching the end is not a failure.
    var isReplay = false
    var onPosition: (Double, Double?) -> Void = { _, _ in }
    var onFinished: () -> Void = {}

    func makeUIViewController(context: Context) -> UIViewController {
        UIViewController()
    }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSelectChannel = onSelectChannel
        coordinator.onStall = onStall
        coordinator.onConfirmed = onConfirmed
        coordinator.onDismiss = onStop
        coordinator.insights = insights
        coordinator.onPosition = onPosition
        coordinator.onFinished = isReplay ? onFinished : nil

        guard let request else {
            coordinator.dismissIfPresenting(from: host)
            return
        }

        coordinator.show(
            request,
            from: host,
            metadata: metadataItems(for: request),
            menuItems: menuItems(currentIndex: request.index, statsPresenter: { coordinator.presentStatistics() })
        )
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    // MARK: - Player furniture

    /// Channel switching lives in the transport bar so the viewer never has to
    /// back out to the detail screen mid-match.
    private func menuItems(currentIndex: Int, statsPresenter: (() -> Void)?) -> [UIMenuElement] {


        let actions = channels.enumerated().map { index, source -> UIAction in
            let action = UIAction(title: source.name) { _ in
                guard index != currentIndex else { return }
                onSelectChannel(index)
            }
            action.state = index == currentIndex ? .on : .off
            return action
        }

        let toggle = UIAction(title: insights.danmakuEnabled ? "关闭弹幕" : "开启弹幕",
                              // Not a captions bubble: that is the system's own subtitles button.
                              image: UIImage(systemName: insights.danmakuEnabled ? "text.bubble.fill" : "text.bubble")) { _ in
            insights.danmakuEnabled.toggle()
        }
        let stats = UIAction(title: "比赛数据", image: UIImage(systemName: "chart.bar.xaxis")) { _ in
            // Present on the active native player, preserving tvOS Menu handling.
            statsPresenter?()
        }
        var items: [UIMenuElement] = channels.count > 1
            // A menu needs an image to get a button in the transport bar.
            ? [UIMenu(title: isReplay ? "选择视频" : "切换线路",
                      image: UIImage(systemName: isReplay ? "list.and.film" : "antenna.radiowaves.left.and.right"),
                      options: .singleSelection, children: actions)] : []
        if insights.mid != nil && !isReplay { items.append(toggle) }
        items.append(stats)
        return items
    }

    /// Populates the tvOS Info panel. Without this the panel shows the bare
    /// stream URL, which is the clearest tell of an unfinished player.
    private func metadataItems(for request: PlaybackRequest) -> [AVMetadataItem] {
        if isReplay {
            return [
                metadataItem(.commonIdentifierTitle, value: "\(match.homeTeam) vs \(match.awayTeam) 回看"),
                metadataItem(.iTunesMetadataTrackSubTitle, value: request.sourceName),
                metadataItem(.commonIdentifierDescription, value: "录像来自微博网友上传 · 共 \(channels.count) 个视频")
            ].compactMap { $0 }
        }
        return [
            metadataItem(.commonIdentifierTitle,
                         value: "\(match.homeTeam) vs \(match.awayTeam)"),
            metadataItem(.iTunesMetadataTrackSubTitle,
                         value: "\(match.league) · \(request.sourceName)"),
            metadataItem(.commonIdentifierDescription,
                         value: "\(match.time) 开赛 · 共 \(channels.count) 条线路")
        ].compactMap { $0 }
    }

    private func metadataItem(_ identifier: AVMetadataIdentifier, value: String) -> AVMetadataItem? {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value as NSString
        item.extendedLanguageTag = "und"
        return item.copy() as? AVMetadataItem
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        var onSelectChannel: (Int) -> Void = { _ in }
        var onStall: (UUID, String) -> Void = { _, _ in }
        var onConfirmed: (UUID, TimeInterval) -> Void = { _, _ in }
        var onDismiss: () -> Void = {}
        var onPosition: (Double, Double?) -> Void = { _, _ in }
        /// Set for replays only: the item playing to its end.
        var onFinished: (() -> Void)?

        var insights: MatchInsightsModel?
        private var commentsHost: UIHostingController<UIKitHostedScene<SportsDanmakuOverlay>>?

        /// The statistics sit beside the picture, which shrinks to make room
        /// and keeps playing. A sheet over the player hid the match, and the
        /// watchdog, seeing no picture, reconnected the stream behind it.
        func presentStatistics() {
            guard let insights, let controller, controller.presentedViewController == nil else { return }
            let panel = UIHostingController(rootView: UIKitHostedScene {
                StatisticsSidePanel(model: insights) { [weak self] in self?.dismissStatistics() }
            })
            panel.view.backgroundColor = .clear
            panel.modalPresentationStyle = .overFullScreen
            panel.modalTransitionStyle = .crossDissolve
            controller.present(panel, animated: true)
            controller.view.superview?.backgroundColor = .black
            // The click that brought up the transport bar also paused the match.
            if onFinished == nil { controller.player?.play() }
            let bounds = controller.view.bounds
            let scale = (bounds.width - StatisticsSidePanel.width) / bounds.width
            UIView.animate(withDuration: 0.3) {
                controller.view.transform = CGAffineTransform(translationX: -StatisticsSidePanel.width / 2, y: 0)
                    .scaledBy(x: scale, y: scale)
            }
        }

        private func dismissStatistics() {
            guard let controller else { return }
            controller.presentedViewController?.dismiss(animated: true)
            UIView.animate(withDuration: 0.3) { controller.view.transform = .identity }
        }

        private weak var controller: AVPlayerViewController?
        private var shownRequestID: UUID?
        private var stallWatchdog: Task<Void, Never>?
        private let endObserver = PlaybackEndObserver()

        func show(
            _ request: PlaybackRequest,
            from host: UIViewController,
            metadata: [AVMetadataItem],
            menuItems: [UIMenuElement]
        ) {
            guard shownRequestID != request.id else {
                controller?.transportBarCustomMenuItems = menuItems
                return
            }
            shownRequestID = request.id

            if let current = controller, current.presentingViewController == nil || current.isBeingDismissed {
                // Off screen or on its way out (Menu pressed a moment ago, or
                // a presentation that never landed). Swapping the new stream
                // into it would play it where nobody can see it, and the play
                // button would look dead; present a fresh player instead.
                current.player?.pause()
                current.player = nil
                controller = nil
            }

            let item = AVPlayerItem(url: request.url)
            item.externalMetadata = metadata
            let player = AVPlayer(playerItem: item)
            player.allowsExternalPlayback = true
            if let start = request.startAt, start > 1 {
                player.seek(to: CMTime(seconds: start, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
            }

            if let controller {
                // Already on screen — a transport-bar channel switch. Swap the
                // item in place instead of dismissing and re-presenting.
                controller.player = player
                controller.transportBarCustomMenuItems = menuItems
                player.play()
                startStallWatchdog(for: player, requestID: request.id)
                return
            }

            let controller = AVPlayerViewController()
            controller.player = player
            controller.playbackControlsIncludeInfoViews = true
            controller.transportBarCustomMenuItems = menuItems
            controller.delegate = self
            PlayerWatermark.install(on: controller)
            if let insights, let overlay = controller.contentOverlayView {
                let host = UIHostingController(rootView: UIKitHostedScene { SportsDanmakuOverlay(model: insights) })
                controller.addChild(host)
                host.view.backgroundColor = .clear
                host.view.isUserInteractionEnabled = false
                host.view.translatesAutoresizingMaskIntoConstraints = false
                overlay.addSubview(host.view)
                NSLayoutConstraint.activate([
                    host.view.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                    host.view.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                    host.view.topAnchor.constraint(equalTo: overlay.topAnchor),
                    host.view.bottomAnchor.constraint(equalTo: overlay.bottomAnchor)
                ])
                host.didMove(toParent: controller)
                commentsHost = host
            }
            self.controller = controller

            let present = {
                host.present(controller, animated: true) {
                    player.play()
                    self.startStallWatchdog(for: player, requestID: request.id)
                }
            }
            // A present asked for while the last player is still animating
            // away is dropped by UIKit; wait for that to finish.
            if let transition = host.transitionCoordinator {
                transition.animate(alongsideTransition: nil) { _ in present() }
            } else {
                present()
            }
        }

        func dismissIfPresenting(from host: UIViewController) {
            endObserver.stop()
            stallWatchdog?.cancel()
            stallWatchdog = nil
            shownRequestID = nil
            commentsHost = nil

            guard let controller, controller.presentingViewController != nil else {
                self.controller = nil
                return
            }
            controller.player?.pause()
            controller.player = nil
            self.controller = nil
            host.dismiss(animated: true)
        }

        private func startStallWatchdog(for player: AVPlayer, requestID: UUID) {
            stallWatchdog?.cancel()
            if let item = player.currentItem {
                endObserver.observe(item) { [weak self, weak player] finished in
                    guard let self, let player, self.controller?.player === player,
                          self.shownRequestID == requestID else { return }
                    if finished, let onFinished = self.onFinished { onFinished(); return }
                    self.onStall(requestID, "播放已停止，请重试或切换线路。")
                }
            }
            stallWatchdog = Task { @MainActor [weak self, weak player] in
                var health = PlaybackHealthMonitor(now: ProcessInfo.processInfo.systemUptime)
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard !Task.isCancelled, let self, let player,
                          self.controller?.player === player, self.shownRequestID == requestID else { return }
                    if player.currentItem?.status == .readyToPlay {
                        let duration = player.currentItem?.duration.seconds
                        self.onPosition(player.currentTime().seconds, duration?.isFinite == true ? duration : nil)
                    }
                    let event = health.sample(now: ProcessInfo.processInfo.systemUptime,
                        mediaTime: player.currentTime().seconds, playing: player.timeControlStatus == .playing,
                        paused: player.timeControlStatus == .paused && player.currentItem?.status != .unknown,
                        // Behind another screen no frames are drawn, which is not a stall.
                        ready: self.controller?.isReadyForDisplay == true
                            || self.controller?.presentedViewController != nil,
                        itemFailed: player.currentItem?.status == .failed,
                        buffered: player.currentItem?.loadedTimeRanges.last.map { CMTimeRangeGetEnd($0.timeRangeValue).seconds })
                    switch event {
                    case .confirmed(let startup): self.onConfirmed(requestID, startup)
                    case .stalled:
                        self.onStall(requestID, player.currentItem?.error?.localizedDescription
                            ?? (health.confirmed ? "播放中断，暂时无法恢复。" : "20 秒内没有出现画面。"))
                        return
                    case nil: break
                    }
                }
            }
        }

        func playerViewControllerDidEndDismissalTransition(
            _ playerViewController: AVPlayerViewController
        ) {
            playerViewController.player?.pause()
            playerViewController.player = nil
            // A newer player already replaced this one; ending playback now
            // would close it.
            guard playerViewController === controller else { return }
            endObserver.stop()
            stallWatchdog?.cancel()
            stallWatchdog = nil
            playerViewController.player?.pause()
            playerViewController.player = nil
            controller = nil
            shownRequestID = nil
            commentsHost = nil
            onDismiss()
        }
    }
}

/// 比赛数据 on the right of the shrunken picture. Menu closes it.
private struct StatisticsSidePanel: View {
    static let width: CGFloat = 720
    @ObservedObject var model: MatchInsightsModel
    let close: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Color.clear
            VStack(spacing: 24) {
                SportsScoreLine(model: model)
                ScrollView {
                    SportsStatsContent(model: model, showsScoreboard: false).padding(.bottom, 40)
                }
                .scrollIndicators(.hidden)
            }
            .padding(.top, 48)
            .padding(.leading, 28)
            .padding(.trailing, 40)
            .frame(width: Self.width)
            .background(Palette.backgroundBottom)
        }
        .ignoresSafeArea()
        .onExitCommand(perform: close)
    }
}
