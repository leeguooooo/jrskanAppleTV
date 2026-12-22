#if targetEnvironment(macCatalyst)
import XCTest
@testable import JRKANiOS

@MainActor
final class PrivacyReviewTests: XCTestCase {
    private func shot(_ time: Double, faces: Int = 1) -> PrivacyClip.Shot {
        .init(time: time, jpeg: Data([1, 2, 3]), sighting: faces > 1 ? "others" : "viewer",
              faces: (0..<faces).map { FaceMark(box: CGRect(x: 0.3 * Double($0), y: 0.2, width: 0.2, height: 0.3), confidence: 0.6) },
              scores: nil, yaw: nil)
    }

    /// Shapes measured from recorded events: a bowed head in a cap boxed twice,
    /// and a colleague's small face far behind the owner.
    func testOneHeadBoxedTwiceIsOneFace() {
        let brim = FaceMark(box: CGRect(x: 0.553, y: 0.118, width: 0.102, height: 0.136), confidence: 0.63)
        let chin = FaceMark(box: CGRect(x: 0.497, y: 0.064, width: 0.101, height: 0.134), confidence: 0.64)
        XCTAssertEqual(FaceMark.counted([brim, chin]), [1])

        let owner = FaceMark(box: CGRect(x: 0.4, y: 0.2, width: 0.18, height: 0.24), confidence: 0.85)
        let behind = FaceMark(box: CGRect(x: 0.2, y: 0.5, width: 0.04, height: 0.053), confidence: 0.61)
        XCTAssertEqual(FaceMark.counted([owner, behind]), [0, 1])
        // Peeking from right beside the owner's head still counts.
        let peeking = FaceMark(box: CGRect(x: 0.57, y: 0.34, width: 0.06, height: 0.08), confidence: 0.6)
        XCTAssertEqual(FaceMark.counted([owner, peeking]), [0, 1])
        let shoulder = FaceMark(box: CGRect(x: 0.57, y: 0.22, width: 0.16, height: 0.21), confidence: 0.8)
        XCTAssertEqual(FaceMark.counted([owner, shoulder]), [0, 1])
        // Over the shoulder, partly hidden by the owner's head: a clear owner
        // face never swallows it, whichever of the two is surer.
        let overShoulder = CGRect(x: 0.52, y: 0.28, width: 0.15, height: 0.2)
        for (first, second) in [(0.85, 0.6), (0.6, 0.85), (0.85, 0.85)] as [(Float, Float)] {
            XCTAssertEqual(FaceMark.counted([FaceMark(box: owner.box, confidence: first),
                                             FaceMark(box: overShoulder, confidence: second)]), [0, 1])
        }
        // The same clear face reported twice is still one.
        XCTAssertEqual(FaceMark.counted([owner, FaceMark(box: owner.box.insetBy(dx: 0.01, dy: 0.01), confidence: 0.8)]), [0])
        XCTAssertEqual(FaceMark.counted([FaceMark(box: owner.box, confidence: 0.4)]), [])
    }

    func testClipKeepsASecondEitherSide() throws {
        var clip = PrivacyClip()
        var result: (trigger: Double, shots: [PrivacyClip.Shot])?
        for i in 0...80 where result == nil {
            result = clip.add(shot(Double(i) / 10), covers: i == 60)
        }
        let done = try XCTUnwrap(result)
        XCTAssertEqual(done.trigger, 6)
        XCTAssertEqual(try XCTUnwrap(done.shots.first).time, 5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(done.shots.last).time, 7, accuracy: 0.001)
        XCTAssertLessThanOrEqual(clip.shots.count, 51)
    }

    func testCameraGapDropsOldFrames() {
        var clip = PrivacyClip()
        _ = clip.add(shot(0), covers: true)
        XCTAssertNil(clip.add(shot(10), covers: false))
        XCTAssertEqual(clip.shots.count, 1)
    }

    func testSaveJudgeAndDelete() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let review = PrivacyReview(folder: folder)
        let now = ProcessInfo.processInfo.systemUptime
        review.save([shot(now - 0.1), shot(now, faces: 2)], trigger: now, kind: .covered, ownerOnly: false)
        let event = try XCTUnwrap(review.events.first)
        XCTAssertEqual(event.frames.count, 2)
        XCTAssertEqual(event.reason, "看到 2 张脸，把握 60%、60%")
        review.judge(event, .wrong)
        XCTAssertEqual(PrivacyReview(folder: folder).events.first?.verdict, .wrong)
        review.delete(event)
        XCTAssertTrue(review.events.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testOldEventsAreRemoved() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let review = PrivacyReview(folder: folder)
        let old = ProcessInfo.processInfo.systemUptime - 8 * 86_400
        review.save([shot(old)], trigger: old, kind: .covered, ownerOnly: false)
        XCTAssertTrue(review.events.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }
}
#endif
