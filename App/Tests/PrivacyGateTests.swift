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
}
#endif
