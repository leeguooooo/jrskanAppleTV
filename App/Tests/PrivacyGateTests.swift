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

    func testSingleViewerNeverRevealsWithoutClick() {
        for count in [-1, 0, 2, 3] {
            var gate = PrivacyGate()
            gate.resume(at: 0)
            XCTAssertTrue(gate.covered)
            gate.observe(1, at: 0)
            gate.resume(at: 0.1)
            XCTAssertFalse(gate.covered)
            gate.observe(count, at: 0.2)
            gate.resume(at: 0.3)
            XCTAssertTrue(gate.covered)
            for step in 1...30 {
                gate.observe(1, at: Double(step) / 2)
                XCTAssertTrue(gate.covered)
            }
            gate.resume(at: 15.1)
            XCTAssertFalse(gate.covered)
        }
    }

    func testInterruptedCameraRequiresFreshConfirmation() {
        var gate = PrivacyGate()
        gate.observe(1, at: 0)
        gate.resume(at: 1)
        XCTAssertTrue(gate.covered)
        gate.observe(1, at: 2)
        gate.resume(at: 2.1)
        XCTAssertFalse(gate.covered)
        gate.observe(1, at: 4)
        XCTAssertTrue(gate.covered)
        XCTAssertTrue(gate.canResume(at: 4))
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

    func testBriefOcclusionOnlyMaintainsVerifiedPlayback() {
        let template = OwnerTemplate(vectors: Array(repeating: owner, count: 5), openEyes: 0.25)
        let box = CGRect(x: 0.3, y: 0.3, width: 0.3, height: 0.4)
        let viewer = CameraSample(count: 1, vector: owner, pose: front, faceBox: box)
        let partial = CameraSample(count: 1, faceBox: box.offsetBy(dx: 0, dy: 0.04))
        var gate = PrivacyGate()
        gate.observeOwner(viewer, template: template, at: 0)
        gate.observeOwner(partial, template: template, at: 0.1)
        gate.resume(at: 0.2)
        XCTAssertTrue(gate.covered)
        gate.observeOwner(viewer, template: template, at: 1)
        gate.resume(at: 1)
        for t in [1.2, 1.7, 2.1, 2.4] {
            gate.observeOwner(partial, template: template, at: t)
            XCTAssertFalse(gate.covered)
        }
        var recovered = gate
        recovered.observeOwner(viewer, template: template, at: 2.45)
        XCTAssertFalse(recovered.covered)
        XCTAssertTrue(gate.stale(at: 2.5))
        gate.observeOwner(partial, template: template, at: 2.5)
        XCTAssertTrue(gate.covered)
        gate.observeOwner(viewer, template: template, at: 2.6)
        XCTAssertTrue(gate.covered)
    }

    func testOcclusionCannotMaskIdentityOrCountChange() {
        let template = OwnerTemplate(vectors: Array(repeating: owner, count: 5), openEyes: 0.25)
        let box = CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.4)
        for sample in [CameraSample(count: 1, vector: other, pose: front, faceBox: box),
                       CameraSample(count: 1, faceBox: box.offsetBy(dx: 0.3, dy: 0)),
                       CameraSample(count: 1), CameraSample(count: 0),
                       CameraSample(count: 2), CameraSample(count: -1)] {
            var gate = PrivacyGate()
            gate.observeOwner(CameraSample(count: 1, vector: owner, pose: front, faceBox: box),
                              template: template, at: 0)
            gate.resume(at: 0)
            gate.observeOwner(CameraSample(count: 1, faceBox: box), template: template, at: 0.1)
            XCTAssertFalse(gate.covered)
            gate.observeOwner(sample, template: template, at: 0.2)
            XCTAssertTrue(gate.covered)
        }
    }
}
#endif
