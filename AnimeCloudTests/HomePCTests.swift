import AVFoundation
import XCTest
@testable import AnimeCloud

final class HomePCTests: XCTestCase {
    private let fingerprint = String(repeating: "a", count: 64)
    private let token = String(repeating: "b", count: 43)

    private func link(host: String = "192.168.1.12", port: String = "47991") -> String {
        "animecloud-pc://pair?host=\(host)&port=\(port)&fingerprint=\(fingerprint)&token=\(token)"
    }

    func testMediaRetriesOneTransientFailureAndDoesNotRetryAuthenticationOrCancellation() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MediaRecoveryProtocol.self]
        let client = HomePCClient(pairing: try HomePCPairing(link: link()), configuration: configuration)
        MediaRecoveryProtocol.reset([.failure(.networkConnectionLost), .response(200)])
        let body = try await client.media("/v1/sessions/" + String(repeating: "a", count: 64) + "/1.ts").0
        XCTAssertEqual(body, Data("media".utf8))
        XCTAssertEqual(MediaRecoveryProtocol.requests.count, 2)
        XCTAssertTrue(MediaRecoveryProtocol.requests.allSatisfy { $0.timeoutInterval <= 25 })
        MediaRecoveryProtocol.reset([.response(401), .response(200)])
        do { _ = try await client.media("/v1/sessions/" + String(repeating: "a", count: 64) + "/1.ts"); XCTFail("Authentication failure must be surfaced") }
        catch { XCTAssertEqual(MediaRecoveryProtocol.requests.count, 1) }
        MediaRecoveryProtocol.reset([.failure(.cancelled), .response(200)])
        do { _ = try await client.media("/v1/sessions/" + String(repeating: "a", count: 64) + "/1.ts"); XCTFail("Cancellation must be surfaced") }
        catch { XCTAssertEqual(MediaRecoveryProtocol.requests.count, 1) }
    }

    func testClosingBridgeCancelsAnAlreadyRunningPCRequest() async throws {
        let started = expectation(description: "Upstream request started")
        let cancelled = expectation(description: "Upstream request cancelled")
        MediaRecoveryProtocol.reset([.hold], started: { started.fulfill() }, cancelled: { cancelled.fulfill() })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MediaRecoveryProtocol.self]
        let client = HomePCClient(pairing: try HomePCPairing(link: link()), configuration: configuration)
        let bridge = HomePCMediaBridge(client: client, sessionID: String(repeating: "a", count: 64))
        let url = try await bridge.start()
        let request = Task { _ = try? await URLSession.shared.data(from: url) }
        await fulfillment(of: [started], timeout: 3)
        bridge.stop()
        await fulfillment(of: [cancelled], timeout: 2)
        request.cancel()
        _ = await request.value
    }

    func testIntroTimingWindowIsConservativeAcrossEditionsAndRejectsBadIntervals() throws {
        let longer = try XCTUnwrap(IntroSkipInterval.validated(start: 102.565, end: 192.565,
            reference: 1432.2084, duration: 1441.273, provider: "AniSkip"))
        XCTAssertEqual(longer.start, 111.6296, accuracy: 0.001)
        XCTAssertEqual(longer.end, 192.565, accuracy: 0.001)
        XCTAssertFalse(longer.contains(100))
        XCTAssertTrue(longer.contains(120))
        XCTAssertFalse(longer.contains(longer.end))
        let shorter = try XCTUnwrap(IntroSkipInterval.validated(start: 20, end: 110,
            reference: 1440, duration: 1430, provider: "Anime Skip"))
        XCTAssertEqual(shorter.start, 20)
        XCTAssertEqual(shorter.end, 100)
        XCTAssertNil(IntroSkipInterval.validated(start: 20, end: 110, reference: 1440, duration: 1400, provider: "AniSkip"))
        XCTAssertNil(IntroSkipInterval.validated(start: -.infinity, end: 110, reference: 1440, duration: 1440, provider: "AniSkip"))
        XCTAssertNil(IntroSkipInterval.validated(start: 110, end: 20, reference: 1440, duration: 1440, provider: "AniSkip"))
    }

    func testIntroIdentityRequiresAnExactUnambiguousTitleAndYear() {
        let anime = Anime(id: "local", name: "Black Clover", year: "2017")
        let right = AniListMedia(id: 97940, idMal: 34572,
            title: AniListMediaTitle(romaji: "Black Clover"), startDate: AniListFuzzyDate(year: 2017))
        var wrong = right
        wrong.id = 1
        wrong.startDate = AniListFuzzyDate(year: 2026)
        XCTAssertEqual(IntroSkipService.exactMatch(anime, candidates: [wrong, right])?.idMal, 34572)
        XCTAssertNil(IntroSkipService.exactMatch(anime, candidates: [wrong]))
        wrong.startDate = right.startDate
        XCTAssertNil(IntroSkipService.exactMatch(anime, candidates: [wrong, right]))
    }

    func testIntroProviderFallbackCachingAndUnavailableServicesDoNotBlockPlayback() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IntroFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        let name = "IntroSkipTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let anime = Anime(id: "clover", name: "Black Clover", year: "2017")
        IntroFixtureProtocol.reset(mode: .aniSkip)
        let service = IntroSkipService(session: session, defaults: defaults)
        let primary = await service.intro(anime: anime, episode: 42, duration: 1440)
        XCTAssertEqual(primary?.provider, "AniSkip")
        XCTAssertEqual(primary?.start, 100)
        XCTAssertEqual(primary?.end, 190)
        let beforeOutro = IntroFixtureProtocol.requests.count
        let outro = await service.outro(anime: anime, episode: 42, duration: 1440)
        XCTAssertEqual(outro?.start, 1320)
        XCTAssertEqual(outro?.end, 1410)
        XCTAssertEqual(IntroFixtureProtocol.requests.count, beforeOutro, "One AniSkip request must supply both intro and outro")
        let types = URLComponents(url: try XCTUnwrap(IntroFixtureProtocol.requests.first { $0.url?.host == "api.aniskip.com" }?.url), resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "types[]" }.compactMap(\.value)
        XCTAssertEqual(Set(types ?? []), Set(["op", "ed"]))
        let count = IntroFixtureProtocol.requests.count
        let restored = IntroSkipService(session: session, defaults: defaults)
        let cached = await restored.intro(anime: anime, episode: 42, duration: 1440)
        XCTAssertEqual(cached, primary)
        XCTAssertEqual(IntroFixtureProtocol.requests.count, count, "Saved episode timings must work without another lookup")
        XCTAssertNil(IntroFixtureProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"))
        IntroFixtureProtocol.reset(mode: .animeSkip)
        let fallback = await service.intro(anime: anime, episode: 43, duration: 1440)
        XCTAssertEqual(fallback?.provider, "Anime Skip")
        XCTAssertEqual(fallback?.start, 90)
        XCTAssertEqual(fallback?.end, 180)
        let fallbackOutro = await service.outro(anime: anime, episode: 43, duration: 1440)
        XCTAssertEqual(fallbackOutro?.provider, "Anime Skip")
        XCTAssertEqual(fallbackOutro?.start, 1330)
        XCTAssertEqual(fallbackOutro?.end, 1420)
        XCTAssertTrue(IntroFixtureProtocol.requests.contains { $0.value(forHTTPHeaderField: "X-Client-ID") == IntroSkipService.sharedAnimeSkipClientID })
        IntroFixtureProtocol.reset(mode: .unavailable)
        let unavailable = await service.intro(anime: anime, episode: 44, duration: 1440)
        XCTAssertNil(unavailable)
        let cachedOutro = await restored.outro(anime: anime, episode: 42, duration: 1440)
        XCTAssertEqual(cachedOutro, outro, "Outro timings must persist for offline reuse separately from intro timings")
    }

    func testOutroHandlesTerminalCreditsAndRejectsMixedCreditsOrWrongEdition() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IntroFixtureProtocol.self]
        let name = "OutroSkipTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        IntroFixtureProtocol.reset(mode: .terminalCredits)
        let service = IntroSkipService(session: URLSession(configuration: configuration), defaults: defaults)
        let terminal = try await service.animeSkip(titles: ["Black Clover"], episode: 43, duration: 1440, type: "ed")
        XCTAssertEqual(terminal?.start, 1330)
        XCTAssertEqual(terminal?.end, 1440)
        let wrongEdition = try await service.animeSkip(titles: ["Black Clover"], episode: 43, duration: 1400, type: "ed")
        XCTAssertNil(wrongEdition)
        IntroFixtureProtocol.reset(mode: .mixedCredits)
        let mixedService = IntroSkipService(session: URLSession(configuration: configuration), defaults: defaults)
        let mixed = try await mixedService.animeSkip(titles: ["Black Clover"], episode: 43, duration: 1440, type: "ed")
        XCTAssertNil(mixed)
    }

    func testNextEpisodeUsesOutroWindowAndKeepsPostCreditsOutOfIt() throws {
        let outro = try XCTUnwrap(IntroSkipInterval.validated(start: 1320, end: 1410, reference: 1440, duration: 1440, provider: "AniSkip"))
        XCTAssertFalse(NextEpisodeTiming.isNearEnd(position: 1319, duration: 1440, leadTime: 300, outro: outro))
        XCTAssertTrue(NextEpisodeTiming.isNearEnd(position: 1320, duration: 1440, outro: outro))
        XCTAssertTrue(NextEpisodeTiming.isNearEnd(position: 1400, duration: 1440, outro: outro))
        XCTAssertFalse(NextEpisodeTiming.isNearEnd(position: 1415, duration: 1440, outro: outro))
        XCTAssertFalse(NextEpisodeTiming.isNearEnd(position: 1319, duration: 1440))
        XCTAssertTrue(NextEpisodeTiming.isNearEnd(position: 1320, duration: 1440))
    }

    func testLiveIntroProvidersIfRequestedByLocalFixture() async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:47990/live-intro.json")!)
        request.timeoutInterval = 1
        guard let data = try? await URLSession.shared.data(for: request).0,
              let value = try? JSONDecoder().decode([String: Bool].self, from: data), value["enabled"] == true else {
            throw XCTSkip("Live intro provider checks are not enabled")
        }
        let name = "LiveIntroTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let service = IntroSkipService(defaults: defaults)
        let primary = await service.intro(anime: Anime(id: "live-clover", name: "Black Clover", year: "2017"),
            episode: 42, duration: 1441.273)
        XCTAssertEqual(primary?.provider, "AniSkip")
        XCTAssertGreaterThan(primary?.end ?? 0, primary?.start ?? 0)
        let fallback = try await service.animeSkip(titles: ["Black Clover"], episode: 160, duration: 1434)
        XCTAssertEqual(fallback?.provider, "Anime Skip")
        XCTAssertGreaterThan(fallback?.end ?? 0, fallback?.start ?? 0)
    }

    func testPreparedIntroSectionsAreServedLocallyWithoutAnotherPCTransfer() async throws {
        IntroMediaProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IntroMediaProtocol.self]
        let client = HomePCClient(pairing: try HomePCPairing(link: link()), configuration: configuration)
        let bridge = HomePCMediaBridge(client: client, sessionID: String(repeating: "a", count: 64))
        let url = try await bridge.start()
        defer { bridge.stop() }
        try await bridge.prepareIntroSeek(at: 8)
        let count = IntroMediaProtocol.paths.count
        let segment = url.deletingLastPathComponent().appendingPathComponent("1.ts")
        let body = try await URLSession.shared.data(from: segment).0
        XCTAssertEqual(body, Data("prepared-video".utf8))
        XCTAssertEqual(IntroMediaProtocol.paths.count, count, "The skip target must already be on the phone")
        XCTAssertEqual(IntroMediaProtocol.paths.filter { $0.hasSuffix("/intro/1.ts") }.count, 1)
        XCTAssertEqual(IntroMediaProtocol.paths.filter { $0.hasSuffix("/intro/2.ts") }.count, 3,
            "Retry a timeout and a busy response for the second section without discarding the first")
        bridge.stop()
        do { try await bridge.prepareIntroSeek(at: 8); XCTFail("Closed bridge must not warm more video") }
        catch { XCTAssertEqual(IntroMediaProtocol.paths.count, count) }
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
        // Prepare real HLS sections on the phone, then cross their boundary
        // with the remote session closed: the skip must not need another fetch.
        player.pause()
        try await playback.prepareIntroSkip(at: 10)
        _ = try await client.request("/v1/sessions/\(playback.id)", method: "DELETE")
        let preparedSeek = await player.seek(to: CMTime(seconds: 10, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(preparedSeek)
        player.play()
        for _ in 0..<150 {
            if player.currentTime().seconds > 12.2 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(player.currentTime().seconds, 12.2, "Prepared intro skip must cross the next section without the PC session.")

        // Next episode can have exactly the same duration. Its session exists
        // before its local bridge, so intro preparation must follow player setup.
        let next = try await HomePCPlayback.create(source: URL(string: "https://example.invalid/sample.mp4")!, pairing: pairing, episodeID: "next-intro-fixture", resolution: "1440")
        defer { next.stop() }
        do {
            try await next.prepareIntroSkip(at: 10)
            XCTFail("An assigned session alone is not ready for intro preparation.")
        } catch is CancellationError { /* The player must be prepared first. */ }
        let nextURL = try await next.prepare()
        let nextAsset = AVURLAsset(url: nextURL)
        let nextDuration = try await nextAsset.load(.duration).seconds
        XCTAssertEqual(nextDuration, duration, accuracy: 0.01)
        let nextPlayer = AVPlayer(playerItem: AVPlayerItem(asset: nextAsset))
        defer { nextPlayer.pause(); nextPlayer.replaceCurrentItem(with: nil) }
        nextPlayer.play()
        for _ in 0..<150 {
            if nextPlayer.currentTime().seconds > 0.2 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await next.prepareIntroSkip(at: 10)
        let nextSkip = await nextPlayer.seek(to: CMTime(seconds: 10, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(nextSkip)
        for _ in 0..<150 {
            if nextPlayer.currentTime().seconds > 12.2 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(nextPlayer.currentTime().seconds, 12.2, "The same-duration next episode must prepare its own intro skip without closing the player sheet.")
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
    func testActualRenderedTailPlaybackIfFixtureRunning() async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:47990/rendered-tail.json")!)
        request.timeoutInterval = 1
        struct TailFixture: Decodable { let url: URL; let duration: Double }
        guard let data = try? await URLSession.shared.data(for: request).0,
              let fixture = try? JSONDecoder().decode(TailFixture.self, from: data),
              fixture.url.host == "127.0.0.1" else {
            throw XCTSkip("Actual rendered tail fixture is not running")
        }
        let item = AVPlayerItem(url: fixture.url)
        item.preferredForwardBufferDuration = 6
        let player = AVPlayer(playerItem: item)
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        for position in [0.0, 8.0, fixture.duration - 10] {
            let sought = await player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                toleranceBefore: .zero, toleranceAfter: .zero)
            XCTAssertTrue(sought)
            player.play()
            for _ in 0..<600 {
                if item.status == .failed || player.currentTime().seconds > position + 7 { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let events = item.errorLog()?.events.suffix(3).map { "\($0.errorDomain):\($0.errorStatusCode)" }.joined(separator: ", ") ?? "none"
            XCTAssertNotEqual(item.status, .failed, "\(String(describing: item.error)); \(events)")
            XCTAssertGreaterThan(player.currentTime().seconds, position + 7,
                "Actual rendered tail failed at \(position); status \(item.status.rawValue), \(events)")
            player.pause()
        }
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

private final class MediaRecoveryProtocol: URLProtocol, @unchecked Sendable {
    enum Step { case failure(URLError.Code), response(Int), hold }
    private static let lock = NSLock()
    private static var steps = [Step]()
    private static var recorded = [URLRequest]()
    private static var started: (() -> Void)?
    private static var cancelled: (() -> Void)?
    static var requests: [URLRequest] { lock.withLock { recorded } }
    static func reset(_ values: [Step], started: (() -> Void)? = nil, cancelled: (() -> Void)? = nil) {
        lock.withLock { steps = values; recorded = []; self.started = started; self.cancelled = cancelled }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let work = Self.lock.withLock { () -> (Step, (() -> Void)?) in
            Self.recorded.append(request)
            return (Self.steps.isEmpty ? .response(500) : Self.steps.removeFirst(), Self.started)
        }
        work.1?()
        switch work.0 {
        case .failure(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .response(let status):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "video/mp2t"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("media".utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .hold: break
        }
    }
    override func stopLoading() {
        let callback = Self.lock.withLock { Self.cancelled }
        callback?()
    }
}

private final class IntroFixtureProtocol: URLProtocol, @unchecked Sendable {
    enum Mode { case aniSkip, animeSkip, terminalCredits, mixedCredits, unavailable }
    private static let lock = NSLock()
    private static var mode = Mode.aniSkip
    private static var recorded = [URLRequest]()
    static var requests: [URLRequest] { lock.withLock { recorded } }
    static func reset(mode: Mode) { lock.withLock { self.mode = mode; recorded = [] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let mode = Self.lock.withLock { Self.recorded.append(request); return Self.mode }
        let host = request.url!.host!
        let body: String
        var status = 200
        if mode == .unavailable { status = 429; body = "{}" }
        else if host == "graphql.anilist.co" {
            body = #"{"data":{"Page":{"media":[{"id":97940,"idMal":34572,"title":{"romaji":"Black Clover"},"startDate":{"year":2017}}]}}}"#
        } else if host == "api.aniskip.com" {
            body = mode == .aniSkip
                ? #"{"found":true,"results":[{"skipType":"op","episodeLength":1440,"interval":{"startTime":100,"endTime":190}},{"skipType":"ed","episodeLength":1440,"interval":{"startTime":1320,"endTime":1410}}]}"#
                : #"{"found":false,"results":[]}"#
        } else {
            var payload = request.httpBody ?? Data()
            if payload.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 2048)
                while payload.count < 8192 {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    payload.append(contentsOf: buffer.prefix(count))
                }
            }
            let json = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
            let query = json?["query"] as? String ?? ""
            if query.contains("searchShows") {
                body = #"{"data":{"searchShows":[{"id":"clover-show","name":"Black Clover"},{"id":"wrong-show","name":"Black Clover Movie"}]}}"#
            } else {
                if mode == .terminalCredits {
                    body = #"{"data":{"findEpisodesByShowId":[{"absoluteNumber":"43","baseDuration":1440,"timestamps":[{"at":1330,"type":{"name":"Credits"}}]}]}}"#
                } else if mode == .mixedCredits {
                    body = #"{"data":{"findEpisodesByShowId":[{"absoluteNumber":"43","baseDuration":1440,"timestamps":[{"at":1330,"type":{"name":"Mixed Credits"}},{"at":1420,"type":{"name":"Canon"}}]}]}}"#
                } else {
                body = #"{"data":{"findEpisodesByShowId":[{"absoluteNumber":"43","baseDuration":1440,"timestamps":[{"at":90,"type":{"name":"Intro"}},{"at":180,"type":{"name":"Canon"}},{"at":1330,"type":{"name":"Credits"}},{"at":1420,"type":{"name":"Canon"}}]}]}}"#
                }
            }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type":"application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class IntroMediaProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var recorded = [String]()
    static var paths: [String] { lock.withLock { recorded } }
    static func reset() { lock.withLock { recorded = [] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let attempt = Self.lock.withLock {
            Self.recorded.append(path)
            return Self.recorded.filter { $0 == path }.count
        }
        if path.hasSuffix("/intro/2.ts"), attempt == 1 {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let waiting = path.hasSuffix("/intro/2.ts") && attempt == 2
        let body: String, mime: String
        if path == "/v1/status" { body = #"{"introSeekPreparation":true}"#; mime = "application/json" }
        else if waiting { body = #"{"status":"waiting"}"#; mime = "application/json" }
        else if path.contains("/intro/") { body = "prepared-video"; mime = "video/mp2t" }
        else { body = #"{"duration":18,"segmentSeconds":6}"#; mime = "application/json" }
        let response = HTTPURLResponse(url: request.url!, statusCode: waiting ? 202 : 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type":mime])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
