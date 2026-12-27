import AppKit
import Combine
import EmperCore

/// A music app Emper can follow. Both post a distributed notification on every play/pause/track change
/// and are scriptable with AppleScript.
enum Player: String, CaseIterable {
    case spotify = "com.spotify.client"
    case music = "com.apple.Music"

    var bundleID: String { rawValue }
    var name: String { self == .spotify ? "Spotify" : "Apple Music" }
    var notification: Notification.Name {
        Notification.Name(self == .spotify ? "com.spotify.client.PlaybackStateChanged" : "com.apple.Music.playerInfo")
    }
    var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }
    /// AppleScript `duration` unit: Spotify milliseconds, Music seconds.
    var scriptDurationScale: Double { self == .spotify ? 1000 : 1 }
}

/// Shared "what's playing" state for Spotify and Apple Music. One instance for all islands.
/// The player that last started playing is the active one; controls go to it.
/// - Track/state: each app's distributed notification (no permission needed).
/// - Controls, artwork, position: macOS Now Playing by default (no permission); AppleScript only after the
///   person allows direct control (macOS then asks for Automation once per app).
/// - Lyrics (opt-in): lrclib.net.
/// Never launches a music app by itself.
@MainActor
final class NowPlaying: ObservableObject {
    static let shared = NowPlaying()

    @Published private(set) var title = ""
    @Published private(set) var artist = ""
    @Published private(set) var album = ""
    @Published private(set) var isPlaying = false {
        didSet { if isPlaying != oldValue { syncLyricTimer() } }
    }
    @Published private(set) var duration: Double = 0
    @Published private(set) var artwork: NSImage?
    @Published private(set) var lyrics: [LyricLine] = [] {
        didSet { syncLyricTimer() }
    }
    @Published private(set) var lyricsStatus = ""
    /// Index of the lyric line playing now (published only when it changes).
    @Published private(set) var lyricIndex: Int?
    @Published private(set) var player: Player = .spotify
    /// Bundle id of another app playing (browser, other player) via system detection; nil = Spotify/Music.
    @Published private(set) var systemSource: String?
    /// Round 23: badge left of the controls (Spotify / Apple Music / YouTube / the app's own icon).
    @Published private(set) var source: MediaSource = .none
    @Published var status = ""
    @Published var lyricsEnabled = false {
        didSet { if lyricsEnabled != oldValue { loadLyrics(); syncLyricTimer() } }
    }
    /// Show the current lyric line inside the idle live activity.
    @Published var idleLyrics = true
    /// Self-test: no AppleScript, no network.
    var offline = false
    /// AppleScript to Spotify / Music is allowed (Settings › Music). Off = no Automation prompt ever.
    var scriptingAllowed = false
    /// macOS Now Playing is running, so it also covers Spotify / Music while scripting is off.
    var systemAudioOn = false
    /// Spotify / Music come through macOS Now Playing instead of their own notifications + AppleScript.
    private var musicViaSystem: Bool { !scriptingAllowed && systemAudioOn }
    /// Spotify / Music played but macOS Now Playing never reported it (e.g. a macOS update broke it).
    @Published private(set) var systemMissedMusic = false
    /// Turns on Settings › Music › direct control (set by the island manager).
    static var enableAppControl: () -> Void = {}
    /// The Music tab shows an Allow button: Spotify / Music is around but only direct control would make
    /// it work (controls without Now Playing, or Now Playing missed it).
    var needsAppControl: Bool {
        guard !scriptingAllowed, !offline else { return false }
        if systemMissedMusic { return true }
        if hasTrack { return systemSource == nil }
        return !systemAudioOn && Player.allCases.contains { $0.isRunning }
    }

    /// ✕ in the Music tab: this app's paused track stays hidden until the app plays again.
    private(set) var dismissed: String?
    /// Spotify's track id from its notification (artwork when neither AppleScript nor Now Playing has it).
    private var spotifyTrackID: String?
    private var position: Double = 0
    private var positionStamp = Date()
    private var trackKey = ""
    private var artworkTask: Task<Void, Never>?
    private var lyricsTask: Task<Void, Never>?
    private var resyncTimer: Timer?

    var hasTrack: Bool { !title.isEmpty }
    /// The idle live activity shows the current lyric line.
    var showsIdleLyrics: Bool { lyricsEnabled && idleLyrics && !lyrics.isEmpty }
    var currentLyric: String {
        guard let i = lyricIndex, lyrics.indices.contains(i) else { return "" }
        return lyrics[i].text
    }
    var currentPosition: Double {
        isPlaying ? position + Date().timeIntervalSince(positionStamp) : position
    }
    var isRunning: Bool { player.isRunning }
    /// Name of the app playing now.
    var sourceName: String {
        guard let b = systemSource else { return player.name }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: b)
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? b
    }

    private var lyricTimer: Timer?
    var isLyricTimerRunning: Bool { lyricTimer != nil }

    private init() {
        for p in Player.allCases {
            DistributedNotificationCenter.default().addObserver(forName: p.notification, object: nil, queue: .main) { [weak self] note in
                let info = note.userInfo ?? [:]
                MainActor.assumeIsolated { self?.apply(info, from: p) }
            }
        }
        // Lyrics need an accurate clock; resync the position every 10 s while it matters.
        resyncTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.lyricsEnabled, self.isPlaying, !self.offline else { return }
                self.resyncPosition()
            }
        }
    }

    /// Runs the 5-Hz lyric line check only while a song with synced lyrics is actively playing.
    private func syncLyricTimer() {
        let need = isPlaying && lyricsEnabled && !lyrics.isEmpty
        if need, lyricTimer == nil {
            lyricTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tickLyric() }
            }
        } else if !need, let t = lyricTimer {
            t.invalidate()
            lyricTimer = nil
        }
    }

    private func tickLyric() {
        let i = lyrics.isEmpty ? nil : LRC.index(at: currentPosition + 0.25, in: lyrics)
        if i != lyricIndex { lyricIndex = i }
    }

    private func resyncPosition() {
        guard systemSource == nil else { SystemMedia.shared.send("refresh"); return }
        let p = player, key = trackKey
        runAsync("tell application id \"\(p.bundleID)\" to return player position", for: p) { [weak self] out, _ in
            guard let self, self.systemSource == nil, self.player == p, self.trackKey == key,
                  let out, let v = Double(out.replacingOccurrences(of: ",", with: ".")) else { return }
            self.position = v
            self.positionStamp = Date()
        }
    }

    /// Spotify: Name, Artist, Album, Player State, Playback Position (s), Duration (ms).
    /// Music: Name, Artist, Album, Player State, Total Time (ms); no position, so it is asked for.
    private func apply(_ info: [AnyHashable: Any], from p: Player) {
        if musicViaSystem {
            // Check that Now Playing really follows it; if not, the Music tab offers direct control.
            if info["Player State"] as? String == "Playing" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.musicViaSystem, p.isRunning else { return }
                        if !self.hasTrack, !self.systemMissedMusic { self.systemMissedMusic = true }
                    }
                }
            }
            // Now Playing follows this app: it covers track, artwork and controls.
            if systemSource == p.bundleID { return }
            // Another app holds Now Playing (e.g. QuickTime), so the app's own notification is the only
            // up-to-date source; fall through. Controls then need direct control (Settings › Music).
        }
        let state = info["Player State"] as? String ?? ""
        let playing = state == "Playing"
        if dismissed == p.bundleID { if playing { dismissed = nil } else { return } }
        // Another app pausing/stopping must not hide the one that is playing.
        if (p != player || systemSource != nil), !playing, isPlaying { return }
        if state == "Stopped" || (info["Name"] as? String ?? "").isEmpty {
            if p == player, systemSource == nil { clear() }
            return
        }
        player = p
        systemSource = nil
        spotifyTrackID = p == .spotify ? info["Track ID"] as? String : nil
        let ms = (info[p == .spotify ? "Duration" : "Total Time"] as? Double) ?? 0
        update(title: info["Name"] as? String ?? "",
               artist: info["Artist"] as? String ?? "",
               album: info["Album"] as? String ?? "",
               playing: playing,
               position: (info["Playback Position"] as? Double) ?? 0,
               duration: ms / 1000,
               artworkURL: nil)
        if p == .music, !offline { resyncPosition() }
        refreshSource()
    }

    func update(title: String, artist: String, album: String, playing: Bool,
                position: Double, duration: Double, artworkURL: String?) {
        self.position = position
        positionStamp = Date()
        if isPlaying != playing { isPlaying = playing }
        if self.duration != duration { self.duration = duration }
        status = ""
        let key = "\(title)|\(artist)"
        guard key != trackKey else { return }
        trackKey = key
        self.title = title
        self.artist = artist
        self.album = album
        artwork = nil
        loadArtwork(url: artworkURL)
        loadLyrics()
    }

    /// System detection (any app). Spotify / Music lines are skipped: their own notifications cover them.
    /// The app that starts playing takes over; a paused or stopped app only updates itself.
    func applySystem(_ i: SystemMedia.Info) {
        guard !offline else { return }
        // Nobody holds Now Playing any more (no app, no track): the app it came from let go of it, e.g.
        // Telegram after a voice message or video. Dropping this line left that track stuck (Pang 0.2.0).
        if i.bundle.isEmpty {
            guard i.title.isEmpty, let old = systemSource else { return }
            if Player(rawValue: old) != nil { lostNowPlaying(old) } else { clear(); systemSource = nil }
            return
        }
        guard musicViaSystem || Player(rawValue: i.bundle) == nil else { return }
        if dismissed == i.bundle { if i.playing { dismissed = nil } else { return } }
        let mine = systemSource == i.bundle
        if i.title.isEmpty {
            if mine { clear(); systemSource = nil }
            else if let old = systemSource { lostNowPlaying(old) }
            return
        }
        guard mine || i.playing || !hasTrack else { return }
        systemSource = i.bundle
        if systemMissedMusic, Player(rawValue: i.bundle) != nil { systemMissedMusic = false }
        let pos = i.elapsed + (i.playing ? (i.timestamp.map { Date().timeIntervalSince($0) } ?? 0) : 0)
        let changed = "\(i.title)|\(i.artist)" != trackKey
        update(title: i.title, artist: i.artist, album: i.album, playing: i.playing,
               position: pos, duration: i.duration, artworkURL: nil)
        if let d = i.artwork, let img = NSImage(data: d) { artwork = img } else if changed { artwork = nil }
        if changed || source == .none { refreshSource() }
    }

    /// Another app took Now Playing without a track of its own (e.g. QuickTime with a paused video).
    /// The shown source no longer gets updates or commands through it: Spotify / Music fall back to
    /// their own notifications, an app that quit is cleared.
    private func lostNowPlaying(_ old: String) {
        if let p = Player(rawValue: old) {
            player = p
            systemSource = nil
            refreshSource()
        } else if NSRunningApplication.runningApplications(withBundleIdentifier: old).isEmpty {
            clear()
            systemSource = nil
        } else if isPlaying {
            // A browser / other player still open: its last state is unknown, so show it paused (✕ hides it).
            position = currentPosition
            positionStamp = Date()
            isPlaying = false
        }
    }

    /// ✕: hide the paused track until its app plays again.
    func dismiss() {
        guard hasTrack, !isPlaying else { return }
        dismissed = systemSource ?? player.bundleID
        clear()
        systemSource = nil
    }

    /// Works out the badge once per track (not per tick).
    func refreshSource() {
        let s = MediaSource.detect(bundle: systemSource, nativeSpotify: player == .spotify, title: title)
        if s != source { source = s }
    }

    func clear() {
        trackKey = ""
        title = ""; artist = ""; album = ""
        isPlaying = false
        artwork = nil
        lyrics = []
        lyricIndex = nil
        lyricsStatus = ""
        source = .none
    }

    /// Self-test hook.
    func simulate(title: String, playing: Bool) {
        offline = true
        if title.isEmpty { clear() } else {
            update(title: title, artist: "Emper", album: "", playing: playing, position: 0, duration: 180, artworkURL: nil)
            if source == .none { source = .spotify }
        }
    }

    /// Self-test hook: Spotify via Now Playing, then QuickTime takes Now Playing with no track.
    /// Emper must keep the Spotify track and stop routing commands through Now Playing.
    func selfTestNowPlayingTakeover() -> Bool {
        let saved = (offline, systemAudioOn, scriptingAllowed, lyricsEnabled)
        lyricsEnabled = false; scriptingAllowed = false; systemAudioOn = true; offline = false
        defer {
            clear(); systemSource = nil
            offline = saved.0; systemAudioOn = saved.1; scriptingAllowed = saved.2; lyricsEnabled = saved.3
        }
        func info(_ b: String, _ t: String, _ playing: Bool) -> SystemMedia.Info {
            .init(bundle: b, playing: playing, title: t, artist: t.isEmpty ? "" : "Emper", album: "",
                  duration: 180, elapsed: 0, timestamp: nil, artwork: nil)
        }
        applySystem(info(Player.spotify.bundleID, "Takeover Song", true))
        guard systemSource == Player.spotify.bundleID else { return false }
        applySystem(info("com.apple.QuickTimePlayerX", "", false))
        return systemSource == nil && player == .spotify && title == "Takeover Song"
    }

    /// Self-test hook: a browser plays then pauses; ✕ hides it, paused updates stay hidden, playing shows it.
    func selfTestDismiss() -> Bool {
        let saved = (offline, systemAudioOn, scriptingAllowed, lyricsEnabled)
        lyricsEnabled = false; scriptingAllowed = false; systemAudioOn = true; offline = false
        defer {
            clear(); systemSource = nil; dismissed = nil
            offline = saved.0; systemAudioOn = saved.1; scriptingAllowed = saved.2; lyricsEnabled = saved.3
        }
        func info(_ playing: Bool) -> SystemMedia.Info {
            .init(bundle: "com.google.Chrome", playing: playing, title: "Video", artist: "YouTube", album: "",
                  duration: 300, elapsed: 10, timestamp: nil, artwork: nil)
        }
        applySystem(info(true)); applySystem(info(false))
        guard hasTrack, !isPlaying else { return false }
        dismiss()
        applySystem(info(false))
        guard !hasTrack else { return false }
        applySystem(info(true))
        return hasTrack && isPlaying && dismissed == nil
    }

    /// Self-test hook: Telegram plays a voice message, then lets go of Now Playing (empty line): it is cleared.
    func selfTestReleased() -> Bool {
        let saved = (offline, systemAudioOn, scriptingAllowed, lyricsEnabled)
        lyricsEnabled = false; scriptingAllowed = false; systemAudioOn = true; offline = false
        defer {
            clear(); systemSource = nil; dismissed = nil
            offline = saved.0; systemAudioOn = saved.1; scriptingAllowed = saved.2; lyricsEnabled = saved.3
        }
        applySystem(.init(bundle: "com.tdesktop.Telegram", playing: true, title: "Voice message", artist: "Pang",
                          album: "", duration: 12, elapsed: 0, timestamp: nil, artwork: nil))
        guard hasTrack, systemSource == "com.tdesktop.Telegram" else { return false }
        applySystem(.init(bundle: "", playing: false, title: "", artist: "", album: "",
                          duration: 0, elapsed: 0, timestamp: nil, artwork: nil))
        return !hasTrack && systemSource == nil
    }

    /// Self-test hook: pretend this source is playing.
    func simulateSource(_ s: MediaSource) { source = s }

    /// Self-test hook: pretend lrclib returned these lines.
    func simulateLyrics(_ lines: [LyricLine]) {
        lyrics = lines
        lyricsStatus = ""
        tickLyric()
    }

    // MARK: Controls

    /// "previous track", "playpause" and "next track" are the same in Spotify and Music.
    func command(_ cmd: String) {
        if systemSource != nil {
            let map = ["playpause": "toggle", "next track": "next", "previous track": "previous"]
            SystemMedia.shared.send(map[cmd] ?? cmd)
            return
        }
        guard scriptingAllowed else {
            status = "Turn on Spotify & Apple Music control in Settings › Music"
            return
        }
        guard isRunning else {
            let running = Player.allCases.first { $0.isRunning }
            guard let r = running else { status = "Open Spotify or Apple Music to play"; return }
            player = r
            return command(cmd)
        }
        runAsync("tell application id \"\(player.bundleID)\" to \(cmd)", for: player)
    }

    /// Jump to `seconds` in the current track (Spotify and Music both take seconds).
    /// Bring the player app (Spotify / Apple Music) to the front.
    func openPlayer() {
        let id = systemSource ?? player.bundleID
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
            app.activate()
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    func seek(to seconds: Double) {
        guard hasTrack, duration > 0 else { return }
        let t = min(max(seconds, 0), duration)
        if systemSource != nil { SystemMedia.shared.send("seek \(String(format: "%.2f", t))") }
        else { command("set player position to \(String(format: "%.2f", t))") }
        position = t
        positionStamp = Date()
        objectWillChange.send()
        tickLyric()
    }

    /// Pull current state once (e.g. at launch, before any notification arrived). A playing app wins
    /// over a paused one. Only asks apps that are already running (AppleScript would launch them).
    func refreshIfRunning() {
        guard !offline, scriptingAllowed else { return }
        let running = Player.allCases.filter(\.isRunning)
        guard !running.isEmpty else { return }
        Self.scriptQueue.async {
            var chosen: (Player, [String])?
            var errHit: (Player, Int)?
            for p in running {
                let script = """
                tell application id "\(p.bundleID)"
                    if player state is stopped then return "stopped"
                    set t to current track
                    return (name of t) & tab & (artist of t) & tab & (album of t) & tab & (player state as string) & tab & (player position as string) & tab & ((duration of t) as string)
                end tell
                """
                let r = Self.execScript(script)
                if let code = r.errorCode { errHit = (p, code); continue }
                guard let out = r.string else { continue }
                let f = out.components(separatedBy: "\t")
                guard f.count == 6 else { continue }
                if f[3] == "playing" { chosen = (p, f); break }
                if chosen == nil { chosen = (p, f) }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, !self.offline, self.scriptingAllowed else { return }
                    if let (p, f) = chosen {
                        if self.hasTrack, self.isPlaying, f[3] != "playing" { return }
                        self.apply(fields: f, from: p)
                    } else if let (p, code) = errHit {
                        self.reportScriptError(code, for: p)
                    }
                }
            }
        }
    }

    private func apply(fields f: [String], from p: Player) {
        player = p
        let num = { (s: String) in Double(s.replacingOccurrences(of: ",", with: ".")) ?? 0 }
        update(title: f[0], artist: f[1], album: f[2], playing: f[3] == "playing",
               position: num(f[4]), duration: num(f[5]) / p.scriptDurationScale, artworkURL: nil)
        // Launch path: the badge (Spotify / Apple Music logo) must show right away, not after the next event.
        refreshSource()
    }

    /// Self-test hook: a track read at launch (no notification yet) gets its source badge.
    func selfTestLaunchSource() -> Bool {
        let saved = (offline, lyricsEnabled, player)
        lyricsEnabled = false; offline = true
        defer { clear(); systemSource = nil; offline = saved.0; lyricsEnabled = saved.1; player = saved.2 }
        clear(); systemSource = nil
        apply(fields: ["Launch Song", "Emper", "", "playing", "0", "180000"], from: .spotify)
        return source == .spotify
    }

    // MARK: Artwork & lyrics

    private func loadArtwork(url: String?) {
        artworkTask?.cancel()
        guard !offline, systemSource == nil else { return }
        let key = trackKey
        if player == .music {
            // Music has no artwork URL; the artwork's raw image data comes straight from AppleScript.
            guard isRunning, scriptingAllowed else { return }
            runAsync("tell application id \"\(Player.music.bundleID)\" to get raw data of artwork 1 of current track",
                     for: .music, wantData: true) { [weak self] _, d in
                guard let self, self.trackKey == key, let d, let img = NSImage(data: d) else { return }
                self.artwork = img
            }
            return
        }
        if let url { return fetchArtwork(urlString: url, key: key) }
        if isRunning, scriptingAllowed {
            let p = player
            runAsync("tell application id \"\(p.bundleID)\" to return artwork url of current track", for: p) { [weak self] s, _ in
                guard let self, self.trackKey == key else { return }
                if let s { self.fetchArtwork(urlString: s, key: key) }
                else if p == .spotify, let id = self.spotifyTrackID { self.loadSpotifyCover(id, key: key) }
            }
            return
        }
        if player == .spotify, let id = spotifyTrackID { loadSpotifyCover(id, key: key) }
    }

    private func fetchArtwork(urlString: String, key: String) {
        // Artwork over HTTPS only (no plain-HTTP fetch of a URL reported by another app).
        guard let u = URL(string: urlString), u.scheme?.lowercased() == "https" else { return }
        artworkTask = Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: u), let img = NSImage(data: data) else { return }
            guard let self, self.trackKey == key else { return }
            self.artwork = img
        }
    }

    /// Spotify without AppleScript or Now Playing: the cover from Spotify's public oEmbed (sends only the
    /// track id, to Spotify).
    private func loadSpotifyCover(_ trackID: String, key: String) {
        let id = trackID.replacingOccurrences(of: "spotify:track:", with: "")
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber }),
              let url = URL(string: "https://open.spotify.com/oembed?url=https://open.spotify.com/track/\(id)") else { return }
        artworkTask = Task { [weak self] in
            struct OEmbed: Decodable { let thumbnail_url: String? }
            guard let (d, _) = try? await URLSession.shared.data(from: url),
                  let s = (try? JSONDecoder().decode(OEmbed.self, from: d))?.thumbnail_url,
                  let u = URL(string: s), u.scheme?.lowercased() == "https",
                  let (img, _) = try? await URLSession.shared.data(from: u), let image = NSImage(data: img) else { return }
            guard let self, self.trackKey == key, self.artwork == nil else { return }
            self.artwork = image
        }
    }

    private func loadLyrics() {
        lyricsTask?.cancel()
        lyrics = []
        lyricsStatus = ""
        guard lyricsEnabled, hasTrack, !offline else { return }
        var comps = URLComponents(string: "https://lrclib.net/api/get")!
        comps.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "album_name", value: album),
        ]
        if duration > 0 { comps.queryItems?.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }
        guard let url = comps.url else { return }
        var req = URLRequest(url: url)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        req.setValue("Emper/\(version) (macOS)", forHTTPHeaderField: "User-Agent")
        lyricsStatus = "Loading lyrics…"
        let key = trackKey
        lyricsTask = Task { [weak self] in
            struct Response: Decodable { let syncedLyrics: String?; let plainLyrics: String? }
            let result = try? await URLSession.shared.data(for: req)
            guard let self, self.trackKey == key else { return }
            guard let (data, resp) = result, (resp as? HTTPURLResponse)?.statusCode == 200,
                  let r = try? JSONDecoder().decode(Response.self, from: data) else {
                self.lyricsStatus = "No lyrics found"
                return
            }
            let lines = LRC.parse(r.syncedLyrics ?? "")
            self.lyrics = lines
            self.tickLyric()
            self.lyricsStatus = lines.isEmpty ? (r.plainLyrics == nil ? "No lyrics found" : "No synced lyrics") : ""
        }
    }

    // MARK: AppleScript

    /// Serial background queue: NSAppleScript is not thread-safe across threads and must never block the UI.
    private static let scriptQueue = DispatchQueue(label: "com.skrubbb.emper.applescript", qos: .userInitiated)

    private func reportScriptError(_ code: Int, for p: Player) {
        status = code == -1743
            ? "Allow Emper to control \(p.name) in System Settings › Privacy & Security › Automation"
            : "Couldn't reach \(p.name) (\(code))"
    }

    private func runAsync(_ source: String, for p: Player? = nil, wantData: Bool = false,
                          done: (@MainActor (String?, Data?) -> Void)? = nil) {
        // Never touch another app without the person's opt-in (this is what makes macOS ask).
        guard scriptingAllowed, !offline else { done?(nil, nil); return }
        let target = p ?? player
        Self.scriptQueue.async {
            let r = Self.execScript(source, wantData: wantData)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    if let code = r.errorCode {
                        self.reportScriptError(code, for: target)
                        done?(nil, nil)
                    } else {
                        done?(r.string, r.data)
                    }
                }
            }
        }
    }

    nonisolated private static func execScript(_ source: String, wantData: Bool = false)
        -> (string: String?, data: Data?, errorCode: Int?) {
        var err: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&err)
        if let err {
            return (nil, nil, err[NSAppleScript.errorNumber] as? Int ?? 0)
        }
        return (wantData ? nil : result?.stringValue, wantData ? result?.data : nil, nil)
    }
}
