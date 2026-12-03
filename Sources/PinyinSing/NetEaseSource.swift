import Foundation

/// Lyrics source: NetEase Cloud Music's public web search and lyric endpoints.
/// Unofficial; it's kept in its own file so it can be removed on its own if needed.
extension LyricsService {
    // MARK: NetEase Cloud Music (public web API, line timing; word timing when it's returned)

    struct NESearch: Decodable {
        struct Result: Decodable { let songs: [Song]? }
        struct Song: Decodable {
            let id: Int
            let name: String
            let artists: [Artist]
            let duration: Double?
        }
        struct Artist: Decodable { let name: String }
        let result: Result?
    }

    struct NELyric: Decodable {
        struct Block: Decodable { let lyric: String? }
        let lrc: Block?
        let yrc: Block?
    }

    /// Search "title + first artist (no brackets)" and the title alone, results together.
    static func neteaseSearch(title: String, artist: String) async -> [NESearch.Song] {
        let parts = artistParts(artist)
        let shortArtist = parts.first { !$0.contains("(") } ?? parts.first ?? ""
        var songs: [NESearch.Song] = []
        for q in Set([shortArtist.isEmpty ? title : "\(title) \(shortArtist)", title]).sorted(by: { $0.count > $1.count }) {
            var c = URLComponents(string: "https://music.163.com/api/search/get")!
            c.queryItems = [.init(name: "s", value: q), .init(name: "type", value: "1"), .init(name: "limit", value: "15")]
            if let r: NESearch = try? await get(c.url!, referer: "https://music.163.com") {
                for s in r.result?.songs ?? [] where !songs.contains(where: { $0.id == s.id }) { songs.append(s) }
            }
        }
        return songs
    }

    /// One song's lyrics: word timing (YRC) when NetEase has it, else line timing.
    static func neteaseLyrics(id: Int) async -> [LyricLine]? {
        var lc = URLComponents(string: "https://music.163.com/api/song/lyric")!
        lc.queryItems = [.init(name: "id", value: String(id)), .init(name: "lv", value: "1"),
                         .init(name: "yv", value: "1"), .init(name: "tv", value: "-1")]
        guard let lyr: NELyric = try? await get(lc.url!, referer: "https://music.163.com") else { return nil }
        if let y = lyr.yrc?.lyric, case let lines = LyricsParser.yrc(y), !lines.isEmpty { return lines }
        if let l = lyr.lrc?.lyric, case let lines = LyricsParser.lrc(l), lines.count > 2 { return lines }
        return nil
    }

    struct NEDetail: Decodable { let songs: [NESearch.Song]? }

    /// Title, artists and length of one NetEase song (for links).
    static func neteaseSong(id: Int) async -> NESearch.Song? {
        var c = URLComponents(string: "https://music.163.com/api/song/detail/")!
        c.queryItems = [.init(name: "ids", value: "[\(id)]")]
        let d: NEDetail? = try? await get(c.url!, referer: "https://music.163.com")
        return d?.songs?.first
    }

    /// NetEase's id for a song (used to open it in the NetEase app).
    static func neteaseID(title: String, artist: String, duration: Double) async -> Int? {
        var c = URLComponents(string: "https://music.163.com/api/search/get")!
        c.queryItems = [.init(name: "s", value: "\(title) \(artist)"),
                        .init(name: "type", value: "1"), .init(name: "limit", value: "10")]
        guard let search: NESearch = try? await get(c.url!, referer: "https://music.163.com"),
              let songs = search.result?.songs, !songs.isEmpty else { return nil }
        let best = songs.max { score($0, title, artist, duration) < score($1, title, artist, duration) }!
        return score(best, title, artist, duration) > 2 ? best.id : nil
    }

    static func score(_ s: NESearch.Song, _ title: String, _ artist: String, _ duration: Double) -> Double {
        var v = 0.0
        let n = s.name.lowercased(), t = title.lowercased()
        if n == t { v += 3 } else if n.contains(t) || t.contains(n) { v += 1.5 }
        if sameArtist(artist, s.artists.map(\.name)) { v += 2 }
        if duration > 0, let d = s.duration {
            let diff = abs(d / 1000 - duration)
            if diff < 3 { v += 2 } else if diff < 10 { v += 1 } else if diff > 30 { v -= 1 }
        }
        return v
    }
}
