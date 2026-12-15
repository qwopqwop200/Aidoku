import Foundation
import Network
import Nuke
import UIKit
import WebKit

/// Shared by source interpreters, page images, downloads and source web views.
/// Tracking and translation API sessions keep their existing network policies.
actor SourceNetwork {
    static let shared = SourceNetwork()
    static let enabledKey = "Network.httpsBypass"
    private let proxy = HTTPSBypassProxy { Task { await SourceNetwork.shared.proxyChanged() } }
    private var startup: Task<NWEndpoint, Error>?
    private var proxiedSession: URLSession?
    private var proxiedLoader: DataLoader?
    /// Hosts that failed on a direct connection and therefore go through the bypass relay.
    /// Everything else connects directly, so unblocked sites pay no relay or DNS-over-HTTPS cost.
    private var bypassHosts = Set(UserDefaults.standard.stringArray(forKey: "Network.httpsBypassHosts") ?? [])
    private let directLoader: DataLoader = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        return DataLoader(configuration: config)
    }()

    init() {
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in
            Task { await SourceNetwork.shared.revive() }
        }
    }

    deinit { proxy.stop(); proxiedSession?.invalidateAndCancel() }

    private func revive() { if startup != nil { proxy.revive() } }

    nonisolated static var isEnabled: Bool {
        if #available(iOS 17.0, *) { return UserDefaults.standard.bool(forKey: enabledKey) }
        return false
    }

    @available(iOS 17.0, *)
    func proxyConfiguration() async throws -> ProxyConfiguration {
        if startup == nil { startup = Task { try await proxy.start() } }
        do {
            let endpoint = try await startup!.value
            try Task.checkCancellation()
            var config = ProxyConfiguration(socksv5Proxy: endpoint)
            config.allowFailover = false
            return config
        } catch {
            if !(error is CancellationError) { startup = nil }
            throw error
        }
    }

    /// Bumped whenever the proxy moves, so other session owners can rebuild.
    private(set) var proxyGeneration = 0

    // The proxy moved to another port: drop everything that still points at the old one.
    private func proxyChanged() {
        proxyGeneration += 1
        startup = nil
        proxiedSession?.finishTasksAndInvalidate(); proxiedSession = nil
        proxiedLoader = nil
        Task { @MainActor in try? await Self.refreshWebStores() }
    }

    func configuration(_ base: URLSessionConfiguration = .default, bypass: Bool? = nil) async throws -> URLSessionConfiguration {
        guard let config = base.copy() as? URLSessionConfiguration else { throw URLError(.unknown) }
        if #available(iOS 17.0, *), bypass ?? Self.isEnabled {
            config.proxyConfigurations = [try await proxyConfiguration()]
        }
        return config
    }

    /// Errors a censoring network produces for a site (withheld DNS answer, reset handshake, forged certificate).
    nonisolated static func suggestsBlocking(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return [.cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .networkConnectionLost, .cannotConnectToHost, .serverCertificateUntrusted,
                .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot].contains(code)
    }

    /// Whether `url` should try a direct connection first while the bypass is on.
    func direct(_ url: URL?) -> Bool {
        guard Self.isEnabled, let host = url?.host?.lowercased() else { return true }
        return !bypassHosts.contains(host)
    }

    func markBlocked(_ url: URL?) {
        guard let host = url?.host?.lowercased(), bypassHosts.insert(host).inserted else { return }
        UserDefaults.standard.set(Array(bypassHosts.suffix(256)), forKey: "Network.httpsBypassHosts")
    }

    /// Runs `body` directly when the host is not known to be blocked; a blocking-shaped failure
    /// remembers the host and repeats the request through the bypass relay.
    func routed<T: Sendable>(_ url: URL?, _ body: @Sendable (URLSession) async throws -> T) async throws -> T {
        guard Self.isEnabled, direct(url) else { return try await body(session()) }
        do { return try await body(.shared) } catch where Self.suggestsBlocking(error) {
            try Task.checkCancellation()
            markBlocked(url)
            return try await body(session())
        }
    }

    func session() async throws -> URLSession {
        guard Self.isEnabled else { return .shared }
        if let proxiedSession { return proxiedSession }
        let config = try await configuration(bypass: true)
        if let proxiedSession { return proxiedSession }
        let session = URLSession(configuration: config)
        proxiedSession = session
        return session
    }

    func imageLoader(for url: URL? = nil) async throws -> DataLoader {
        guard Self.isEnabled, !direct(url) else { return directLoader }
        if let proxiedLoader { return proxiedLoader }
        let config = try await configuration(bypass: true)
        if let proxiedLoader { return proxiedLoader }
        config.urlCache = nil
        let loader = DataLoader(configuration: config)
        proxiedLoader = loader
        return loader
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await routed(request.url) { try await $0.data(for: request) }
    }

    func download(for request: URLRequest) async throws -> (URL, URLResponse) {
        try await routed(request.url) { try await $0.download(for: request) }
    }

    nonisolated func object<T: Decodable>(from url: URL) async throws -> T { try await object(from: URLRequest(url: url)) }
    // Decoding off the actor keeps large JSON from delaying image loader lookups.
    nonisolated func object<T: Decodable>(from request: URLRequest) async throws -> T {
        let (data, _) = try await data(for: request)
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Tests the configured path even before the user enables it; never stores bodies.
    @available(iOS 17.0, *)
    func test(url: URL) async throws -> (status: Int, fragmented: Bool) {
        // A separate probe prevents concurrent downloads from inflating its result.
        let probe = HTTPSBypassProxy()
        defer { probe.stop() }
        var route = ProxyConfiguration(socksv5Proxy: try await probe.start())
        route.allowFailover = false
        let config = URLSessionConfiguration.ephemeral
        config.proxyConfigurations = [route]
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        let (_, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (response.statusCode, await probe.fragmentCount() > 0)
    }

    /// Apply before the first navigation; WK networking lives in another process.
    @MainActor static func configure(_ store: WKWebsiteDataStore) async throws {
        SourceWebStores.stores.add(store)
        if #available(iOS 17.0, *) {
            store.proxyConfigurations = isEnabled ? [try await shared.proxyConfiguration()] : []
        }
    }

    @MainActor static func refreshWebStores() async throws {
        for store in SourceWebStores.stores.allObjects { try await configure(store) }
    }
}

@MainActor private enum SourceWebStores {
    static let stores = NSHashTable<WKWebsiteDataStore>.weakObjects()
}

/// Keeps Nuke's streaming, cancellation, cookie and image-cache behavior intact.
final class SourceImageDataLoader: DataLoading, @unchecked Sendable {
    private let network = SourceNetwork.shared
    func loadData(with request: URLRequest, didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
                  completion: @escaping @Sendable (Error?) -> Void) -> any Cancellable {
        let operation = Operation()
        let network = network
        @Sendable func start(retried: Bool) {
            operation.setTask(Task {
                do {
                    let direct = await network.direct(request.url)
                    let loader = try await network.imageLoader(for: request.url)
                    try Task.checkCancellation()
                    let received = ReceivedFlag()
                    operation.setLoad(loader.loadData(with: request, didReceiveData: { d, r in
                        received.set(); didReceiveData(d, r)
                    }, completion: { error in
                        let any = received.value
                        // A direct attempt that a censoring network cut off before any byte arrived goes through the relay once.
                        if let error, direct, !retried, !any, SourceNetwork.isEnabled, SourceNetwork.suggestsBlocking(error) {
                            Task { await network.markBlocked(request.url); start(retried: true) }
                            return
                        }
                        completion(error)
                    }))
                } catch { completion(error) }
            })
        }
        start(retried: false)
        return operation
    }

    private final class ReceivedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        func set() { lock.withLock { flag = true } }
        var value: Bool { lock.withLock { flag } }
    }

    private final class Operation: DataLoadingPriorityUpdating, @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var load: (any Cancellable)?
        private var cancelled = false
        private var priority: Float = URLSessionTask.defaultPriority
        func setPriority(_ priority: Float) {
            // Serialized so an older priority cannot overwrite a newer one.
            lock.lock()
            self.priority = priority
            (load as? any DataLoadingPriorityUpdating)?.setPriority(priority)
            lock.unlock()
        }
        func setTask(_ task: Task<Void, Never>) {
            lock.lock(); let cancelled = cancelled; self.task = task; lock.unlock()
            if cancelled { task.cancel() }
        }
        func setLoad(_ load: any Cancellable) {
            lock.lock()
            let cancelled = cancelled
            self.load = load
            (load as? any DataLoadingPriorityUpdating)?.setPriority(priority)
            lock.unlock()
            if cancelled { load.cancel() }
        }
        func cancel() {
            lock.lock(); cancelled = true; let task = task; let load = load; lock.unlock()
            task?.cancel(); load?.cancel()
        }
    }
}
