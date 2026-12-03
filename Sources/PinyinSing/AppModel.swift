import AppKit
import CoreImage
import SwiftUI

/// Ties it together: what's playing → find (or load saved) lyrics → show them.
@MainActor
final class AppModel: ObservableObject {
    enum Status: Equatable {
        case idle               // nothing playing
        case searching
        case found
        case notFound           // nothing online; user can paste
    }

    let nowPlaying = NowPlayingMonitor()
    let library = LyricsLibrary()
    let settings = AppSettings()
    let listener = Listener()
    let wordSync = WordSync()
    private var syncTimer: Timer?
    private var lastPos: Double = 0
    private var lastTick = Date()

    @Published private(set) var song: SavedSong?
    @Published private(set) var status: Status = .idle

    private var searchTask: Task<Void, Never>?
    private var lastKey: String?

    /// Whether the floating lyrics island is showing. The app opens with the dashboard instead.
    @Published var islandShown = false
    /// Set when translations are on but this Mac doesn't have the language pack yet.
    @Published var translationNeedsDownload: Locale.Language?

    /// Translates the current song's lines into English (once; saved with the song).
    func translateCurrent() {
        guard settings.showTranslation, let s = song, !LyricTranslator.pending(s).isEmpty else { return }
        Task {
            switch await LyricTranslator.translate(s) {
            case .done(let t):
                translationNeedsDownload = nil
                // Keep edits made meanwhile; only add the translations.
                var latest = library.song(forKey: t.id) ?? t
                guard latest.lines.count == t.lines.count else { return }
                for i in latest.lines.indices where latest.lines[i].translation == nil {
                    latest.lines[i].translation = t.lines[i].translation
                }
                update(latest)
            case .needsDownload(let lang):
                translationNeedsDownload = lang
            case .unavailable:
                break
            }
        }
    }

    /// The platform the current song is playing on (YouTube and Spotify can both be Chrome).
    @Published private(set) var platform: String?
    private var platformLink: String?

    /// Message after trying to play a saved song in its app (shown as a toast).
    @Published var playMessage: String?
    /// A song whose app isn't known yet; the dashboard asks which app to open it in.
    @Published var choosingApp: SavedSong?
    /// Moves the island back to bottom-center (set up by the app delegate).
    var resetIsland: () -> Void = {}

    /// Short message about the last 汽水音乐 link import, shown on the Now Playing page.
    @Published var qishuiMessage: String?
    @Published private(set) var qishuiBusy = false
    private var pasteboardCount = NSPasteboard.general.changeCount
    private var pasteboardTimer: Timer?

    /// Listening test: where in the song it started, and the result once stopped.
    @Published private(set) var listenStart: Double?
    @Published private(set) var listenReport: ListenScore.Report?

    init() {
        nowPlaying.start()
        wordSync.onSynced = { [weak self] synced, count in
            guard let self else { return }
            // Keep any edits made while it was aligning (pinyin fixes, likes), add the word times.
            var s = self.library.song(forKey: synced.id) ?? synced
            if synced.offsetTries != s.offsetTries {
                // Timing measured against the singing.
                let before = s.offset
                s.offsetTries = synced.offsetTries
                s.offsetChecked = synced.offsetChecked
                if synced.offsetChecked == true, s.offset == 0 { s.offset = synced.offset }
                self.update(s)
                if s.offset != before {
                    self.notify("Timing fixed", detail: String(format: "%@ was %.2f s %@; it's matched to the singing now",
                                                               s.title, abs(s.offset), s.offset > 0 ? "late" : "early"))
                }
                return
            }
            if s.timing == .none, synced.timing == .word, s.lines.count == synced.lines.count {
                // Pasted lyrics timed from a whole play: every line gets its time.
                let fixes = Dictionary(s.lines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                s.lines = synced.lines.map { l in
                    var l = l
                    l.pinyinOverride = fixes[l.id]?.pinyinOverride ?? l.pinyinOverride
                    l.translation = fixes[l.id]?.translation ?? l.translation
                    return l
                }
                s.timing = .word
                self.update(s)
                self.notify("Lyrics timed", detail: "\(s.title) now follows the singing")
                return
            }
            for (i, line) in synced.lines.enumerated() where i < s.lines.count && line.words != nil && s.lines[i].words == nil {
                s.lines[i].words = line.words
                s.lines[i].start = line.start
            }
            self.update(s)
            self.notify("Words synced", detail: "\(count) lines of \(s.title) now follow the singing")
        }
        syncTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.syncTick() }
        }
        // Songs saved before platforms: turn the stored app into a platform, start the list of
        // platforms, and move the single link into the per-platform links.
        for var s in library.songs {
            var changed = false
            if s.app == nil, s.source == "汽水音乐" { s.app = "qishui"; changed = true }
            if let a = s.app, a.contains(".") { s.app = Platform.migrate(a); changed = true }
            if s.apps == nil, let a = s.app { s.apps = [a]; changed = true }
            if let link = s.playLink, let a = s.app {
                s.links = (s.links ?? [:]).merging([a: link]) { old, _ in old }
                s.playLink = nil
                changed = true
            }
            if changed { library.save(s) }
        }
        // A 汽水音乐 share link copied while a song has no lyrics gets imported automatically.
        pasteboardTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkPasteboard() }
        }
        Task { @MainActor in
            for await art in nowPlaying.$artwork.values {
                if let art, let id = self.song?.id { self.library.saveArtwork(art, for: id) }
                // The Album theme takes its color from the art.
                withAnimation(.easeInOut(duration: 0.8)) { self.settings.artColor = art.flatMap(averageColor) }
            }
        }
        // React to song changes.
        Task { @MainActor in
            for await track in nowPlaying.$track.values {
                self.trackChanged(track)
            }
        }
    }

    /// Playback time for the lyrics, including the song's own offset.
    func position(at date: Date) -> Double {
        nowPlaying.position(at: date) + (song?.offset ?? 0) + settings.leadTime
    }

    /// Records line-timed songs so Sync words can time each character. A pause or jump ends
    /// the current recording (it gets synced) and a new one starts when playback continues.
    private func syncTick() {
        let now = Date()
        let pos = nowPlaying.position(at: now)
        defer { lastPos = pos; lastTick = now }
        let lyricPos = pos + (song?.offset ?? 0)
        if let id = wordSync.recordingSongID {
            let expected = lastPos + now.timeIntervalSince(lastTick)
            let lastLyric = lastPos + (song?.offset ?? 0)
            // Measuring the offset only needs about 40 s of singing.
            let measuredEnough = song.map { !WordSync.needsSync($0) && WordSync.needsOffsetCheck($0) } == true
                && lastPos - (wordSync.recordingStart ?? lastPos) > 40
            if id != song?.id || !nowPlaying.isPlaying || abs(pos - expected) > 1.5 || measuredEnough {
                wordSync.stopRecording(at: lastLyric, keep: true)
            } else {
                return
            }
        }
        guard settings.syncWords, nowPlaying.isPlaying, let s = song, status == .found,
              let track = nowPlaying.track, WordSync.needsSync(s) || WordSync.needsOffsetCheck(s),
              listener.state != .listening else { return }
        // Untimed lyrics are timed from one whole play, so the recording has to start at the start.
        if WordSync.needsWholeSong(s), pos > 4 { return }
        wordSync.startRecording(s, bundleID: track.bundleID, at: lyricPos)
    }

    private func trackChanged(_ track: Track?) {
        guard let track else {
            lastKey = nil
            status = .idle
            return
        }
        guard track.key != lastKey else { return }
        lastKey = track.key
        searchTask?.cancel()
        let (p, link) = Player.identify(track)
        platform = p
        platformLink = link
        browserAccessDenied = Player.browserAccessDenied
        if Platform.isBrowser(track.bundleID), p == "browser" || link == nil { identifyAgain(track) }
        if ProcessInfo.processInfo.environment["YY_FORCE_NOTFOUND"] != nil {   // developer check for the empty state
            song = nil
            status = .notFound
            return
        }

        if let (found, fuzzy) = library.song(matching: track) {
            var saved = found
            if fuzzy {
                // Remember this app's name for the song so next time it's an exact match.
                saved.aliases = (saved.aliases ?? []) + [track.key]
            }
            saved = played(saved, on: track)
            library.save(saved)
            song = saved
            status = .found
            keepArtwork()
            return
        }
        song = nil
        status = .searching
        searchTask = Task { [weak self] in
            let found = await LyricsService.find(for: track)
            guard let self, !Task.isCancelled, self.lastKey == track.key else { return }
            if let found {
                let s = self.played(found, on: track)
                self.library.save(s)
                self.song = s
                self.status = .found
                self.keepArtwork()
            } else {
                self.status = .notFound
            }
        }
    }

    func retrySearch() {
        lastKey = nil
        if let t = nowPlaying.track {
            if let s = library.song(forKey: t.key) { library.delete(s) }
            trackChanged(t)
        }
    }

    /// Save lyrics the user pasted in (LRC with times, or plain text). Plain text gets its timing
    /// from a timed copy of the same words online; if there's none, from the singing the first
    /// time the song plays from start to end (Sync words). Returns a message for the user.
    func savePasted(_ text: String, title: String, artist: String) async -> String {
        let (lines, timing) = LyricsParser.pasted(text)
        guard !lines.isEmpty else { return "There were no lyrics in that text." }
        var s = SavedSong(id: "", title: title, artist: artist, duration: nil, source: "Pasted", timing: timing, lines: lines)
        if timing == .none { s = await timed(s) }
        attach(s, title: title, artist: artist)
        return message(for: s)
    }

    /// Lyrics from a link (song page or lyrics site). Returns a message for the user.
    func importLink(_ link: String, title: String, artist: String) async -> String {
        do {
            switch try await LinkImport.fetch(link) {
            case .song(var s):
                if s.timing == .none { s = await timed(s) }
                attach(s, title: title.isEmpty ? s.title : title, artist: artist.isEmpty ? s.artist : artist)
                return message(for: s)
            case .text(let lines, _):
                var s = SavedSong(id: "", title: title, artist: artist, duration: nil, source: "Link", timing: .none, lines: lines)
                s = await timed(s)
                attach(s, title: title, artist: artist)
                return message(for: s)
            }
        } catch {
            return error.localizedDescription
        }
    }

    /// Untimed lyrics: borrows the timing of an online copy with the same words.
    private func timed(_ s: SavedSong) async -> SavedSong {
        let duration = nowPlaying.track?.duration ?? s.duration ?? 0
        guard let copy = await LyricsService.timedCopy(of: s.lines, title: s.title, artist: s.artist, duration: duration),
              let (lines, timing) = LyricsMatch.transferTiming(to: s.lines, from: copy.lines) else { return s }
        var out = s
        out.lines = lines
        out.timing = timing
        out.source = "\(s.source) · timed by \(copy.source)"
        return out
    }

    private func message(for s: SavedSong) -> String {
        switch s.timing {
        case .word: return "Saved. It follows along word by word."
        case .line: return "Saved. It follows along line by line."
        case .none:
            return settings.syncWords && WordSync.isInstalled
                ? "Saved. No timed copy online, so play the song once from the start to the end: it gets timed to the singing and follows along from then on."
                : "Saved, but there's no timed copy online. Turn on Sync words in Settings and play it once from the start to time it to the singing."
        }
    }

    /// Saves lyrics for a song, keeping what's known about it (plays, platforms, likes, pinyin fixes).
    /// When it's the song playing, it's shown right away.
    private func attach(_ found: SavedSong, title: String, artist: String) {
        let key = SongKey.make(title: title, artist: artist)
        let playing = nowPlaying.track.flatMap { $0.key == key ? $0 : nil }
        let existing = library.song(forKey: key) ?? playing.flatMap { library.song(matching: $0)?.song }
        var s: SavedSong
        if let existing {
            s = existing.replacingLyrics(with: found)
        } else {
            s = found
            s.sourceTitle = found.title.isEmpty ? nil : found.title
            s.id = key
            s.title = TitleCleaner.title(title)
            s.artist = TitleCleaner.artist(artist)
        }
        if let d = playing?.duration, d > 0 { s.duration = d }
        library.save(s)
        if playing != nil || song?.id == s.id {
            song = s
            status = .found
            lastKey = nowPlaying.track?.key
            keepArtwork()
        }
    }

    /// Lyrics the user picked from the "Wrong lyrics?" list.
    func choose(_ c: LyricsService.Candidate, for current: SavedSong) async -> Bool {
        guard let found = await LyricsService.download(c) else { return false }
        update(current.replacingLyrics(with: found))
        return true
    }

    /// Notes the platform it played on (added to its list, so a song played on 汽水音乐 and on
    /// Spotify shows up under both), a link back to it, and the play count.
    private func played(_ s: SavedSong, on track: Track) -> SavedSong {
        var s = s
        let p = platform ?? Platform.from(bundle: track.bundleID)
        guard p != "browser" else {   // unknown site: count the play, don't file it anywhere
            s.playCount = (s.playCount ?? 0) + 1
            s.lastPlayed = Date()
            return s
        }
        s.app = p
        if !(s.apps ?? []).contains(p) { s.apps = (s.apps ?? []) + [p] }
        if let link = platformLink { s.links = (s.links ?? [:]).merging([p: link]) { _, new in new } }
        s.playCount = (s.playCount ?? 0) + 1
        s.lastPlayed = Date()
        return s
    }

    /// Opens a saved song in the app it came from, behind the dashboard.
    func play(_ s: SavedSong) {
        guard s.app != nil else { choosingApp = s; return }
        Task {
            switch await Player.play(s) {
            case .playing(let name): toast("Opening in \(name)…")
            case .openedApp(let name):
                toast("\(name) opened behind this window. It can't be told which song to play, so \"\(s.title)\" is copied: press ⌘V in its search.")
            case .unavailable:
                toast("Couldn't open \(s.title).")
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @Published private(set) var checking = false
    @Published private(set) var checkMessage: String?

    /// Re-checks every saved song (see `LibraryCheck`).
    func checkLibrary() {
        guard !checking else { return }
        checking = true
        Task {
            var fixed = 0, upgraded = 0, total = 0
            let all = library.songs
            for s in all {
                total += 1
                checkMessage = "Checking \(total) of \(all.count)…"
                let (v, new) = await LibraryCheck.check(s, library: library.songs)
                guard let new, var latest = library.song(forKey: s.id) else { continue }
                latest = latest.replacingLyrics(with: new)
                latest.lines = new.lines   // keep the checked lines exactly (timing moved onto them)
                update(latest)
                if v == .wrong { fixed += 1 } else if v == .upgraded { upgraded += 1 }
            }
            checking = false
            checkMessage = "Done: \(fixed) wrong lyrics replaced, \(upgraded) songs now word by word."
        }
    }

    /// macOS didn't let us read the browser's tabs, so Spotify and YouTube can't be told apart.
    @Published private(set) var browserAccessDenied = false

    /// The browser tab's title often changes a moment after the song starts, so look again
    /// (twice) and file the song under its platform once it's known.
    private func identifyAgain(_ track: Track) {
        Task { @MainActor in
            for delay in [2.5, 6.0] {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard nowPlaying.track?.key == track.key else { return }
                let (p, link) = Player.identify(track)
                browserAccessDenied = Player.browserAccessDenied
                guard p != "browser" else { continue }
                let changed = p != platform || (link != nil && link != platformLink)
                platform = p
                platformLink = link ?? platformLink
                if changed, var s = song {
                    if !(s.apps ?? []).contains(p) { s.apps = (s.apps ?? []) + [p] }
                    s.app = p
                    if let link { s.links = (s.links ?? [:]).merging([p: link]) { _, new in new } }
                    update(s)
                }
                if link != nil { return }
            }
        }
    }

    /// Asks again for browser access (macOS shows its prompt), or opens the Automation settings.
    func fixBrowserAccess() {
        Player.openAutomationSettings()
    }

    /// Plays a song on a chosen platform and remembers it there.
    func play(_ s: SavedSong, in platform: String) {
        var s = s
        s.app = platform
        if !(s.apps ?? []).contains(platform) { s.apps = (s.apps ?? []) + [platform] }
        update(s)
        play(s)
    }

    /// Short confirmation shown in the middle of the dashboard for 3 seconds.
    struct Notice: Equatable { var id = UUID(); var title: String; var detail: String? }
    @Published var notice: Notice?
    private var noticeTask: Task<Void, Never>?

    func notify(_ title: String, detail: String? = nil) {
        noticeTask?.cancel()
        withAnimation(.spring(response: 0.38, dampingFraction: 0.75)) { notice = Notice(title: title, detail: detail) }
        noticeTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.35)) { notice = nil }
        }
    }

    private var toastTask: Task<Void, Never>?
    func toast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { playMessage = text }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { playMessage = nil }
        }
    }

    /// Plays from a lyric line's time (undoing the song's timing shift and the lead time).
    func seek(toLyricTime t: Double) {
        nowPlaying.seek(to: t - (song?.offset ?? 0) - settings.leadTime - 0.2)
    }

    private func keepArtwork() {
        translateCurrent()
        if let art = nowPlaying.artwork, let id = song?.id { library.saveArtwork(art, for: id) }
    }

    // MARK: 汽水音乐 share links

    private func checkPasteboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != pasteboardCount else { return }
        pasteboardCount = pb.changeCount
        // Accepted when the song has no lyrics, or when it's playing in 汽水音乐 and its lyrics
        // came from somewhere else (汽水音乐's own are exact for its remixes, with word timing).
        let wanted = status == .notFound
            || (nowPlaying.track?.bundleID == "com.soda.music" && song?.source != "汽水音乐")
        guard wanted, !qishuiBusy, let text = pb.string(forType: .string),
              Qishui.looksLikeLink(text) else { return }
        Task { await importQishui(text) }
    }

    /// Gets lyrics from a 汽水音乐 share link and attaches them to the song that's playing
    /// (when it's the same song), so they load automatically from now on.
    func importQishui(_ link: String) async {
        qishuiBusy = true
        defer { qishuiBusy = false }
        qishuiMessage = "Getting lyrics from 汽水音乐…"
        guard let result = try? await Qishui.fetch(link: link) else {
            qishuiMessage = "That link didn't have lyrics. Make sure it's a song's share link from 汽水音乐."
            return
        }
        var s = result.song
        if let track = nowPlaying.track, isSameSong(result, track) {
            let ownKey = s.id
            s.id = track.key
            s.aliases = ownKey == track.key ? nil : [ownKey]
            if track.duration > 0 { s.duration = track.duration }
            if let old = library.song(forKey: track.key) { library.delete(old) }
            library.save(s)
            song = s
            lastKey = track.key
            status = .found
            keepArtwork()
            qishuiMessage = "Saved \(s.title) from 汽水音乐 (\(timingLabel(s.timing)))."
        } else {
            library.save(s)
            qishuiMessage = "Saved \(s.title) by \(s.artist). It isn't the song playing now, so it'll show up when that song plays."
        }
    }

    private func isSameSong(_ r: Qishui.Result, _ t: Track) -> Bool {
        if r.duration > 0, t.duration > 0 { return abs(r.duration - t.duration) < 3 }
        let titles = Set(TitleCleaner.searchVariants(t.title).map { $0.lowercased() })
        return titles.contains(r.title.lowercased())
    }

    // MARK: Listening (speech recognition)

    /// Starts listening to the app that's playing. With lyrics already saved, it's an accuracy test.
    func startListening() {
        guard let track = nowPlaying.track else { return }
        listenReport = nil
        listenStart = nowPlaying.position()
        let hints = song?.lines.map(\.text) ?? []
        Task {
            await listener.start(bundleID: track.bundleID, hints: hints) { [weak self] in
                self?.nowPlaying.position() ?? 0
            }
        }
    }

    /// Stops listening. A song with lyrics gets a score; a song without gets the heard lyrics saved.
    func stopListening() {
        listener.stop()
        defer { listenStart = nil }
        guard let from = listenStart, let track = nowPlaying.track else { return }
        let to = nowPlaying.position()
        if let s = song, s.timing != .none || !s.lines.isEmpty, s.source != "Heard" {
            listenReport = ListenScore.compare(heard: listener.heard, with: s, from: from, to: to)
            return
        }
        let lines = listener.lines()
        guard !lines.isEmpty else { return }
        var s = song?.source == "Heard" ? song! : SavedSong(
            id: track.key, title: TitleCleaner.title(track.title), artist: TitleCleaner.artist(track.artist),
            duration: track.duration, source: "Heard", timing: .word, lines: [])
        // Keep lines from earlier listens that don't overlap this one.
        s.lines = (s.lines.filter { $0.start < from - 0.5 || $0.start > to } + lines).sorted { $0.start < $1.start }
        library.save(s)
        song = s
        status = .found
        keepArtwork()
    }

    func update(_ s: SavedSong) {
        library.save(s)
        if song?.id == s.id { song = s }
    }

    func delete(_ s: SavedSong) {
        library.delete(s)
        if song?.id == s.id {
            song = nil
            lastKey = nil
            status = .notFound
        }
    }
}

/// Average color of an image (Core Image's area average), for the Album theme.
func averageColor(_ image: NSImage) -> Color? {
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let ci = CIImage(cgImage: cg)
    guard let f = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: ci, kCIInputExtentKey: CIVector(cgRect: ci.extent)]),
          let out = f.outputImage else { return nil }
    var px = [UInt8](repeating: 0, count: 4)
    CIContext(options: [.workingColorSpace: NSNull()])
        .render(out, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
    return Color(.sRGB, red: Double(px[0]) / 255, green: Double(px[1]) / 255, blue: Double(px[2]) / 255)
}
