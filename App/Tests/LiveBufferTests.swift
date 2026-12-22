import XCTest
#if os(tvOS)
@testable import JRKANTV
#else
@testable import JRKANiOS
#endif

private final class FlakyLoader: HLSLoading, @unchecked Sendable {
    private let lock = NSLock()
    private var playlists: [String] = []
    private var failures: [String: [Error]] = [:]

    func playlist(_ first: Int, _ count: Int) {
        let body = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:\(first)\n"
            + (first..<first + count).map { "#EXTINF:2.0,\n\($0).ts\n" }.joined()
        lock.withLock { playlists.append(body) }
    }
    func fail(_ name: String, _ errors: [Error]) { lock.withLock { failures[name] = errors } }

    func load(_ url: URL) async throws -> (Data, URL) {
        try lock.withLock {
            let name = url.lastPathComponent
            if name == "live.m3u8" {
                return (Data((playlists.count > 1 ? playlists.removeFirst() : playlists[0]).utf8), url)
            }
            if var errors = failures[name], !errors.isEmpty {
                let error = errors.removeFirst()
                failures[name] = errors
                throw error
            }
            return (Data(name.utf8), url)
        }
    }
}

final class LiveBufferTests: XCTestCase {
    private let source = URL(string: "https://cdn.example/live.m3u8")!

    private func list(_ buffer: LiveBuffer) -> String {
        String(decoding: buffer.body(for: "index.m3u8") ?? Data(), as: UTF8.self)
    }

    private func wait(_ buffer: LiveBuffer, until condition: (String) -> Bool) async throws {
        for _ in 0..<100 {
            if condition(list(buffer)) { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("timed out with:\n\(list(buffer))")
    }

    func testKeepsSegmentsTheOriginHasDroppedAndRetriesFailedOnes() async throws {
        let loader = FlakyLoader()
        loader.playlist(10, 3)
        loader.playlist(13, 3)
        loader.fail("11.ts", [URLError(.timedOut), URLError(.networkConnectionLost)])
        let buffer = LiveBuffer(source: source, loader: loader)
        defer { buffer.stop() }
        try await buffer.start()
        try await wait(buffer) { $0.contains("5.ts") }
        XCTAssertFalse(list(buffer).contains("#EXT-X-DISCONTINUITY\n"))
        XCTAssertEqual((0..<6).map { String(decoding: buffer.body(for: "\($0).ts")!, as: UTF8.self) },
                       (10..<16).map { "\($0).ts" })
        XCTAssertFalse(buffer.isWaitingForNetwork)
    }

    func testMissedAndRefusedSegmentsBecomeDiscontinuities() async throws {
        let loader = FlakyLoader()
        loader.playlist(10, 3)
        loader.playlist(20, 2)
        loader.fail("11.ts", [RecordingError.badStatus(404), RecordingError.badStatus(404)])
        let buffer = LiveBuffer(source: source, loader: loader)
        defer { buffer.stop() }
        try await buffer.start()
        // 10, 12 (after the refused 11), 20 (after the jump), 21.
        try await wait(buffer) { $0.contains("3.ts") }
        XCTAssertEqual(list(buffer).components(separatedBy: "#EXT-X-DISCONTINUITY\n").count - 1, 2)
    }

    func testHoldKeepsNewSegmentsBackUntilTheCushionIsThere() async throws {
        let loader = FlakyLoader()
        loader.playlist(10, 1)
        let buffer = LiveBuffer(source: source, loader: loader)
        defer { buffer.stop() }
        try await buffer.start()
        buffer.hold(untilAhead: 4)
        loader.playlist(11, 1)
        try await wait(buffer) { _ in buffer.body(for: "1.ts") != nil }
        XCTAssertFalse(list(buffer).contains("1.ts"))
        XCTAssertTrue(buffer.isWaitingForNetwork)
        loader.playlist(12, 1)
        try await wait(buffer) { $0.contains("2.ts") }
        XCTAssertTrue(list(buffer).contains("1.ts"))
        XCTAssertFalse(buffer.isWaitingForNetwork)
    }

    func testSlowsDownOnlyWhileTheCushionIsThin() {
        XCTAssertEqual(LiveBuffer.rate(ahead: 5, current: 1), 0.95)
        XCTAssertEqual(LiveBuffer.rate(ahead: 14, current: 0.95), 0.95)
        XCTAssertEqual(LiveBuffer.rate(ahead: 14, current: 1), 1)
        XCTAssertEqual(LiveBuffer.rate(ahead: 17, current: 0.95), 1)
    }

    func testUnsupportedStreamIsRefusedSoItPlaysDirectly() async {
        struct Master: HLSLoading {
            func load(_ url: URL) async throws -> (Data, URL) {
                (Data("#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",URI=\"a.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=1\nv.m3u8\n".utf8), url)
            }
        }
        let buffer = LiveBuffer(source: source, loader: Master())
        defer { buffer.stop() }
        do { try await buffer.start(); XCTFail("should throw") } catch {
            XCTAssertEqual(error as? RecordingError, .separateAudio)
        }
    }

    func testDeadChannelGivesUpLongBeforeTheTimeout() async {
        struct Dead: HLSLoading {
            func load(_ url: URL) async throws -> (Data, URL) { throw RecordingError.badStatus(404) }
        }
        let buffer = LiveBuffer(source: source, loader: Dead())
        defer { buffer.stop() }
        let began = Date()
        do { try await buffer.start(); XCTFail("should throw") } catch {
            XCTAssertEqual(error as? RecordingError, .badStatus(404))
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
    }

    func testNetworkOutageGetsTheLongerStallLimit() {
        var monitor = PlaybackHealthMonitor(now: 0)
        for second in 1...5 {
            _ = monitor.sample(now: Double(second), mediaTime: Double(second), playing: true, paused: false,
                               ready: true, itemFailed: false)
        }
        for second in 6...40 {
            XCTAssertNil(monitor.sample(now: Double(second), mediaTime: 5, playing: false, paused: false,
                                        ready: true, itemFailed: false, waitingForNetwork: true))
        }
        XCTAssertEqual(monitor.sample(now: 51, mediaTime: 5, playing: false, paused: false,
                                      ready: true, itemFailed: false, waitingForNetwork: true), .stalled)
    }
}
