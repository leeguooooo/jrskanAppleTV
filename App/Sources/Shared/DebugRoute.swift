#if DEBUG
import Foundation

/// Debug-only launch argument that jumps straight to a screen, so a page can
/// be checked on a simulator without driving the remote or synthesising taps
/// (both are unreliable from the command line). Release builds do not
/// contain this code.
///
///     xcrun simctl launch <udid> com.leeguoo.jrskan.tv -route play:live
///
/// Routes:
///   account         open the account screen at launch (pair with
///                   `-account-mock trial|member|expired|free`)
///   settings        iOS: open 设置 at launch
///   recordings      iOS: open the recordings list at launch
///   recordings:play iOS: …and play the newest recording
///   replays         iOS: open 回看 from the toolbar at launch
///   replays:play    …and play the newest recording in the live player
///                   (pair with `-replay-break-after <s>` to break its link
///                   mid-game, `-close-player <s>` to close it again)
///   membership      tvOS: open the scan-to-pay screen
///   resume          exercise the Continue Watching action after schedule refresh
///   detail:<n>      open the n-th match of the current filter
///   play:<n>        open it and start the suggested channel
///   detail:finished open the first finished match (its 回放 section)
///   play:live       open the most recently started live match that has
///                   channels and start playing
enum DebugRoute {
    static var raw: String? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "-route"), index + 1 < args.count else { return nil }
        return args[index + 1]
    }

    static var autoplay: Bool { raw?.hasPrefix("play:") ?? false }

    /// The match the route points at, once the list has loaded.
    static func target(in matches: [LiveMatch], now: Date = Date()) -> LiveMatch? {
        guard let raw else { return nil }
        let argument = raw.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        if argument == "live" {
            return matches
                .filter { !$0.sources.isEmpty }
                .compactMap { match -> (LiveMatch, Int)? in
                    if MatchSchedule.status(for: match, now: now).isLive {
                        let kickoff = MatchSchedule.kickoff(from: match.time, now: now) ?? now
                        return (match, Int(now.timeIntervalSince(kickoff) / 60))
                    }
                    return nil
                }
                .min { $0.1 < $1.1 }?.0
        }
        if argument == "finished" {
            return matches.first { MatchSchedule.status(for: $0, now: now) == .finished }
        }
        if argument.hasPrefix("team=") {
            let team = String(argument.dropFirst(5))
            return matches.first { $0.homeTeam == team || $0.awayTeam == team }
        }
        if let index = Int(argument), matches.indices.contains(index) {
            return matches[index]
        }
        return nil
    }
}
#endif
