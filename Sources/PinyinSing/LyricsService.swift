import Foundation

/// Finds timed lyrics online from Kugou (word-by-word timing for most Chinese songs), NetEase and
/// LRCLIB. A result is only used when its title is the song's title; a different singer or a
/// length more than 10 s off is only accepted from the user's own pick (see `candidates`).
enum LyricsService {
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) PinyinSing/0.2"

    /// One song a lyrics site has, before its lyrics are downloaded.
    struct Candidate: Identifiable, Hashable {
        var id: String { "\(source):\(key)" }
        var source: String          // "Kugou", "NetEase", "LRCLIB"
        var key: String             // the site's id for it
        var title: String
        var artist: String
        var duration: Double?       // seconds
        var wordTiming: Bool        // known before downloading (Kugou always has it)
        var accesskey: String? = nil
        var lrclibText: String? = nil
    }

    static func find(for track: Track) async -> SavedSong? {
        let artist = TitleCleaner.artist(track.artist)
        for title in TitleCleaner.searchVariants(track.title) {
            let all = await candidates(title: title, artist: artist, duration: track.duration)
            let ok = all.filter { accept($0, title: track.title, artist: artist, duration: track.duration) }
            for c in ranked(ok, artist: artist, duration: track.duration, title: track.title) {
                guard var s = await download(c) else { continue }
                if s.timing != .word, let better = await LinkImport.wordTimed(like: s) { s = better }
                return s.with(track: track)
            }
        }
        return nil
    }

    /// Everything the three sites return for a search, unfiltered (the "Wrong lyrics?" list).
    static func candidates(title: String, artist: String, duration: Double) async -> [Candidate] {
        async let kg = kugouSearch(title: title, artist: artist, duration: duration)
        async let ne = neteaseSearch(title: title, artist: artist)
        async let lr = lrclibSearch(title: title, artist: artist)
        var out: [Candidate] = []
        for c in await kg {
            out.append(Candidate(source: "Kugou", key: c.id, title: c.song ?? "", artist: c.singer ?? "",
                                 duration: c.duration.map { $0 / 1000 }, wordTiming: true, accesskey: c.accesskey))
        }
        for s in await ne {
            out.append(Candidate(source: "NetEase", key: String(s.id), title: s.name,
                                 artist: s.artists.map(\.name).joined(separator: ", "),
                                 duration: s.duration.map { $0 / 1000 }, wordTiming: false))
        }
        for i in await lr {
            out.append(Candidate(source: "LRCLIB", key: i.trackName ?? "", title: i.trackName ?? "", artist: i.artistName ?? "",
                                 duration: i.duration, wordTiming: false, lrclibText: i.syncedLyrics))
        }
        return out
    }

    /// Same title; same singer or (for covers) the exact same length; length within 10 s.
    static func accept(_ c: Candidate, title: String, artist: String, duration: Double) -> Bool {
        guard LyricsMatch.sameTitle(c.title, title) || LyricsMatch.sameTitle(c.title, TitleCleaner.title(title)) else { return false }
        // Instrumentals have no lyrics worth showing.
        if hasMarker(c.title, ["伴奏", "纯音乐", "instrumental", "karaoke", "inst."]) && !hasMarker(title, ["伴奏", "纯音乐", "instrumental", "karaoke", "inst."]) { return false }
        let diff = (duration > 0 && (c.duration ?? 0) > 0) ? abs(c.duration! - duration) : nil
        if let diff, diff > 10 { return false }
        if artist.isEmpty || sameArtist(artist, [c.artist]) { return true }
        return diff.map { $0 < 2 } ?? false
    }

    /// Best first: right length, word timing, right singer.
    static func ranked(_ cs: [Candidate], artist: String, duration: Double, title wantedTitle: String = "") -> [Candidate] {
        func score(_ c: Candidate) -> Double {
            var v = 0.0
            if let d = c.duration, duration > 0 {
                let diff = abs(d - duration)
                v += diff < 2 ? 3 : diff < 5 ? 2 : 1
            }
            // Without a length, Kugou's first results are often short preview clips.
            if c.wordTiming { v += duration > 0 ? 2 : -1 }
            if !artist.isEmpty, sameArtist(artist, [c.artist]) { v += 2 }
            if c.source == "NetEase" { v += 0.5 }
            // A remix, cover or live version when the player's title doesn't say so.
            if hasMarker(c.title, versionMarkers) && !hasMarker(wantedTitle, versionMarkers) { v -= 3 }   // NetEase's line times are usually the most careful
            return v
        }
        return cs.sorted { score($0) > score($1) }
    }

    static let versionMarkers = ["remix", "dj", "live", "翻自", "cover", "钢琴", "acoustic", "版", "mix", "现场", "伴奏", "demo", "加速", "降调", "升调", "0.8x", "1.2x"]

    static func hasMarker(_ title: String, _ markers: [String]) -> Bool {
        let t = title.lowercased()
        return markers.contains { t.contains($0) }
    }

    /// Gets the lyrics for one candidate. Credits ("作词：…") are dropped.
    static func download(_ c: Candidate) async -> SavedSong? {
        var lines: [LyricLine]?
        var neteaseID: Int?
        switch c.source {
        case "Kugou":
            lines = await kugouLyrics(id: c.key, accesskey: c.accesskey ?? "")
        case "NetEase":
            if let id = Int(c.key) { lines = await neteaseLyrics(id: id); neteaseID = id }
        case "LRCLIB":
            lines = c.lrclibText.map(LyricsParser.lrc)
        default: break
        }
        guard var lines else { return nil }
        lines = LyricsMatch.dropCredits(lines, title: c.title, artist: c.artist)
        guard lines.count > 2 else { return nil }
        let timing: Timing = lines.filter { $0.words != nil }.count * 2 >= lines.count ? .word : .line
        var s = SavedSong(id: "", title: c.title, artist: c.artist, duration: c.duration, source: c.source,
                          timing: timing, lines: lines)
        s.neteaseID = neteaseID
        s.sourceTitle = c.title
        s.sourceArtist = c.artist
        return s
    }

    /// Finds a timed copy of lyrics the user pasted (no timing): searches the title, then keeps the
    /// result whose words match the pasted words, whatever its title says.
    static func timedCopy(of lines: [LyricLine], title: String, artist: String, duration: Double) async -> SavedSong? {
        let text = lines.map(\.text)
        var tried = Set<String>()
        var best: (SavedSong, Double)?
        for q in [(title, artist), (title, "")] {
            for c in await candidates(title: q.0, artist: q.1, duration: duration) where !tried.contains(c.id) {
                tried.insert(c.id)
                if tried.count > 12 { break }
                // Another recording of the song (different intro) would put every line off.
                if duration > 0, let d = c.duration, abs(d - duration) > 4 { continue }
                guard let s = await download(c) else { continue }
                let o = LyricsMatch.overlap(text, s.lines.map(\.text))
                if o > 0.55, o + (s.timing == .word ? 0.1 : 0) > (best?.1 ?? 0) { best = (s, o + (s.timing == .word ? 0.1 : 0)) }
            }
            if best != nil { break }
        }
        return best?.0
    }

    /// Splits "胖虎(董欣怡), 牧言 MuYan" into comparable names: full-width characters made
    /// half-width (（ → (), lowercased, split on , / & 、 feat., with and without the part in brackets.
    static func artistParts(_ s: String) -> [String] {
        let half = (s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s).lowercased()
        let pieces = half.replacingOccurrences(of: #"\s*(,|/|&|、|;|\bfeat\.?|\bft\.?|\bx\b)\s*"#,
                                               with: "|", options: .regularExpression)
            .split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var out: [String] = []
        for p in pieces {
            out.append(p)
            let bare = p.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if !bare.isEmpty, bare != p { out.append(bare) }
            // "牧言 MuYan": also try just the Chinese name.
            if let first = p.split(separator: " ").first, first.count < p.count { out.append(String(first)) }
        }
        return out
    }

    /// True if any name in `artist` matches any of the source's artist names.
    static func sameArtist(_ artist: String, _ names: [String]) -> Bool {
        let mine = artistParts(artist)
        let theirs = names.flatMap(artistParts)
        return mine.contains { m in theirs.contains { t in m == t || (m.count > 1 && t.contains(m)) || (t.count > 1 && m.contains(t)) } }
    }

    /// No cookies and no cache: NetEase starts returning unrelated songs to a session that
    /// keeps its cookies.
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    static func get<T: Decodable>(_ url: URL, referer: String?) async throws -> T {
        var r = URLRequest(url: url, timeoutInterval: 10)
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let referer { r.setValue(referer, forHTTPHeaderField: "Referer") }
        let (data, _) = try await session.data(for: r)
        return try JSONDecoder().decode(T.self, from: data)
    }
}

extension SavedSong {
    /// Saves under the *player's* title/artist so the same song is found again next time.
    func with(track: Track) -> SavedSong {
        var s = self
        s.id = track.key
        if s.sourceTitle == nil { s.sourceTitle = s.title; s.sourceArtist = s.artist }
        s.title = TitleCleaner.title(track.title)
        s.artist = TitleCleaner.artist(track.artist)
        if track.duration > 0 { s.duration = track.duration }
        return s
    }
}
