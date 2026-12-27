/// What changed in each release, newest first, shown in Settings › About (0.1.3).
/// Only the last `keep` releases ship, so someone who skipped a few updates in a busy week still sees them.
import Foundation

public enum Changelog {
    public struct Release: Equatable, Sendable {
        public let version: String
        public let date: String
        public let changes: [String]
        public init(version: String, date: String, changes: [String]) {
            self.version = version; self.date = date; self.changes = changes
        }
    }

    public static let keep = 5

    public static let all: [Release] = [
        Release(version: "0.3.0", date: "2026-12-27", changes: [
            "Reminders is out of the experimental list: view your upcoming Apple Reminders chronologically (Overdue, Today, Tomorrow, Upcoming), check them off with a 2-second Undo grace, or right-click to delete.",
            "Quick Add (+): add new reminders inline with auto-focused title and note fields, one-tap Today/Tmrw chips, a zero-scroll landscape calendar, direct time typing or All-day toggle, repeat rules, and list selection.",
            "Reminders adapts cleanly across all Emper sizes: top/bottom tabs, 1×/1.5×/2× Home side cards, and left/right vertical Empers, staying 100% event-driven with zero background polling.",
            "Settings › About now previews the changelog of a newly available update before you install it.",
            "Lighter WindowServer footprint: each Emper now sizes its backing panel strictly to its own active tabs and idle activities.",
            "Smoother UI: AppleScript playback calls now run off the main thread, and the 10 Hz hover loop skips work while the cursor is stationary and all Empers are closed.",
            "Fixed a position blink when adding, removing, or cancelling placeholders in Edit mode.",
        ]),
        Release(version: "0.2.1", date: "2026-12-02", changes: [
            "Every animation is now capped at 60 fps, including Settings, so 120 Hz screens draw less.",
            "Cards in an open Emper are now solid instead of gradient, without the inner shadow.",
            "The Emper, the lyric pill and the side controls no longer cast a shadow.",
            "Lighter at idle: the lyric timer now runs only while a song with synced lyrics is playing.",
            "Fixed a CPU spike that could occur if the macOS Now Playing helper stopped.",
            "Fixed Cancel in Edit mode leaving the main Home slot shifted after adding or removing a left placeholder.",
            "Fixed System Stats showing a stale CPU reading on reopen and guarded against a long-uptime crash.",
            "Recent setting changes are now always saved when quitting Emper.",
            "Update checks wait briefly after launch and retry once if the network isn't ready yet.",
        ]),
        Release(version: "0.2.0", date: "2026-11-30", changes: [
            "System Stats is out of the experimental list: a new bento layout with CPU, GPU and memory, plus a shortcut to Activity Monitor.",
            "Hover and close have a small spring overshoot; the close dips just below the idle size and settles.",
            "Idle content fades in from just below its spot after a close, instead of rising from the bottom of the open Emper.",
            "The pill on side Empers comes out first, from the screen edge as a circle that morphs into the pill, and goes back the same way on close.",
            "Screenshots on a 1.5× side Emper show 6 shots (2 across, 3 down), with a thin divider around each shot.",
            "Music: rounder cover, and play/pause in a round frame the size of the cover, so the margins match.",
            "Lyrics under the main-slot player get more room: the Emper grows down instead of cutting them off.",
            "Open and close animations are capped at 60 fps, also on 120 Hz ProMotion screens.",
            "Fixed a Telegram track (voice message or video) staying on the Emper after it ended.",
            "Fixed the Emper getting stuck as the thin full-screen line after leaving full screen.",
            "Fixed the missing close animation on the notch Emper with a lyric strip.",
            "Fixed side Empers flashing pointed ends with a stray line on the first frame of opening.",
            "Small idle sizes keep properly rounded ends.",
            "Tabs no longer drop when switching between Home and another tab.",
            "The bottom margin of the top Emper now matches its side margins.",
        ]),
        Release(version: "0.1.3", date: "2026-11-28", changes: [
            "Lighter while music plays: the animated equalizer is now a plain play/pause button, so macOS no longer redraws the Emper on every frame.",
            "The ✕ beside the music controls stays in place and is dimmed until the track is paused, so play and pause never move.",
            "Music in a side placeholder shows the player logo, artist and ✕ at every size; larger sizes add lyrics and the progress bar with times.",
            "New music layouts for placeholders on left and right Empers, including a tall one with large artwork.",
            "The Spotify or Apple Music logo shows right away when Emper opens with a track already playing.",
            "One Players menu replaces the separate music-detection toggle, and its caption says which choices need Automation permission.",
            "Hitbox Width and Depth rows show the size of the area they cover.",
            "Permissions can be allowed straight from Settings: macOS shows its own prompt, no searching in System Settings.",
            "About shows this changelog and a shorter update status.",
        ]),
        Release(version: "0.1.2", date: "2026-11-27", changes: [
            "Shrink button next to the pencil: turns an Emper into a thin line for full-screen apps.",
            "✕ on a paused track hides it until that app plays again.",
            "Fixed an old Spotify song staying on the Emper when another app took over Now Playing.",
            "The Now Playing helper restarts on its own if it stops.",
            "Spotify covers load even when the player doesn't provide one.",
        ]),
        Release(version: "0.1.1", date: "2026-11-26", changes: [
            "First public release of Emper.",
        ]),
    ]

    /// The newest `keep` releases.
    public static var recent: [Release] { Array(all.prefix(keep)) }

    /// Extracts bullet lines from a Sparkle appcast `<description>` (HTML `<li>` or plain bullets).
    public static func parseReleaseNotes(_ raw: String?) -> [String] {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let range = NSRange(raw.startIndex..., in: raw)
        if let liRe = try? NSRegularExpression(pattern: #"<li[^>]*>(.*?)</li>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let matches = liRe.matches(in: raw, range: range)
            if !matches.isEmpty {
                return matches.compactMap { m -> String? in
                    guard let r = Range(m.range(at: 1), in: raw) else { return nil }
                    let cleaned = decodeHTML(stripTags(String(raw[r])))
                        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    return cleaned.isEmpty ? nil : cleaned
                }
            }
        }
        return raw.split(whereSeparator: \.isNewline).compactMap { line in
            var s = line.trimmingCharacters(in: .whitespaces)
            for prefix in ["- ", "• ", "* "] where s.hasPrefix(prefix) { s = String(s.dropFirst(prefix.count)); break }
            s = s.trimmingCharacters(in: .whitespaces)
            return s.isEmpty ? nil : s
        }
    }

    private static func stripTags(_ s: String) -> String {
        s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
    }

    private static func decodeHTML(_ s: String) -> String {
        var out = s
        for (entity, ch) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
                             ("&#39;", "'"), ("&#x27;", "'"), ("&apos;", "'"), ("&nbsp;", " ")] {
            out = out.replacingOccurrences(of: entity, with: ch)
        }
        return out
    }
}
