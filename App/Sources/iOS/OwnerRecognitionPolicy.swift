#if targetEnvironment(macCatalyst)
// Adapted from clintonimaroo/QuietGlass at 6025c4d, MIT (QuietGlass-LICENSE.txt).
// Copyright (c) 2026 Clinton Imaro. SFace model under Apache 2.0 (SFace-LICENSE.txt).
import Foundation

/// A versioned biometric template, never a photograph or a name.
public struct OwnerTemplate: Codable, Equatable {
    public static let modelID = "sface-2021dec-rgb-v1"
    public static let dimensions = 128
    public let model: String
    public let vectors: [[Float]]
    public let openEyes: Double

    public init(vectors: [[Float]], openEyes: Double) {
        model = Self.modelID
        self.vectors = vectors
        self.openEyes = openEyes
    }

    public var isValid: Bool {
        model == Self.modelID && (3...8).contains(vectors.count) && openEyes.isFinite &&
        (0.14...0.6).contains(openEyes) && vectors.allSatisfy { v in
            guard v.count == Self.dimensions, v.allSatisfy(\.isFinite) else { return false }
            let norm = v.reduce(Float(0)) { $0 + $1 * $1 }
            return abs(norm - 1) < 0.01
        }
    }

    public static func normalize(_ values: [Float]) -> [Float]? {
        guard values.count == dimensions, values.allSatisfy(\.isFinite) else { return nil }
        let norm = sqrt(values.reduce(Float(0)) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 0.000001 else { return nil }
        return values.map { $0 / norm }
    }

    public static func similarity(_ a: [Float], _ b: [Float]) -> Float {
        guard let a = normalize(a), let b = normalize(b) else { return -1 }
        return zip(a, b).reduce(Float(0)) { $0 + $1.0 * $1.1 }
    }

    /// Similarity to each enrolled vector, lowest first.
    public func scores(_ vector: [Float]) -> [Float] {
        vectors.map { Self.similarity($0, vector) }.sorted()
    }

    public func matches(_ vector: [Float]) -> Bool {
        guard isValid else { return false }
        // Deliberately stricter than SFace's LFW example threshold (0.363).
        // This similarity threshold is an operating point, not a calibrated probability.
        let scores = scores(vector)
        return scores[scores.count / 2] >= 0.50 && scores[0] >= 0.35
    }
}

public struct OwnerPose: Equatable {
    public let yaw: Double
    public let eyes: Double
    public let widestEye: Double
    public init(yaw: Double, eyes: Double, widestEye: Double? = nil) {
        self.yaw = yaw; self.eyes = eyes; self.widestEye = widestEye ?? eyes
    }
    // Measurement validity is separate from the angle requested by a step.
    // A visible face turning past the target must not erase enrollment.
    public var isValid: Bool { yaw.isFinite && eyes.isFinite && widestEye.isFinite && abs(yaw) <= .pi / 2 && (0...0.7).contains(eyes) && (eyes...0.7).contains(widestEye) }
}

/// A modest still-photo obstacle. RGB landmarks do not provide depth or reliable
/// presentation-attack detection; a video/deepfake may reproduce this sequence.
public struct OwnerChallenge {
    public enum Stage: Equatable { case center, turn, returnToCenter, complete }
    public private(set) var stage: Stage = .center
    public let turnPositive: Bool
    private var heldSince: TimeInterval?
    private var lastSample: TimeInterval?
    private var stageSince: TimeInterval?

    public init(turnPositive: Bool) { self.turnPositive = turnPositive }

    public var prompt: String {
        switch stage {
        case .center: return "请正视摄像头"
        case .turn: return turnPositive ? "向左轻转头，稍作停留" : "向右轻转头，稍作停留"
        case .returnToCenter: return "请转回正面"
        case .complete: return "完成"
        }
    }

    public mutating func observe(_ pose: OwnerPose, openEyes: Double, at time: TimeInterval) -> Bool {
        guard pose.isValid, openEyes.isFinite, openEyes >= 0.14, time.isFinite else { reset(); return false }
        if let lastSample, time <= lastSample { return stage == .complete }
        if let lastSample, time - lastSample > 0.6 { reset() }
        lastSample = time
        if let stageSince, time - stageSince > 10 { reset(); lastSample = time }
        if stageSince == nil { stageSince = time }
        let centered = abs(pose.yaw) <= 0.14
        let eyesOpen = pose.eyes >= openEyes * 0.78
        let accepted: Bool
        switch stage {
        case .center, .returnToCenter: accepted = centered && eyesOpen
        // Eye landmarks change shape in profile. Validate head motion here;
        // looking back at the camera finishes the sequence. No forced blink.
        case .turn: accepted = (turnPositive ? pose.yaw : -pose.yaw) >= 0.22 && abs(pose.yaw) <= 1.05
        case .complete: return true
        }
        guard accepted else { heldSince = nil; return false }
        if heldSince == nil { heldSince = time }
        if time - (heldSince ?? time) >= 0.25 {
            switch stage {
            case .center: stage = .turn
            case .turn: stage = .returnToCenter
            case .returnToCenter: stage = .complete
            case .complete: break
            }
            heldSince = nil
            stageSince = time
        }
        return stage == .complete
    }

    public mutating func pause() { heldSince = nil }

    public mutating func reset() {
        stage = .center
        heldSince = nil
        lastSample = nil
        stageSince = nil
    }
}

public struct OwnerEnrollment {
    public private(set) var challenge: OwnerChallenge
    public private(set) var vectors: [[Float]] = []
    private var eyeSamples: [Double] = []
    private var lastCollected: TimeInterval?
    public init(turnPositive: Bool) { challenge = OwnerChallenge(turnPositive: turnPositive) }
    public var template: OwnerTemplate? {
        guard vectors.count == 5, challenge.stage == .complete else { return nil }
        let result = OwnerTemplate(vectors: vectors, openEyes: eyeSamples.sorted()[eyeSamples.count / 2])
        return result.isValid ? result : nil
    }
    public var prompt: String { vectors.count < 5 ? "请正视摄像头，保持双眼睁开" : challenge.prompt }
    public var progress: Double {
        if vectors.count < 5 { return Double(vectors.count) * 0.04 }
        switch challenge.stage {
        case .center: return 0.2
        case .turn: return 1.0 / 3
        case .returnToCenter: return 2.0 / 3
        case .complete: return 1
        }
    }
    public mutating func reset() {
        vectors.removeAll(); eyeSamples.removeAll(); lastCollected = nil; challenge.reset()
    }
    public mutating func observe(vector: [Float]?, pose: OwnerPose?, faceCount: Int, at time: TimeInterval) {
        guard time.isFinite, faceCount == 1, let vector = vector.flatMap(OwnerTemplate.normalize),
              let pose, pose.isValid else { reset(); return }
        if let first = vectors.first, OwnerTemplate.similarity(first, vector) < 0.55 { reset(); return }
        if vectors.count < 5 {
            guard abs(pose.yaw) <= 0.14, (0.14...0.6).contains(pose.eyes) else { return }
            if let lastCollected, time - lastCollected < 0.25 { return }
            vectors.append(vector); eyeSamples.append(pose.eyes); lastCollected = time
        } else {
            _ = challenge.observe(pose, openEyes: eyeSamples.sorted()[eyeSamples.count / 2], at: time)
        }
    }
}
#endif
