import CryptoKit
import Foundation

/// Per-series `PipelineGlossary` files (Application Support/TranslationGlossary), keyed by source and manga key.
actor TranslationGlossaryStore {
    static let shared = TranslationGlossaryStore()

    private var loaded: [String: PipelineGlossary] = [:]
    private let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("TranslationGlossary", isDirectory: true)

    private func file(_ key: String) -> URL? {
        let name = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory?.appendingPathComponent(name + ".json")
    }

    func glossary(_ key: String) -> PipelineGlossary {
        if let glossary = loaded[key] { return glossary }
        let glossary = file(key).flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(PipelineGlossary.self, from: $0) } ?? PipelineGlossary()
        loaded[key] = glossary
        return glossary
    }

    /// The series key a reader uses for its glossary.
    static func key(_ manga: MangaIdentifier) -> String { manga.sourceKey + "/" + manga.mangaKey }

    func record(_ terms: [RemoteTranslationTerm], into key: String) {
        update(key) { $0.record(terms) }
    }

    /// A user edit, saved at once.
    func update(_ key: String, _ change: (inout PipelineGlossary) -> Void) {
        var glossary = glossary(key)
        change(&glossary)
        loaded[key] = glossary
        guard let url = file(key), let data = try? JSONEncoder().encode(glossary) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
