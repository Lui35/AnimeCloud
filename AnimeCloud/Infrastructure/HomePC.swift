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
        config.timeoutIntervalForResource = 150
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
        guard data.count <= 32 * 1024 * 1024 else { throw HomePCError.message("The PC returned an oversized segment.") }
        return (data, http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream")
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
    var status: String?
    var error: String?
}

@MainActor
final class HomePCSettings: ObservableObject {
    static let shared = HomePCSettings()
    @Published private(set) var pairing: HomePCPairing?
    @Published var enabled: Bool = false {
        didSet { UserDefaults.standard.set(enabled, forKey: "playback.homePC.enabled") }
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

    private init(client: HomePCClient, id: String) { self.client = client; self.id = id }

    static func create(source: URL, pairing: HomePCPairing) async throws -> HomePCPlayback {
        let client = HomePCClient(pairing: pairing)
        let response = try await client.json("/v1/sessions", method: "POST", body: ["source": source.absoluteString])
        guard let id = response.id, id.range(of: #"^[A-Za-z0-9_-]{20,64}$"#, options: .regularExpression) != nil else {
            throw HomePCError.message("The PC returned an invalid session.")
        }
        return HomePCPlayback(client: client, id: id)
    }

    func prepare() async throws -> URL {
        for _ in 0..<330 {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            let status = try await client.json("/v1/sessions/\(id)")
            if status.status == "failed" { throw HomePCError.message(status.error ?? "PC preparation failed.") }
            if status.status == "ready" {
                let bridge = HomePCMediaBridge(client: client, sessionID: id)
                self.bridge = bridge
                return try await bridge.start()
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw HomePCError.message("PC preparation timed out. Try original playback.")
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
                    Text("Run Start-Companion.cmd on Windows, then scan its QR code or paste its pairing link here. Pair again whenever the companion restarts. Keep the code and link private.")
                }
                if let pairing = settings.pairing {
                    Section {
                        LabeledContent("Address", value: pairing.host)
                        Toggle("Use Home PC for streamed episodes", isOn: $settings.enabled)
                        Button("Test connection") { checkConnection(replace: false) }.disabled(isChecking)
                        Button("Forget PC", role: .destructive) {
                            do { try settings.forget(); message = nil } catch { show(error) }
                        }.disabled(isChecking)
                    } header: {
                        Text("Paired computer")
                    } footer: {
                        Text("Changes apply to the next player you open. Downloaded episodes stay on this device. First playback downloads the source to the PC before streaming; HLS sources and separate subtitle tracks are not supported in this preview.")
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
                let pairing: HomePCPairing
                if replace { pairing = try HomePCPairing(link: link) }
                else if let saved = settings.pairing { pairing = saved }
                else { return }
                let response = try await HomePCClient(pairing: pairing).json("/v1/status")
                try Task.checkCancellation()
                guard response.version == 1, ["nvidia-anime4k", "software-test"].contains(response.mode ?? "") else {
                    throw HomePCError.message("This companion version is incompatible. Update the Windows companion.")
                }
                if replace { try settings.pair(pairing); link = "" }
                isError = false
                message = response.mode == "software-test"
                    ? "Connected in software test mode. Anime4K and NVIDIA enhancement are disabled on the PC."
                    : "Connected to \(response.name ?? "Home PC"). Ready for a playback test."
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
