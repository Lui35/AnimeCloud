
import SwiftUI

@MainActor
struct IntroAdvanceFixture: View {
    @State private var ready = false
    @State private var presented: Episode?
    @State private var error: String?
    @StateObject private var model = AppModel(
        api: LegacyAPI(session: URLSession(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [IntroAdvanceSource.self]
            return config
        }())),
        defaults: UserDefaults(suiteName: "intro.advance.ui.fixture")!
    )
    let anime = Anime(id: "intro-advance-fixture", name: "Intro Advance Fixture")
    private var fullscreen: Bool { ProcessInfo.processInfo.arguments.contains("--intro-advance-fullscreen") }
    private var first: Episode { fixtureEpisode(1, "first") }
    private var second: Episode { fixtureEpisode(2, "second") }
    private var third: Episode { fixtureEpisode(3, "third") }

    private func fixtureEpisode(_ number: Int, _ name: String) -> Episode {
        Episode(id: "ui-\(name)\(fullscreen ? "-fullscreen" : "")", name: "Episode \(number)")
    }

    var body: some View {
        VStack {
            if let error { Text(error) }
            Button("Open test episode") { presented = first }.disabled(!ready)
            Button("Reopen episode 2") {
                model.playbackProgress.clear(episodeID: second.id)
                presented = second
            }.disabled(!ready)
        }
        .preferredColorScheme(.dark)
        .fullScreenCover(item: $presented) { episode in
            PlayerSheet(anime: anime, initialEpisode: episode, episodes: [third, second, first],
                        library: model.library, progressStore: model.playbackProgress)
                .environmentObject(model)
        }
        .task {
            do {
                let result = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:47990/pairing")!).0
                let pairing = try JSONDecoder().decode([String: String].self, from: result)
                try HomePCSettings.shared.pair(HomePCPairing(link: pairing["link"]!))
                HomePCSettings.shared.useHotspot = false
                HomePCSettings.shared.enabled = true
                HomePCSettings.shared.resolution = "1080"
                UserDefaults.standard.set(fullscreen, forKey: "playback.prefersFullscreen")
                UserDefaults.standard.set(18, forKey: NextEpisodeTiming.storageKey(for: anime.id))
                UserDefaults.standard.set(true, forKey: "playback.introSkip.enabled")
                struct Timing: Codable { let saved: Date; let interval: IntroSkipInterval }
                let opening = IntroSkipInterval(start: 0, end: 30, referenceDuration: 72, provider: "UI fixture")
                let firstEnding = IntroSkipInterval(start: fullscreen ? 60 : 40, end: 70, referenceDuration: 72, provider: "UI fixture")
                let secondEnding = IntroSkipInterval(start: 40, end: 58, referenceDuration: 72, provider: "UI fixture")
                let data = try JSONEncoder().encode([
                    "intro-advance-fixture|1|72": Timing(saved: Date(), interval: opening),
                    "intro-advance-fixture|2|72": Timing(saved: Date(), interval: opening),
                    "intro-advance-fixture|1|72|ed": Timing(saved: Date(), interval: firstEnding),
                    "intro-advance-fixture|2|72|ed": Timing(saved: Date(), interval: secondEnding)
                ])
                UserDefaults.standard.set(data, forKey: "playback.introTimings.v1")
                model.playbackProgress.clearAll()
                model.playbackProgress.save(episodeID: first.id, position: fullscreen ? 61 : 44, duration: 72)
                ready = true
            } catch { self.error = error.localizedDescription }
        }
    }
}

final class IntroAdvanceSource: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let result = Data(#"{"result":[{"url":"https://example.invalid/sample.mp4"}]}"#.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
