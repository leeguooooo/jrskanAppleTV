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

    func testOnlyContinuousSingleViewerReveals() {
        for count in [-1, 0, 2, 3] {
            var gate = PrivacyGate()
            XCTAssertTrue(gate.covered)
            for step in 0..<8 {
                gate.observe(1, at: Double(step) / 4)
                XCTAssertTrue(gate.covered)
            }
            gate.observe(1, at: 2)
            XCTAssertFalse(gate.covered)
            gate.observe(count, at: 2.1)
            XCTAssertTrue(gate.covered)
            gate.observe(1, at: 2.2)
            XCTAssertTrue(gate.covered)
        }
    }

    func testInterruptedCameraRequiresFreshConfirmation() {
        var gate = PrivacyGate()
        for step in 0...4 { gate.observe(1, at: Double(step) / 2) }
        XCTAssertFalse(gate.covered)
        XCTAssertTrue(gate.stale(at: 3))
        gate.observe(1, at: 3)
        XCTAssertTrue(gate.covered)
    }
}
#endif
