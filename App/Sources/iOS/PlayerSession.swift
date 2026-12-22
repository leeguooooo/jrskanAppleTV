import AVFoundation
import AVKit
import Combine
import SwiftUI

/// The one playing stream, owned above any screen.
///
/// The player used to live inside the full-screen cover, so anything that
/// removed that view — a layout swap on rotation, closing the screen while
/// Picture in Picture was up — tore the stream down with it. Here the player,
/// its controller, the health watchdog and the match model outlive the
/// screen: closing the screen during Picture in Picture leaves the floating
/// window playing (and switching channels if one dies), and the window's
/// restore button brings the screen back.
@MainActor
final class PlayerSession: NSObject, ObservableObject {
    static let shared = PlayerSession()

    /// Drives the root-level full-screen cover.
    @Published var isPresented = false
    @Published private(set) var model: MatchPlaybackModel?
    @Published var fillsScreen = false {
        didSet { controller.videoGravity = fillsScreen ? .resizeAspectFill : .resizeAspect }
    }
    /// How much of the picture is held back, 0 (full) to `maxDimming`: a black
    /// layer over the video, under AVKit's controls, so the match is less
    /// eye-catching on a work screen without touching the display brightness.
    /// Kept across launches. Sound is left alone.
    @Published var dimming: Double {
        didSet {
            // Reassigning inside didSet does not call didSet again.
            let clamped = min(Self.maxDimming, max(0, dimming))
            if clamped != dimming { dimming = clamped }
            UserDefaults.standard.set(dimming, forKey: Self.dimmingKey)
            applyDimming()
        }
    }
    /// The picture blacked out completely (the stream and sound keep going).
    @Published var isCovered = false {
        didSet { applyDimming() }
    }
    #if targetEnvironment(macCatalyst)
    /// The main window's AppKit side, for 置顶 while watching.
    let mainWindow = MacWindowHandle()
    @Published var pinsWindow = false
    #endif
    /// 代码伪装: a scrolling diff over the picture; 0 is off, otherwise the
    /// veil's opacity. Kept across launches.
    @Published var codeVeil: Double = UserDefaults.standard.double(forKey: "playerCodeVeil") {
        didSet {
            UserDefaults.standard.set(codeVeil, forKey: "playerCodeVeil")
            if codeVeil > 0 { UserDefaults.standard.set(codeVeil, forKey: "playerCodeVeilLast") }
        }
    }
    static let codeVeilRange = 0.1...0.9
    /// The strength the veil comes back at when switched on again.
    var lastCodeVeil: Double {
        let saved = UserDefaults.standard.double(forKey: "playerCodeVeilLast")
        return saved > 0 ? saved : 0.4
    }
    func setCodeVeil(on: Bool) { codeVeil = on ? lastCodeVeil : 0 }
    static let maxDimming = 0.85
    private static let dimmingKey = "playerDimming"
    /// Lives in `contentOverlayView`, above the watermark.
    private let dimView = UIView()

    let player = AVPlayer()
    /// Reused for the whole session so Picture in Picture survives the screen
    /// closing; a controller recreated per screen would end it.
    let controller = AVPlayerViewController()

    private(set) var isPictureInPictureActive = false
    /// The player screen is in the window, which lags `isPresented` by the
    /// length of the cover's animation.
    private var screenIsUp = false
    private var presentsWhenGone = false
    /// AVKit's restore callback, held until the screen it restores into is
    /// in the window. Answered at once, AVKit animated the picture back into
    /// a controller that was not on screen yet and paused the stream.
    private var pendingRestore: ((Bool) -> Void)?
    private var resumesAfterPictureInPicture = false
    private var watchdog: Task<Void, Never>?
    private var shownRequestID: UUID?
    private var playbackObservation: AnyCancellable?
    private let endObserver = PlaybackEndObserver()
    /// Phones play live streams through a cushion (see `LiveBuffer`).
    private var buffer: LiveBuffer?
    private var connecting: Task<Void, Never>?
    private var externalObservation: AnyCancellable?
    /// The first seconds of a stream are being fetched.
    @Published private(set) var isConnecting = false

    override private init() {
        #if targetEnvironment(macCatalyst)
        dimming = min(Self.maxDimming, max(0, UserDefaults.standard.double(forKey: Self.dimmingKey)))
        #else
        // Phones change the screen's own brightness (`PictureLevels`).
        dimming = 0
        #endif
        super.init()
        player.allowsExternalPlayback = true
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        #if targetEnvironment(macCatalyst)
        // The Mac's menu-bar 正在播放 would show both teams to anyone glancing at it.
        controller.updatesNowPlayingInfoCenter = false
        PrivacyGuard.shared.register(player, controller: controller)
        #else
        controller.updatesNowPlayingInfoCenter = true
        #endif
        controller.videoGravity = .resizeAspect
        controller.delegate = self
        PlayerWatermark.install(on: controller)
        installDimView()
        // AirPlay hands the TV the URL, and it cannot reach this phone's
        // loopback address: give it the stream itself.
        externalObservation = player.publisher(for: \.isExternalPlaybackActive)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] external in
                MainActor.assumeIsolated {
                    guard external, let self, self.buffer != nil,
                          let request = self.model?.playback, request.id == self.shownRequestID else { return }
                    self.play(request, from: request.url, buffer: nil)
                }
            }
        // Replays remember where they were left; live streams ignore this.
        player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 1), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, let model = self.model, model.isReplay,
                      self.player.currentItem?.status == .readyToPlay else { return }
                let duration = self.player.currentItem?.duration.seconds
                model.reportPosition(time.seconds, duration: duration?.isFinite == true ? duration : nil)
            }
        }
    }

    private func installDimView() {
        guard let overlay = controller.contentOverlayView else { return }
        dimView.backgroundColor = .black
        dimView.isUserInteractionEnabled = false
        dimView.isAccessibilityElement = false
        dimView.frame = overlay.bounds
        dimView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.addSubview(dimView)
        applyDimming()
    }

    private func applyDimming() {
        dimView.alpha = isCovered ? 1 : dimming
    }

    /// What is left of the picture, for layers drawn over it (danmaku).
    var pictureVisibility: Double { isCovered ? 0 : 1 - dimming }

    /// One step darker or brighter, for the menu and keyboard shortcuts.
    func adjustDimming(by step: Double) {
        isCovered = false
        dimming = ((dimming + step) * 100).rounded() / 100
    }

    /// Called when a match screen's model has a resolved stream to show.
    /// `userInitiated` is the viewer tapping 继续观看: that always brings the
    /// screen back, floating window or not; only automatic switches stay out.
    func show(_ model: MatchPlaybackModel, userInitiated: Bool = false) {
        if self.model !== model {
            end()
            self.model = model
            // Channel switches, automatic fallback and "all channels failed"
            // all arrive as changes to `playback`.
            playbackObservation = model.$playback
                .removeDuplicates { $0?.id == $1?.id }
                .sink { [weak self] request in
                    // @Published emits before the property is set; read the
                    // value it delivers rather than the model.
                    Task { @MainActor in self?.apply(request) }
                }
        } else if isPictureInPictureActive && !isPresented && !userInitiated {
            // An automatic channel switch inside the floating window must
            // not throw the full-screen player back over the match list.
            return
        }
        if screenIsUp && !isPresented {
            // The last screen is still animating away. A cover asked for now
            // is dropped, and its disappearance would then end this stream;
            // present once it has gone instead.
            presentsWhenGone = true
            return
        }
        isPresented = true
        if userInitiated && isPictureInPictureActive {
            // Take the picture back from the floating window; left floating,
            // the screen would open on AVKit's empty placeholder.
            controller.allowsPictureInPicturePlayback = false
            #if targetEnvironment(macCatalyst)
            controller.allowsPictureInPicturePlayback = !PrivacyGuard.shared.enabled
            #else
            controller.allowsPictureInPicturePlayback = true
            #endif
        }
    }

    func screenDidAppear() {
        screenIsUp = true
        guard let restore = pendingRestore else { return }
        pendingRestore = nil
        // Let the host adopt the controller first.
        Task { @MainActor in restore(true) }
    }

    /// The player screen left the window. Without Picture in Picture that is
    /// the viewer closing it; with it, the floating window keeps playing.
    var isPaused: Bool { controller.player?.timeControlStatus == .paused }

    /// The tap that brought the controls up may also have hit AVKit's hidden
    /// play button. Undo a pause that follows it at once.
    func ignorePauseFromTap() {
        guard !isPaused else { return }
        Task { @MainActor in
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                if isPaused { controller.player?.play(); return }
            }
        }
    }

    func screenDidDisappear() {
        screenIsUp = false
        #if !targetEnvironment(macCatalyst)
        PictureLevels.shared.reset()
        #endif
        if presentsWhenGone {
            presentsWhenGone = false
            Task { @MainActor in self.isPresented = self.model != nil }
            return
        }
        isPresented = false
        if !isPictureInPictureActive { end() }
    }

    /// Stop everything and forget the match.
    func end() {
        watchdog?.cancel()
        watchdog = nil
        connecting?.cancel()
        connecting = nil
        isConnecting = false
        endObserver.stop()
        player.pause()
        player.replaceCurrentItem(with: nil)
        use(nil)
        shownRequestID = nil
        playbackObservation = nil
        pendingRestore?(false)
        pendingRestore = nil
        resumesAfterPictureInPicture = false
        model?.stopPlayback()
        model = nil
        presentsWhenGone = false
        isPresented = false
        // The next match opens with a picture, not a black screen.
        isCovered = false
    }

    private func apply(_ request: PlaybackRequest?) {
        guard let request else {
            // Every channel failed or the model was stopped: the error is on
            // the match screen, so close the player and the floating window.
            if model != nil { end() }
            return
        }
        guard request.id != shownRequestID, let model else { return }
        shownRequestID = request.id
        connecting?.cancel()
        isConnecting = false
        #if !targetEnvironment(macCatalyst)
        if !model.isReplay && !player.isExternalPlaybackActive {
            connect(request)
            return
        }
        #endif
        play(request, from: request.url, buffer: nil)
    }

    /// Opens the stream through a live buffer. What was playing carries on
    /// until the new stream has something to show. A stream the buffer cannot
    /// serve goes to the player directly.
    private func connect(_ request: PlaybackRequest) {
        isConnecting = true
        connecting = Task { [weak self] in
            let fresh = LiveBuffer(source: request.url)
            var url: URL?
            do {
                try await fresh.start()
                url = try await RecordingServer.shared.add(fresh)
            } catch {
                fresh.stop()
                #if DEBUG
                print("live buffer: playing directly, \(error)")
                #endif
            }
            guard let self, !Task.isCancelled, self.shownRequestID == request.id else {
                fresh.stop()
                RecordingServer.shared.remove(fresh)
                return
            }
            self.isConnecting = false
            let external = self.player.isExternalPlaybackActive
            if external { fresh.stop(); RecordingServer.shared.remove(fresh) }
            if let url, !external {
                self.play(request, from: url, buffer: fresh)
            } else {
                self.play(request, from: request.url, buffer: nil)
            }
        }
    }

    private func use(_ next: LiveBuffer?) {
        if let old = buffer, old !== next {
            old.stop()
            RecordingServer.shared.remove(old)
        }
        buffer = next
    }

    private func play(_ request: PlaybackRequest, from url: URL, buffer next: LiveBuffer?) {
        guard let model else { return }
        let item = AVPlayerItem(url: url)
        #if !targetEnvironment(macCatalyst)
        item.externalMetadata = metadataItems(for: request, match: model.match)
        #endif
        player.replaceCurrentItem(with: item)
        use(next)
        endObserver.observe(item) { [weak model] finished in
            // A replay that reached its end is over, not broken.
            if finished, model?.isReplay == true { model?.replayFinished(); return }
            model?.handleStall("播放已停止，请重试或切换线路。", requestID: request.id)
        }
        if let start = request.startAt, start > 1 {
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
            #if DEBUG
            print("replay: starting at \(Int(start))s")
            #endif
        }
        player.play()
        startWatchdog(requestID: request.id)
        #if DEBUG
        if model.isReplay, request.startAt == nil { scheduleDebugBreak(for: request) }
        #endif
    }

    #if DEBUG
    /// `-replay-break-after <s>`: that long into a replay, swap in its link
    /// with a broken signature, which the CDN answers 403 exactly like an
    /// expired one, to check the model renews it and carries on in place.
    private func scheduleDebugBreak(for request: PlaybackRequest) {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "-replay-break-after"), index + 1 < args.count,
              let seconds = Double(args[index + 1]) else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, let model = self.model, self.shownRequestID == request.id,
                  var components = URLComponents(url: request.url, resolvingAgainstBaseURL: false) else { return }
            components.queryItems = components.queryItems?.map { $0.name == "ssig" ? URLQueryItem(name: "ssig", value: "broken0000") : $0 }
            guard let broken = components.url else { return }
            let position = self.player.currentTime()
            print("replay: debug break at \(Int(position.seconds))s")
            let item = AVPlayerItem(url: broken)
            self.player.replaceCurrentItem(with: item)
            self.endObserver.observe(item) { [weak model] _ in
                model?.handleStall("debug break", requestID: request.id)
            }
            await self.player.seek(to: position)
            self.player.play()
        }
    }
    #endif

    private func startWatchdog(requestID: UUID) {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            var health = PlaybackHealthMonitor(now: ProcessInfo.processInfo.systemUptime)
            var pausedFor = 0.0, isDry = false, cushion = 6.0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self, let model = self.model,
                      model.playback?.id == requestID else { return }
                let player = self.player
                if let buffer = self.buffer {
                    pausedFor = player.timeControlStatus == .paused ? pausedFor + 0.5 : 0
                    buffer.setIdle(pausedFor >= 30)
                    // Ran dry mid-match: gather a cushion, a bigger one each time.
                    let dry = health.confirmed && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    if dry && !isDry {
                        buffer.hold(untilAhead: cushion)
                        cushion = min(14, cushion + 4)
                    }
                    isDry = dry
                    // Only between the two speeds, so one the viewer picks stays.
                    if health.confirmed, player.timeControlStatus == .playing, [0.95, 1].contains(player.rate),
                       let loaded = player.currentItem?.loadedTimeRanges.last {
                        let ahead = CMTimeRangeGetEnd(loaded.timeRangeValue).seconds - player.currentTime().seconds
                        let rate = LiveBuffer.rate(ahead: ahead, current: player.rate)
                        if rate != player.rate { player.rate = rate }
                    }
                }
                let event = health.sample(now: ProcessInfo.processInfo.systemUptime,
                    mediaTime: player.currentTime().seconds, playing: player.timeControlStatus == .playing,
                    paused: player.timeControlStatus == .paused && player.currentItem?.status != .unknown,
                    ready: self.hasPicture,
                    itemFailed: player.currentItem?.status == .failed,
                    buffered: player.currentItem?.loadedTimeRanges.last.map { CMTimeRangeGetEnd($0.timeRangeValue).seconds },
                    waitingForNetwork: self.buffer?.isWaitingForNetwork ?? false)
                switch event {
                case .confirmed(let startup):
                    model.confirmPlayback(requestID: requestID, startupSeconds: startup)
                case .stalled:
                    model.handleStall(player.currentItem?.error?.localizedDescription
                        ?? (health.confirmed ? "播放中断，暂时无法恢复。" : "20 秒内没有出现画面。"), requestID: requestID)
                    return
                case nil: break
                }
            }
        }
    }

    /// Whether a picture is reaching the viewer. During AirPlay the frames go
    /// to the TV and the local controller never reports ready for display;
    /// treating that as "no picture" used to fail a perfectly good stream
    /// after 20 seconds and hop channels on the TV.
    private var hasPicture: Bool {
        controller.isReadyForDisplay || player.isExternalPlaybackActive
            || (isPictureInPictureActive && player.currentItem?.status == .readyToPlay)
    }

    private func metadataItems(for request: PlaybackRequest, match: LiveMatch) -> [AVMetadataItem] {
        if match.id.hasPrefix("replay:") {
            return [
                metadataItem(.commonIdentifierTitle, value: "\(match.homeTeam) vs \(match.awayTeam) 回看"),
                metadataItem(.iTunesMetadataTrackSubTitle, value: request.sourceName)
            ].compactMap { $0 }
        }
        return [
            metadataItem(.commonIdentifierTitle, value: "\(match.homeTeam) vs \(match.awayTeam)"),
            metadataItem(.iTunesMetadataTrackSubTitle, value: "\(match.league) · \(request.sourceName)")
        ].compactMap { $0 }
    }

    private func metadataItem(_ identifier: AVMetadataIdentifier, value: String) -> AVMetadataItem? {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value as NSString
        item.extendedLanguageTag = "und"
        return item.copy() as? AVMetadataItem
    }
}

extension PlayerSession: AVPlayerViewControllerDelegate {
    nonisolated func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        MainActor.assumeIsolated { isPictureInPictureActive = true }
    }

    /// AVKit hides the inline controls, close button included, while the
    /// floating window is up, which would strand the viewer on an empty black
    /// screen. Step out of the way the way system apps do: the window keeps
    /// playing over the match list, and its restore button brings this back.
    nonisolated func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        MainActor.assumeIsolated { isPresented = false }
    }

    /// Will-start already set the flag. Left set, closing the screen would
    /// keep the stream playing unseen and 继续观看 would do nothing.
    nonisolated func playerViewController(
        _ playerViewController: AVPlayerViewController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        MainActor.assumeIsolated {
            isPictureInPictureActive = false
            if !isPresented { end() }
        }
    }

    nonisolated func playerViewControllerWillStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        MainActor.assumeIsolated { resumesAfterPictureInPicture = player.timeControlStatus != .paused }
    }

    nonisolated func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        MainActor.assumeIsolated {
            isPictureInPictureActive = false
            // Closed from the floating window with no screen behind it.
            if !isPresented && !presentsWhenGone { end(); return }
            // Coming back to the app hands the picture back; AVKit can leave
            // it paused on the way, and a live match should just carry on.
            if resumesAfterPictureInPicture && model?.playback != nil { player.play() }
            resumesAfterPictureInPicture = false
        }
    }

    nonisolated func playerViewController(
        _ playerViewController: AVPlayerViewController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        MainActor.assumeIsolated {
            guard model != nil else { return completionHandler(false) }
            if screenIsUp && isPresented { return completionHandler(true) }
            pendingRestore?(false)
            pendingRestore = completionHandler
            if screenIsUp { presentsWhenGone = true } else { isPresented = true }
            // Never leave AVKit waiting if the screen does not come up.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, let restore = self.pendingRestore else { return }
                self.pendingRestore = nil
                restore(self.screenIsUp)
            }
        }
    }
}
