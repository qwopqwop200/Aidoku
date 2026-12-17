import Foundation
import CryptoKit

private func isASCIIAlphaNumeric(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 48...57, 65...90, 97...122: true
    default: false
    }
}

extension RemoteTranslationError {
    /// A reply cut off at the output cap (a page answer stuck in a sampling loop).
    static func isTruncation(_ error: Error) -> Bool {
        guard case let RemoteTranslationError.invalidResponse(reason) = error else { return false }
        return reason.hasPrefix("the Responses API response is incomplete") || reason.hasPrefix("the chat completion was truncated")
    }

    /// A reply the provider sent but that cannot be used as-is (cut off, broken JSON, wrong schema):
    /// another sample can fix it, unlike HTTP, transport or credential failures.
    static func isUnusableReply(_ error: Error) -> Bool {
        if case RemoteTranslationError.invalidResponse = error { return true }
        return false
    }

    /// A server-side failure, rate limit or dropped connection; another attempt can succeed.
    static func isServerOrNetworkFailure(_ error: Error) -> Bool {
        switch error as? RemoteTranslationError {
        case .httpStatus(let status, _)?: [408, 409, 425, 429].contains(status) || (500...599).contains(status)
        case .transport(let code)?: [.timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
                                     .dnsLookupFailed, .secureConnectionFailed].contains(code)
        default: (error as? URLError).map { [.timedOut, .networkConnectionLost].contains($0.code) } ?? false
        }
    }
}

enum RemoteTranslationError: Error, Equatable, LocalizedError, Sendable {
    case invalidConfiguration(String)
    case invalidRequest(String)
    case invalidResponse(String)
    case missingCredential
    case missingModel
    case credentialAccessFailed
    case insecureEndpoint
    case redirectRejected
    case responseTooLarge
    case httpStatus(Int, requestID: String?)
    case transport(URLError.Code)
    case privateTailnetUnavailable
    case refused

    private static func httpStatusKey(_ status: Int) -> String {
        switch status {
        case 401, 403: "TRANSLATION_ERROR_HTTP_KEY"
        case 404: "TRANSLATION_ERROR_HTTP_NOT_FOUND"
        case 429: "TRANSLATION_ERROR_HTTP_LIMIT"
        case 500...: "TRANSLATION_ERROR_HTTP_SERVER"
        default: "TRANSLATION_ERROR_HTTP"
        }
    }

    var errorDescription: String? {
        // Diagnostic payloads and request IDs stay in the error for logs; user-facing text is localized.
        switch self {
        case .invalidConfiguration: NSLocalizedString("TRANSLATION_ERROR_CONFIGURATION")
        case .invalidRequest: NSLocalizedString("TRANSLATION_ERROR_REQUEST")
        case .invalidResponse: NSLocalizedString("TRANSLATION_ERROR_RESPONSE")
        case .missingCredential: NSLocalizedString("TRANSLATION_ERROR_KEY_REQUIRED")
        case .missingModel: NSLocalizedString("TRANSLATION_ERROR_MODEL_REQUIRED")
        case .credentialAccessFailed: NSLocalizedString("TRANSLATION_ERROR_KEY_ACCESS")
        case .insecureEndpoint: NSLocalizedString("TRANSLATION_ERROR_ENDPOINT")
        case .redirectRejected: NSLocalizedString("TRANSLATION_ERROR_REDIRECT")
        case .responseTooLarge: NSLocalizedString("TRANSLATION_ERROR_RESPONSE_SIZE")
        case let .httpStatus(status, _):
            String(format: NSLocalizedString(Self.httpStatusKey(status)), status)
        case let .transport(code): String(format: NSLocalizedString("TRANSLATION_ERROR_NETWORK_CODE"), code.rawValue)
        case .privateTailnetUnavailable: NSLocalizedString("TRANSLATION_ERROR_CONNECTION")
        case .refused: NSLocalizedString("TRANSLATION_ERROR_REFUSED")
        }
    }
}

enum RemoteTranslationProtocol: String, Codable, Hashable, Sendable {
    case responses
    case chatCompletions
}

enum RemoteTranslationProvider: String, Codable, Hashable, Sendable {
    case openAI = "openai"
    case custom

    /// The endpoint host decides: https api.openai.com is OpenAI, every other server is custom.
    init(baseURL: String) {
        let url = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))
        let isOpenAI = url?.scheme?.lowercased() == "https" && url?.host?.lowercased() == "api.openai.com" &&
            (url?.port ?? 443) == 443
        self = isOpenAI ? .openAI : .custom
    }
}

enum OpenAIReasoningEffort: String, Codable, CaseIterable, Hashable, Sendable {
    case modelDefault, none, minimal, low, medium, high, xhigh, max
}

struct RemoteTranslationSegment: Codable, Hashable, Sendable {
    let id: String
    let text: String
    var bounds: [Double]? = nil
    /// Printed readings beside the source, "base=reading" (absent from coding when nil, so other keys are unchanged).
    var readings: [String]? = nil
}

/// Provider classification whose spelling/schema was validated, not independent
/// semantic proof. Old cached results omit this optional metadata.
enum RemoteTranslationTextRole: String, Codable, Hashable, CaseIterable, Sendable {
    case dialogue, narration
    case storyText = "story_text"
    case sfx, background, error
}

struct RemoteTranslatedSegment: Codable, Hashable, Sendable {
    let id: String
    let text: String
    var isSFX: Bool? = nil
    var textRole: RemoteTranslationTextRole? = nil
}

/// Request-local derived value; it retains no image bytes and is shared only
/// while request copies refer to the same immutable Data value.
private final class TranslationImageDigestMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    func digest(of data: Data) -> String {
        lock.withLock {
            if let value { return value }
            let digest = Self.compute(data)
            value = digest
            return digest
        }
    }

    static func compute(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct RemoteTranslationRequest: Codable, Hashable, Sendable {
    static let singleSegmentID = "segment-0"
    static let maximumSegments = 32
    static let maximumSegmentIDBytes = 128
    static let maximumSegmentTextBytes = 16 * 1024
    static let maximumSourceBytes = 128 * 1024

    /// Provider sampling seed; a truncated page answer retries once with another seed. Not part of
    /// the request identity (equality, coding, cache keys).
    var samplingSeed = 0
    /// Page path only, not part of the request identity: the reply also lists the page's names ("terms"),
    /// and `glossary` holds the series' settled names found in this page's source.
    var collectsTerms = false
    var glossary: String? = nil

    var imageJPEG: Data? = nil {
        didSet { imageDigestMemo = imageJPEG == nil ? nil : TranslationImageDigestMemo() }
    }
    private var imageDigestMemo: TranslationImageDigestMemo?
    var imageDigest: String? {
        guard let imageJPEG else { return nil }
        return imageDigestMemo?.digest(of: imageJPEG) ?? TranslationImageDigestMemo.compute(imageJPEG)
    }

    mutating func copyImageRepresentation(from request: Self) {
        imageJPEG = request.imageJPEG
        imageDigestMemo = request.imageDigestMemo
    }
    private enum CodingKeys: String, CodingKey {
        case imageJPEG, filtersSFX, filtersBackground, translatesPageLettering, sourceLanguage, targetLanguage, segments
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.imageJPEG == rhs.imageJPEG && lhs.filtersSFX == rhs.filtersSFX && lhs.filtersBackground == rhs.filtersBackground
            && lhs.translatesPageLettering == rhs.translatesPageLettering && lhs.sourceLanguage == rhs.sourceLanguage && lhs.targetLanguage == rhs.targetLanguage
            && lhs.segments == rhs.segments
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(imageJPEG); hasher.combine(filtersSFX); hasher.combine(filtersBackground); hasher.combine(translatesPageLettering)
        hasher.combine(sourceLanguage); hasher.combine(targetLanguage)
        hasher.combine(segments)
    }

    var filtersSFX: Bool? = nil
    var filtersBackground: Bool? = nil
    /// Page OCR requires an image and text-role classification, unlike metadata.
    var translatesPageLettering: Bool? = nil

    let sourceLanguage: String
    let targetLanguage: String
    let segments: [RemoteTranslationSegment]

    init(sourceLanguage: String, targetLanguage: String, segments: [RemoteTranslationSegment]) {
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.segments = segments
    }

    init(sourceLanguage: String, targetLanguage: String, sourceText: String) {
        self.init(sourceLanguage: sourceLanguage, targetLanguage: targetLanguage,
                  segments: [RemoteTranslationSegment(id: Self.singleSegmentID, text: sourceText)])
    }

    func validate() throws {
        if let imageJPEG, imageJPEG.isEmpty || imageJPEG.count > 4 * 1024 * 1024 {
            throw RemoteTranslationError.invalidRequest("translation image exceeds its safe size limit")
        }
        try validateLanguage(sourceLanguage, field: "source language", permitsAuto: true)
        try validateLanguage(targetLanguage, field: "target language", permitsAuto: false)
        guard !segments.isEmpty, segments.count <= Self.maximumSegments else {
            throw RemoteTranslationError.invalidRequest("translation batch must contain 1...\(Self.maximumSegments) segments")
        }
        var segmentIDs = Set<String>()
        var sourceBytes = 0
        for segment in segments {
            if let bounds = segment.bounds {
                guard bounds.count == 4, bounds.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
                    throw RemoteTranslationError.invalidRequest("invalid segment bounds")
                }
            }
            guard Self.hasValidIdentifier(segment), segmentIDs.insert(segment.id).inserted else {
                throw RemoteTranslationError.invalidRequest("segment IDs must be unique, stable, and URL-safe")
            }
            guard Self.hasNonBlankSourceText(segment) else {
                throw RemoteTranslationError.invalidRequest("translation segments cannot be blank")
            }
            guard Self.hasSafeSourceTextSize(segment) else {
                throw RemoteTranslationError.invalidRequest("source segments exceed their safe size limit")
            }
            sourceBytes += segment.text.utf8.count
        }
        guard sourceBytes <= Self.maximumSourceBytes else {
            throw RemoteTranslationError.invalidRequest("source segments exceed their safe size limit")
        }
    }

    /// Individually safe, unambiguous candidates, so one bad OCR line cannot fail its whole batch.
    static func admissibleSegmentIndices(in segments: [RemoteTranslationSegment]) -> [Int] {
        let identifierCounts = segments.reduce(into: [String: Int]()) { $0[$1.id, default: 0] += 1 }
        return segments.indices.filter { index in
            let segment = segments[index]
            return hasValidIdentifier(segment) && hasNonBlankSourceText(segment) &&
                hasSafeSourceTextSize(segment) && identifierCounts[segment.id] == 1
        }
    }

    /// Segment IDs use ASCII letters, digits and `-_.:`.
    static func isSegmentIDScalar(_ scalar: Unicode.Scalar) -> Bool {
        isASCIIAlphaNumeric(scalar) || "-_.:".unicodeScalars.contains(scalar)
    }

    private static func hasValidIdentifier(_ segment: RemoteTranslationSegment) -> Bool {
        !segment.id.isEmpty && segment.id.utf8.count <= maximumSegmentIDBytes &&
            segment.id.unicodeScalars.allSatisfy(isSegmentIDScalar)
    }

    private static func hasNonBlankSourceText(_ segment: RemoteTranslationSegment) -> Bool {
        !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func hasSafeSourceTextSize(_ segment: RemoteTranslationSegment) -> Bool {
        segment.text.utf8.count <= maximumSegmentTextBytes
    }

    private func validateLanguage(_ value: String, field: String, permitsAuto: Bool) throws {
        guard value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.utf8.count <= 35,
              value.unicodeScalars.allSatisfy({ isASCIIAlphaNumeric($0) || $0 == "-" }),
              permitsAuto || value.caseInsensitiveCompare("auto") != .orderedSame
        else { throw RemoteTranslationError.invalidRequest("\(field) is invalid") }
    }
}

struct RemoteTranslationConfiguration: Hashable, Sendable {
    static let defaultInstructions = "Preserve tone, emphasis and vocal expression naturally."

    static let maximumTimeout: Double = 600
    static let maximumRetryCount = 10

    let provider: RemoteTranslationProvider
    let apiProtocol: RemoteTranslationProtocol
    let baseURL: String
    let model: String
    let credentialAccount: String
    /// Increment whenever an API key, organization, project, or tenant binding
    /// changes. Secrets themselves never enter cache keys or persistence.
    var credentialGeneration: UInt64 = 0
    var instructions = RemoteTranslationConfiguration.defaultInstructions
    var reasoningEffort = OpenAIReasoningEffort.modelDefault
    var timeout: TimeInterval = 60
    /// Extra attempts after a failed or unusable reply; nil = automatic.
    var retryCount: Int? = nil
    var maximumResponseBytes = 1024 * 1024
    /// Development-only; endpoint policy limits it to canonical loopback hosts.
    var allowsInsecureLocalhostForDevelopment = false
    /// Sampling; nil = the app default (temperature 1, top_p 0.95, an automatic output cap).
    var temperature: Double? = nil
    var topP: Double? = nil
    var maxOutputTokens: Int? = nil
    /// Common OpenAI-compatible sampling fields, sent only when set (not every server takes each one).
    var topK: Int? = nil
    var minP: Double? = nil
    var frequencyPenalty: Double? = nil
    var presencePenalty: Double? = nil
    var repetitionPenalty: Double? = nil
    /// Provider options any OpenAI-compatible server may take (routing, quantization, top_k, ...):
    /// "Name: value" header lines, and a JSON object merged into the body last (null removes a key).
    var extraHeaders = ""
    var extraBody = ""

    /// Identity of the non-default request options, nil when all are default (so older cache keys stay valid).
    /// Headers may hold secrets, so only a digest of them enters a key. The migrated routing of older builds
    /// sends the body those builds sent, so it keeps their keys.
    var requestOptionsIdentity: String? {
        let body = extraBody == TranslationHTTPCodec.legacyExtraBody(baseURL: baseURL, model: model) ? "" : extraBody
        let numbers: [(String, String?)] = [
            ("t", temperature.map { String($0) }), ("p", topP.map { String($0) }), ("m", maxOutputTokens.map { String($0) }),
            ("k", topK.map { String($0) }), ("mp", minP.map { String($0) }), ("fp", frequencyPenalty.map { String($0) }),
            ("pp", presencePenalty.map { String($0) }), ("rp", repetitionPenalty.map { String($0) }),
        ]
        guard numbers.contains(where: { $0.1 != nil }) || !extraHeaders.isEmpty || !body.isEmpty else { return nil }
        let headers = extraHeaders.isEmpty ? "" : SHA256.hash(data: Data(extraHeaders.utf8)).map { String(format: "%02x", $0) }.joined()
        return (numbers.compactMap { name, value in value.map { name + "=" + $0 } } + ["h=" + headers, "b=" + body])
            .joined(separator: "|")
    }

    static func openAI(
        model: String, credentialAccount: String = "openai", credentialGeneration: UInt64 = 0,
        instructions: String = Self.defaultInstructions, reasoningEffort: OpenAIReasoningEffort = .modelDefault,
        timeout: TimeInterval = 60
    ) -> Self {
        Self(provider: .openAI, apiProtocol: .responses, baseURL: "https://api.openai.com", model: model,
             credentialAccount: credentialAccount, credentialGeneration: credentialGeneration, instructions: instructions,
             reasoningEffort: reasoningEffort, timeout: timeout)
    }

    func validatedEndpoint() throws -> URL {
        func isTrimmedPlainText(_ value: String, maximumBytes: Int) -> Bool {
            value == value.trimmingCharacters(in: .whitespacesAndNewlines) && !value.isEmpty &&
                value.utf8.count <= maximumBytes &&
                !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
        guard !model.isEmpty else { throw RemoteTranslationError.missingModel }
        guard isTrimmedPlainText(model, maximumBytes: 256) else {
            throw RemoteTranslationError.invalidConfiguration("model is invalid")
        }
        guard isTrimmedPlainText(credentialAccount, maximumBytes: 256) else {
            throw RemoteTranslationError.invalidConfiguration("credential account is invalid")
        }
        guard !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              instructions.utf8.count <= 32 * 1024 else {
            throw RemoteTranslationError.invalidConfiguration("instructions exceed their safe size limit or are blank")
        }
        guard (1...Self.maximumTimeout).contains(timeout) else {
            throw RemoteTranslationError.invalidConfiguration("timeout must be between 1 and 600 seconds")
        }
        if let retryCount, !(0...Self.maximumRetryCount).contains(retryCount) {
            throw RemoteTranslationError.invalidConfiguration("retry count must be between 0 and \(Self.maximumRetryCount)")
        }
        guard (4 * 1024...4 * 1024 * 1024).contains(maximumResponseBytes) else {
            throw RemoteTranslationError.invalidConfiguration("response limit is outside the supported range")
        }
        if let temperature, !(0...2).contains(temperature) {
            throw RemoteTranslationError.invalidConfiguration("temperature must be between 0 and 2")
        }
        if let topP, !(topP > 0 && topP <= 1) {
            throw RemoteTranslationError.invalidConfiguration("top-p must be above 0 and at most 1")
        }
        if let maxOutputTokens, !(1...1_000_000).contains(maxOutputTokens) {
            throw RemoteTranslationError.invalidConfiguration("max tokens must be between 1 and 1000000")
        }
        if let topK, !(1...1_000_000).contains(topK) {
            throw RemoteTranslationError.invalidConfiguration("top-k must be between 1 and 1000000")
        }
        if let minP, !(0...1).contains(minP) {
            throw RemoteTranslationError.invalidConfiguration("min-p must be between 0 and 1")
        }
        for (name, penalty) in [("frequency", frequencyPenalty), ("presence", presencePenalty)] {
            if let penalty, !(-2...2).contains(penalty) {
                throw RemoteTranslationError.invalidConfiguration("\(name) penalty must be between -2 and 2")
            }
        }
        if let repetitionPenalty, !(repetitionPenalty > 0 && repetitionPenalty <= 10) {
            throw RemoteTranslationError.invalidConfiguration("repetition penalty must be above 0 and at most 10")
        }
        _ = try TranslationHTTPCodec.extraHeaders(extraHeaders)
        _ = try TranslationHTTPCodec.extraBody(extraBody)
        guard provider == .custom || !allowsInsecureLocalhostForDevelopment else {
            throw RemoteTranslationError.invalidConfiguration("the OpenAI provider cannot enable insecure development transport")
        }
        let endpoint = try TranslationEndpointPolicy.endpoint(for: self)
        guard provider != .openAI || (endpoint.scheme == "https" && endpoint.host?.lowercased() == "api.openai.com") else {
            throw RemoteTranslationError.invalidConfiguration("the OpenAI provider endpoint is fixed to api.openai.com")
        }
        return endpoint
    }
}

/// Every field that can change translation semantics is stored directly.
/// Deliberately avoid lossy hashes here: cache equality must remain exact.
struct TranslationCacheKey: Codable, Hashable, Sendable {
    static let schemaVersion = 25

    let imageDigest: String?
    let roleVerificationPolicy: String?
    let imageSupportRevision: Int?
    let sfxPolicy: String?
    let backgroundPolicy: String?
    let letteringPolicy: String?
    let version: Int
    let provider: RemoteTranslationProvider
    let apiProtocol: RemoteTranslationProtocol
    let endpointNamespace: String
    let model: String
    let credentialAccount: String
    let credentialGeneration: UInt64
    let sourceLanguage: String
    let targetLanguage: String
    let segments: [RemoteTranslationSegment]
    let instructions: String
    let reasoningEffort: OpenAIReasoningEffort
    let samplingTemperature: Double?
    let samplingTopP: Double?
    let maxOutputTokens: Int
    /// Extra headers (digest) and body; absent when unused, so older keys stay valid.
    let requestOptions: String?

    init(configuration: RemoteTranslationConfiguration, endpoint: URL, request: RemoteTranslationRequest) {
        let canonicalRequest = request.canonicalizedForTranslationSemantics().request
        backgroundPolicy = request.filtersBackground == true
            ? (request.imageJPEG == nil ? TranslationHTTPCodec.textOnlyBackgroundPolicy : TranslationHTTPCodec.backgroundPolicy)
            : nil
        sfxPolicy = request.filtersSFX == true
            ? (request.imageJPEG == nil ? TranslationHTTPCodec.textOnlySFXPolicy : TranslationHTTPCodec.sfxPolicy)
            : nil
        letteringPolicy = request.translatesPageLettering == true ? TranslationHTTPCodec.letteringPolicy : nil
        imageDigest = request.imageDigest
        roleVerificationPolicy = request.imageJPEG != nil && (request.filtersSFX == true || request.filtersBackground == true)
            ? TranslationHTTPCodec.roleVerificationPolicy : nil
        imageSupportRevision = request.imageJPEG == nil ? nil : TranslationImageSupport.shared.revision(for: configuration)
        version = Self.schemaVersion
        provider = configuration.provider
        apiProtocol = configuration.apiProtocol
        endpointNamespace = endpoint.absoluteString
        model = configuration.model
        credentialAccount = configuration.credentialAccount
        credentialGeneration = configuration.credentialGeneration
        sourceLanguage = canonicalRequest.sourceLanguage
        targetLanguage = canonicalRequest.targetLanguage
        segments = canonicalRequest.segments
        instructions = configuration.instructions
        reasoningEffort = configuration.reasoningEffort
        let temperature = configuration.temperature ?? TranslationHTTPCodec.samplingTemperature
        samplingTemperature = temperature == 0 ? nil : temperature
        samplingTopP = configuration.topP ?? TranslationHTTPCodec.samplingTopP
        maxOutputTokens = configuration.maxOutputTokens ?? TranslationHTTPCodec.maxOutputTokens
        requestOptions = configuration.requestOptionsIdentity
    }
}

enum TranslationResultSource: String, Codable, Hashable, Sendable {
    case network
    case memoryCache
}

struct RemoteTranslationBatchResult: Hashable, Sendable {
    let translations: [RemoteTranslatedSegment]
    let source: TranslationResultSource
    let providerRequestID: String?
    var terms: [RemoteTranslationTerm] = []
}

/// A name on a page and the target form its translation used.
struct RemoteTranslationTerm: Codable, Hashable, Sendable {
    let source: String
    let target: String
    /// The page printed this name's reading (ruby), so its target is not a guess; never on the wire.
    var read = false

    init(source: String, target: String, read: Bool = false) {
        self.source = source
        self.target = target
        self.read = read
    }

    private enum CodingKeys: String, CodingKey { case source, target }
}

/// Carries a reply's terms out of the segment parser.
final class RemoteTranslationTermsBox: @unchecked Sendable {
    var terms: [RemoteTranslationTerm] = []
}

/// Caller (OCR tracker) IDs replaced by batch-local ordinals so identical ordered
/// text shares the cache and in-flight requests; results get the caller IDs back.
struct CanonicalRemoteTranslationRequest: Sendable {
    let request: RemoteTranslationRequest
    private let callerSegmentIDs: [String]

    init(request: RemoteTranslationRequest, callerSegmentIDs: [String]) {
        self.request = request
        self.callerSegmentIDs = callerSegmentIDs
    }

    /// Every result leaves the service here, so leaked JSON escapes are decoded once.
    private func repairedText(_ text: String, at index: Int) -> String {
        TranslationHTTPCodec.decodingLeakedEscapes(
            in: text, source: request.segments.indices.contains(index) ? request.segments[index].text : nil)
    }

    func restoringCallerSegmentIDs(in result: RemoteTranslationBatchResult) throws -> RemoteTranslationBatchResult {
        let expectedCanonicalIDs = request.segments.map(\.id)
        guard expectedCanonicalIDs.count == callerSegmentIDs.count,
              result.translations.count == expectedCanonicalIDs.count else {
            throw RemoteTranslationError.invalidResponse("canonical translation result count does not match the caller request")
        }
        var translationsByCanonicalID: [String: RemoteTranslatedSegment] = [:]
        for translation in result.translations {
            guard expectedCanonicalIDs.contains(translation.id), translationsByCanonicalID[translation.id] == nil else {
                throw RemoteTranslationError.invalidResponse("canonical translation result contains an unexpected segment")
            }
            translationsByCanonicalID[translation.id] = translation
        }
        let restored = try expectedCanonicalIDs.enumerated().map { index, canonicalID in
            guard let translation = translationsByCanonicalID[canonicalID] else {
                throw RemoteTranslationError.invalidResponse("canonical translation result omitted a segment")
            }
            let text = repairedText(translation.text, at: index)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw RemoteTranslationError.invalidResponse("restored translation text is blank")
            }
            return RemoteTranslatedSegment(id: callerSegmentIDs[index], text: text, isSFX: translation.isSFX, textRole: translation.textRole)
        }
        return RemoteTranslationBatchResult(translations: restored, source: result.source, providerRequestID: result.providerRequestID)
    }
}

extension RemoteTranslationRequest {
    static func batchLocalSegmentID(at index: Int) -> String {
        precondition(index >= 0)
        return "segment-\(index)"
    }

    func canonicalizedForTranslationSemantics() -> CanonicalRemoteTranslationRequest {
        let canonical = replacingSegments(segments.enumerated().map { index, segment in
            RemoteTranslationSegment(id: Self.batchLocalSegmentID(at: index), text: segment.text, bounds: segment.bounds,
                                     readings: segment.readings)
        })
        return CanonicalRemoteTranslationRequest(request: canonical, callerSegmentIDs: segments.map(\.id))
    }

    /// The same image, languages and role settings over different segments.
    func replacingSegments(_ segments: [RemoteTranslationSegment]) -> Self {
        var copy = Self(sourceLanguage: sourceLanguage, targetLanguage: targetLanguage, segments: segments)
        copy.copyImageRepresentation(from: self)
        copy.filtersSFX = filtersSFX
        copy.filtersBackground = filtersBackground
        copy.translatesPageLettering = translatesPageLettering
        return copy
    }
}
