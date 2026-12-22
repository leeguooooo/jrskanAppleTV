#if targetEnvironment(macCatalyst)
import SwiftUI

/// 放行: the one neighbour the viewer said not to cover for. In memory only,
/// chosen by hand each time, and dropped as soon as it is doubtful who is
/// there: out of sight for a while, elsewhere in the picture, or much closer.
/// Someone let through still covers the window on turning toward the screen.
struct PrivacyPass {
    /// Within this of straight at the camera counts as looking over. Trial
    /// value: one recorded neighbour at his own screen read 22 to 59 degrees.
    static let facing = 20 * Double.pi / 180
    /// Seconds without a face or a body in that place before the pass ends.
    static let forget = 10.0
    /// How long the neighbour last seen can still be let through.
    static let candidateLife = 60.0

    private(set) var allowed: CGRect?
    private var candidate: (face: CGRect, time: Double)?
    private var lastSeen = 0.0

    /// The other face when there are exactly two and one is clearly the
    /// viewer's, so much nearer that the two cannot be mixed up.
    static func neighbour(_ faces: [FaceMark]) -> FaceMark? {
        guard faces.count == 2 else { return nil }
        let sorted = faces.sorted { area($0.box) < area($1.box) }
        return area(sorted[0].box) <= area(sorted[1].box) / 2 ? sorted[0] : nil
    }

    private static func area(_ box: CGRect) -> CGFloat { box.width * box.height }

    /// The same place in the picture and about the same distance away.
    static func samePlace(_ face: CGRect, as place: CGRect) -> Bool {
        guard place.width > 0, place.height > 0 else { return false }
        let scale = (area(face) / area(place)).squareRoot()
        return hypot((face.midX - place.midX) / place.width, (face.midY - place.midY) / place.height) <= 1.5
            && scale >= 0.65 && scale <= 1.5
    }

    mutating func note(_ marks: [FaceMark], at now: Double) {
        guard let other = Self.neighbour(FaceMark.counted(marks).map { marks[$0] }) else { candidate = nil; return }
        candidate = (other.box, now)
    }

    func canAllow(at now: Double) -> Bool {
        candidate.map { now - $0.time <= Self.candidateLife } ?? false
    }

    mutating func allow(at now: Double) {
        guard canAllow(at: now), let candidate else { return }
        allowed = candidate.face
        lastSeen = now
    }

    mutating func clear() { allowed = nil; candidate = nil }

    /// Whether the second face in this frame is the neighbour let through, still
    /// in place and looking elsewhere. Call for every frame while one is allowed.
    mutating func excuses(_ marks: [FaceMark], bodies: [CGRect], at now: Double) -> Bool {
        guard let place = allowed else { return false }
        guard now - lastSeen <= Self.forget else { allowed = nil; return false }
        let faces = FaceMark.counted(marks).map { marks[$0] }
        let viewer = faces.max { Self.area($0.box) < Self.area($1.box) }
        let center = CGPoint(x: place.midX, y: place.midY)
        // Turned away there is no face; the body in that place keeps the pass.
        if bodies.contains(where: { body in
            body.contains(center) && !(viewer.map { !Self.samePlace($0.box, as: place)
                && body.contains(CGPoint(x: $0.box.midX, y: $0.box.midY)) } ?? false)
        }) { lastSeen = now }
        guard faces.count > 1 else {
            if let only = faces.first, Self.samePlace(only.box, as: place) { lastSeen = now }
            return false
        }
        guard faces.count == 2 else { return false }
        guard let other = Self.neighbour(faces), Self.samePlace(other.box, as: place) else {
            allowed = nil   // Someone else, or the Mac or the neighbour moved.
            return false
        }
        lastSeen = now
        return other.yaw.map { abs($0) >= Self.facing } ?? false
    }
}

/// The angle to the camera says something about the screen only when both are
/// the Mac's own, so letting someone through needs every window on that screen.
@MainActor
enum BuiltInScreen {
    static var hasAllWindows: Bool {
        let windows = DesktopDanmakuWindow.appKitWindows().filter { $0.value(forKey: "visible") as? Bool == true }
        return !windows.isEmpty && windows.allSatisfy { window in
            guard let screen = window.value(forKey: "screen") as? NSObject,
                  let description = screen.value(forKey: "deviceDescription") as? [AnyHashable: Any],
                  let number = description["NSScreenNumber"] as? NSNumber else { return false }
            return CGDisplayIsBuiltin(number.uint32Value) != 0
        }
    }
}

/// Shown for a few seconds after the cover is clicked away, never on the cover.
struct PrivacyPassOffer: View {
    let allow: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text("旁边这位不用再遮？").font(.subheadline)
            Button("放行", action: allow).buttonStyle(.borderedProminent)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
        }
        .foregroundStyle(Palette.primaryText)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.surface)
        .help("他转头看过来、离开或换了位置，会再遮上")
    }
}
#endif
