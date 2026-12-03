import Foundation

/// Re-checks saved songs against the lyrics sites: finds lyrics that belong to another song
/// (saved by the older, looser search) and line-timed songs that now have word timing.
enum LibraryCheck {
    enum Verdict: String {
        case ok            // the saved lyrics are this song's
        case upgraded      // same song, now with word-by-word timing
        case wrong         // the saved lyrics are another song's; replaced
        case suspect       // two sites agree on other words; left alone for the user to pick
        case unconfirmed   // no site has this title, so it can't be checked
        case skipped       // pasted, 汽水音乐 or heard: the user's own choice
    }

    /// `library`: the other saved songs. Lyrics that are word for word another saved song's
    /// (with a different title) are the old search's mistake, and get replaced.
    static func check(_ s: SavedSong, library: [SavedSong] = []) async -> (Verdict, SavedSong?) {
        guard ["NetEase", "LRCLIB", "Kugou"].contains(s.source) else { return (.skipped, nil) }
        let mine = s.lines.map(\.text)
        let copiesAnother = library.contains { o in
            o.id != s.id && !LyricsMatch.sameTitle(o.title, s.title) && LyricsMatch.overlap(mine, o.lines.map(\.text)) >= 0.6
        }
        let duration = s.duration ?? 0
        var accepted: [LyricsService.Candidate] = []
        for title in TitleCleaner.searchVariants(s.title) {
            let all = await LyricsService.candidates(title: title, artist: s.artist, duration: duration)
            accepted = LyricsService.ranked(all.filter { LyricsService.accept($0, title: s.title, artist: s.artist, duration: duration) },
                                            artist: s.artist, duration: duration, title: s.title)
            if !accepted.isEmpty { break }
        }
        guard !accepted.isEmpty else { return (.unconfirmed, nil) }

        var found: [SavedSong] = []
        for c in accepted.prefix(6) {
            if let f = await LyricsService.download(c) { found.append(f) }
        }
        let texts = found.map { $0.lines.map(\.text) }
        let same = found.indices.filter { LyricsMatch.overlap(mine, texts[$0]) >= 0.5 }
        if !same.isEmpty {
            if s.timing != .word, !wordSynced(s), let w = same.first(where: { found[$0].timing == .word }) {
                // Keep the song's own text (traditional characters, its line breaks); take the times.
                let mineClean = LyricsMatch.dropCredits(s.lines, title: s.title, artist: s.artist)
                if let (lines, timing) = LyricsMatch.transferTiming(to: mineClean, from: found[w].lines), timing == .word {
                    var up = s
                    up.lines = lines
                    up.timing = .word
                    up.offset = 0
                    return (.upgraded, up)
                }
                // Whole new lyrics only when they're timed like the old ones (same recording).
                if let gap = LyricsMatch.timingGap(s.lines, found[w].lines), gap < 0.8 {
                    return (.upgraded, s.replacingLyrics(with: found[w]))
                }
                return (.ok, nil)
            }
            return (.ok, nil)
        }
        if copiesAnother, let first = found.first {
            return (.wrong, s.replacingLyrics(with: found.first { $0.timing == .word } ?? first))
        }
        // Two different sites agreeing on other words is a strong hint, but versions (rap
        // remixes, medleys) differ too, so the user decides.
        for i in found.indices {
            let agree = found.indices.filter { $0 != i && found[$0].source != found[i].source
                && LyricsMatch.overlap(texts[i], texts[$0]) >= 0.5 }
            if !agree.isEmpty {
                return (.suspect, nil)
            }
        }
        return (.unconfirmed, nil)
    }

    /// Most lines already timed by Sync words: keep them.
    private static func wordSynced(_ s: SavedSong) -> Bool {
        s.lines.filter { $0.words != nil }.count * 2 >= s.lines.count
    }
}

extension SavedSong {
    /// New lyrics for the same saved song: keeps its name, platforms, links, plays and likes,
    /// and carries pinyin fixes and translations over to lines with the same words.
    func replacingLyrics(with found: SavedSong) -> SavedSong {
        var s = self
        s.lines = found.lines
        s.source = found.source
        s.timing = found.timing
        s.offset = 0
        s.sourceTitle = found.sourceTitle ?? found.title
        s.sourceArtist = found.sourceArtist ?? found.artist
        if found.source == "NetEase" { s.neteaseID = found.neteaseID }
        if s.duration == nil { s.duration = found.duration }
        var fixes: [String: [String]] = [:], translations: [String: String] = [:]
        for l in lines {
            let k = LyricsMatch.normalize(l.text)
            if let p = l.pinyinOverride { fixes[k] = p }
            if let t = l.translation { translations[k] = t }
        }
        for i in s.lines.indices {
            let k = LyricsMatch.normalize(s.lines[i].text)
            s.lines[i].pinyinOverride = fixes[k]
            s.lines[i].translation = translations[k]
        }
        return s
    }
}
