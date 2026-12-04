import Foundation

struct IntroSkipInterval: Codable, Equatable, Sendable {
    let start: Double
    let end: Double
    let referenceDuration: Double
    let provider: String

    static func validated(start: Double, end: Double, reference: Double, duration: Double, provider: String) -> Self? {
        guard [start, end, reference, duration].allSatisfy(\.isFinite), duration > 0, reference > 0,
              start >= 0, end <= reference + 0.5, (5...180).contains(end - start),
              abs(duration - reference) <= 15 else { return nil }
        // Use the inner window when editions differ; never guess that extra runtime is all at the start.
        let lower = start + max(0, duration - reference)
        let upper = min(duration, end + min(0, duration - reference))
        guard upper - lower >= 5 else { return nil }
        return Self(start: lower, end: upper, referenceDuration: reference, provider: provider)
    }

    func contains(_ position: Double) -> Bool { position.isFinite && position >= start && position < end - 0.25 }
}

actor IntroSkipService {
    static let shared = IntroSkipService()
    // The provider explicitly permits this shared public ID; a registered app ID can override it.
    static let sharedAnimeSkipClientID = "ZGfO0sMF3eCwLYf8yMSCJjlynwNGRXWE"
    private struct Cached: Codable { let saved: Date; let interval: IntroSkipInterval }
    private struct AniSkipResponse: Decodable {
        struct Row: Decodable {
            struct Interval: Decodable { let startTime: Double; let endTime: Double }
            let interval: Interval
            let skipType: String
            let episodeLength: Double
        }
        let found: Bool
        let results: [Row]?
    }
    private struct GraphQL<Value: Decodable>: Decodable {
        struct Failure: Decodable { let message: String }
        let data: Value?
        let errors: [Failure]?
    }
    private struct Show: Decodable { let id: String; let name: String; let originalName: String? }
    private struct EpisodeRecord: Decodable {
        struct Stamp: Decodable {
            struct Kind: Decodable { let name: String }
            let at: Double
            let type: Kind
        }
        let number: String?
        let absoluteNumber: String?
        let baseDuration: Double?
        let timestamps: [Stamp]
    }
    private let session: URLSession
    private let defaults: UserDefaults
    private let clientID: String
    private var cache: [String: Cached]
    private var showEpisodes: [String: (saved: Date, rows: [EpisodeRecord])] = [:]
    private static let cacheKey = "playback.introTimings.v1"

    init(session: URLSession? = nil, defaults: UserDefaults = .standard, clientID: String? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        self.session = session ?? URLSession(configuration: configuration)
        self.defaults = defaults
        self.clientID = clientID ?? (Bundle.main.object(forInfoDictionaryKey: "AnimeSkipClientID") as? String) ?? Self.sharedAnimeSkipClientID
        cache = defaults.data(forKey: Self.cacheKey).flatMap { try? JSONDecoder().decode([String: Cached].self, from: $0) } ?? [:]
    }

    static func exactMatch(_ anime: Anime, candidates: [AniListMedia]) -> AniListMedia? {
        let title = AniListSyncManager.normalizedTitle(anime.name)
        let year = Int(anime.year ?? "")
        let matches = candidates.filter { item in
            item.title.values.contains { AniListSyncManager.normalizedTitle($0) == title }
                && (year == nil || item.startDate?.year == year)
        }
        return matches.count == 1 ? matches.first : nil
    }

    func intro(anime: Anime, episode: Int, duration: Double, linkedAniListID: Int? = nil) async -> IntroSkipInterval? {
        await timing(anime: anime, episode: episode, duration: duration, linkedAniListID: linkedAniListID, type: "op")
    }

    func outro(anime: Anime, episode: Int, duration: Double, linkedAniListID: Int? = nil) async -> IntroSkipInterval? {
        await timing(anime: anime, episode: episode, duration: duration, linkedAniListID: linkedAniListID, type: "ed")
    }

    private func timing(anime: Anime, episode: Int, duration: Double, linkedAniListID: Int?, type: String) async -> IntroSkipInterval? {
        guard episode > 0, duration.isFinite, (5...14400).contains(duration) else { return nil }
        let baseKey = "\(anime.id)|\(episode)|\(Int(duration.rounded()))"
        let key = type == "op" ? baseKey : baseKey + "|ed"
        if let cached = cache[key], Date().timeIntervalSince(cached.saved) < 7 * 86400 { return cached.interval }
        var titles = [anime.name]
        var match: AniListMedia?
        let aniList = AniListClient(session: session)
        do {
            if let linkedAniListID { match = try await aniList.media(id: linkedAniListID) }
            else { match = Self.exactMatch(anime, candidates: try await aniList.search(title: anime.name, token: "")) }
        } catch { if Task.isCancelled { return nil } }
        if let match { titles += match.title.values }
        var interval: IntroSkipInterval?
        if let malID = match?.idMal, malID > 0 {
            do {
                let timings = try await aniSkip(malID: malID, episode: episode, duration: duration)
                guard !Task.isCancelled else { return nil }
                for (kind, value) in timings {
                    cache[kind == "op" ? baseKey : baseKey + "|ed"] = Cached(saved: Date(), interval: value)
                }
                interval = timings[type]
            }
            catch { if Task.isCancelled { return nil } }
        }
        guard !Task.isCancelled else { return nil }
        if interval == nil {
            do { interval = try await animeSkip(titles: titles, episode: episode, duration: duration, type: type) }
            catch { if Task.isCancelled { return nil } }
        }
        guard !Task.isCancelled else { return nil }
        if let interval { cache[key] = Cached(saved: Date(), interval: interval) }
        if !cache.isEmpty {
            let newest = cache.sorted { $0.value.saved > $1.value.saved }.prefix(64)
            cache = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
            if let data = try? JSONEncoder().encode(cache) { defaults.set(data, forKey: Self.cacheKey) }
        }
        return interval
    }

    private func aniSkip(malID: Int, episode: Int, duration: Double) async throws -> [String: IntroSkipInterval] {
        var url = URLComponents(string: "https://api.aniskip.com/v2/skip-times/\(malID)/\(episode)")!
        url.queryItems = [URLQueryItem(name: "types[]", value: "op"), URLQueryItem(name: "types[]", value: "ed"),
            URLQueryItem(name: "episodeLength", value: String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), duration))]
        var request = URLRequest(url: url.url!)
        request.timeoutInterval = 8
        let response: AniSkipResponse = try await data(request)
        guard response.found else { return [:] }
        var timings = [String: IntroSkipInterval]()
        for type in ["op", "ed"] {
            timings[type] = response.results?.filter { $0.skipType == type }
                .compactMap { IntroSkipInterval.validated(start: $0.interval.startTime, end: $0.interval.endTime,
                    reference: $0.episodeLength, duration: duration, provider: "AniSkip") }
                .filter { type == "op" || $0.start >= duration * 0.5 }
                .min { abs($0.referenceDuration - duration) < abs($1.referenceDuration - duration) }
        }
        return timings
    }

    func animeSkip(titles: [String], episode: Int, duration: Double, type: String = "op") async throws -> IntroSkipInterval? {
        struct Shows: Decodable { let searchShows: [Show] }
        struct Episodes: Decodable { let findEpisodesByShowId: [EpisodeRecord] }
        let shows: Shows = try await graphQL("query ($search: String!) { searchShows(search: $search, limit: 8) { id name originalName } }", variables: ["search": titles[0]])
        let names = Set(titles.map(AniListSyncManager.normalizedTitle))
        let exact = shows.searchShows.filter { show in
            names.contains(AniListSyncManager.normalizedTitle(show.name)) || show.originalName.map { names.contains(AniListSyncManager.normalizedTitle($0)) } == true
        }
        guard exact.count <= 3 else { return nil }
        var choices = [IntroSkipInterval]()
        for show in exact {
            try Task.checkCancellation()
            let rows: [EpisodeRecord]
            if let cached = showEpisodes[show.id], Date().timeIntervalSince(cached.saved) < 3600 { rows = cached.rows }
            else {
                let result: Episodes = try await graphQL("query ($show: ID!) { findEpisodesByShowId(showId: $show) { number absoluteNumber baseDuration timestamps { at type { name } } } }", variables: ["show": show.id])
                rows = result.findEpisodesByShowId
                if showEpisodes.count >= 4 { showEpisodes.removeAll() }
                showEpisodes[show.id] = (Date(), rows)
            }
            let absolute = rows.filter { Int($0.absoluteNumber ?? "") == episode }
            let matches = absolute.isEmpty ? rows.filter { $0.absoluteNumber == nil && Int($0.number ?? "") == episode } : absolute
            for row in matches {
                guard let reference = row.baseDuration else { continue }
                let stamps = row.timestamps.sorted { $0.at < $1.at }
                for (index, stamp) in stamps.enumerated() where (type == "op" ? ["intro", "opening"] : ["credits"]).contains(stamp.type.name.lowercased()) {
                    let end: Double
                    if index + 1 < stamps.count { end = stamps[index + 1].at }
                    else if type == "ed" { end = reference }
                    else { continue }
                    guard let choice = IntroSkipInterval.validated(start: stamp.at, end: end,
                            reference: reference, duration: duration, provider: "Anime Skip") else { continue }
                    guard type == "op" || choice.start >= duration * 0.5 else { continue }
                    choices.append(choice)
                }
            }
        }
        let sorted = choices.sorted { abs($0.referenceDuration - duration) < abs($1.referenceDuration - duration) }
        guard let best = sorted.first else { return nil }
        if sorted.dropFirst().contains(where: { abs(abs($0.referenceDuration - duration) - abs(best.referenceDuration - duration)) < 0.5 && (abs($0.start - best.start) > 0.5 || abs($0.end - best.end) > 0.5) }) { return nil }
        return best
    }

    private func graphQL<T: Decodable>(_ query: String, variables: [String: String]) async throws -> T {
        var request = URLRequest(url: URL(string: "https://api.anime-skip.com/graphql")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(clientID, forHTTPHeaderField: "X-Client-ID")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        let result: GraphQL<T> = try await data(request)
        guard result.errors?.isEmpty != false, let value = result.data else { throw URLError(.badServerResponse) }
        return value
    }

    private func data<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), body.count <= 2 * 1024 * 1024 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: body)
    }
}
