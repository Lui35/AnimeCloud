import AVFoundation
import CryptoKit
import Foundation
import Network
import Security
import SwiftUI
import VisionKit

enum HomePCError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

struct HomePCPairing: Codable, Equatable {
    let host: String
    let port: Int
    let fingerprint: String
    let token: String

    init(link: String) throws {
        guard let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "animecloud-pc", parts.host == "pair", parts.user == nil,
              parts.password == nil, parts.fragment == nil,
              let items = parts.queryItems, items.count == 4,
              Set(items.map(\.name)) == Set(["host", "port", "fingerprint", "token"]) else {
            throw HomePCError.message("Paste the complete pairing link shown by the Windows companion.")
        }
        let values = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        let host = values["host"] ?? ""
        let octets = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard octets.count == 4,
              host == octets.map(String.init).joined(separator: "."),
              octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1])) ||
                (octets[0] == 192 && octets[1] == 168) || octets[0] == 127,
              let port = Int(values["port"] ?? ""), (1...65535).contains(port),
              let fingerprint = values["fingerprint"], fingerprint.count == 64,
              fingerprint.allSatisfy({ "0123456789abcdef".contains($0) }),
              let token = values["token"], (32...128).contains(token.count),
              token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            throw HomePCError.message("The pairing link must contain a home-network IPv4 address and valid PC credentials.")
        }
        self.host = host
        self.port = port
        self.fingerprint = fingerprint
        self.token = token
    }
    func connection(useHotspot: Bool, hotspotAddress: String = "192.168.137.1") throws -> HomePCPairing {
        useHotspot ? try atAddress(hotspotAddress) : self
    }

    func routes(homeAddress: String?, hotspotAddress: String) throws -> (home: HomePCPairing, usesHotspot: Bool) {
        let hotspot = host == hotspotAddress || host == "192.168.137.1"
        if hotspot, let homeAddress { return (try atAddress(homeAddress), true) }
        return (self, hotspot)
    }

    func atAddress(_ address: String) throws -> HomePCPairing {
        do { return try HomePCPairing(link: "animecloud-pc://pair?host=\(address)&port=\(port)&fingerprint=\(fingerprint)&token=\(token)") }
        catch { throw HomePCError.message("Enter a private IPv4 address such as 192.168.137.1, without a port or link.") }
    }

}

enum HomePCQuality: String, CaseIterable, Codable, Identifiable {
    case fullHD = "1080", quadHD = "1440", ultraHD = "2160"
    var id: String { rawValue }
    var title: String {
        switch self { case .fullHD: "Full HD"; case .quadHD: "2K"; case .ultraHD: "4K" }
    }
    var detail: String {
        switch self { case .fullHD: "1920 × 1080"; case .quadHD: "2560 × 1440"; case .ultraHD: "3840 × 2160" }
    }
    var safeMbps: Double {
        switch self { case .fullHD: 40; case .quadHD: 60; case .ultraHD: 80 }
    }
    static func title(for resolution: String) -> String { Self(rawValue: resolution)?.title ?? "Full HD" }
}

struct HomePCRenderCheck: Codable {
    let resolution: Int
    let clipSeconds: Double
    let renderSeconds: Double
    let outputBytes: Int?
    init(resolution: Int, clipSeconds: Double, renderSeconds: Double, outputBytes: Int? = nil) {
        self.resolution = resolution; self.clipSeconds = clipSeconds; self.renderSeconds = renderSeconds; self.outputBytes = outputBytes
    }
    func supports(networkMbps: Double) -> Bool {
        guard hasHeadroom, let outputBytes, outputBytes > 0, networkMbps.isFinite, networkMbps > 0 else { return false }
        // A section is rendered before transfer. Reserve space for audio/TS overhead and time for jitter.
        let transferSeconds = (Double(outputBytes) * 1.1 + clipSeconds * 32000) * 8 / networkMbps / 1_000_000
        return renderSeconds + transferSeconds <= clipSeconds * 0.9
    }
    var hasHeadroom: Bool {
        clipSeconds.isFinite && renderSeconds.isFinite && clipSeconds > 0 && renderSeconds > 0 && renderSeconds <= clipSeconds * 0.85
    }
}

struct HomePCConnectionReport: Codable {
    let date: Date
    let samplesMbps: [Double]
    let renderChecks: [HomePCRenderCheck]
    var minimumMbps: Double { samplesMbps.count == 3 && samplesMbps.allSatisfy({ $0.isFinite && $0 > 0 }) ? (samplesMbps.min() ?? 0) : 0 }
    var averageMbps: Double { minimumMbps > 0 ? samplesMbps.reduce(0, +) / Double(samplesMbps.count) : 0 }
    var networkOnly: Bool { renderChecks.isEmpty }
    func supports(_ quality: HomePCQuality) -> Bool {
        minimumMbps >= quality.safeMbps && (networkOnly || renderChecks.contains { String($0.resolution) == quality.rawValue && $0.supports(networkMbps: minimumMbps) })
    }
    var recommended: HomePCQuality? { HomePCQuality.allCases.reversed().first(where: supports) }
    static func megabits(bytes: Int, seconds: Double) -> Double {
        guard bytes > 0, seconds.isFinite, seconds > 0 else { return 0 }
        return Double(bytes) * 8 / seconds / 1_000_000
    }
}

private final class HomePCTrust: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    let pairing: HomePCPairing
    init(_ pairing: HomePCPairing) { self.pairing = pairing }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == pairing.host,
              let trust = challenge.protectionSpace.serverTrust,
              let certificates = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let certificate = certificates.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let digest = SHA256.hash(data: SecCertificateCopyData(certificate) as Data)
            .map { String(format: "%02x", $0) }.joined()
        guard digest == pairing.fingerprint else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class HomePCClient: @unchecked Sendable {
    let pairing: HomePCPairing
    private let session: URLSession

    init(pairing: HomePCPairing, configuration: URLSessionConfiguration = .ephemeral) {
        self.pairing = pairing
        let config = configuration
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 7200
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: config, delegate: HomePCTrust(pairing), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func media(_ path: String) async throws -> (Data, String) {
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        for attempt in 0..<2 {
            try Task.checkCancellation()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw URLError(.timedOut) }
            do {
                return try await request(path, timeout: min(25, remaining))
            } catch {
                guard attempt == 0, Self.isTransientMediaError(error) else { throw error }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        throw URLError(.timedOut)
    }

    static func isTransientMediaError(_ error: Error) -> Bool {
        let network = error as NSError
        return network.domain == NSURLErrorDomain &&
            [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
             NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet].contains(network.code)
    }

    func request(_ path: String, method: String = "GET", body: [String: String]? = nil, timeout: TimeInterval = 120) async throws -> (Data, String) {
        guard path.hasPrefix("/v1/"), !path.contains(".."), !path.contains("?"),
              let url = URL(string: "https://\(pairing.host):\(pairing.port)\(path)") else {
            throw HomePCError.message("Invalid PC request.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HomePCError.message("The PC returned an invalid response.") }
        guard (200...299).contains(http.statusCode) else {
            let message = (try? JSONDecoder().decode(HomePCResponse.self, from: data))?.error
            throw HomePCError.message(message ?? "The PC could not complete this request (\(http.statusCode)).")
        }
        guard data.count <= 64 * 1024 * 1024 else { throw HomePCError.message("The PC returned an oversized segment.") }
        return (data, http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream")
    }

    private func transferRequest(_ path: String, method: String) throws -> URLRequest {
        guard path.range(of: #"^/v1/sessions/[A-Za-z0-9_-]{20,64}/enhanced\.mp4$"#, options: .regularExpression) != nil,
              let url = URL(string: "https://\(pairing.host):\(pairing.port)\(path)") else {
            throw HomePCError.message("Invalid PC transfer.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        return request
    }

    func download(id: String) async throws -> URL {
        let request = try transferRequest("/v1/sessions/\(id)/enhanced.mp4", method: "GET")
        let (file, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.mimeType == "video/mp4" else {
            try? FileManager.default.removeItem(at: file)
            throw HomePCError.message("The PC could not send the enhanced copy. Try again.")
        }
        let mp4 = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
        do { try FileManager.default.moveItem(at: file, to: mp4) }
        catch { try? FileManager.default.removeItem(at: file); throw error }
        return mp4
    }

    func benchmark(onProgress: @MainActor (String) -> Void) async throws -> HomePCConnectionReport {
        let status = try await json("/v1/status", timeout: 10)
        guard status.connectionBenchmark == true else { throw HomePCError.message("Update the Windows companion to run the connection test.") }
        func sample(_ bytes: Int) async throws -> Double {
            let began = ProcessInfo.processInfo.systemUptime
            let (data, type) = try await request("/v1/benchmark/bytes/\(bytes)", timeout: 12)
            guard data.count == bytes, type.hasPrefix("application/octet-stream") else { throw HomePCError.message("The connection test was interrupted. Pause playback and try again.") }
            return HomePCConnectionReport.megabits(bytes: data.count, seconds: max(0.001, ProcessInfo.processInfo.systemUptime - began))
        }
        await onProgress("Checking PC → iPhone speed…")
        let pilot = try await sample(524288)
        let size = pilot >= 80 ? 16777216 : pilot >= 30 ? 8388608 : pilot >= 8 ? 2097152 : 524288
        var samples = [Double]()
        for index in 1...3 {
            try Task.checkCancellation()
            await onProgress("Measuring connection · \(index) of 3…")
            samples.append(try await sample(size))
        }
        return HomePCConnectionReport(date: Date(), samplesMbps: samples, renderChecks: status.renderBenchmarks ?? [])
    }

    func json(_ path: String, method: String = "GET", body: [String: String]? = nil, timeout: TimeInterval = 120) async throws -> HomePCResponse {
        let (data, _) = try await request(path, method: method, body: body, timeout: timeout)
        return try JSONDecoder().decode(HomePCResponse.self, from: data)
    }
}

struct HomePCResponse: Decodable {
    var id: String?
    var name: String?
    var mode: String?
    var version: Int?
    var apiVersion: Int?
    var cancellableExports: Bool?
    var stage: String?
    var downloadBytes: Int?
    var downloadTotal: Int?
    var isolatedPlayback: Bool?
    var persistentPairing: Bool?
    var temporaryCache: Bool?
    var nextEpisodePreload: Bool?
    var introSeekPreparation: Bool?
    var segmentSeconds: Double?
    var homeAddress: String?
    var connectionBenchmark: Bool?
    var outputResolutions: [Int]?
    var renderBenchmarks: [HomePCRenderCheck]?
    var duration: Double?
    var exportStatus: String?
    var exportProgress: Double?
    var exportError: String?
    var status: String?
    var error: String?
    var preparationMessage: String {
        let title = stage ?? "Preparing video on your PC"
        guard title.hasPrefix("Downloading"), let bytes = downloadBytes else { return title + "…" }
        if let total = downloadTotal, total > 0 {
            return "\(title)… \(min(100, Int(Double(bytes) / Double(total) * 100)))% · \(bytes / 1_048_576)/\(total / 1_048_576) MiB"
        }
        return "\(title)… \(bytes / 1_048_576) MiB"
    }

}

@MainActor
final class HomePCSettings: ObservableObject {
    static let shared = HomePCSettings()
    @Published private(set) var homePairing: HomePCPairing?
    var pairing: HomePCPairing? { try? homePairing?.connection(useHotspot: useHotspot, hotspotAddress: hotspotAddress) }
    @Published var useHotspot = UserDefaults.standard.bool(forKey: "playback.homePC.hotspot") {
        didSet { UserDefaults.standard.set(useHotspot, forKey: "playback.homePC.hotspot") }
    }
    @Published private(set) var hotspotAddress = UserDefaults.standard.string(forKey: "playback.homePC.hotspotAddress") ?? "192.168.137.1"
    @Published private(set) var name = UserDefaults.standard.string(forKey: "playback.homePC.name") ?? "Home PC"
    @Published private(set) var reports = [String: HomePCConnectionReport]()
    @Published var enabled: Bool = false {
        didSet { UserDefaults.standard.set(enabled, forKey: "playback.homePC.enabled") }
    }
    @Published var resolution: String = HomePCQuality(rawValue: UserDefaults.standard.string(forKey: "playback.homePC.resolution") ?? "")?.rawValue ?? "1080" {
        didSet { UserDefaults.standard.set(resolution, forKey: "playback.homePC.resolution") }
    }
    private static let keychain: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.animecloud.homePC",
        kSecAttrAccount as String: "paired-companion"
    ]

    private init() {
        var query = Self.keychain
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess, let data = value as? Data {
            homePairing = try? JSONDecoder().decode(HomePCPairing.self, from: data)
        }
        if let homePairing, (try? homePairing.atAddress(hotspotAddress)) == nil { hotspotAddress = "192.168.137.1" }
        if let saved = UserDefaults.standard.data(forKey: "playback.homePC.reports") {
            reports = (try? JSONDecoder().decode([String: HomePCConnectionReport].self, from: saved)) ?? [:]
        }
        enabled = homePairing != nil && UserDefaults.standard.bool(forKey: "playback.homePC.enabled")
    }

    func pair(_ pairing: HomePCPairing, name: String? = nil) throws {
        let changedPC = homePairing?.fingerprint != pairing.fingerprint
        let data = try JSONEncoder().encode(pairing)
        let attributes: [String: Any] = [kSecValueData as String: data,
                                       kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(Self.keychain as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = Self.keychain.merging(attributes) { _, new in new }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
                throw HomePCError.message("Could not save the PC credentials in Keychain.")
            }
        } else if status != errSecSuccess {
            throw HomePCError.message("Could not update the PC credentials in Keychain.")
        }
        self.homePairing = pairing
        if changedPC {
            hotspotAddress = "192.168.137.1"
            UserDefaults.standard.removeObject(forKey: "playback.homePC.hotspotAddress")
        }
        if let name { self.name = String(name.prefix(80)); UserDefaults.standard.set(self.name, forKey: "playback.homePC.name") }
    }

    func setAddress(_ address: String) throws {
        guard let homePairing else { return }
        let candidate = try homePairing.atAddress(address)
        if useHotspot {
            hotspotAddress = candidate.host
            UserDefaults.standard.set(candidate.host, forKey: "playback.homePC.hotspotAddress")
        } else { try pair(candidate) }
    }

    private func reportKey(_ pairing: HomePCPairing) -> String { "\(pairing.fingerprint):\(pairing.host):\(pairing.port):\(useHotspot)" }
    var connectionReport: HomePCConnectionReport? { pairing.flatMap { reports[reportKey($0)] } }
    func saveReport(_ report: HomePCConnectionReport, pairing: HomePCPairing) {
        reports[reportKey(pairing)] = report
        reports = Dictionary(uniqueKeysWithValues: reports.sorted { $0.value.date > $1.value.date }.prefix(10).map { ($0.key, $0.value) })
        if let data = try? JSONEncoder().encode(reports) { UserDefaults.standard.set(data, forKey: "playback.homePC.reports") }
    }

    func forget() throws {
        let status = SecItemDelete(Self.keychain as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw HomePCError.message("Could not remove the PC credentials from Keychain.")
        }
        enabled = false
        homePairing = nil
        useHotspot = false
        reports = [:]
        name = "Home PC"
        hotspotAddress = "192.168.137.1"
        UserDefaults.standard.removeObject(forKey: "playback.homePC.name")
        UserDefaults.standard.removeObject(forKey: "playback.homePC.hotspotAddress")
        UserDefaults.standard.removeObject(forKey: "playback.homePC.reports")
    }
}

// AVPlayer reads loopback HLS; this bridge pins the PC certificate on every upstream request.
// Credentials and unencrypted media never cross the LAN. No certificate installation is needed.
final class HomePCMediaBridge: @unchecked Sendable {
    // Listener state callbacks run serially on queue.
    private final class StartState: @unchecked Sendable { var completed = false }
    private let client: HomePCClient
    private let sessionID: String
    private let secret = UUID().uuidString
    private let queue = DispatchQueue(label: "com.animecloud.homePC.media")
    private let errorLock = NSLock()
    private var upstreamError: String?
    private var pending = [UUID: Task<Void, Never>]()
    private var connections = [UUID: NWConnection]()
    private var stopped = false
    private var preparedMedia = [String: Data]()
    var failureMessage: String? { errorLock.withLock { upstreamError } }
    private var listener: NWListener?

    init(client: HomePCClient, sessionID: String) {
        self.client = client
        self.sessionID = sessionID
    }

    func start() async throws -> URL {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            let id = UUID()
            let accepted = self.errorLock.withLock {
                guard !self.stopped else { return false }
                self.connections[id] = connection
                return true
            }
            guard accepted else { connection.cancel(); return }
            connection.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.finish(id) }
                if case .cancelled = state { self?.finish(id) }
            }
            connection.start(queue: self.queue)
            self.receive(connection, id: id, accumulated: Data())
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let startState = StartState()
            listener.stateUpdateHandler = { [weak listener] state in
                guard let listener, !startState.completed else { return }
                switch state {
                case .ready:
                    startState.completed = true
                    continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error):
                    startState.completed = true
                    continuation.resume(throwing: error)
                case .cancelled:
                    startState.completed = true
                    continuation.resume(throwing: CancellationError())
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(port)/\(secret)/v1/sessions/\(sessionID)/index.m3u8")!
    }

    private func receive(_ connection: NWConnection, id: UUID, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            var header = accumulated
            if let data { header.append(data) }
            guard header.count <= 8192, error == nil else { self.finish(id); return }
            guard header.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if complete { self.finish(id) } else { self.receive(connection, id: id, accumulated: header) }
                return
            }
            let fields = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n")[0].split(separator: " ")
            let prefix = "/\(self.secret)/v1/sessions/\(self.sessionID)/"
            guard fields.count == 3, fields[0] == "GET" || fields[0] == "HEAD",
                  fields[1].hasPrefix(prefix) else { self.finish(id); return }
            let filename = String(fields[1].dropFirst(prefix.count))
            guard filename == "index.m3u8" || filename.range(of: #"^\d+\.ts$"#, options: .regularExpression) != nil else {
                self.finish(id); return
            }
            let path = "/v1/sessions/\(self.sessionID)/\(filename)"
            let headOnly = fields[0] == "HEAD"
            self.errorLock.withLock {
                guard !self.stopped else { connection.cancel(); return }
                self.pending[id] = Task { [weak self] in
                    guard let self else { connection.cancel(); return }
                    defer { _ = self.errorLock.withLock { self.pending.removeValue(forKey: id) } }
                    do {
                        let cached = self.errorLock.withLock { self.preparedMedia[filename] }
                        let body: Data, kind: String
                        if let cached { body = cached; kind = "video/mp2t" }
                        else { (body, kind) = try await self.client.media(path) }
                        let response = "HTTP/1.1 200 OK\r\nContent-Type: \(kind)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                        var data = Data(response.utf8)
                        if !headOnly { data.append(body) }
                        connection.send(content: data, completion: .contentProcessed { [weak self] _ in self?.finish(id) })
                    } catch {
                        if (error as NSError).code != NSURLErrorCancelled {
                            self.errorLock.withLock { self.upstreamError = "PC stream \(filename): \(error.localizedDescription)" }
                        }
                        let response = Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                        connection.send(content: response, completion: .contentProcessed { [weak self] _ in self?.finish(id) })
                    }
                }
            }
        }
    }

    func prepareIntroSeek(at time: Double) async throws {
        try Task.checkCancellation()
        guard !errorLock.withLock({ stopped }) else { throw CancellationError() }
        let capability = try await client.json("/v1/status")
        guard capability.introSeekPreparation == true else {
            throw HomePCError.message("Update the companion to prepare intro skips.")
        }
        let status = try await client.json("/v1/sessions/\(sessionID)")
        guard let seconds = status.segmentSeconds, seconds.isFinite, (1...10).contains(seconds),
              let duration = status.duration, duration.isFinite, duration > 0, duration <= 14400,
              time.isFinite, time >= 0, time < duration else {
            throw HomePCError.message("The PC could not locate the end of the intro.")
        }
        let first = Int(time / seconds)
        let count = Int(ceil(duration / seconds))
        let deadline = ProcessInfo.processInfo.systemUptime + min(300, max(180, time))
        var prepared = [String: Data]()
        var bytes = 0
        for index in first..<min(first + 2, count) {
            while true {
                try Task.checkCancellation()
                guard !errorLock.withLock({ stopped }) else { throw CancellationError() }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw HomePCError.message("Post-intro video is not ready yet.") }
                let body: Data, kind: String
                do {
                    (body, kind) = try await client.request("/v1/sessions/\(sessionID)/intro/\(index).ts", timeout: min(25, remaining))
                } catch where HomePCClient.isTransientMediaError(error) {
                    try await Task.sleep(for: .seconds(1))
                    continue
                }
                if kind.hasPrefix("video/mp2t") {
                    bytes += body.count
                    guard !body.isEmpty, bytes <= 80 * 1024 * 1024 else {
                        throw HomePCError.message("The prepared intro skip exceeds the phone buffer limit.")
                    }
                    prepared["\(index).ts"] = body
                    break
                }
                guard (try? JSONDecoder().decode(HomePCResponse.self, from: body).status) == "waiting" else {
                    throw HomePCError.message("The PC could not prepare the intro skip.")
                }
                try await Task.sleep(for: .seconds(1))
            }
        }
        try Task.checkCancellation()
        try errorLock.withLock {
            guard !stopped else { throw CancellationError() }
            preparedMedia = prepared
        }
    }

    private func finish(_ id: UUID) {
        let work = errorLock.withLock { (connections.removeValue(forKey: id), pending.removeValue(forKey: id)) }
        work.0?.cancel()
        work.1?.cancel()
    }

    func stop() {
        let work = errorLock.withLock {
            stopped = true
            let work = (Array(connections.values), Array(pending.values))
            connections.removeAll()
            pending.removeAll()
            preparedMedia.removeAll()
            return work
        }
        listener?.cancel()
        listener = nil
        work.1.forEach { $0.cancel() }
        work.0.forEach { $0.cancel() }
    }
    deinit { stop() }
}

final class HomePCPlayback {
    let client: HomePCClient
    let id: String
    private var bridge: HomePCMediaBridge?
    private var stopped = false
    var failureMessage: String? { bridge?.failureMessage }
    let resolution: String

    private init(client: HomePCClient, id: String, resolution: String) { self.client = client; self.id = id; self.resolution = resolution }

    static func cached(episodeID: String, pairing: HomePCPairing, resolution: String) async throws -> HomePCPlayback? {
        let client = HomePCClient(pairing: pairing)
        let capability = try await client.json("/v1/status")
        guard capability.apiVersion == 2, capability.isolatedPlayback == true else {
            throw HomePCError.message("Update the Windows companion for reliable PC playback and seeking.")
        }
        guard (capability.outputResolutions ?? [1080, 2160]).contains(Int(resolution) ?? 0) else {
            throw HomePCError.message("Update the Windows companion for 2K output.")
        }
        let response = try await client.json("/v1/sessions", method: "POST",
            body: ["source": "cached", "episode": episodeID, "resolution": resolution,
                   "playback": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()])
        if response.status == "missing" { return nil }
        guard let id = response.id, id.range(of: #"^[A-Za-z0-9_-]{20,64}$"#, options: .regularExpression) != nil else {
            throw HomePCError.message("The PC returned an invalid session.")
        }
        return HomePCPlayback(client: client, id: id, resolution: resolution)
    }

    static func create(source: URL, pairing: HomePCPairing, episodeID: String? = nil, resolution: String = "1080") async throws -> HomePCPlayback {
        guard source.scheme?.lowercased() == "https", let host = source.host, !host.isEmpty,
              source.user == nil, source.password == nil else {
            throw HomePCError.message("PC enhancement needs an online HTTPS video link. Your original download remains playable.")
        }
        let client = HomePCClient(pairing: pairing)
        let capability = try await client.json("/v1/status")
        guard capability.apiVersion == 2, capability.isolatedPlayback == true else {
            throw HomePCError.message("Update the Windows companion for A+A HQ playback.")
        }
        guard (capability.outputResolutions ?? [1080, 2160]).contains(Int(resolution) ?? 0) else {
            throw HomePCError.message("Update the Windows companion for 2K output.")
        }
        var body = ["source": source.absoluteString, "resolution": resolution,
                    "playback": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()]
        if let episodeID { body["episode"] = episodeID }
        let response = try await client.json("/v1/sessions", method: "POST", body: body)
        guard let id = response.id, id.range(of: #"^[A-Za-z0-9_-]{20,64}$"#, options: .regularExpression) != nil else {
            throw HomePCError.message("The PC returned an invalid session.")
        }
        let playback = HomePCPlayback(client: client, id: id, resolution: resolution)
        return playback
    }

    func prepare(onProgress: (@MainActor (String) -> Void)? = nil) async throws -> URL {
        for _ in 0..<330 {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            let status = try await client.json("/v1/sessions/\(id)")
            if status.status == "failed" { throw HomePCError.message(status.error ?? "PC preparation failed.") }
            await onProgress?(status.preparationMessage)
            if status.status == "ready" {
                let bridge = HomePCMediaBridge(client: client, sessionID: id)
                self.bridge = bridge
                return try await bridge.start()
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw HomePCError.message("PC preparation timed out. Try original playback.")
    }

    func prepareIntroSkip(at time: Double) async throws {
        guard !stopped, let bridge else { throw CancellationError() }
        try await bridge.prepareIntroSeek(at: time)
    }

    func preloadNext(source: URL, episodeID: String) async throws {
        guard !stopped else { throw CancellationError() }
        guard source.scheme?.lowercased() == "https", source.host != nil,
              source.user == nil, source.password == nil else {
            throw HomePCError.message("Preloading needs an online HTTPS video link.")
        }
        let capability = try await client.json("/v1/status")
        guard capability.nextEpisodePreload == true else { return }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        _ = try await client.json("/v1/sessions/\(id)/preload", method: "POST",
            body: ["source": source.absoluteString, "episode": episodeID, "resolution": resolution])
    }

    private var lastStallReport = -Double.infinity

    @MainActor
    func reportPlaybackEvent(_ kind: String, position: Double, duration: Double, error: Error?) {
        let now = ProcessInfo.processInfo.systemUptime
        if kind == "stall" {
            guard now - lastStallReport >= 30 else { return }
            lastStallReport = now
        }
        let problem = error as NSError?
        let body = ["session": id, "event": kind,
                    "position": String(position.isFinite ? max(0, position) : 0),
                    "duration": String(duration.isFinite ? max(0, duration) : 0),
                    "domain": problem?.domain ?? "unknown", "code": String(problem?.code ?? 0),
                    "detail": String((failureMessage ?? problem?.localizedDescription ?? "Player buffer stalled").prefix(600))]
        let client = client
        Task { _ = try? await client.json("/v1/diagnostics/playback", method: "POST", body: body) }
    }

    func cancelExport() async throws {
        _ = try await client.json("/v1/sessions/\(id)/export/cancel", method: "POST")
    }

    func stop(preservePreload: Bool = false) {
        guard !stopped else { return }
        stopped = true
        bridge?.stop()
        bridge = nil
        let client = client, id = id
        Task { _ = try? await client.request("/v1/sessions/\(id)", method: "DELETE", body: ["keepPreload": preservePreload ? "true" : "false"]) }
    }

    deinit { stop() }
}

struct HomePCSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = HomePCSettings.shared
    @State private var link = ""
    @State private var address = ""
    @State private var message: String?
    @State private var isError = false
    @State private var connectedHost: String?
    @State private var checkedReplacement = false
    @State private var isChecking = false
    @State private var checkingTask: Task<Void, Never>?
    @State private var isScanning = false
    @State private var isBenchmarking = false
    @State private var benchmarkProgress = ""
    @State private var benchmarkError: String?
    @State private var benchmarkTask: Task<Void, Never>?
    private var isBusy: Bool { isChecking || isBenchmarking }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("A+A HQ on your PC", systemImage: "desktopcomputer")
                        .font(.headline)
                    Text("Your PC enhances the picture. Your iPhone plays the stream. Keep the companion open while watching.")
                        .foregroundStyle(.secondary)
                }
                if settings.homePairing == nil {
                    Section {
                        Button { startScanning() } label: { Label("Scan PC QR code", systemImage: "qrcode.viewfinder") }
                            .disabled(isBusy)
                        connectionFeedback
                        DisclosureGroup("Connect with a pairing link") { pairingFields }
                    } header: { Text("Connect once") } footer: {
                        Text("Open Start-Companion.cmd on your Windows PC and scan its private QR code. Pairing is remembered across normal PC restarts.")
                    }
                } else {
                    Section("Your PC") {
                        Label(settings.name, systemImage: "desktopcomputer")
                        Label(connectedHost == settings.pairing?.host && !isError ? "Connected" : "Saved PC", systemImage: connectedHost == settings.pairing?.host && !isError ? "checkmark.circle.fill" : "link")
                            .foregroundStyle(connectedHost == settings.pairing?.host && !isError ? Color.green : Color.secondary)
                        Button("Check connection") { checkConnection(replace: false) }.disabled(isBusy)
                        connectionFeedback
                    }
                    Section {
                        Toggle("Use Windows hotspot", isOn: $settings.useHotspot).disabled(isBusy)
                        LabeledContent(settings.useHotspot ? "Hotspot address" : "Home-network address", value: settings.pairing?.host ?? "")
                            .foregroundStyle(.secondary)
                    } header: { Text("Connection") } footer: {
                        Text(settings.useHotspot
                            ? "Connect your iPhone to the PC’s Windows Mobile Hotspot first. The usual PC address is 192.168.137.1. Your home-network address is kept for switching back."
                            : "Use your home Wi-Fi with the PC on the same local network. Switching to a hotspot keeps the same secure pairing.")
                    }
                    Section {
                        Toggle("Use PC for streamed episodes", isOn: $settings.enabled)
                        LabeledContent("Enhancement", value: "Anime4K A+A HQ")
                        Picker("Output quality", selection: $settings.resolution) {
                            ForEach(HomePCQuality.allCases) { quality in Text("\(quality.title) · \(quality.rawValue)p").tag(quality.rawValue) }
                        }
                        if let quality = HomePCQuality(rawValue: settings.resolution) {
                            Text("\(quality.detail), preserving the video’s aspect ratio.").foregroundStyle(.secondary)
                        }
                    } header: { Text("Playback") } footer: {
                        Text("A+A HQ is the PC preset at every resolution. Quality changes apply to the next episode session. PC episode files stay for 15 idle minutes after you leave, so you can return or adjust settings. The PC prepares up to three sections ahead during playback. Phone downloads stay intact.")
                    }
                    Section {
                        Button { runBenchmark() } label: { Label("Find best quality", systemImage: "speedometer") }.disabled(isBusy)
                        if isBenchmarking {
                            ProgressView(benchmarkProgress)
                            Button("Cancel test", role: .cancel) { benchmarkTask?.cancel() }
                        }
                        if let benchmarkError { Label(benchmarkError, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                        if let report = settings.connectionReport { benchmarkResult(report) }
                    } header: { Text("Connection test") } footer: {
                        Text("Pause playback before testing. This sends up to 49 MiB of generated data directly from your PC to this iPhone. No internet speed-test service is used. Retest after changing networks or moving farther from the PC.")
                    }
                    Section {
                        DisclosureGroup("Advanced") {
                            TextField("Different PC IPv4 address", text: $address)
                                .keyboardType(.numbersAndPunctuation)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            Button("Connect at this address") { checkConnection(replace: false) }
                                .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
                            // Keep feedback beside the address action as well as the main connection action.
                            if !checkedReplacement { connectionFeedback }
                            LabeledContent("Saved home address", value: settings.homePairing?.host ?? "")
                            LabeledContent("Port", value: String(settings.pairing?.port ?? 47991))
                            Text("Use another address only if Windows reports a different IP. The QR code sets the port and credentials automatically.")
                                .foregroundStyle(.secondary)
                            Divider()
                            Button { startScanning() } label: { Label("Scan a different PC", systemImage: "qrcode.viewfinder") }.disabled(isBusy)
                            pairingFields
                            if checkedReplacement { connectionFeedback }
                            Button("Forget PC", role: .destructive) {
                                do { try settings.forget(); message = nil; connectedHost = nil } catch { show(error) }
                            }.disabled(isBusy)
                        }
                    }
                }
            }
            .navigationTitle("Home PC")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task { if settings.pairing != nil { checkConnection(replace: false) } }
        .onChange(of: settings.useHotspot) { _, _ in
            address = ""; message = nil; connectedHost = nil; benchmarkError = nil
            if settings.pairing != nil { checkConnection(replace: false) }
        }
        .sheet(isPresented: $isScanning) {
            NavigationStack {
                HomePCQRScanner { result in
                    isScanning = false
                    switch result {
                    case .success(let scanned):
                        do {
                            _ = try HomePCPairing(link: scanned)
                            link = scanned
                            address = ""
                            checkConnection(replace: true)
                        } catch { show(error) }
                    case .failure(let error): show(error)
                    }
                }
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Scan PC QR code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { isScanning = false } } }
                .safeAreaInset(edge: .bottom) {
                    Text("Point at the private QR code on your PC’s pairing page.")
                        .padding().frame(maxWidth: .infinity).background(.regularMaterial)
                }
            }
        }
        .onDisappear { checkingTask?.cancel(); benchmarkTask?.cancel() }
    }

    @ViewBuilder private var connectionFeedback: some View {
        if isChecking { ProgressView("Connecting securely…") }
        if let message {
            Label(message, systemImage: isError ? "exclamationmark.triangle" : "checkmark.circle")
                .foregroundStyle(isError ? Color.red : Color.secondary)
        }
    }

    private var pairingFields: some View {
        Group {
            SecureField("Private pairing link", text: $link)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button(settings.homePairing == nil ? "Connect to PC" : "Replace paired PC") { checkConnection(replace: true) }
                .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
        }
    }

    private func benchmarkResult(_ report: HomePCConnectionReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let quality = report.recommended {
                Label(report.networkOnly ? "Network estimate: \(quality.title)" : "\(quality.title) recommended", systemImage: "checkmark.seal")
                    .font(.headline)
                Button(settings.resolution == quality.rawValue ? "\(quality.title) is selected" : "Use \(quality.title)") { settings.resolution = quality.rawValue }
                    .disabled(settings.resolution == quality.rawValue || isBusy)
            } else {
                Label("Limited playback headroom", systemImage: "exclamationmark.triangle").font(.headline)
                Text("No output passed the safety margin. Full HD is the lightest option. Try a stronger local connection and test again.")
            }
            LabeledContent("Lowest transfer speed", value: "\(report.minimumMbps.formatted(.number.precision(.fractionLength(1)))) Mbps")
            LabeledContent("Average transfer speed", value: "\(report.averageMbps.formatted(.number.precision(.fractionLength(1)))) Mbps")
            ForEach(HomePCQuality.allCases) { quality in
                LabeledContent(quality.title, value: report.supports(quality) ? (report.networkOnly ? "Network fits" : "Good fit") : "Low headroom")
            }
            if report.networkOnly {
                Text("PC rendering was not measured. This result estimates the network only.")
            } else if let quality = report.recommended, let check = report.renderChecks.first(where: { String($0.resolution) == quality.rawValue }) {
                Text("PC render: \(check.clipSeconds.formatted(.number.precision(.fractionLength(0)))) seconds of video in \(check.renderSeconds.formatted(.number.precision(.fractionLength(1)))) seconds.")
            }
            Text("An estimate with spare capacity, using a 24 fps sample. PC load, the video source and more demanding episodes can still cause buffering.")
                .foregroundStyle(.secondary)
            Text("Tested \(report.date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 4)
    }

    private func startScanning() {
        checkingTask = Task { @MainActor in
            guard DataScannerViewController.isSupported else {
                show(HomePCError.message("QR scanning is unavailable on this device. Paste the PC pairing link instead.")); return
            }
            let authorized = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled else { return }
            guard authorized, DataScannerViewController.isAvailable else {
                show(HomePCError.message("Allow camera access in iPhone Settings, or paste the PC pairing link instead.")); return
            }
            isScanning = true
        }
    }

    private func show(_ error: Error) {
        isError = true
        connectedHost = nil
        message = (error as? HomePCError)?.errorDescription ?? (settings.useHotspot
            ? "Could not reach the hotspot. Turn on Windows Mobile Hotspot and connect this iPhone to it. Check Advanced if Windows shows a different IP."
            : "Could not reach your PC. Keep the companion open and both devices on the same local network.")
    }

    private func checkConnection(replace: Bool) {
        checkingTask?.cancel()
        checkedReplacement = replace
        isChecking = true; message = nil; connectedHost = nil
        checkingTask = Task { @MainActor in
            defer { isChecking = false }
            do {
                let base: HomePCPairing
                if replace { base = try HomePCPairing(link: link) }
                else if let saved = settings.homePairing { base = saved }
                else { return }
                let entered = address.trimmingCharacters(in: .whitespacesAndNewlines)
                let candidate = replace ? base : try base.connection(useHotspot: settings.useHotspot, hotspotAddress: settings.hotspotAddress)
                let pairing = entered.isEmpty ? candidate : try candidate.atAddress(entered)
                let response = try await HomePCClient(pairing: pairing).json("/v1/status", timeout: 10)
                try Task.checkCancellation()
                guard response.version == 1, response.apiVersion == 2, ["nvidia-anime4k", "software-test"].contains(response.mode ?? "") else {
                    throw HomePCError.message("Update the Windows companion to connect.")
                }
                if replace {
                    let routes = try pairing.routes(homeAddress: response.homeAddress, hotspotAddress: settings.hotspotAddress)
                    try settings.pair(routes.home, name: response.name)
                    settings.useHotspot = routes.usesHotspot
                    if routes.usesHotspot { try settings.setAddress(pairing.host) }
                    link = ""
                } else if !entered.isEmpty {
                    try settings.setAddress(entered)
                } else if base.host == settings.hotspotAddress || base.host == "192.168.137.1" {
                    // Migrate a hotspot address saved by the old manual reconnect UI, without rescanning.
                    let routes = try base.routes(homeAddress: response.homeAddress, hotspotAddress: settings.hotspotAddress)
                    try settings.pair(routes.home, name: response.name)
                    settings.useHotspot = routes.usesHotspot
                    if routes.usesHotspot { try settings.setAddress(base.host) }
                }
                address = ""; isError = false; connectedHost = pairing.host
                message = response.mode == "software-test" ? "Connected in software test mode. NVIDIA enhancement is disabled." : "Secure connection ready. A+A HQ is the default."
                if response.connectionBenchmark != true || response.persistentPairing != true || response.temporaryCache != true { message = (message ?? "") + " Update the companion for saved pairing, temporary episode files, 2K and connection tests." }
            } catch is CancellationError { }
            catch { if !Task.isCancelled { show(error) } }
        }
    }

    private func runBenchmark() {
        guard let pairing = settings.pairing else { return }
        isBenchmarking = true; benchmarkError = nil; benchmarkProgress = "Connecting to your PC…"
        benchmarkTask = Task { @MainActor in
            defer { isBenchmarking = false }
            do {
                let result = try await HomePCClient(pairing: pairing).benchmark { benchmarkProgress = $0 }
                try Task.checkCancellation()
                settings.saveReport(result, pairing: pairing)
            } catch is CancellationError { }
            catch { if !Task.isCancelled { benchmarkError = (error as? HomePCError)?.errorDescription ?? "Connection test interrupted. Pause playback, check Wi-Fi and try again." } }
        }
    }
}

private struct HomePCQRScanner: UIViewControllerRepresentable {
    let completion: (Result<String, Error>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced, recognizesMultipleItems: false, isGuidanceEnabled: true,
            isHighlightingEnabled: true)
        controller.delegate = context.coordinator
        do { try controller.startScanning() }
        catch { DispatchQueue.main.async { context.coordinator.finish(.failure(error)) } }
        return controller
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) { }
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let completion: (Result<String, Error>) -> Void
        private var finished = false
        init(completion: @escaping (Result<String, Error>) -> Void) { self.completion = completion }
        func finish(_ result: Result<String, Error>) {
            guard !finished else { return }
            finished = true
            completion(result)
        }
        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let barcode) in addedItems {
                if let value = barcode.payloadStringValue { finish(.success(value)); return }
            }
        }
        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            finish(.failure(error))
        }
    }
}


struct HomePCSaveView: View {
    @Environment(\.dismiss) private var dismiss
    let existing: HomePCPlayback?
    let makeSession: @MainActor () async throws -> HomePCPlayback
    let store: @MainActor (URL, String) throws -> Void
    @State private var message = "Preparing the episode on your PC…"
    @State private var progress: Double = 0
    @State private var finished = false
    @State private var failed = false
    @State private var cancelling = false
    @State private var activePlayback: HomePCPlayback?
    @State private var operation: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: finished ? "checkmark.circle" : "desktopcomputer")
                    .font(.largeTitle).accessibilityHidden(true)
                Text("Save enhanced copy").font(.title2.bold())
                Text(message).multilineTextAlignment(.center)
                if !finished && !failed { ProgressView(value: progress).accessibilityLabel("PC enhancement progress") }
                Text("Keep AnimeCloud open for the transfer. Your original stays intact. PC files are kept for 15 idle minutes after you leave.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if !finished && !failed {
                    Text("Cancel stops the PC render and the phone transfer.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }.padding(28)
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button(finished || failed ? "Done" : cancelling ? "Stopping…" : "Cancel") {
                    if finished || failed { dismiss() }
                    else { cancelSave() }
                }.disabled(cancelling)
            } }
        }
        .interactiveDismissDisabled(!finished && !failed)
        .task {
            let worker = Task { @MainActor in await save() }
            operation = worker
            await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        }
    }

    @MainActor private func cancelSave() {
        cancelling = true
        operation?.cancel()
        message = "Stopping the PC render and phone transfer…"
        Task { @MainActor in
            do {
                if let activePlayback { try await activePlayback.cancelExport() }
                dismiss()
            } catch {
                cancelling = false
                failed = true
                message = "Could not reach the PC to confirm cancellation. A render stops after 30 seconds without phone updates. You can close this sheet."
            }
        }
    }

    @MainActor private func save() async {
            var created: HomePCPlayback?
            var downloaded: URL?
            defer {
                created?.stop()
                if let downloaded { try? FileManager.default.removeItem(at: downloaded) }
            }
            do {
                let playback: HomePCPlayback
                if let existing { playback = existing }
                else {
                    playback = try await makeSession()
                    created = playback
                    _ = try await playback.prepare()
                }
                activePlayback = playback
                try Task.checkCancellation()
                guard try await playback.client.json("/v1/status").cancellableExports == true else {
                    throw HomePCError.message("Update the Windows companion to save with real PC cancellation.")
                }
                try Task.checkCancellation()
                _ = try await playback.client.json("/v1/sessions/\(playback.id)/export", method: "POST",
                    body: ["reuseSegments": existing == nil ? "false" : "true"])
                for _ in 0..<14400 {
                    try Task.checkCancellation()
                    let status = try await playback.client.json("/v1/sessions/\(playback.id)")
                    if status.exportStatus == "cancelled" {
                        throw HomePCError.message("PC rendering was cancelled. Start saving again.")
                    }
                    if status.exportStatus == "failed" {
                        throw HomePCError.message(status.exportError ?? "The PC could not finish this copy.")
                    }
                    progress = (status.exportProgress ?? 0) * 0.9
                    message = "PC: A+A HQ \(HomePCQuality.title(for: playback.resolution)) · \(Int((status.exportProgress ?? 0) * 100))%"
                    if status.exportStatus == "ready" {
                        message = "Transferring and verifying the enhanced copy…"
                        let file = try await playback.client.download(id: playback.id)
                        downloaded = file
                        try Task.checkCancellation()
                        let asset = AVURLAsset(url: file)
                        guard try await asset.load(.isPlayable) else {
                            throw HomePCError.message("The enhanced file could not be played. Your original is safe.")
                        }
                        let duration = try await asset.load(.duration).seconds
                        guard let expected = status.duration, duration.isFinite,
                              abs(duration - expected) <= max(2, expected / 6 * 0.06) else {
                            throw HomePCError.message("The enhanced file is incomplete. Your original is safe.")
                        }
                        try Task.checkCancellation()
                        try store(file, playback.resolution)
                        progress = 1
                        message = "Saved. Choose Play saved enhanced copy in Playback settings, or open it from Downloads. The PC can be off."
                        finished = true
                        return
                    }
                    try await Task.sleep(for: .seconds(2))
                }
                throw HomePCError.message("The PC took too long. Try 1080p or check the PC before saving again.")
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled else { return }
                failed = true
                message = (error as? HomePCError)?.errorDescription ?? "Could not save the enhanced copy. Check PC storage, phone storage and Wi-Fi, then try again. Your original is intact."
            }
    }
}
