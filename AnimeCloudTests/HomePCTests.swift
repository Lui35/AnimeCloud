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
        let playback = try await HomePCPlayback.create(source: URL(string: "https://example.invalid/sample.mp4")!, pairing: pairing)
        defer { playback.stop() }
        let url = try await playback.prepare()
        XCTAssertEqual(url.host, "127.0.0.1")
        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 18, accuracy: 0.1)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        for _ in 0..<300 {
            if player.currentItem?.status != .unknown { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(player.currentItem?.status, .readyToPlay, "\(String(describing: player.currentItem?.error))")
        let forwardSeek = await player.seek(to: CMTime(seconds: 10, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(forwardSeek)
        player.play()
        for _ in 0..<250 {
            if player.currentTime().seconds > 12.2 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(player.currentTime().seconds, 12.2, "Playback must cross a segment boundary after seeking.")
        let backwardSeek = await player.seek(to: CMTime(seconds: 2, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(backwardSeek)
        XCTAssertEqual(player.currentTime().seconds, 2, accuracy: 0.2)
    }
}
