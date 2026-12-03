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
    func atAddress(_ address: String) throws -> HomePCPairing {
        try HomePCPairing(link: "animecloud-pc://pair?host=\(address)&port=\(port)&fingerprint=\(fingerprint)&token=\(token)")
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

    init(pairing: HomePCPairing) {
        self.pairing = pairing
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 7200
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: config, delegate: HomePCTrust(pairing), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func request(_ path: String, method: String = "GET", body: [String: String]? = nil) async throws -> (Data, String) {
        guard path.hasPrefix("/v1/"), !path.contains(".."), !path.contains("?"),
              let url = URL(string: "https://\(pairing.host):\(pairing.port)\(path)") else {
            throw HomePCError.message("Invalid PC request.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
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

    func json(_ path: String, method: String = "GET", body: [String: String]? = nil) async throws -> HomePCResponse {
        let (data, _) = try await request(path, method: method, body: body)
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
    @Published private(set) var pairing: HomePCPairing?
    @Published var enabled: Bool = false {
        didSet { UserDefaults.standard.set(enabled, forKey: "playback.homePC.enabled") }
    }
    @Published var resolution: String = UserDefaults.standard.string(forKey: "playback.homePC.resolution") == "2160" ? "2160" : "1080" {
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
            pairing = try? JSONDecoder().decode(HomePCPairing.self, from: data)
        }
        enabled = pairing != nil && UserDefaults.standard.bool(forKey: "playback.homePC.enabled")
    }

    func pair(_ pairing: HomePCPairing) throws {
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
        self.pairing = pairing
    }

    func forget() throws {
        let status = SecItemDelete(Self.keychain as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw HomePCError.message("Could not remove the PC credentials from Keychain.")
        }
        enabled = false
        pairing = nil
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
            connection.start(queue: self.queue)
            self.receive(connection, accumulated: Data())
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

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            var header = accumulated
            if let data { header.append(data) }
            guard header.count <= 8192, error == nil else { connection.cancel(); return }
            guard header.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if complete { connection.cancel() } else { self.receive(connection, accumulated: header) }
                return
            }
            let fields = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n")[0].split(separator: " ")
            let prefix = "/\(self.secret)/v1/sessions/\(self.sessionID)/"
            guard fields.count == 3, fields[0] == "GET" || fields[0] == "HEAD",
                  fields[1].hasPrefix(prefix) else { connection.cancel(); return }
            let filename = String(fields[1].dropFirst(prefix.count))
            guard filename == "index.m3u8" || filename.range(of: #"^\d+\.ts$"#, options: .regularExpression) != nil else {
                connection.cancel(); return
            }
            let path = "/v1/sessions/\(self.sessionID)/\(filename)"
            let headOnly = fields[0] == "HEAD"
            Task {
                do {
                    let (body, kind) = try await self.client.request(path)
                    let response = "HTTP/1.1 200 OK\r\nContent-Type: \(kind)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                    var data = Data(response.utf8)
                    if !headOnly { data.append(body) }
                    connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
                } catch {
                    if (error as NSError).code != NSURLErrorCancelled {
                        self.errorLock.withLock { self.upstreamError = "PC stream \(filename): \(error.localizedDescription)" }
                    }
                    let response = Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
    }

    func stop() { listener?.cancel(); listener = nil }
    deinit { listener?.cancel() }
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

    func cancelExport() async throws {
        _ = try await client.json("/v1/sessions/\(id)/export/cancel", method: "POST")
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        bridge?.stop()
        bridge = nil
        let client = client, id = id
        Task { _ = try? await client.request("/v1/sessions/\(id)", method: "DELETE") }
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
    @State private var isChecking = false
    @State private var checkingTask: Task<Void, Never>?
    @State private var isScanning = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("Home PC enhancement · Preview", systemImage: "desktopcomputer")
                    Text("Your Windows PC enhances episodes and streams them over your home network. Keep it on with the companion running.")
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button { startScanning() } label: {
                        Label("Scan PC QR code", systemImage: "qrcode.viewfinder")
                    }.disabled(isChecking)
                    SecureField("Private pairing link", text: $link)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("PC IPv4 address (optional)", text: $address)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .disabled(isChecking)
                    Button(settings.pairing == nil ? "Pair PC" : "Replace pairing") { checkConnection(replace: true) }
                        .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isChecking)
                    if isChecking { ProgressView("Checking encrypted connection…") }
                    if let message {
                        Label(message, systemImage: isError ? "exclamationmark.triangle" : "checkmark.circle")
                            .foregroundStyle(isError ? Color.red : Color.primary)
                    }
                } header: {
                    Text("Connect your PC")
                } footer: {
                    Text("Run Start-Companion.cmd on Windows, then scan its QR code or paste its pairing link here. For a Windows hotspot, enter its PC IPv4 address above. Once paired, use Reconnect at this address to change networks without another QR scan. Pairing stays valid across normal companion restarts. Use a new QR only after resetting pairing or moving to a different PC. Keep the code and link private.")
                }
                if let pairing = settings.pairing {
                    Section {
                        LabeledContent("Address", value: pairing.host)
                        Toggle("Use Home PC for streamed episodes", isOn: $settings.enabled)
                        LabeledContent("PC preset", value: "Anime4K A+A HQ")
                        Picker("PC output", selection: $settings.resolution) {
                            Text("1080p").tag("1080")
                            Text("4K · more processing and Wi-Fi bandwidth").tag("2160")
                        }
                        Button(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Test connection" : "Reconnect at this address") { checkConnection(replace: false) }.disabled(isChecking)
                        Button("Forget PC", role: .destructive) {
                            do { try settings.forget(); message = nil } catch { show(error) }
                        }.disabled(isChecking)
                    } header: {
                        Text("Paired computer")
                    } footer: {
                        Text("Changes apply to the next PC session. In the player’s Playback source menu, choose Play enhanced on PC or Save enhanced copy. Original downloads stay intact. Saved enhanced copies work offline without the PC. The PC keeps temporary files only for the current episode, then clears them when you leave or switch episodes.")
                    }
                }
            }
            .navigationTitle("Home PC")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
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
                            isError = false
                            message = "QR code scanned. Tap Pair PC to check the connection."
                        } catch { show(error) }
                    case .failure(let error): show(error)
                    }
                }
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Scan PC QR code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { isScanning = false } } }
                .safeAreaInset(edge: .bottom) {
                    Text("Point at the QR code on your PC’s pairing page.")
                        .padding().frame(maxWidth: .infinity).background(.regularMaterial)
                }
            }
        }
        .onDisappear { checkingTask?.cancel() }
    }

    private func startScanning() {
        checkingTask = Task { @MainActor in
            guard DataScannerViewController.isSupported else {
                show(HomePCError.message("QR scanning is unavailable on this device. Paste the PC pairing link instead."))
                return
            }
            let authorized = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled else { return }
            guard authorized, DataScannerViewController.isAvailable else {
                show(HomePCError.message("Camera access is unavailable. Allow it in iPhone Settings, or paste the PC pairing link instead."))
                return
            }
            isScanning = true
        }
    }

    private func show(_ error: Error) {
        isError = true
        message = (error as? HomePCError)?.errorDescription ?? "Could not reach the PC. Check its pairing link, companion, private-network firewall access, and that both devices are on the same home network."
    }

    private func checkConnection(replace: Bool) {
        isChecking = true
        message = nil
        checkingTask = Task { @MainActor in
            defer { isChecking = false }
            do {
                let base: HomePCPairing
                if replace { base = try HomePCPairing(link: link) }
                else if let saved = settings.pairing { base = saved }
                else { return }
                let enteredAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
                let pairing = enteredAddress.isEmpty ? base : try base.atAddress(enteredAddress)
                let response = try await HomePCClient(pairing: pairing).json("/v1/status")
                try Task.checkCancellation()
                guard response.version == 1, response.apiVersion == 2, ["nvidia-anime4k", "software-test"].contains(response.mode ?? "") else {
                    throw HomePCError.message("This companion version is incompatible. Update the Windows companion.")
                }
                if replace || pairing != settings.pairing { try settings.pair(pairing) }
                if replace { link = "" }
                address = ""
                isError = false
                message = response.mode == "software-test"
                    ? "Connected in software test mode. Anime4K and NVIDIA enhancement are disabled on the PC."
                    : "Connected to \(response.name ?? "Home PC"). Anime4K A+A HQ is ready."
                if response.temporaryCache != true {
                    message = (message ?? "Connected.") + " Update the Windows companion to clear temporary episode files after playback."
                }
                if response.persistentPairing != true {
                    message = (message ?? "Connected.") + " Update the Windows companion to keep pairing across restarts."
                }
            } catch is CancellationError { }
            catch { show(error) }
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
                Text("Keep AnimeCloud open for the transfer. Your original stays intact. Temporary PC files are cleared when this session ends.")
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
                    message = "PC: A+A HQ \(playback.resolution == "2160" ? "4K" : "1080p") · \(Int((status.exportProgress ?? 0) * 100))%"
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
                        message = "Saved. Choose Play saved enhanced copy in Playback source, or open it from Downloads. The PC can be off."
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
