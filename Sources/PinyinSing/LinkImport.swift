import Foundation

/// Gets lyrics from a link the user pastes:
/// - 汽水音乐 share links (word timing, see `Qishui`)
/// - NetEase song links (music.163.com/song?id=…, 163cn.tv short links)
/// - QQ Music song links (y.qq.com …/songDetail/<mid>)
/// - Spotify / YouTube links: the page gives the song's name, which is then searched
/// - any other web page with lyrics on it: timed LRC if the page has it, else the lyric text
enum LinkImport {
    enum Result {
        case song(SavedSong)                          // lyrics with timing
        case text([LyricLine], title: String?)        // lyrics without timing, still to be timed
    }

    enum Failure: Error, LocalizedError {
        case notALink, nothingFound
        var errorDescription: String? {
            switch self {
            case .notALink: return "That doesn't look like a link."
            case .nothingFound: return "Couldn't find lyrics on that page."
            }
        }
    }

    static func fetch(_ raw: String) async throws -> Result {
        guard let url = firstURL(in: raw) else { throw Failure.notALink }
        if Qishui.looksLikeLink(raw), let r = try? await Qishui.fetch(link: raw) { return .song(r.song) }
        var target = url
        // Short links (163cn.tv, c6.y.qq.com, spotify.link) lead to the real page.
        if let host = url.host, ["163cn.tv", "c6.y.qq.com", "spotify.link", "url.cn"].contains(host) {
            target = await resolve(url) ?? url
        }
        let s = target.absoluteString

        if s.contains("163.com"), let id = number(after: "id=", in: s) ?? number(after: "/song/", in: s) {
            if let song = await neteaseSong(id) { return .song(song) }
        }
        if s.contains("y.qq.com"), let mid = qqMid(s), let song = await qqSong(mid) { return .song(song) }
        if s.contains("open.spotify.com/track/") {
            let id = s.components(separatedBy: "/track/")[1].prefix { $0.isLetter || $0.isNumber }
            if let (title, artist, d) = await spotifyTrack(String(id)),
               let song = await LyricsService.find(for: Track(title: title, artist: artist, album: "", duration: d, bundleID: "link")) {
                return .song(song)
            }
            throw Failure.nothingFound
        }
        if s.contains("youtube.com/watch") || s.contains("youtu.be/")
            || s.contains("music.apple.com") {
            if let (title, artist) = await pageSongName(target),
               let song = await LyricsService.find(for: Track(title: title, artist: artist, album: "", duration: 0, bundleID: "link")) {
                return .song(song)
            }
            throw Failure.nothingFound
        }
        return try await lyricsPage(target)
    }

    static func firstURL(in text: String) -> URL? {
        let d = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let ns = text as NSString
        return d?.firstMatch(in: text, range: NSRange(location: 0, length: ns.length))?.url
    }

    private static func resolve(_ url: URL) async -> URL? {
        var r = URLRequest(url: url, timeoutInterval: 10)
        r.setValue(LyricsService.userAgent, forHTTPHeaderField: "User-Agent")
        return try? await LyricsService.session.data(for: r).1.url
    }

    private static func number(after key: String, in s: String) -> Int? {
        guard let r = s.range(of: key) else { return nil }
        return Int(s[r.upperBound...].prefix { $0.isNumber })
    }

    // MARK: NetEase

    private static func neteaseSong(_ id: Int) async -> SavedSong? {
        let info = await LyricsService.neteaseSong(id: id)
        let c = LyricsService.Candidate(source: "NetEase", key: String(id), title: info?.name ?? "",
                                        artist: info?.artists.map(\.name).joined(separator: ", ") ?? "",
                                        duration: info?.duration.map { $0 / 1000 }, wordTiming: false)
        guard var s = await LyricsService.download(c) else { return nil }
        // Same song with word timing from Kugou, when its words match.
        if s.timing != .word, let better = await wordTimed(like: s) { s = better }
        return s
    }

    /// A word-timed copy of `s` (same words) from Kugou, with `s`'s own text kept.
    static func wordTimed(like s: SavedSong) async -> SavedSong? {
        // Without a length Kugou offers short preview clips first; the last line gives a rough one.
        let d = s.duration ?? ((s.lines.last?.start ?? 0) + 8)
        let cands = await LyricsService.candidates(title: s.title, artist: s.artist, duration: d)
            .filter { $0.source == "Kugou" && ($0.duration ?? 0) >= d - 15 && ($0.duration ?? 0) <= d + 40
                && LyricsService.accept($0, title: s.title, artist: s.artist, duration: 0) }
        for c in cands.prefix(3) {
            guard let k = await LyricsService.download(c),
                  LyricsMatch.overlap(s.lines.map(\.text), k.lines.map(\.text)) >= 0.6,
                  let (lines, timing) = LyricsMatch.transferTiming(to: s.lines, from: k.lines), timing == .word else { continue }
            var out = s
            out.lines = lines
            out.timing = .word
            return out
        }
        return nil
    }

    // MARK: QQ Music

    private static func qqMid(_ s: String) -> String? {
        for key in ["songDetail/", "songmid=", "songmid/", "song/"] {
            if let r = s.range(of: key) {
                let mid = s[r.upperBound...].prefix { $0.isLetter || $0.isNumber }
                if mid.count >= 10 { return String(mid) }
            }
        }
        return nil
    }

    private struct QQLyric: Decodable { let lyric: String? }

    private static func qqSong(_ mid: String) async -> SavedSong? {
        var c = URLComponents(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg")!
        c.queryItems = [.init(name: "songmid", value: mid), .init(name: "format", value: "json"),
                        .init(name: "nobase64", value: "1"), .init(name: "g_tk", value: "5381")]
        guard let r: QQLyric = try? await LyricsService.get(c.url!, referer: "https://y.qq.com/"),
              let text = r.lyric.map(decodeEntities) else { return nil }
        let title = tag("ti", in: text) ?? "", artist = tag("ar", in: text) ?? ""
        var lines = LyricsParser.lrc(text)
        lines = LyricsMatch.dropCredits(lines, title: title, artist: artist)
        guard lines.count > 2 else { return nil }
        var s = SavedSong(id: "", title: title, artist: artist, duration: nil, source: "QQ Music", timing: .line, lines: lines)
        s.sourceTitle = title
        s.sourceArtist = artist
        if let better = await wordTimed(like: s) { s = better }
        return s
    }

    private static func tag(_ name: String, in lrc: String) -> String? {
        guard let r = lrc.range(of: "[\(name):") else { return nil }
        let v = lrc[r.upperBound...].prefix { $0 != "]" }.trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? nil : v
    }

    // MARK: Pages

    private static func html(_ url: URL) async throws -> String {
        var r = URLRequest(url: url, timeoutInterval: 15)
        r.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                   forHTTPHeaderField: "User-Agent")
        r.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        let (data, _) = try await LyricsService.session.data(for: r)
        if let s = String(data: data, encoding: .utf8) { return s }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String(data: data, encoding: String.Encoding(rawValue: gb)) ?? ""
    }

    /// Title, artists and length of a Spotify track, from its embed page (the normal page is
    /// only filled in by JavaScript).
    static func spotifyTrack(_ id: String) async -> (String, String, Double)? {
        guard let url = URL(string: "https://open.spotify.com/embed/track/\(id)"), let page = try? await html(url) else { return nil }
        func first(_ p: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: p),
                  let m = re.firstMatch(in: page, range: NSRange(page.startIndex..., in: page)),
                  let r = Range(m.range(at: 1), in: page) else { return nil }
            return String(page[r])
        }
        guard let title = first(#""title":"([^"]+)""#) else { return nil }
        var artists: [String] = []
        if let block = first(#""artists":\[(.*?)\]"#),
           let re = try? NSRegularExpression(pattern: #""name":"([^"]+)""#) {
            let ns = block as NSString
            artists = re.matches(in: block, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
        }
        let d = first(#""duration":(\d+)"#).flatMap(Double.init).map { $0 / 1000 } ?? 0
        return (title, artists.joined(separator: ", "), d)
    }

    /// Song name and artist from a YouTube/Apple Music page's title.
    static func pageSongName(_ url: URL) async -> (String, String)? {
        guard let page = try? await html(url) else { return nil }
        let og = meta("og:title", in: page)
        let desc = meta("og:description", in: page) ?? ""
        let title = og ?? htmlTitle(page) ?? ""
        if url.host?.contains("spotify") == true {
            // og:description: "Artist · Album · Song · 2020"; page title: "Song - song and lyrics by Artist | Spotify"
            let t = htmlTitle(page) ?? ""
            if let r = t.range(of: " - song and lyrics by ") {
                let song = String(t[..<r.lowerBound])
                let artist = t[r.upperBound...].components(separatedBy: " | ").first ?? ""
                return (song, artist)
            }
            return (title, desc.components(separatedBy: " · ").first ?? "")
        }
        if url.host?.contains("youtu") == true {
            let name = title.replacingOccurrences(of: " - YouTube", with: "")
            for sep in [" - ", " – ", "-", "|"] {
                let p = name.components(separatedBy: sep)
                if p.count >= 2 { return (TitleCleaner.title(p[1...].joined(separator: sep)), p[0].trimmingCharacters(in: .whitespaces)) }
            }
            return (TitleCleaner.title(name), "")
        }
        return title.isEmpty ? nil : (title, "")
    }

    /// Any lyrics web page: LRC text if it has times, else the block of short lines that reads
    /// most like lyrics.
    private static func lyricsPage(_ url: URL) async throws -> Result {
        let page = try await html(url)
        let text = pageText(page)
        let timed = LyricsParser.lrc(text)
        if timed.count > 5 {
            let title = meta("og:title", in: page) ?? htmlTitle(page)
            let lines = LyricsMatch.dropCredits(timed, title: title ?? "", artist: "")
            let s = SavedSong(id: "", title: title ?? "", artist: "", duration: nil, source: "Link",
                              timing: lines.contains { $0.words != nil } ? .word : .line, lines: lines)
            return .song(s)
        }
        let block = lyricBlock(text)
        guard block.count >= 4 else { throw Failure.nothingFound }
        return .text(block.map { LyricLine(start: 0, text: $0) }, title: meta("og:title", in: page) ?? htmlTitle(page))
    }

    /// Visible text of a page, one line per line break / paragraph.
    static func pageText(_ html: String) -> String {
        var t = html
        for p in [#"(?is)<script.*?</script>"#, #"(?is)<style.*?</style>"#, #"(?is)<noscript.*?</noscript>"#, #"(?s)<!--.*?-->"#] {
            t = t.replacingOccurrences(of: p, with: " ", options: .regularExpression)
        }
        t = t.replacingOccurrences(of: #"(?i)<br\s*/?>|</p>|</div>|</li>|</h\d>|</tr>"#, with: "\n", options: .regularExpression)
        t = t.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return decodeEntities(t)
    }

    /// The longest run of lyric-like lines (short, mostly letters), allowing a few blank lines
    /// between verses.
    static func lyricBlock(_ text: String) -> [String] {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        func lyricLike(_ l: String) -> Bool {
            let n = LyricsMatch.normalize(l)
            guard !n.isEmpty, l.count <= 60 else { return false }
            if l.contains("http") || l.contains("©") || l.contains("{") || l.contains("=") { return false }
            return Double(n.count) / Double(l.count) > 0.55
        }
        var best: [String] = [], cur: [String] = [], blanks = 0
        for l in lines {
            if l.isEmpty { blanks += 1; if blanks > 3 { if cur.count > best.count { best = cur }; cur = [] }; continue }
            if lyricLike(l) { cur.append(l); blanks = 0 } else {
                if cur.count > best.count { best = cur }
                cur = []; blanks = 0
            }
        }
        if cur.count > best.count { best = cur }
        return best
    }

    private static func meta(_ property: String, in html: String) -> String? {
        let p = #"<meta[^>]+(?:property|name)=["']\#(property)["'][^>]+content=["']([^"']*)["']"#
        guard let re = try? NSRegularExpression(pattern: p, options: .caseInsensitive),
              let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let r = Range(m.range(at: 1), in: html) else { return nil }
        let v = decodeEntities(String(html[r])).trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? nil : v
    }

    private static func htmlTitle(_ html: String) -> String? {
        guard let a = html.range(of: "<title", options: .caseInsensitive),
              let gt = html[a.upperBound...].firstIndex(of: ">"),
              let b = html[gt...].range(of: "</title>", options: .caseInsensitive) else { return nil }
        let t = decodeEntities(String(html[html.index(after: gt)..<b.lowerBound])).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    static func decodeEntities(_ s: String) -> String {
        var t = s
        for (k, v) in ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'",
                       "&#10;": "\n", "&#13;": "", "&#32;": " ", "&#40;": "(", "&#41;": ")", "&#45;": "-", "&#46;": ".", "&#58;": ":"] {
            t = t.replacingOccurrences(of: k, with: v)
        }
        // Numeric entities (&#20320; / &#x4f60;)
        let re = try! NSRegularExpression(pattern: #"&#(x?)([0-9a-fA-F]+);"#)
        let ns = t as NSString
        var out = "", last = 0
        for m in re.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let hex = ns.substring(with: m.range(at: 1)) == "x"
            if let v = UInt32(ns.substring(with: m.range(at: 2)), radix: hex ? 16 : 10), let u = Unicode.Scalar(v) {
                out.unicodeScalars.append(u)
            }
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }
}
