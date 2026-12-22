#if targetEnvironment(macCatalyst)
import XCTest
@testable import JRKANiOS

/// Positions, sizes and angles are those of recorded events.
final class PrivacyPassTests: XCTestCase {
    private let viewer = FaceMark(box: CGRect(x: 0.40, y: 0.11, width: 0.20, height: 0.26), confidence: 0.87, yaw: 0.05)
    private let body = CGRect(x: 0.03, y: 0.01, width: 0.20, height: 0.34)

    private func neighbour(x: Double = 0.16, y: Double = 0.26, scale: Double = 1, degrees: Double? = 35) -> FaceMark {
        FaceMark(box: CGRect(x: x, y: y, width: 0.04 * scale, height: 0.055 * scale), confidence: 0.6,
                 yaw: degrees.map { $0 * .pi / 180 })
    }

    private func passed() -> PrivacyPass {
        var pass = PrivacyPass()
        pass.note([viewer, neighbour()], at: 0)
        pass.allow(at: 1)
        XCTAssertNotNil(pass.allowed)
        return pass
    }

    func testNobodyIsExcusedWithoutBeingLetThrough() {
        var pass = PrivacyPass()
        pass.note([viewer, neighbour()], at: 0)
        XCTAssertFalse(pass.excuses([viewer, neighbour()], bodies: [body], at: 0.1))
        XCTAssertFalse(pass.canAllow(at: 61))
        pass.allow(at: 61)
        XCTAssertNil(pass.allowed)
    }

    func testNeighbourLookingElsewhereIsExcused() {
        var pass = passed()
        for (step, place) in [(0.16, 0.27), (0.17, 0.26), (0.15, 0.27), (0.17, 0.22)].enumerated() {
            XCTAssertTrue(pass.excuses([viewer, neighbour(x: place.0, y: place.1)], bodies: [], at: 2 + Double(step)))
        }
        XCTAssertTrue(pass.excuses([viewer, neighbour(degrees: -40)], bodies: [], at: 7))
    }

    func testTurningTowardTheScreenCovers() {
        var pass = passed(), gate = PrivacyGate()
        for (step, degrees) in [50.0, 35, 19, 5].enumerated() {
            let faces = [viewer, neighbour(degrees: degrees)]
            gate.observe(pass.excuses(faces, bodies: [], at: 2 + Double(step) / 15) ? .excused : .others, at: 2 + Double(step) / 15)
            XCTAssertEqual(gate.covered, step == 3)
        }
        XCTAssertFalse(pass.excuses([viewer, neighbour(degrees: nil)], bodies: [], at: 3), "no angle, no benefit of the doubt")
    }

    func testAnotherPlaceOrCloserEndsThePass() {
        // The Mac tilted between two recorded events; someone standing at the side; leaning in.
        for other in [neighbour(x: 0.17, y: 0.14), neighbour(x: 0.06, y: 0.39), neighbour(scale: 1.8)] {
            var pass = passed()
            XCTAssertFalse(pass.excuses([viewer, other], bodies: [body], at: 2))
            XCTAssertNil(pass.allowed)
            XCTAssertFalse(pass.excuses([viewer, neighbour()], bodies: [body], at: 2.1))
        }
    }

    func testAThirdFaceCovers() {
        var pass = passed()
        XCTAssertFalse(pass.excuses([viewer, neighbour(), neighbour(x: 0.8)], bodies: [body], at: 2))
    }

    func testPassEndsWhenTheNeighbourIsGone() {
        var pass = passed()
        // Turned away: only the body shows, and that keeps it.
        for second in 2...30 { _ = pass.excuses([viewer], bodies: second % 5 == 0 ? [body] : [], at: Double(second)) }
        XCTAssertNotNil(pass.allowed)
        // The viewer's own body reaching over that place does not.
        let viewerBody = CGRect(x: 0.1, y: 0, width: 0.6, height: 0.5)
        for second in 31...42 { _ = pass.excuses([viewer], bodies: [viewerBody], at: Double(second)) }
        XCTAssertNil(pass.allowed)
        XCTAssertFalse(pass.excuses([viewer, neighbour()], bodies: [], at: 43), "whoever sits down there next is new")
    }

    func testSomeoneBesideTheViewerCannotBeLetThrough() {
        var pass = PrivacyPass()
        pass.note([viewer, FaceMark(box: CGRect(x: 0.7, y: 0.1, width: 0.18, height: 0.24), confidence: 0.8, yaw: 0.6)], at: 0)
        XCTAssertFalse(pass.canAllow(at: 0))
    }

    /// Records written before the angle was kept still open.
    func testOldFaceMarksDecode() throws {
        let old = Data(#"{"box":[[0.1,0.2],[0.3,0.4]],"confidence":0.6}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(FaceMark.self, from: old).yaw)
    }
}
#endif
