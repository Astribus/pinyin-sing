import Foundation
import zlib

/// Lyrics source: Kugou's lyric server, which has word-by-word timing (KRC) for most Chinese songs.
/// Unofficial; kept in its own file so it can be removed on its own if needed.
extension LyricsService {
    struct KGSearch: Decodable {
        struct Candidate: Decodable {
            let id: String
            let accesskey: String
            let singer: String?
            let song: String?
            let duration: Double?   // milliseconds
        }
        let candidates: [Candidate]?
    }

    private struct KGDownload: Decodable { let content: String? }

    /// Songs Kugou has lyrics for, closest to the search first.
    static func kugouSearch(title: String, artist: String, duration: Double) async -> [KGSearch.Candidate] {
        var c = URLComponents(string: "https://krcs.kugou.com/search")!
        let keyword = artist.isEmpty ? title : "\(artist) - \(title)"
        c.queryItems = [.init(name: "ver", value: "1"), .init(name: "man", value: "yes"), .init(name: "client", value: "mobi"),
                        .init(name: "keyword", value: keyword),
                        .init(name: "duration", value: duration > 0 ? String(Int(duration * 1000)) : "")]
        let r: KGSearch? = try? await get(c.url!, referer: nil)
        return r?.candidates ?? []
    }

    /// Downloads and unpacks one KRC file (XOR with Kugou's fixed key, then zlib).
    static func kugouLyrics(id: String, accesskey: String) async -> [LyricLine]? {
        var c = URLComponents(string: "https://krcs.kugou.com/download")!
        c.queryItems = [.init(name: "ver", value: "1"), .init(name: "client", value: "pc"), .init(name: "id", value: id),
                        .init(name: "accesskey", value: accesskey), .init(name: "fmt", value: "krc"),
                        .init(name: "charset", value: "utf8")]
        guard let d: KGDownload = try? await get(c.url!, referer: nil),
              let b64 = d.content, let raw = Data(base64Encoded: b64), raw.count > 4,
              raw.prefix(4) == Data("krc1".utf8) else { return nil }
        let key: [UInt8] = [64, 71, 97, 119, 94, 50, 116, 71, 81, 54, 49, 45, 206, 210, 110, 105]
        let xored = Data(raw.dropFirst(4).enumerated().map { $0.element ^ key[$0.offset % 16] })
        guard let text = inflate(xored).flatMap({ String(data: $0, encoding: .utf8) }) else { return nil }
        let lines = LyricsParser.krc(text)
        return lines.isEmpty ? nil : lines
    }

    /// zlib-wrapped deflate data → bytes.
    static func inflate(_ data: Data) -> Data? {
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var out = Data()
        var input = [UInt8](data)
        let chunk = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        var status: Int32 = Z_OK
        input.withUnsafeMutableBufferPointer { inp in
            stream.next_in = inp.baseAddress
            stream.avail_in = uInt(inp.count)
            repeat {
                buffer.withUnsafeMutableBufferPointer { buf in
                    stream.next_out = buf.baseAddress
                    stream.avail_out = uInt(chunk)
                    status = zlib.inflate(&stream, Z_NO_FLUSH)
                    out.append(buf.baseAddress!, count: chunk - Int(stream.avail_out))
                }
            } while status == Z_OK
        }
        return status == Z_STREAM_END ? out : nil
    }
}
