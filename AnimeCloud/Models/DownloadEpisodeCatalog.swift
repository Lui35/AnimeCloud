import Foundation

enum DownloadEpisodeCatalog {
    static func merge(_ catalog: [Episode], records: [EpisodeDownload]) -> [Episode] {
        var seen = Set<String>()
        return (catalog + records.sorted { ($0.catalogPosition, $0.id) < ($1.catalogPosition, $1.id) }.map(\.episode))
            .filter { seen.insert($0.id).inserted }
    }

    static func savedSpan(in catalog: [Episode], records: [EpisodeDownload]) -> [Episode] {
        let ids = Set(records.map(\.id))
        let indices = catalog.indices.filter { ids.contains(catalog[$0].id) }
        guard let first = indices.first, let last = indices.last else { return [] }
        return Array(catalog[first...last])
    }

    static func nextBatch(in catalog: [Episode], records: [EpisodeDownload], count: Int, includeFillers: Bool) -> [Episode] {
        guard count > 0 else { return [] }
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let chronological = Array(catalog.reversed())
        guard let lastSaved = chronological.lastIndex(where: { byID[$0.id]?.status == .ready }) else { return [] }
        return Array(chronological.dropFirst(lastSaved + 1).filter {
            (includeFillers || !$0.isFiller) && (byID[$0.id] == nil || byID[$0.id]?.status == .failed)
        }.prefix(count))
    }

    static func rangeSummary(_ episodes: [Episode]) -> String {
        let numbers = Set(episodes.compactMap(\.episodeNumber)).sorted()
        var ranges: [String] = []
        if let first = numbers.first {
            var start = first
            var end = first
            for value in numbers.dropFirst() {
                if end < Int.max, value == end + 1 { end = value }
                else {
                    ranges.append(start == end ? "\(start)" : "\(start)–\(end)")
                    start = value; end = value
                }
            }
            ranges.append(start == end ? "\(start)" : "\(start)–\(end)")
        }
        var text = ranges.prefix(8).joined(separator: ", ")
        if ranges.count > 8 { text += " + \(ranges.count - 8) more ranges" }
        let specials = episodes.filter { $0.episodeNumber == nil }.count
        if specials > 0 { text += (text.isEmpty ? "" : " · ") + "\(specials) \(specials == 1 ? "special" : "specials")" }
        return text.isEmpty ? "None" : text
    }
}
