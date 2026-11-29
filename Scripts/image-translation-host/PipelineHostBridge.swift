import Foundation

// Mac host stand-ins for app-only symbols referenced by the pipeline compile closure.

/// The app's reader diagnostics sink is not part of the pipeline host; legacy
/// translation transport calls are accepted and dropped.
enum ReaderTranslationDiagnostics {
    static func record(_ event: String, page: Int = -1, count: Int = 0, code: Int = 0,
                       elapsedMilliseconds: Double? = nil, outcome: Int = 0) {}
}

/// Content-free timing hooks of the legacy TranslationService (app file log);
/// the pipeline host records its own per-stage timings instead.
enum TranslationPerformanceDiagnostics {
    static func clientPhaseCompleted(phase: String, segmentCount: Int, elapsedMilliseconds: Double) {}
    static func transportCompleted(segmentCount: Int, responseBytes: Int, statusCode: Int,
                                   metrics: TranslationHTTPTransportMetrics) {}
    /// One stderr line per OpenRouter reply, so a run log can tally outcomes per upstream host.
    static func providerReplied(provider: String, outcome: String, label: String?) {
        FileHandle.standardError.write(Data("provider_reply provider=\(provider) outcome=\(outcome) page=\(label ?? "-")\n".utf8))
    }
    static func elapsedMilliseconds(since uptime: TimeInterval) -> Double {
        max(0, (ProcessInfo.processInfo.systemUptime - uptime) * 1_000)
    }
}

/// Connection cap read by BoundedURLSessionTransport (same value as TranslationService.swift).
enum BoundedTranslationBatchExecutor { static let allowedMaximumConcurrentRequests = 64 }
