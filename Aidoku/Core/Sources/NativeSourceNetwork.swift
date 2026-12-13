import AidokuRunner
import Foundation

/// Shared source transport: source cookies, user-agent selection and interactive verification.
enum NativeSourceNetwork {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// A hostile or misconfigured server must not make one request buffer an unbounded body in memory.
    static let maximumBodyBytes = 64 * 1024 * 1024

    static func fetch(sourceKey: String) -> Fetch {
        { original in
            try Task.checkCancellation()
            guard let url = original.url else { throw URLError(.badURL) }
            let request = await AidokuRunner.Source.modify(url: url, request: original)
            try Task.checkCancellation()
            let (data, response) = try await limitedData(for: request)
            try Task.checkCancellation()
            if let http = response as? HTTPURLResponse,
               CloudflareHandler.shared.shouldHandle(response: http, data: data) {
                do {
                    return try await CloudflareHandler.shared.handle(request: request, fetch: { try await limitedData(for: $0) })
                } catch let error as CloudflareHandler.HandleError {
                    // Keep the blocked HTTP response available to the source.
                    LogManager.logger.error("Verification failed for native source \(sourceKey): \(error)")
                    try Task.checkCancellation()
                    return (data, response)
                }
            }
            return (data, response)
        }
    }

    /// Streams through `session` (default: the shared source session), stopping once the body exceeds `maximum`.
    static func limitedData(
        for request: URLRequest,
        session: URLSession? = nil,
        maximum: Int = maximumBodyBytes
    ) async throws -> (Data, URLResponse) {
        @Sendable func read(_ session: URLSession) async throws -> (Data, URLResponse) {
            do {
                return try await SourceResponseBody.read(request, session: session) { _ in .limited(maximum) }
            } catch is SourceResponseBody.TooLarge {
                throw URLError(.dataLengthExceedsMaximum)
            }
        }
        if let session { return try await read(session) }
        return try await SourceNetwork.shared.routed(request.url, read)
    }
}
