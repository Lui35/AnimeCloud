import AVFoundation
import XCTest
@testable import AnimeCloud

final class HomePCTests: XCTestCase {
    private let fingerprint = String(repeating: "a", count: 64)
    private let token = String(repeating: "b", count: 43)

    private func link(host: String = "192.168.1.12", port: String = "47991") -> String {
        "animecloud-pc://pair?host=\(host)&port=\(port)&fingerprint=\(fingerprint)&token=\(token)"
    }

    func testPairingAcceptsPrivateAddressesAndRejectsMalformedOrPublicLinks() throws {
        for host in ["192.168.1.12", "10.0.0.2", "172.16.0.1", "172.31.255.254", "127.0.0.1"] {
            let pairing = try HomePCPairing(link: " \n" + link(host: host) + "\n")
            XCTAssertEqual(pairing.host, host)
            XCTAssertEqual(pairing.port, 47991)
        }
        for host in ["example.org", "8.8.8.8", "172.32.0.1", "169.254.169.254", "192.168.1.256", "192.168.1", "0192.168.1.1", "192.168.1.1.2"] {
            XCTAssertThrowsError(try HomePCPairing(link: link(host: host)), host)
        }
        for invalid in [link(port: "0"), link(port: "65536"), link() + "&host=10.0.0.1",
                        link() + "&extra=x", link().replacingOccurrences(of: fingerprint, with: "abc"),
                        link().replacingOccurrences(of: token, with: "short"),
                        link().replacingOccurrences(of: "animecloud-pc", with: "http")] {
            XCTAssertThrowsError(try HomePCPairing(link: invalid))
        }
        let pairing = try HomePCPairing(link: link())
        XCTAssertEqual(try JSONDecoder().decode(HomePCPairing.self, from: JSONEncoder().encode(pairing)), pairing)
    }

    func testHotspotAddressRetainsPairingCredentialsAndRejectsPublicAddresses() throws {
        let pairing = try HomePCPairing(link: link())
        let hotspot = try pairing.atAddress("192.168.137.1")
        XCTAssertEqual(hotspot.host, "192.168.137.1")
        XCTAssertEqual(hotspot.port, pairing.port)
        XCTAssertEqual(hotspot.token, pairing.token)
        XCTAssertEqual(hotspot.fingerprint, pairing.fingerprint)
        for invalid in ["8.8.8.8", "example.org", "192.168.137.1:47991", "192.168.137.1&port=80"] {
            XCTAssertThrowsError(try pairing.atAddress(invalid))
        }
    }

    func testHotspotSwitchRetainsHomeAddressAndCredentials() throws {
        let home = try HomePCPairing(link: link())
        let hotspot = try home.connection(useHotspot: true)
        XCTAssertEqual(hotspot.host, "192.168.137.1")
        XCTAssertEqual(hotspot.port, home.port)
        XCTAssertEqual(hotspot.token, home.token)
        XCTAssertEqual(hotspot.fingerprint, home.fingerprint)
        XCTAssertEqual(try home.connection(useHotspot: false), home)
        XCTAssertEqual(home.host, "192.168.1.12")
        XCTAssertThrowsError(try home.connection(useHotspot: true, hotspotAddress: "8.8.8.8"))
        let routes = try hotspot.routes(homeAddress: home.host, hotspotAddress: "192.168.137.1")
        XCTAssertEqual(routes.home, home)
        XCTAssertTrue(routes.usesHotspot)
        XCTAssertEqual(try home.routes(homeAddress: nil, hotspotAddress: "192.168.137.1").home, home)
        XCTAssertFalse(try home.routes(homeAddress: nil, hotspotAddress: "192.168.137.1").usesHotspot)
        XCTAssertThrowsError(try hotspot.routes(homeAddress: "8.8.8.8", hotspotAddress: "192.168.137.1"))
    }

    func testQualityRecommendationUsesSlowestSampleAndRenderHeadroom() throws {
        let fast = [1080, 1440, 2160].map { HomePCRenderCheck(resolution: $0, clipSeconds: 6, renderSeconds: 4, outputBytes: 1_000_000) }
        func report(_ samples: [Double], _ checks: [HomePCRenderCheck] = []) -> HomePCConnectionReport {
            HomePCConnectionReport(date: Date(), samplesMbps: samples, renderChecks: checks)
        }
        XCTAssertEqual(HomePCConnectionReport.megabits(bytes: 8_000_000, seconds: 1), 64)
        XCTAssertEqual(report([100, 90, 95], fast).recommended, .ultraHD)
        XCTAssertEqual(report([90, 65, 75], fast).recommended, .quadHD)
        XCTAssertEqual(report([60, 45, 55], fast).recommended, .fullHD)
        XCTAssertNil(report([100, 35, 100], fast).recommended)
        XCTAssertNil(report([.infinity, 100, 100], fast).recommended)
        XCTAssertNil(report([0, 100, 100], fast).recommended)
        let slow4K = [HomePCRenderCheck(resolution: 1080, clipSeconds: 6, renderSeconds: 3, outputBytes: 1_000_000),
                      HomePCRenderCheck(resolution: 1440, clipSeconds: 6, renderSeconds: 4.5, outputBytes: 1_000_000),
                      HomePCRenderCheck(resolution: 2160, clipSeconds: 6, renderSeconds: 6.2, outputBytes: 1_000_000)]
        XCTAssertEqual(report([100, 100, 100], slow4K).recommended, .quadHD)
        let combinedSlow = [fast[0], fast[1], HomePCRenderCheck(resolution: 2160, clipSeconds: 6, renderSeconds: 4.8, outputBytes: 18_000_000)]
        XCTAssertEqual(report([100, 100, 100], combinedSlow).recommended, .quadHD, "Render and transfer must fit together, not only independently.")
        XCTAssertTrue(report([100, 100, 100]).networkOnly)
        XCTAssertEqual(report([100, 100, 100]).recommended, .ultraHD)
        let decoded = try JSONDecoder().decode(HomePCConnectionReport.self, from: JSONEncoder().encode(report([100, 90, 95], fast)))
        XCTAssertEqual(decoded.recommended, .ultraHD)
    }

    @MainActor
    func testConnectionBenchmarkIfFixtureRunning() async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:47990/pairing")!)
        request.timeoutInterval = 1
        let data: Data
        do { data = try await URLSession.shared.data(for: request).0 }
        catch { throw XCTSkip("Local companion fixture is not running.") }
        let fixture = try JSONDecoder().decode([String: String].self, from: data)
        let pairing = try HomePCPairing(link: XCTUnwrap(fixture["link"]))
        let client = HomePCClient(pairing: pairing)
        let capability = try await client.json("/v1/status")
        XCTAssertTrue(capability.outputResolutions?.contains(1440) == true)
        var progress = [String]()
        let report = try await client.benchmark { progress.append($0) }
        XCTAssertEqual(report.samplesMbps.count, 3)
        XCTAssertGreaterThan(report.minimumMbps, 0)
        XCTAssertTrue(report.networkOnly)
        XCTAssertEqual(progress.count, 4)
    }

    func testSourcePreparationReportsDownloadProgressSafely() throws {
        let response = try JSONDecoder().decode(HomePCResponse.self, from: Data(#"{"stage":"Downloading video directly on PC","downloadBytes":1048576,"downloadTotal":2097152}"#.utf8))
        XCTAssertTrue(response.preparationMessage.contains("50%"))
        let unknown = try JSONDecoder().decode(HomePCResponse.self, from: Data(#"{"stage":"Downloading video directly on PC","downloadBytes":1048576,"downloadTotal":0}"#.utf8))
        XCTAssertFalse(unknown.preparationMessage.contains("%"))
    }

    @MainActor
    func testLocalCompanionPlaybackIfFixtureRunning() async throws {
        // Optional integration: run Companion/integration_fixture.py on the simulator's Mac.
        var request = URLRequest(url: URL(string: "http://127.0.0.1:47990/pairing")!)
        request.timeoutInterval = 1
        let fixture: Data
        do { fixture = try await URLSession.shared.data(for: request).0 }
        catch { throw XCTSkip("Local companion fixture is not running.") }
        let info = try JSONDecoder().decode([String: String].self, from: fixture)
        let link = try XCTUnwrap(info["link"])
        let pairing = try HomePCPairing(link: link)
        let client = HomePCClient(pairing: pairing)
        let status = try await client.json("/v1/status")
        XCTAssertEqual(status.mode, "software-test")
        let wrongLink = link.replacingOccurrences(of: pairing.fingerprint, with: String(repeating: "0", count: 64))
        do {
            _ = try await HomePCClient(pairing: HomePCPairing(link: wrongLink)).json("/v1/status")
            XCTFail("A different certificate must never be trusted.")
        } catch { /* Expected certificate pin rejection. */ }
        let expiredBridge = HomePCMediaBridge(client: client, sessionID: String(repeating: "0", count: 64))
        let expiredURL = try await expiredBridge.start()
        let (_, expiredResponse) = try await URLSession.shared.data(from: expiredURL)
        XCTAssertEqual((expiredResponse as? HTTPURLResponse)?.statusCode, 502)
        XCTAssertTrue(expiredBridge.failureMessage?.contains("Session expired") == true)
        expiredBridge.stop()
        let playback = try await HomePCPlayback.create(source: URL(string: "https://example.invalid/sample.mp4")!, pairing: pairing, resolution: "1440")
        defer { playback.stop() }
        var preparationMessages = [String]()
        let url = try await playback.prepare { preparationMessages.append($0) }
        XCTAssertFalse(preparationMessages.isEmpty)
        XCTAssertEqual(url.host, "127.0.0.1")
        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 18, accuracy: 0.1)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        // Match the app: resume before waiting for AVPlayerItem readiness.
        let forwardSeek = await player.seek(to: CMTime(seconds: 10, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(forwardSeek)
        player.play()
        for _ in 0..<250 {
            if player.currentTime().seconds > 12.2 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(player.currentTime().seconds, 12.2, "Playback must cross a segment boundary after seeking.")
        guard player.currentTime().seconds > 12.2 else { return }
        XCTAssertEqual(player.currentItem?.presentationSize.width, 2560)
        XCTAssertEqual(player.currentItem?.presentationSize.height, 1440)
        let backwardSeek = await player.seek(to: CMTime(seconds: 2, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(backwardSeek)
        XCTAssertEqual(player.currentTime().seconds, 2, accuracy: 0.2)
    }
    @MainActor
    func testEnhancedCopyPreservesOriginalAndSurvivesReload() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "HomePCCopyTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let anime = Anime(id: "series", name: "Series")
        let episode = Episode(id: "episode", name: "Episode 1")
        let original = directory.appending(path: "original.mp4")
        try Data("original".utf8).write(to: original)
        let record = EpisodeDownload(anime: anime, episode: episode, catalogPosition: 0,
            finalCanonEpisode: nil, status: .ready, relativePath: "original.mp4")
        defaults.set(try JSONEncoder().encode([episode.id: record]), forKey: "downloads.episodes")
        let downloads = EpisodeDownloads(api: .live, defaults: defaults, directory: directory)
        let enhanced = directory.appending(path: "incoming.mp4")
        try Data("enhanced".utf8).write(to: enhanced)
        try downloads.storeEnhancedCopy(enhanced, anime: anime, episode: episode, position: 0, resolution: "2160")
        XCTAssertEqual(try Data(contentsOf: original), Data("original".utf8))
        let saved = try XCTUnwrap(downloads.enhancedURL(for: episode.id))
        XCTAssertEqual(try Data(contentsOf: saved), Data("enhanced".utf8))
        XCTAssertEqual(downloads.originalURL(for: episode.id), original)
        XCTAssertEqual(downloads.localURL(for: episode.id, originalOnly: true), original)
        let reloaded = EpisodeDownloads(api: .live, defaults: defaults, directory: directory)
        XCTAssertEqual(reloaded.enhancedURL(for: episode.id), saved)
        XCTAssertEqual(reloaded.records[episode.id]?.enhancedResolution, "2160")
        let replacement = directory.appending(path: "replacement.mp4")
        try Data("replacement".utf8).write(to: replacement)
        try reloaded.storeEnhancedCopy(replacement, anime: anime, episode: episode, position: 0, resolution: "1080")
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertEqual(try Data(contentsOf: original), Data("original".utf8))
        try reloaded.removeAll(forAnimeID: anime.id)
        XCTAssertNil(reloaded.enhancedURL(for: episode.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        let onlyEnhanced = directory.appending(path: "only-enhanced.mp4")
        try Data("offline".utf8).write(to: onlyEnhanced)
        try reloaded.storeEnhancedCopy(onlyEnhanced, anime: anime, episode: episode, position: 0, resolution: "1080")
        XCTAssertNil(reloaded.originalURL(for: episode.id))
        XCTAssertNotNil(reloaded.localURL(for: episode.id))
        XCTAssertNil(reloaded.localURL(for: episode.id, originalOnly: true), "Switching to original must not silently replay an enhanced copy")
    }

    @MainActor
    func testLongStreamResumeAndRepeatedSeekingIfFixtureRunning() async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:47990/pairing")!)
        request.timeoutInterval = 1
        let data: Data
        do { data = try await URLSession.shared.data(for: request).0 }
        catch { throw XCTSkip("Long-stream fixture is not running.") }
        struct Fixture: Decodable { let link: String; let duration: Double? }
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        guard let duration = fixture.duration, duration > 700 else { throw XCTSkip("Long-stream fixture required.") }
        let pairing = try HomePCPairing(link: fixture.link)
        let playback = try await HomePCPlayback.create(source: URL(string: "https://example.invalid/sample.mp4")!,
            pairing: pairing, resolution: "2160")
        defer { playback.stop() }
        let asset = AVURLAsset(url: try await playback.prepare())
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 6
        let player = AVPlayer(playerItem: item)
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        for position in [632.0, 310.0, 632.0, duration - 180, duration - 12] {
            let sought = await player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                toleranceBefore: .zero, toleranceAfter: .zero)
            XCTAssertTrue(sought, "Seek to \(position): \(String(describing: item.error))")
            player.play()
            for _ in 0..<600 {
                if item.status == .failed || player.currentTime().seconds > position + 8 { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertNotEqual(item.status, .failed, "\(String(describing: item.error))")
            XCTAssertGreaterThan(player.currentTime().seconds, position + 8)
            player.pause()
        }
    }

    @MainActor
    func testNextEpisodePreloadPromotesWithoutStoppingTheActiveEpisodeIfFixtureRunning() async throws {
        let fixtureURL = URL(string: "http://127.0.0.1:47990/pairing")!
        guard let data = try? await URLSession.shared.data(from: fixtureURL).0,
              let fixture = try? JSONDecoder().decode([String: String].self, from: data),
              let link = fixture["link"] else { throw XCTSkip("Local companion fixture is not running") }
        let pairing = try HomePCPairing(link: link)
        let source = URL(string: "https://example.invalid/sample.mp4")!
        let current = try await HomePCPlayback.create(source: source, pairing: pairing, episodeID: "preload-current")
        defer { current.stop() }
        _ = try await current.prepare()
        try await current.preloadNext(source: source, episodeID: "preload-next")
        let client = HomePCClient(pairing: pairing)
        var ready = false
        for _ in 0..<100 {
            let result = try await client.json("/v1/sessions/\(current.id)/preload", method: "POST",
                body: ["source": source.absoluteString, "episode": "preload-next", "resolution": "1080"])
            if result.status == "ready" { ready = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(ready)
        let currentStatus = try await client.json("/v1/sessions/\(current.id)")
        XCTAssertEqual(currentStatus.status, "ready")
        current.stop(preservePreload: true)
        let cachedNext = try await HomePCPlayback.cached(episodeID: "preload-next", pairing: pairing, resolution: "1080")
        let next = try XCTUnwrap(cachedNext)
        defer { next.stop() }
        _ = try await next.prepare()
        XCTAssertNotEqual(next.id, current.id)
        let nextStatus = try await client.json("/v1/sessions/\(next.id)")
        XCTAssertEqual(nextStatus.status, "ready")
    }

    @MainActor
    func testPhoneFilesAreRejectedBeforePCConnection() async throws {
        let pairing = try HomePCPairing(link: link(host: "127.0.0.1"))
        for source in [URL(fileURLWithPath: "/nonexistent-phone-episode.mp4"),
                       URL(string: "http://example.invalid/episode.mp4")!] {
            do {
                _ = try await HomePCPlayback.create(source: source, pairing: pairing)
                XCTFail("PC enhancement must require an online video link.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("HTTPS video link"), error.localizedDescription)
            }
        }
    }

    @MainActor
    func testLinkedEpisodeCanBeSavedOfflineIfFixtureRunning() async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:47990/pairing")!)
        request.timeoutInterval = 1
        let data: Data
        do { data = try await URLSession.shared.data(for: request).0 }
        catch { throw XCTSkip("Local companion fixture is not running.") }
        let info = try JSONDecoder().decode([String: String].self, from: data)
        let pairing = try HomePCPairing(link: XCTUnwrap(info["link"]))
        let source = URL(string: "https://example.invalid/sample.mp4")!
        let playback = try await HomePCPlayback.create(source: source, pairing: pairing, episodeID: "linked-offline-test")
        defer { playback.stop() }
        _ = try await playback.prepare()
        let capabilities = try await playback.client.json("/v1/status")
        XCTAssertEqual(capabilities.cancellableExports, true)
        try await playback.cancelExport()
        _ = try await playback.client.json("/v1/sessions/\(playback.id)/export", method: "POST",
            body: ["reuseSegments": "false"])
        for _ in 0..<180 {
            let status = try await playback.client.json("/v1/sessions/\(playback.id)")
            if status.exportStatus == "failed" { XCTFail(status.exportError ?? "Export failed"); return }
            if status.exportStatus == "ready" {
                let file = try await playback.client.download(id: playback.id)
                defer { try? FileManager.default.removeItem(at: file) }
                let asset = AVURLAsset(url: file)
                let playable = try await asset.load(.isPlayable)
                XCTAssertTrue(playable)
                let duration = try await asset.load(.duration).seconds
                XCTAssertEqual(duration, 18, accuracy: 0.25)
                let cached = try await HomePCPlayback.cached(episodeID: "linked-offline-test", pairing: pairing, resolution: "1080")
                XCTAssertNotEqual(cached?.id, playback.id)
                playback.stop()
                let reused = try XCTUnwrap(cached)
                _ = try await reused.prepare()
                let active = try await reused.client.json("/v1/sessions/\(reused.id)")
                XCTAssertEqual(active.status, "ready")
                cached?.stop()
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        XCTFail("PC export did not finish.")
    }

}
