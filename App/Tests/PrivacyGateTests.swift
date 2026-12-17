#if targetEnvironment(macCatalyst)
import XCTest
@testable import JRKANiOS

final class PrivacyGateTests: XCTestCase {
    func testIntroductionOnlyBeforeFirstDecision() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = PrivacyPreference(defaults: defaults)
        XCTAssertNil(preference.choice)
        preference.choice = false
        XCTAssertEqual(PrivacyPreference(defaults: defaults).choice, false)
        defaults.set(true, forKey: "macCameraPrivacy")
        XCTAssertEqual(preference.choice, true)
        defaults.set(false, forKey: "macCameraPrivacy")
        XCTAssertEqual(preference.choice, false)
    }

    func testOwnerLookingAwayNeverCovers() {
        var gate = PrivacyGate()
        var t = 0.0
        for sighting: PrivacyGate.Sighting in [.viewer, .nobody, .unknown, .nobody, .viewer, .unknown] {
            for _ in 0..<20 {
                gate.observe(sighting, at: t)
                t += 0.125
                XCTAssertFalse(gate.covered)
            }
        }
        // The camera pausing for a while does not cover either.
        gate.observe(.nobody, at: t + 30)
        XCTAssertFalse(gate.covered)
    }

    func testSecondFaceCoversUntilClicked() {
        var gate = PrivacyGate()
        gate.observe(.others, at: 0)
        XCTAssertFalse(gate.covered, "one misdetected frame must not flash the cover")
        gate.observe(.others, at: 0.07)
        XCTAssertTrue(gate.covered)
        // Covered stays covered after they leave, until clicked.
        for step in 1...20 { gate.observe(.viewer, at: 0.07 + Double(step) / 15) }
        XCTAssertTrue(gate.covered)
        gate.resume()
        XCTAssertFalse(gate.covered)
    }

    func testClickWithSomeoneStillThereCoversAgain() {
        var gate = PrivacyGate()
        gate.observe(.others, at: 0)
        gate.observe(.others, at: 0.07)
        gate.resume()
        XCTAssertFalse(gate.covered)
        gate.observe(.others, at: 0.13)
        XCTAssertFalse(gate.covered)
        gate.observe(.others, at: 0.2)
        XCTAssertTrue(gate.covered)
    }

    func testStreakNeedsConsecutiveFrames() {
        var gate = PrivacyGate()
        for (i, sighting) in [PrivacyGate.Sighting.others, .viewer, .others, .nobody, .stranger, .stranger, .viewer]
            .enumerated() {
            gate.observe(sighting, at: Double(i) / 8)
        }
        XCTAssertFalse(gate.covered)
        gate.observe(.others, at: 1)
        gate.observe(.others, at: 3)
        XCTAssertFalse(gate.covered, "frames across a camera gap are not consecutive")
        gate.observe(.stranger, at: 3.125)
        gate.observe(.stranger, at: 3.25)
        XCTAssertTrue(gate.covered)
    }

    func testStrangerNeedsThreeFrames() {
        var gate = PrivacyGate()
        gate.observe(.stranger, at: 0)
        gate.observe(.stranger, at: 0.125)
        XCTAssertFalse(gate.covered)
        gate.observe(.unknown, at: 0.25)
        gate.observe(.stranger, at: 0.375)
        XCTAssertTrue(gate.covered)
    }

    private var owner: [Float] { [1] + Array(repeating: 0, count: 127) }
    private var other: [Float] { [0, 1] + Array(repeating: 0, count: 126) }
    private var front: OwnerPose { OwnerPose(yaw: 0, eyes: 0.25) }

    func testOwnerRequiredEvenForOneFace() {
        let template = OwnerTemplate(vectors: Array(repeating: owner, count: 5), openEyes: 0.25)
        let stranger = CameraSample(count: 1, vector: other, pose: front)
        XCTAssertTrue(stranger.accepted(ownerOnly: false, template: nil))
        XCTAssertFalse(stranger.accepted(ownerOnly: true, template: template))
        let viewer = CameraSample(count: 1, vector: owner, pose: front)
        XCTAssertTrue(viewer.accepted(ownerOnly: true, template: template))
        XCTAssertFalse(viewer.accepted(ownerOnly: true, template: nil))
        for sample in [CameraSample(count: 1), CameraSample(count: 2, vector: owner, pose: front),
                       CameraSample(count: 1, vector: [.nan], pose: front)] {
            XCTAssertFalse(sample.accepted(ownerOnly: true, template: template))
        }
    }

    func testEnrollmentRejectsSubstitution() {
        var enrollment = OwnerEnrollment(turnPositive: true)
        for i in 0...4 {
            enrollment.observe(vector: owner, pose: front, faceCount: 1, at: Double(i) * 0.3)
        }
        XCTAssertEqual(enrollment.vectors.count, 5)
        enrollment.observe(vector: other, pose: front, faceCount: 1, at: 1.6)
        XCTAssertTrue(enrollment.vectors.isEmpty)
        XCTAssertNil(enrollment.template)
    }

    func testStaticPoseAndWrongDirectionCannotResume() {
        var challenge = OwnerChallenge(turnPositive: true)
        for i in 0...15 {
            let pose = i < 12 ? front : OwnerPose(yaw: -0.3, eyes: 0.25)
            XCTAssertFalse(challenge.observe(pose, openEyes: 0.25, at: Double(i) * 0.3))
        }
        XCTAssertEqual(challenge.stage, .turn)
        for i in 16...19 {
            let pose = i < 18 ? OwnerPose(yaw: 0.3, eyes: 0.25) : front
            XCTAssertEqual(challenge.observe(pose, openEyes: 0.25, at: Double(i) * 0.3), i == 19)
        }
    }

    func testOnlyACleanMismatchIsAStranger() {
        let template = OwnerTemplate(vectors: Array(repeating: owner, count: 5), openEyes: 0.25)
        let cases: [(CameraSample, Bool, OwnerTemplate?, PrivacyGate.Sighting)] = [
            (CameraSample(count: 1, vector: owner, pose: front), true, template, .viewer),
            (CameraSample(count: 1, vector: other, pose: front), true, template, .stranger),
            (CameraSample(count: 1), true, template, .unknown),
            (CameraSample(count: 1, vector: other), true, template, .unknown),
            (CameraSample(count: 1, vector: [.nan], pose: front), true, template, .unknown),
            (CameraSample(count: 1, vector: other, pose: front), true, nil, .unknown),
            (CameraSample(count: 1, vector: other, pose: front), false, nil, .viewer),
            (CameraSample(count: 2, vector: owner, pose: front), true, template, .others),
            (CameraSample(count: 2), false, nil, .others),
            (CameraSample(count: 0), true, template, .nobody),
            (CameraSample(count: -1), false, nil, .unknown),
        ]
        for (sample, ownerOnly, template, expected) in cases {
            XCTAssertEqual(PrivacyGate.sighting(sample, ownerOnly: ownerOnly, template: template), expected)
        }
    }
}
#endif
