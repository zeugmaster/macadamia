import Combine
import Foundation
import ImageIO
import Network
import os
import UIKit

/// The wallet owns routing and session lifetime; packages receive ordinary URLSessions.
@MainActor
final class NetworkController: ObservableObject {
    static let shared = NetworkController()
    static let preferenceKey = "TorOnly"
    static let policyChanged = Notification.Name("NetworkPolicyChanged")
    nonisolated static let appGroupID = "group.com.cypherbase.macadamia"
    /// No request outlives this, so a mint cannot receive one of ours later.
    static let requestLifetime: TimeInterval = 180

    enum Route: Equatable { case direct, tor }
    enum TorState: Equatable {
        case stopped, connecting, connected, reconnecting, unavailable, restartRequired
        var label: String {
            switch self {
            case .stopped: String(localized: "Tor is idle")
            case .connecting: String(localized: "Connecting to Tor…")
            case .connected: String(localized: "Connected to Tor")
            case .reconnecting: String(localized: "Reconnecting to Tor…")
            case .unavailable: String(localized: "Tor is unavailable")
            case .restartRequired: String(localized: "Tor stopped. Restart macadamia to reconnect.")
            }
        }
    }
    enum Error: LocalizedError {
        case invalidURL, insecureURL, localAddress, openMainApp, unavailable, restartRequired, policyChanged
        var errorDescription: String? {
            switch self {
            case .invalidURL: String(localized: "This connection address is invalid.")
            case .insecureURL: String(localized: "Public addresses must use HTTPS, or WSS for relays. Unencrypted addresses work only for onion services and, outside Tor only mode, your local network.")
            case .localAddress: String(localized: "Local network addresses cannot be reached in Tor only mode.")
            case .openMainApp: String(localized: "Open macadamia to connect through Tor.")
            case .unavailable: String(localized: "Could not connect to Tor. Check your connection and try again.")
            case .restartRequired: String(localized: "Tor stopped. Restart macadamia to connect through Tor.")
            case .policyChanged: String(localized: "The connection mode changed. Please try again.")
            }
        }
    }

    @Published private(set) var torOnly: Bool
    @Published var torState: TorState = .stopped
    private let defaults: UserDefaults
    private let isExtension: Bool
    private let configuration: URLSessionConfiguration
    private var directSession: URLSession?
    private var torSession: URLSession?
    private var generation = 0
    var torEndpoint: (() async throws -> NWEndpoint)?

    init(defaults: UserDefaults = UserDefaults(suiteName: appGroupID)!,
         isExtension: Bool = Bundle.main.bundleURL.pathExtension == "appex",
         configuration: URLSessionConfiguration = .ephemeral) {
        self.configuration = configuration
        self.defaults = defaults
        self.isExtension = isExtension
        torOnly = defaults.bool(forKey: Self.preferenceKey)
    }

    deinit {
        Self.retire(directSession)
        Self.retire(torSession)
    }

    nonisolated static func isOnion(_ url: URL) -> Bool {
        url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")).hasSuffix(".onion") == true
    }

    nonisolated static func route(for url: URL, torOnly: Bool) throws -> Route {
        guard let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil,
              let scheme = url.scheme?.lowercased(), ["https", "http", "wss", "ws"].contains(scheme) else {
            throw Error.invalidURL
        }
        if isOnion(url) {
            // Reject obsolete v2 addresses and malformed onion names before any DNS lookup.
            let labels = host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).split(separator: ".")
            guard labels.count >= 2, let service = labels.dropLast().last, service.count == 56,
                  service.allSatisfy({ ("a"..."z").contains(String($0)) || ("2"..."7").contains(String($0)) }) else {
                throw Error.invalidURL
            }
            return .tor
        }
        if Self.isLocalAddress(host) {
            guard !torOnly else { throw Error.localAddress }
            // Local and regtest mints often serve plain HTTP; ATS allows it via NSAllowsLocalNetworking.
            return .direct
        }
        guard scheme == "https" || scheme == "wss" else { throw Error.insecureURL }
        return torOnly ? .tor : .direct
    }

    // Foundation can bypass proxies for local destinations even with failover disabled.
    nonisolated private static func isLocalAddress(_ host: String) -> Bool {
        let host = host.trimmingCharacters(in: CharacterSet(charactersIn: ".[]"))
        if !host.contains("."), !host.contains(":") { return true }
        if host.hasSuffix(".localhost") || host.hasSuffix(".local") || host.hasSuffix(".home.arpa") { return true }
        if let address = IPv4Address(host) {
            let bytes = Array(address.rawValue)
            guard host == bytes.map(String.init).joined(separator: ".") else { return true }
            return address.isLoopback || address.isLinkLocal || bytes[0] == 0 || bytes[0] == 10
                || (bytes[0] == 172 && (16...31).contains(bytes[1]))
                || (bytes[0] == 192 && bytes[1] == 168) || bytes[0] >= 224
                || (bytes[0] == 100 && (64...127).contains(bytes[1]))
        }
        // Reject abbreviated or integer IPv4 forms that Foundation may interpret as local IPs.
        if host.split(separator: ".").last?.allSatisfy(\.isNumber) == true { return true }
        if let address = IPv6Address(host) {
            let bytes = Array(address.rawValue)
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
                return isLocalAddress(bytes.suffix(4).map(String.init).joined(separator: "."))
            }
            return address.isLoopback || address.isLinkLocal || bytes[0] & 0xe0 != 0x20
        }
        return false
    }

    func setTorOnly(_ enabled: Bool) {
        guard enabled != torOnly else { return }
        defaults.set(enabled, forKey: Self.preferenceKey)
        applyPolicy(enabled)
    }

    func refreshPreference() {
        let enabled = defaults.bool(forKey: Self.preferenceKey)
        guard enabled != torOnly else { return }
        applyPolicy(enabled)
    }

    private func applyPolicy(_ enabled: Bool) {
        torOnly = enabled
        generation += 1
        // Direct traffic stops the moment Tor only is on; requests already on Tor may finish either way.
        if enabled {
            Self.retire(directSession)
            directSession = nil
        }
        NotificationCenter.default.post(name: Self.policyChanged, object: self)
    }

    /// Tor requests cannot outlive the circuits; direct requests keep running in the background.
    func invalidateTorSession() {
        generation += 1
        Self.retire(torSession)
        torSession = nil
    }

    func invalidateSessions() {
        invalidateTorSession()
        Self.retire(directSession)
        directSession = nil
    }

    /// Relays and multi-request mint calls keep the session they were given, and creating a task on an
    /// invalidated session raises an exception Swift cannot catch. So sessions are never invalidated:
    /// a retired one cancels its running tasks and every task created on it later.
    /// shortcut: retired sessions are never freed (~35 KB each, one per Tor only switch or backgrounding
    /// with Tor in use); free them once packages ask for a session per request.
    nonisolated private static func retire(_ session: URLSession?) {
        guard let session else { return }
        (session.delegate as? SessionPolicy)?.retire()
        session.getAllTasks { $0.forEach { $0.cancel() } }
    }

    func session(for url: URL) async throws -> URLSession {
        refreshPreference()
        try Task.checkCancellation()
        let route = try Self.route(for: url, torOnly: torOnly)
        if route == .direct {
            if let directSession { return directSession }
            let session = makeSession(route: .direct)
            directSession = session
            return session
        }
        guard !isExtension else { throw Error.openMainApp }
        let currentGeneration = generation
        guard let torEndpoint else { throw Error.unavailable }
        let endpoint = try await torEndpoint()
        try Task.checkCancellation()
        guard generation == currentGeneration else { throw Error.policyChanged }
        if let torSession { return torSession }
        let session = makeSession(route: .tor, endpoint: endpoint)
        torSession = session
        return session
    }

    func data(from url: URL) async throws -> (Data, URLResponse) {
        try await session(for: url).data(from: url)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url else { throw Error.invalidURL }
        return try await session(for: url).data(for: request)
    }

    private func makeSession(route: Route, endpoint: NWEndpoint? = nil) -> URLSession {
        let configuration = self.configuration.copy() as! URLSessionConfiguration
        configuration.timeoutIntervalForRequest = route == .tor ? 90 : 30
        configuration.timeoutIntervalForResource = Self.requestLifetime
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let endpoint {
            var proxy = ProxyConfiguration(socksv5Proxy: endpoint)
            proxy.allowFailover = false
            configuration.proxyConfigurations = [proxy]
        }
        return URLSession(configuration: configuration, delegate: SessionPolicy(), delegateQueue: nil)
    }
}

/// Never forward proofs, credentials or a direct request to another origin on redirect,
/// and never start a task on a retired session.
private final class SessionPolicy: NSObject, URLSessionTaskDelegate {
    private let retired = OSAllocatedUnfairLock(initialState: false)

    func retire() { retired.withLock { $0 = true } }

    // Runs synchronously inside task creation, so the task is cancelled before anyone can resume it.
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        if retired.withLock({ $0 }) { task.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let source = response.url, let destination = request.url,
              source.scheme?.lowercased() == destination.scheme?.lowercased(),
              source.host?.lowercased() == destination.host?.lowercased(),
              (source.port ?? defaultPort(source)) == (destination.port ?? defaultPort(destination)),
              destination.user == nil, destination.password == nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    private func defaultPort(_ url: URL) -> Int {
        ["https", "wss"].contains(url.scheme?.lowercased() ?? "") ? 443 : 80
    }
}

extension UIImage {
    /// Remote images (mint icons, markdown) are decoded at most `maxPixelSize` wide, so a
    /// decompression bomb cannot exhaust memory.
    convenience init?(downsampling data: Data, maxPixelSize: Int = 2048) {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: maxPixelSize] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        self.init(cgImage: pixels)
    }
}
