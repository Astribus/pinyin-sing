import Foundation

/// Lyrics source: LRCLIB (lrclib.net), a free, open lyrics database.
extension LyricsService {
    // MARK: LRCLIB (free, open lyrics database)

    struct LRCLibItem: Decodable {
        let trackName: String?
        let artistName: String?
        let duration: Double?
        let syncedLyrics: String?
    }

    /// LRCLIB songs with timed lyrics for a search.
    static func lrclibSearch(title: String, artist: String) async -> [LRCLibItem] {
        var c = URLComponents(string: "https://lrclib.net/api/search")!
        c.queryItems = [.init(name: "track_name", value: title)]
        if !artist.isEmpty { c.queryItems!.append(.init(name: "artist_name", value: artist)) }
        let items: [LRCLibItem] = (try? await get(c.url!, referer: nil)) ?? []
        return Array(items.filter { !($0.syncedLyrics ?? "").isEmpty }.prefix(8))
    }
}
