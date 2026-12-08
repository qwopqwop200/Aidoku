/// One translated segment, identified by the exact cache key of its request. The
/// whole ordered batch is part of the identity: neighbors can change a translation.
struct NativeTranslationReuseIdentity: Hashable, Sendable {
    let cacheKey: TranslationCacheKey
    let segmentID: String

    static func identitiesBySegmentID(
        configuration: RemoteTranslationConfiguration,
        request: RemoteTranslationRequest
    ) throws -> [String: Self] {
        try request.validate()
        let endpoint = try configuration.validatedEndpoint()
        let cacheKey = TranslationCacheKey(
            configuration: configuration, endpoint: endpoint,
            request: request.canonicalizedForTranslationSemantics().request
        )
        return Dictionary(uniqueKeysWithValues: request.segments.enumerated().map { index, segment in
            (segment.id, Self(cacheKey: cacheKey, segmentID: RemoteTranslationRequest.batchLocalSegmentID(at: index)))
        })
    }

    /// Display-only: keeps the last translation visible while only its neighbors
    /// change. Cache reuse stays exact; any other key or own-segment change rejects.
    func canRemainVisibleWhileRefreshing(expected: NativeTranslationReuseIdentity) -> Bool {
        guard let sourceSegment = cacheKey.segments.first(where: { $0.id == segmentID }),
              let expectedSegment = expected.cacheKey.segments.first(where: { $0.id == expected.segmentID }) else { return false }
        let (key, other) = (cacheKey, expected.cacheKey)
        return sourceSegment.text == expectedSegment.text && sourceSegment.bounds == expectedSegment.bounds &&
            key.imageDigest == other.imageDigest && key.roleVerificationPolicy == other.roleVerificationPolicy &&
            key.imageSupportRevision == other.imageSupportRevision && key.sfxPolicy == other.sfxPolicy &&
            key.backgroundPolicy == other.backgroundPolicy && key.letteringPolicy == other.letteringPolicy &&
            key.version == other.version && key.provider == other.provider && key.apiProtocol == other.apiProtocol &&
            key.endpointNamespace == other.endpointNamespace && key.model == other.model &&
            key.credentialAccount == other.credentialAccount && key.credentialGeneration == other.credentialGeneration &&
            key.sourceLanguage == other.sourceLanguage && key.targetLanguage == other.targetLanguage &&
            key.instructions == other.instructions && key.reasoningEffort == other.reasoningEffort
    }
}
