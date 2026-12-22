#if !targetEnvironment(macCatalyst)
import AVFAudio
import MediaPlayer
import SwiftUI
import UIKit

/// Sliding a finger up or down the picture, as in every video app: the left
/// half sets the screen brightness, the right half the volume.
///
/// Brightness is the phone's own, so what it was comes back when the player
/// closes or the app leaves the front.
@MainActor
final class PictureLevels: NSObject, ObservableObject {
    static let shared = PictureLevels()

    enum Kind { case brightness, volume }
    struct Level: Equatable {
        let kind: Kind
        let value: Double
    }

    /// The level being changed, for the indicator; nil when none is.
    @Published private(set) var shown: Level?

    private var active: Kind?
    private var startValue = 0.0
    private var hiding: Task<Void, Never>?
    private weak var screen: UIScreen?
    private var originalBrightness: CGFloat?
    private var chosenBrightness: CGFloat?
    /// The only public way to set the system volume is this view's slider. It
    /// has to be in the window to work, which also keeps the system's own
    /// volume banner away.
    private let volumeView = MPVolumeView(frame: CGRect(x: -400, y: -400, width: 100, height: 40))
    private var observers: [NSObjectProtocol] = []

    override private init() {
        super.init()
        volumeView.alpha = 0.01
        volumeView.isUserInteractionEnabled = false
        volumeView.isAccessibilityElement = false
        volumeView.accessibilityElementsHidden = true
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let original = self.originalBrightness else { return }
                    self.screen?.brightness = original
                }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let chosen = self.chosenBrightness else { return }
                    self.screen?.brightness = chosen
                }
            }
        ]
    }

    func attach(to view: UIView) {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        view.addGestureRecognizer(pan)
        view.addSubview(volumeView)
    }

    /// The player closed: give the phone its own brightness back.
    func reset() {
        if let originalBrightness { screen?.brightness = originalBrightness }
        originalBrightness = nil
        chosenBrightness = nil
        hiding?.cancel()
        shown = nil
        active = nil
    }

    /// The whole range is a little less than the height of the picture.
    static func value(from start: Double, translation: CGFloat, height: CGFloat) -> Double {
        guard height > 0 else { return start }
        return min(1, max(0, start - Double(translation / (height * 0.8))))
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard let view = pan.view else { return }
        switch pan.state {
        case .began:
            let kind: Kind = pan.location(in: view).x < view.bounds.midX ? .brightness : .volume
            if volumeView.window == nil { view.addSubview(volumeView) }
            if kind == .brightness {
                screen = view.window?.windowScene?.screen
                startValue = Double(screen?.brightness ?? 0.5)
                if originalBrightness == nil { originalBrightness = screen?.brightness }
            } else {
                startValue = Double(AVAudioSession.sharedInstance().outputVolume)
            }
            active = kind
            hiding?.cancel()
            pan.setTranslation(.zero, in: view)
            shown = Level(kind: kind, value: startValue)
        case .changed:
            guard let active else { return }
            let value = Self.value(from: startValue, translation: pan.translation(in: view).y, height: view.bounds.height)
            if active == .brightness {
                screen?.brightness = value
                chosenBrightness = value
            } else {
                volumeView.subviews.compactMap { $0 as? UISlider }.first?.value = Float(value)
            }
            shown = Level(kind: active, value: value)
        default:
            active = nil
            hiding = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard !Task.isCancelled else { return }
                self?.shown = nil
            }
        }
    }
}

extension PictureLevels: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Leave AVKit's own sliders and buttons alone.
        var view = touch.view
        while let current = view, current !== recognizer.view {
            if current is UIControl { return false }
            view = current.superview
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let pan = recognizer as? UIPanGestureRecognizer, let view = pan.view, let window = view.window else { return false }
        let speed = pan.velocity(in: view)
        guard abs(speed.y) > abs(speed.x) * 1.5 else { return false }
        // Swipes from the screen's own edges are Notification Centre and Home.
        let y = pan.location(in: window).y - pan.translation(in: window).y
        return y > 30 && y < window.bounds.height - 30
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// The level while a finger is changing it.
struct PictureLevelIndicator: View {
    @ObservedObject private var levels = PictureLevels.shared

    var body: some View {
        ZStack {
            if let level = levels.shown {
                HStack(spacing: 10) {
                    Image(systemName: symbol(level)).frame(width: 22)
                    Capsule().fill(.white.opacity(0.25))
                        .overlay(alignment: .leading) {
                            Capsule().fill(Palette.accent).frame(width: 110 * level.value)
                        }
                        .clipShape(Capsule())
                        .frame(width: 110, height: 4)
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(.black.opacity(0.65), in: Capsule())
                .transition(.opacity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(level.kind == .brightness ? "亮度" : "音量") \(Int((level.value * 100).rounded()))%")
            }
        }
        .animation(.easeOut(duration: 0.15), value: levels.shown == nil)
        .allowsHitTesting(false)
    }

    private func symbol(_ level: PictureLevels.Level) -> String {
        switch (level.kind, level.value) {
        case (.brightness, ..<0.5): return "sun.min.fill"
        case (.brightness, _): return "sun.max.fill"
        case (.volume, ...0): return "speaker.slash.fill"
        case (.volume, ..<0.5): return "speaker.wave.1.fill"
        case (.volume, _): return "speaker.wave.3.fill"
        }
    }
}
#endif
