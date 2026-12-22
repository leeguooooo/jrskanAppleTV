#if targetEnvironment(macCatalyst)
import XCTest
@testable import JRKANiOS

@MainActor
final class PrivacyReviewTests: XCTestCase {
    private func shot(_ time: Double, faces: Int = 1) -> PrivacyClip.Shot {
        .init(time: time, jpeg: Data([1, 2, 3]), sighting: faces > 1 ? "others" : "viewer",
              faces: (0..<faces).map { FaceMark(box: CGRect(x: 0.1 * Double($0), y: 0.2, width: 0.2, height: 0.3), confidence: 0.6) },
              scores: nil, yaw: nil)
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
