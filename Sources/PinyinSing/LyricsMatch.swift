import Foundation

/// Checks that found lyrics belong to the song (same title, same words), and moves timing from
/// one copy of a song's lyrics onto another (used for pasted lyrics with no timing).
enum LyricsMatch {
    // MARK: Text normalizing

    /// Lowercase, half-width, simplified Chinese, letters and CJK only (no spaces or punctuation).
    static func normalize(_ s: String) -> String {
        var t = s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s
        t = t.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? t
        t = t.lowercased()
        return String(t.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// The main part of a title: no bracketed extras ("(Live)", "（DJ版）", "[MV]") and nothing after
    /// " - ", "_" or " | " ("晴天 - 周杰伦" → "晴天").
    static func coreTitle(_ s: String) -> String {
        var t = s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s
        t = t.replacingOccurrences(of: #"\([^)]*\)|\[[^\]]*\]|【[^】]*】|《|》|「|」"#, with: " ", options: .regularExpression)
        for sep in [" - ", " – ", " — ", "_", " | ", "|"] {
            if let r = t.range(of: sep) {
                let head = String(t[..<r.lowerBound])
                if !normalize(head).isEmpty { t = head }
            }
        }
        return normalize(t)
    }

    /// True when two titles name the same song. Versions ("Live", "DJ版") still count as the same
    /// title; the length check elsewhere keeps a remix's timing off the original.
    static func sameTitle(_ a: String, _ b: String) -> Bool {
        let x = coreTitle(a), y = coreTitle(b)
        if x.isEmpty || y.isEmpty { return normalize(a) == normalize(b) }
        if x == y { return true }
        // "Jumping Machine (跳楼机)" style: either name in the brackets also counts.
        let alsoA = bracketNames(a), alsoB = bracketNames(b)
        return alsoA.contains(y) || alsoB.contains(x) || !alsoA.isDisjoint(with: alsoB)
    }

    private static func bracketNames(_ s: String) -> Set<String> {
        let half = s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s
        let re = try! NSRegularExpression(pattern: #"\(([^)]*)\)"#)
        let ns = half as NSString
        return Set(re.matches(in: half, range: NSRange(location: 0, length: ns.length)).map {
            normalize(ns.substring(with: $0.range(at: 1)))
        }.filter { $0.count >= 2 })
    }

    // MARK: Comparing lyrics

    /// A line as units: each Chinese/Japanese/Korean character is one unit, each latin word is one.
    static func units(_ line: String) -> [String] {
        var t = line.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? line
        t = (t.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? t).lowercased()
        var out: [String] = []
        var word = ""
        for ch in t {
            let isLetter = ch.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
            if isLetter && ch.isASCII { word.append(ch); continue }
            if !word.isEmpty { out.append(word); word = "" }
            if isLetter { out.append(String(ch)) }
        }
        if !word.isEmpty { out.append(word) }
        return out
    }

    /// Pairs of neighbouring units across the whole lyric text, for comparing two lyric copies.
    static func bigrams(_ lines: [String]) -> Set<String> {
        var out = Set<String>()
        for l in lines {
            let u = units(l)
            if u.count == 1 { out.insert(u[0]) }
            if u.count >= 2 { for i in 0..<(u.count - 1) { out.insert(u[i] + " " + u[i + 1]) } }
        }
        return out
    }

    /// How much of `a`'s text is also in `b` (0...1). The same song's lyrics from two sites score
    /// above 0.6; two different songs score under 0.2.
    static func overlap(_ a: [String], _ b: [String]) -> Double {
        let x = bigrams(a), y = bigrams(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        return Double(x.intersection(y).count) / Double(min(x.count, y.count))
    }

    /// Median gap between the start times of the same lines in two copies (nil if few match).
    /// Lines that repeat (choruses, "MONEY MONEY") are skipped: they match the wrong repeat.
    static func timingGap(_ a: [LyricLine], _ b: [LyricLine]) -> Double? {
        var diffs: [Double] = []
        var j = 0
        let counts = Dictionary((a + b).map { (normalize($0.text), 1) }, uniquingKeysWith: +)
        for line in a where counts[normalize(line.text)] == 2 || counts[normalize(line.text)] == 1 {
            var k = j
            while k < b.count, k < j + 6 {
                if lineSimilarity(line.text, b[k].text) >= 0.7 { diffs.append(abs(line.start - b[k].start)); j = k + 1; break }
                k += 1
            }
        }
        guard diffs.count >= 4 else { return nil }
        return diffs.sorted()[diffs.count / 2]
    }

    /// Line-to-line similarity (0...1).
    static func lineSimilarity(_ a: String, _ b: String) -> Double {
        let x = normalize(a), y = normalize(b)
        if x.isEmpty || y.isEmpty { return 0 }
        if x == y { return 1 }
        return overlap([a], [b])
    }

    // MARK: Credits

    private static let creditWords = ["作词", "作曲", "编曲", "词", "曲", "制作人", "制作", "监制", "演唱", "原唱", "混音", "母带",
                                      "和声", "合声", "吉他", "贝斯", "鼓", "钢琴", "弦乐", "录音", "出品", "发行", "统筹", "策划",
                                      "企划", "封面", "op", "sp", "lyrics", "composer", "arranger", "producer", "词曲", "人声",
                                      "配唱", "录音师", "混音师", "版权", "营销", "推广", "宣传", "鸣谢", "后期", "伴奏", "原曲"]

    /// Drops credit lines ("作词：周杰伦", "Bass：陈书伟", "晴天 - 周杰伦") that sources put before the
    /// singing, and singer labels on their own line ("LTEN：").
    static func dropCredits(_ lines: [LyricLine], title: String, artist: String) -> [LyricLine] {
        let t = normalize(title), a = normalize(artist)
        func split(_ text: String) -> (head: String, tail: String)? {
            let half = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
            guard let colon = half.firstIndex(of: ":") else { return nil }
            return (normalize(String(half[..<colon])), normalize(String(half[half.index(after: colon)...])))
        }
        // Lines before the first sung line that look like "who : name" are all credits.
        var leading = 0
        for l in lines {
            let n = normalize(l.text)
            if let p = split(l.text), !p.head.isEmpty, p.head.count <= 14 { leading += 1; continue }
            if !t.isEmpty, !a.isEmpty, n.contains(t), n.contains(a), n.count <= t.count + a.count + 14 { leading += 1; continue }
            if n.isEmpty { leading += 1; continue }
            break
        }
        return lines.enumerated().filter { i, line in
            if i < leading { return false }
            if let p = split(line.text) {
                if p.tail.isEmpty && p.head.count <= 14 { return false }   // "LTEN："
                let head = p.head
                if creditWords.contains(where: { head == $0 || ($0.count >= 2 && head.count <= 8 && head.contains($0)) }) { return false }
            }
            let n = normalize(line.text)
            if n.contains("未经") && n.contains("许可") { return false }
            if n.isEmpty { return false }
            return true
        }.map(\.element)
    }

    // MARK: Moving timing onto pasted lyrics

    /// Gives each pasted line the time of the matching line in `timed` (same song, other copy).
    /// Lines are matched in order (like a diff), so repeated choruses land on the right repeat.
    /// When the two lines read the same, the word times come along too.
    static func transferTiming(to plain: [LyricLine], from timed: [LyricLine]) -> ([LyricLine], Timing)? {
        let n = plain.count, m = timed.count
        guard n > 0, m > 0 else { return nil }
        var sim = Array(repeating: Array(repeating: 0.0, count: m), count: n)
        for i in 0..<n { for j in 0..<m { sim[i][j] = lineSimilarity(plain[i].text, timed[j].text) } }
        // Best in-order matching (longest common subsequence weighted by similarity).
        var dp = Array(repeating: Array(repeating: 0.0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                let take = sim[i][j] >= 0.5 ? sim[i][j] + dp[i + 1][j + 1] : -1
                dp[i][j] = max(take, dp[i + 1][j], dp[i][j + 1])
            }
        }
        var pairs: [Int: Int] = [:]
        var i = 0, j = 0
        while i < n, j < m {
            if sim[i][j] >= 0.5, dp[i][j] == sim[i][j] + dp[i + 1][j + 1] { pairs[i] = j; i += 1; j += 1 }
            else if dp[i][j] == dp[i + 1][j] { i += 1 } else { j += 1 }
        }
        guard pairs.count >= max(2, n / 3) else { return nil }
        // Lines that already have times must agree with the copy's, or it's another recording
        // (a different intro or edit) and its times would be wrong here.
        if plain.contains(where: { $0.start > 0 }) {
            let diffs = pairs.map { abs(plain[$0.key].start - timed[$0.value].start) }.sorted()
            guard diffs[diffs.count / 2] < 1.0 else { return nil }
        }

        var out = plain
        var anyWords = false
        for (pi, tj) in pairs {
            let src = timed[tj]
            out[pi].start = src.start
            if let w = src.words, normalize(src.text) == normalize(plain[pi].text),
               let moved = moveWords(w, onto: plain[pi].text) {
                out[pi].words = moved
                anyWords = true
            }
        }
        // Lines with no match go between their neighbours.
        for k in 0..<n where pairs[k] == nil {
            let prev = (0..<k).reversed().first { pairs[$0] != nil }
            let next = ((k + 1)..<n).first { pairs[$0] != nil }
            switch (prev, next) {
            case let (p?, q?):
                let a = out[p].start, b = out[q].start
                out[k].start = a + (b - a) * Double(k - p) / Double(q - p)
            case let (p?, nil): out[k].start = out[p].start + 3 * Double(k - p)
            case let (nil, q?): out[k].start = max(0, out[q].start - 3 * Double(q - k))
            default: break
            }
        }
        out.sort { $0.start < $1.start }
        let wordLines = out.filter { $0.words != nil }.count
        return (out, anyWords && wordLines * 2 >= out.count ? .word : .line)
    }

    /// Spreads a line's character times onto the same characters written another way
    /// (traditional vs simplified, different punctuation).
    private static func moveWords(_ words: [LyricWord], onto text: String) -> [LyricWord]? {
        var times: [(Double, Double)] = []
        for w in words {
            let chars = w.text.filter { !$0.isWhitespace && !normalize(String($0)).isEmpty }
            guard !chars.isEmpty else { continue }
            let each = w.duration / Double(chars.count)
            for k in 0..<chars.count { times.append((w.start + each * Double(k), each)) }
        }
        var out: [LyricWord] = []
        var k = 0
        for ch in text {
            let s = String(ch)
            if normalize(s).isEmpty {
                if !out.isEmpty { out[out.count - 1].text += s }
                continue
            }
            guard k < times.count else { return nil }
            out.append(LyricWord(text: s, start: times[k].0, duration: times[k].1))
            k += 1
        }
        return k == times.count ? out : nil
    }
}
