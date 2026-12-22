import Foundation

/// A cushion between a live HLS stream and the player, for weak networks.
///
/// The usual channels publish one quality (about 2 Mbps) and a playlist of
/// three segments, some 7 seconds, and delete a segment about 20 seconds after
/// making it. AVPlayer follows that window directly: a dip of a few seconds
/// and the segments it still needs are off the playlist. This fetches them
/// itself, two at a time and with retries, keeps a couple of minutes in
/// memory, and serves the player a much longer playlist over loopback, so
/// after a dip the picture carries on where it stopped instead of skipping or
/// reconnecting.
///
/// It cannot make up for a network that stays slower than the stream; then it
/// trades constant stutter for fewer, longer pauses (`hold`).
final class LiveBuffer: @unchecked Sendable {
    let id = "live-" + UUID().uuidString.lowercased()

    private struct Piece {
        let number: Int
        let file: String
        let data: Data
        let duration: Double
        let discontinuity: Bool
        let mapFile: String?
    }

    private final class Slot {
        let segment: HLSPlaylist.Segment
        let foundAt: TimeInterval
        /// The playlist skipped something right before this segment.
        let afterGap: Bool
        var started = false
        var done = false
        var payload: (data: Data, map: Data?)?
        init(_ segment: HLSPlaylist.Segment, foundAt: TimeInterval, afterGap: Bool) {
            self.segment = segment; self.foundAt = foundAt; self.afterGap = afterGap
        }
    }

    static let keptSeconds = 120.0
    static let keptBytes = 64 * 1_024 * 1_024
    /// Origins drop a segment about this long after listing it.
    static let segmentLifetime: TimeInterval = 20
    static let longestHold: TimeInterval = 12

    private let source: URL
    private let loader: HLSLoading
    private let clock: () -> TimeInterval
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []

    // Guarded by `lock`.
    private var slots: [Slot] = []
    private var pieces: [Piece] = []
    private var maps: [String: Data] = [:]
    private var keys: [URL: Data] = [:]
    private var nextNumber = 0
    private var droppedDiscontinuities = 0
    private var gapPending = false
    private var ended = false
    private var fatal: Error?
    private var transportFailing = false
    /// HTTP refusals before anything arrived: a dead channel, not a slow one.
    private var earlyRefusals = 0
    private var idle = false
    /// Pieces from this number on are kept back until the cushion is there.
    private var heldFrom: Int?
    private var holdStarted: TimeInterval = 0
    private var cushion: Double = 0

    init(source: URL, loader: HLSLoading = LiveBuffer.networkLoader,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.source = source
        self.loader = loader
        self.clock = clock
    }

    /// Times out on silence quickly: on a flaky link a new connection beats
    /// waiting for a dead one.
    static let networkLoader: HLSLoading = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSessionHLSLoader(session: URLSession(configuration: config), timeout: 6)
    }()

    // MARK: - Control

    /// Starts fetching and returns once there is something to play: the whole
    /// first window on a good network, whatever is here 2.5 s after the first segment otherwise. Throws
    /// when the stream is of a kind this cannot serve, or nothing arrived.
    func start(timeout: TimeInterval = 20) async throws {
        let deadline = clock() + timeout
        lock.withLock {
            tasks = [Task { [weak self] in await self?.follow() }]
                + (0..<2).map { _ in Task { [weak self] in await self?.fetchLoop() } }
        }
        var firstAt: TimeInterval?
        while true {
            try Task.checkCancellation()
            let (seconds, ready, error) = lock.withLock {
                (pieces.reduce(0) { $0 + $1.duration }, !pieces.isEmpty && slots.isEmpty, fatal)
            }
            if let error { throw error }
            if seconds > 0 && firstAt == nil { firstAt = clock() }
            if ready || seconds >= 6 || firstAt.map({ clock() - $0 >= 2.5 }) == true { return }
            guard clock() < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func stop() {
        lock.withLock {
            tasks.forEach { $0.cancel() }
            tasks = []; slots = []; pieces = []; maps = [:]
        }
    }

    /// The player ran dry: keep new segments back until `seconds` of them are
    /// here, so it resumes with a cushion rather than for one segment at a time.
    func hold(untilAhead seconds: Double) {
        lock.withLock {
            guard heldFrom == nil else { return }
            heldFrom = nextNumber
            holdStarted = clock()
            cushion = seconds
        }
    }

    /// Playback speed that builds the cushion unnoticed: a little slow while
    /// less than `cushionRange` is loaded ahead, normal once it is.
    static let cushionRange = 12.0...16.0
    static func rate(ahead: Double, current: Float) -> Float {
        if ahead < cushionRange.lowerBound { return 0.95 }
        return ahead >= cushionRange.upperBound ? 1 : current
    }

    /// A paused player needs no more data; do not spend the viewer's traffic.
    func setIdle(_ value: Bool) { lock.withLock { idle = value } }

    /// No picture right now, but for want of network rather than a dead
    /// channel: changing channels would not help.
    var isWaitingForNetwork: Bool {
        lock.withLock { releaseHoldIfReady(); return transportFailing || heldFrom != nil }
    }

    // MARK: - Serving

    func body(for file: String) -> Data? {
        lock.withLock {
            if file == "index.m3u8" { return Data(playlist().utf8) }
            return maps[file] ?? pieces.first { $0.file == file }?.data
        }
    }

    private func releaseHoldIfReady() {
        guard let from = heldFrom else { return }
        let ahead = pieces.reduce(0) { $0 + ($1.number >= from ? $1.duration : 0) }
        if ended || ahead >= cushion || clock() - holdStarted >= Self.longestHold { heldFrom = nil }
    }

    private func playlist() -> String {
        releaseHoldIfReady()
        let shown = heldFrom.map { from in pieces.filter { $0.number < from } } ?? pieces
        let longest = pieces.reduce(0) { max($0, $1.duration) }
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:\(maps.isEmpty ? 3 : 6)",
            "#EXT-X-TARGETDURATION:\(max(1, Int(longest.rounded(.up))))",
            "#EXT-X-MEDIA-SEQUENCE:\(shown.first?.number ?? nextNumber)",
            "#EXT-X-DISCONTINUITY-SEQUENCE:\(droppedDiscontinuities)"
        ]
        var map: String?
        for piece in shown {
            if piece.discontinuity { lines.append("#EXT-X-DISCONTINUITY") }
            if let file = piece.mapFile, file != map {
                lines.append("#EXT-X-MAP:URI=\"\(file)\"")
                map = file
            }
            lines.append("#EXTINF:\(String(format: "%.3f", piece.duration)),")
            lines.append(piece.file)
        }
        if ended && heldFrom == nil { lines.append("#EXT-X-ENDLIST") }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Fetching

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Keeps reading the live playlist, whatever the downloads are doing, so
    /// no segment goes by unnoticed.
    private func follow() async {
        var url = source
        var last: Int?
        while !Task.isCancelled {
            if lock.withLock({ idle }) { await pause(0.5); continue }
            do {
                let (data, base) = try await loader.load(url)
                let list = HLSPlaylist.parse(String(decoding: data, as: UTF8.self), baseURL: base)
                if list.isMaster {
                    if list.hasSeparateAudio { throw RecordingError.separateAudio }
                    guard let variant = list.bestVariant else { throw RecordingError.emptyPlaylist }
                    url = variant.url
                    continue
                }
                if let key = list.segments.compactMap(\.key).first, case .unsupported(let method) = key.method {
                    throw RecordingError.unsupportedEncryption(method)
                }
                let newest = list.segments.last?.sequence ?? 0
                if let seen = last, newest < seen - 3 { last = nil; lock.withLock { gapPending = true } }
                let now = clock()
                lock.withLock {
                    transportFailing = false
                    for segment in list.segments where last.map({ segment.sequence > $0 }) ?? true {
                        let skipped = last.map { segment.sequence > $0 + 1 } ?? false
                        slots.append(Slot(segment, foundAt: now, afterGap: skipped || segment.discontinuity))
                        last = segment.sequence
                    }
                    if list.isEnded && slots.isEmpty { ended = true }
                }
                if lock.withLock({ ended }) { return }
                await pause(min(3, max(0.8, list.targetDuration / 2)))
            } catch let error as RecordingError where error.isFatal {
                lock.withLock { fatal = error }
                return
            } catch {
                noteFailure(error)
                if error is RecordingError { lock.withLock { noteRefusal(error) } }
                await pause(0.8)
            }
        }
    }

    private func noteFailure(_ error: Error) {
        guard !Task.isCancelled, error is URLError else { return }
        lock.withLock { transportFailing = true }
    }

    private func noteRefusal(_ error: Error) {
        guard pieces.isEmpty else { return }
        earlyRefusals += 1
        if earlyRefusals >= 3 { fatal = error }
    }

    private func fetchLoop() async {
        while !Task.isCancelled {
            guard let slot = lock.withLock({ () -> Slot? in
                // The first segment gets the whole connection: a picture soon.
                guard !idle, !pieces.isEmpty || !slots.contains(where: { $0.started && !$0.done }),
                      let slot = slots.first(where: { !$0.started }) else { return nil }
                slot.started = true
                return slot
            }) else { await pause(0.1); continue }
            let payload = await fetch(slot)
            guard !Task.isCancelled else { return }
            lock.withLock {
                slot.payload = payload
                slot.done = true
                commit()
            }
        }
    }

    /// Retries through a network failure for as long as the origin keeps the
    /// segment; an HTTP refusal gets one more try.
    private func fetch(_ slot: Slot) async -> (data: Data, map: Data?)? {
        var refusals = 0
        while !Task.isCancelled, clock() - slot.foundAt < Self.segmentLifetime {
            do {
                var data = try await loader.load(slot.segment.url).0
                if let key = slot.segment.key, key.method == .aes128, let keyURL = key.url {
                    let secret = try await cached(keyURL)
                    guard let plain = HLSRecorder.decryptAES128(
                        data, key: secret, iv: key.iv ?? HLSRecorder.sequenceIV(slot.segment.sequence)) else { return nil }
                    data = plain
                }
                var map: Data?
                if let mapURL = slot.segment.mapURL { map = try await cached(mapURL) }
                lock.withLock { transportFailing = false }
                return (data, map)
            } catch is RecordingError {
                refusals += 1
                if refusals >= 2 { return nil }
            } catch {
                noteFailure(error)
            }
            await pause(0.4)
        }
        return nil
    }

    /// Keys and init segments, which many segments share.
    private func cached(_ url: URL) async throws -> Data {
        if let known = lock.withLock({ keys[url] }) { return known }
        let data = try await loader.load(url).0
        lock.withLock { keys[url] = data }
        return data
    }

    /// Moves finished downloads into the playlist, strictly in order.
    private func commit() {
        while let slot = slots.first, slot.done {
            slots.removeFirst()
            guard let payload = slot.payload else {
                gapPending = true
                noteRefusal(RecordingError.emptyPlaylist)
                continue
            }
            var mapFile: String?
            if let map = payload.map {
                if let known = maps.first(where: { $0.value == map }) { mapFile = known.key } else {
                    let name = "init-\(nextNumber).mp4"
                    maps[name] = map
                    mapFile = name
                }
            }
            pieces.append(Piece(number: nextNumber,
                file: "\(nextNumber).\(HLSRecorder.fileExtension(for: slot.segment.url))", data: payload.data,
                duration: slot.segment.duration,
                discontinuity: !pieces.isEmpty && (gapPending || slot.afterGap), mapFile: mapFile))
            nextNumber += 1
            gapPending = false
        }
        var seconds = pieces.reduce(0) { $0 + $1.duration }
        var bytes = pieces.reduce(0) { $0 + $1.data.count }
        while pieces.count > 4, seconds > Self.keptSeconds || bytes > Self.keptBytes {
            let old = pieces.removeFirst()
            if old.discontinuity { droppedDiscontinuities += 1 }
            seconds -= old.duration
            bytes -= old.data.count
        }
    }
}
