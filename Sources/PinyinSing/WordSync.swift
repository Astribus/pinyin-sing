import AVFoundation
import Foundation

/// "Sync words": times every character of a line-timed song against the singing itself.
///
/// While such a song plays, the music app's sound is recorded (only that app, never the mic).
/// When the song ends, pauses or jumps, the recording goes to `align.py`, which separates the
/// vocals (Demucs) and aligns each line's pinyin to them (torchaudio's MMS_FA). The times are
/// saved with the song, so every later play lights up exactly. Recordings are deleted after.
///
/// The Python tools live in ~/Library/Application Support/Yues Yinyue/sync-env.
@MainActor
final class WordSync: ObservableObject {
    enum State: Equatable {
        case idle
        case recording(String)       // song id
        case aligning(String)
    }
    @Published private(set) var state: State = .idle

    struct Segment {
        var song: SavedSong
        var url: URL
        var start: Double            // song time when recording began
        var end: Double = 0
    }

    private var tap: AppAudioTap?
    private var writer: SegmentWriter?
    private var current: Segment?
    private var queue: [Segment] = []
    private var running = false
    /// Called with the updated song and how many lines got new timing.
    var onSynced: (SavedSong, Int) -> Void = { _, _ in }

    nonisolated static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Yues Yinyue", isDirectory: true)
    }()
    nonisolated static var python: URL { folder.appendingPathComponent("sync-env/bin/python") }
    nonisolated static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: python.path) }
    nonisolated private static var work: URL {
        let u = folder.appendingPathComponent("Sync", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// Lines that still need word timing (no word times from the lyrics source or a past sync).
    /// Pasted lyrics with no timing at all also qualify: they're timed from one whole play.
    nonisolated static func needsSync(_ s: SavedSong) -> Bool {
        s.lines.contains { $0.words == nil && !$0.text.isEmpty }
    }

    /// Word-timed lyrics whose timing hasn't been measured against the singing yet. Another
    /// release of the song (Spotify vs NetEase vs Kugou) can start a second or two apart.
    nonisolated static func needsOffsetCheck(_ s: SavedSong) -> Bool {
        s.timing == .word && s.offset == 0 && s.offsetChecked != true && (s.offsetTries ?? 0) < 3
            && !s.source.hasPrefix("汽水音乐")
    }

    /// Untimed lyrics need the recording to cover the whole song (start to end).
    nonisolated static func needsWholeSong(_ s: SavedSong) -> Bool { s.timing == .none }

    func startRecording(_ song: SavedSong, bundleID: String, at position: Double) {
        guard current == nil, Self.isInstalled, Self.needsSync(song) || Self.needsOffsetCheck(song) else { return }
        let url = Self.work.appendingPathComponent(UUID().uuidString + ".wav")
        let tap = AppAudioTap()
        let writer = SegmentWriter(url: url)
        do {
            try tap.start(bundleID: bundleID) { buffer in writer.write(buffer) }
        } catch {
            log("record failed: \(error.localizedDescription)")
            return
        }
        self.tap = tap
        self.writer = writer
        current = Segment(song: song, url: url, start: position)
        state = .recording(song.id)
        log("recording \(song.title) from \(String(format: "%.1f", position))s")
    }

    /// Ends the current recording. With `keep`, it's aligned (if it's long enough).
    func stopRecording(at position: Double, keep: Bool) {
        guard var seg = current else { return }
        tap?.stop()
        writer?.close()
        tap = nil
        writer = nil
        current = nil
        seg.end = position
        var long = seg.end - seg.start >= 12
        if Self.needsWholeSong(seg.song) {
            // From the start to (nearly) the end, or the words can't be placed.
            let d = seg.song.duration ?? 0
            long = seg.start < 5 && (d > 0 ? seg.end >= d - 20 : seg.end - seg.start > 90)
            log("whole-song recording \(String(format: "%.0f-%.0f", seg.start, seg.end))s of \(Int(d))s: \(long ? "aligning" : "too short, play it from the start to the end")")
        }
        if keep, long {
            queue.append(seg)
            runNext()
        } else {
            try? FileManager.default.removeItem(at: seg.url)
        }
        if case .recording = state { state = running ? state : .idle }
        if !running, queue.isEmpty { state = .idle }
    }

    var recordingSongID: String? { current?.song.id }
    /// Song time the current recording started at.
    var recordingStart: Double? { current?.start }

    private func runNext() {
        guard !running, !queue.isEmpty else { return }
        let seg = queue.removeFirst()
        running = true
        state = .aligning(seg.song.id)
        Task.detached(priority: .utility) {
            let result = await Self.align(seg)
            await MainActor.run {
                self.running = false
                try? FileManager.default.removeItem(at: seg.url)
                if let (song, count) = result, count > 0 || song.offsetTries != seg.song.offsetTries { self.onSynced(song, count) }
                if self.current != nil { self.state = .recording(self.current!.song.id) }
                else if self.queue.isEmpty { self.state = .idle }
                self.runNext()
            }
        }
    }

    // MARK: Alignment job

    private struct Job: Encodable {
        struct Line: Encodable { let index: Int; let start: Double; let end: Double; let units: [String] }
        let offset: Double
        let lines: [Line]
        var full = false
        var pad = 1.5
    }
    private struct Result: Decodable {
        struct Line: Decodable { let index: Int; let score: Double; let times: [[Double]?] }
        let lines: [Line]
    }

    /// Lines fully inside the recording are sent with their pinyin (no tones). Returns the
    /// song with word times filled in for the lines that aligned confidently.
    nonisolated private static func align(_ seg: Segment) async -> (SavedSong, Int)? {
        let song = seg.song
        let units: [[Token]] = await MainActor.run {
            let ja = PinyinEngine.shared.isJapanese(song)
            return song.lines.map { PinyinEngine.shared.tokens(for: $0, style: .none, japanese: ja) }
        }
        let full = needsWholeSong(song)
        let measure = !full && !needsSync(song) && needsOffsetCheck(song)
        var lines: [Job.Line] = []
        for (i, line) in song.lines.enumerated() where full {
            let u = units[i].map { ($0.pinyin ?? $0.text).folding(options: .diacriticInsensitive, locale: nil) }
            lines.append(.init(index: i, start: 0, end: 0, units: u))
        }
        for (i, line) in song.lines.enumerated() where !full && (line.words == nil || measure) {
            let end = i + 1 < song.lines.count ? song.lines[i + 1].start : line.start + 6
            guard line.start >= seg.start - 0.5, end <= seg.end + 0.5, end > line.start else { continue }
            // The aligner reads plain letters, so drop accents (tēze → teze).
            let u = units[i].map { ($0.pinyin ?? $0.text).folding(options: .diacriticInsensitive, locale: nil) }
            guard u.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { continue }
            lines.append(.init(index: i, start: line.start, end: end, units: u))
        }
        guard !lines.isEmpty else { log("nothing to align for \(song.title)"); return nil }

        let jobURL = seg.url.deletingPathExtension().appendingPathExtension("job.json")
        let outURL = seg.url.deletingPathExtension().appendingPathExtension("out.json")
        defer {
            try? FileManager.default.removeItem(at: jobURL)
            try? FileManager.default.removeItem(at: outURL)
        }
        guard let data = try? JSONEncoder().encode(Job(offset: seg.start, lines: lines, full: full, pad: measure ? 3.5 : 1.5)),
              (try? data.write(to: jobURL)) != nil,
              let script = Bundle.main.url(forResource: "align", withExtension: "py") else { return nil }

        let p = Process()
        p.executableURL = python
        p.arguments = [script.path, seg.url.path, jobURL.path, outURL.path]
        let errPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = FileHandle.nullDevice
        let started = Date()
        do { try p.run() } catch { log("align failed to start: \(error)"); return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let out = try? Data(contentsOf: outURL),
              let result = try? JSONDecoder().decode(Result.self, from: out) else {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            log("align failed (\(p.terminationStatus)): \(err.suffix(600))")
            return nil
        }

        if measure { return measureOffset(song, result, units: units) }

        var updated = song
        var count = 0
        for r in result.lines {
            // Whole-song alignment places every line in order, so low-scoring lines are still
            // in the right place; line by line, a low score means it found the wrong spot.
            guard r.score >= (full ? 0 : minScore), r.index < updated.lines.count else { continue }
            let toks = units[r.index]
            guard toks.count == r.times.count else { continue }
            var words: [LyricWord] = []
            var last = updated.lines[r.index].start
            for (tok, t) in zip(toks, r.times) {
                let text = tok.text
                guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                // Punctuation and anything the aligner skipped share the previous time.
                let s = t?[0] ?? last
                let e = t?[1] ?? s
                words.append(LyricWord(text: text, start: s, duration: max(0.06, e - s)))
                last = max(last, e)
            }
            guard let first = words.first else { continue }
            updated.lines[r.index].words = words
            updated.lines[r.index].start = first.start
            count += 1
        }
        if full, count > 0 {
            // Lines the aligner skipped (no letters it knows) go between their neighbours.
            for i in updated.lines.indices where updated.lines[i].words == nil {
                let prev = (0..<i).reversed().first { updated.lines[$0].words != nil }
                let next = ((i + 1)..<updated.lines.count).first { updated.lines[$0].words != nil }
                switch (prev, next) {
                case let (p?, q?): updated.lines[i].start = (updated.lines[p].start + updated.lines[q].start) / 2
                case let (p?, nil): updated.lines[i].start = updated.lines[p].start + 3
                case let (nil, q?): updated.lines[i].start = max(0, updated.lines[q].start - 3)
                default: break
                }
            }
            updated.lines.sort { $0.start < $1.start }
            updated.timing = .word
        }
        log("aligned \(count)/\(lines.count) lines of \(song.title) in \(Int(Date().timeIntervalSince(started)))s, scores \(result.lines.map { String(format: "%.2f", $0.score) }.joined(separator: " "))")
        return (updated, count)
    }

    /// Compares where each confidently aligned line really starts with where the lyrics say it
    /// does. When most lines agree on the same shift, that shift becomes the song's offset.
    nonisolated private static func measureOffset(_ song: SavedSong, _ result: Result, units: [[Token]]) -> (SavedSong, Int)? {
        var diffs: [Double] = []
        for r in result.lines where r.score >= 0.55 && r.index < song.lines.count {
            guard let heard = r.times.compactMap({ $0 }).first?.first,
                  let written = song.lines[r.index].words?.first?.start else { continue }
            diffs.append(heard - written)
        }
        var s = song
        s.offsetTries = (s.offsetTries ?? 0) + 1
        guard diffs.count >= 4 else {
            log("offset check for \(song.title): only \(diffs.count) clear lines, trying again next play")
            return (s, 0)
        }
        let sorted = diffs.sorted()
        let median = sorted[sorted.count / 2]
        let spread = diffs.map { abs($0 - median) }.sorted()[diffs.count / 2]
        log("offset check for \(song.title): singing is \(String(format: "%+.2f", median))s from the lyrics (spread \(String(format: "%.2f", spread))s, \(diffs.count) lines)")
        guard spread < 0.3 else { return (s, 0) }
        s.offsetChecked = true
        // Lyrics at time T are sung at T + median, so read them `median` seconds later.
        if abs(median) >= 0.12 { s.offset = -((median * 20).rounded() / 20) }
        return (s, 1)
    }

    /// Lines whose alignment confidence is below this keep their line timing.
    nonisolated static let minScore = 0.45

    nonisolated static func log(_ s: String) {
        let url = folder.appendingPathComponent("sync.log")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else {
            try? line.data(using: .utf8)?.write(to: url)
        }
    }
    private func log(_ s: String) { Self.log(s) }
}

/// Writes captured audio to a WAV file from the audio thread.
final class SegmentWriter: @unchecked Sendable {
    private let url: URL
    private var file: AVAudioFile?
    private let lock = NSLock()
    private var closed = false

    init(url: URL) { self.url = url }

    func write(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        if file == nil {
            let f = buffer.format
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: f.sampleRate,
                AVNumberOfChannelsKey: f.channelCount,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            file = try? AVAudioFile(forWriting: url, settings: settings,
                                    commonFormat: f.commonFormat, interleaved: f.isInterleaved)
        }
        try? file?.write(from: buffer)
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        closed = true
        file = nil
    }
}
