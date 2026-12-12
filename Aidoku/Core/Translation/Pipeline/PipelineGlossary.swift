import Foundation

/// A series' names, settled by vote: every page reply lists its names ("terms") at no extra request, and a
/// name's target is the one most pages used once two pages agree (a tie only by the names inside it). A page is sent
/// only the settled names its own source contains, by character match after normalization. The user may
/// pin a name's target (it wins over votes, and is kept) or hide a name (never sent; votes still count).
struct PipelineGlossary: Codable, Sendable, Equatable {
    /// About 50 bytes an entry; a page sends at most `maximumPerPage` of them.
    static let maximumEntries = 5_000, maximumPerPage = 20, maximumNameLength = 24

    struct Entry: Codable, Sendable, Equatable {
        var votes: [String: Int] = [:]
        var lastPage = 0
        var pinned: String? = nil
        var hidden: Bool? = nil
        /// The source as first written, kept only when it differs from the key ("Kaolla Su" for "KaollaSu").
        var display: String? = nil
    }

    /// By normalized source.
    var entries: [String: Entry] = [:]
    var pages = 0

    /// Width forms, spacing, middle dots and long-vowel variants do not split a name.
    static func normalized(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "[\\s・·]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[〜~ｰ−—―‐-]", with: "ー", options: .regularExpression)
    }

    /// A name, not a phrase: no sentence or clause punctuation (a period only between letters, "J.K. Rowling"), and short.
    static func isName(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count <= maximumNameLength else { return false }
        for (index, scalar) in scalars.enumerated() where scalar.properties.isTerminalPunctuation {
            // "J.K" or "J. K": a letter on both sides, a space allowed after.
            let next = scalars.dropFirst(index + 1).first { !$0.properties.isWhitespace }
            let inWord = scalar == "." && index > 0 && scalars[index - 1].properties.isAlphabetic
                && next?.properties.isAlphabetic == true
            if !inWord { return false }
        }
        return true
    }

    private static func unspaced(_ text: String) -> String { text.filter { !$0.isWhitespace } }

    /// The written form when it reads differently from the key, else nil (most names: nothing to store).
    private static func display(_ written: String, key: String) -> String? {
        let written = written.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return written.isEmpty || written == key ? nil : written
    }

    /// How a name reads: as first written, not as its matching key.
    func display(_ source: String) -> String { entries[source]?.display ?? source }

    func settled(_ entry: Entry) -> (target: String, votes: Int)? {
        settled(entry, source: nil)
    }

    /// The top-voted target once it has two votes. A tie goes to the one form that agrees with the settled
    /// names inside this one (茜純太 takes the form holding 純太's); otherwise it settles nothing.
    func settled(_ entry: Entry, source: String?) -> (target: String, votes: Int)? {
        if entry.hidden == true { return nil }
        if let pinned = entry.pinned { return (pinned, Int.max) }
        guard let top = entry.votes.values.max(), top >= 2 else { return nil }
        let tied = entry.votes.filter { $0.value == top }.map(\.key)
        if tied.count == 1 { return (tied[0], top) }
        guard let source else { return nil }
        let parts = entries.compactMap { inner, innerEntry -> String? in
            guard inner != source, inner.count >= 2, source.contains(inner) else { return nil }
            return settled(innerEntry, source: inner).map { Self.unspaced($0.target) }
        }
        let agreeing = tied.map { target in (target, parts.filter { Self.unspaced(target).contains($0) }.count) }
        guard let best = agreeing.map(\.1).max(), best > 0 else { return nil }
        let winners = agreeing.filter { $0.1 == best }
        return winners.count == 1 ? (winners[0].0, top) : nil
    }

    /// One page's reply terms: one vote per name and target per page, two when the page printed the name's
    /// reading (ruby, mostly on a name's first page), so later pages without it follow; one-character names are skipped.
    mutating func record(_ terms: [RemoteTranslationTerm]) {
        pages += 1
        var counted = Set<[String]>()
        for term in terms {
            let source = Self.normalized(term.source)
            var target = term.target.trimmingCharacters(in: .whitespacesAndNewlines)
            // Spacing variants of one form ("A B" / "AB") share the first spelling's votes.
            if let known = entries[source]?.votes.keys.first(where: { Self.unspaced($0) == Self.unspaced(target) }) { target = known }
            guard source.count >= 2, !target.isEmpty, Self.normalized(target) != source,
                  Self.isName(source), Self.isName(target),
                  counted.insert([source, target]).inserted else { continue }
            entries[source, default: Entry()].votes[target, default: 0] += term.read ? 2 : 1
            entries[source]?.lastPage = pages
            if entries[source]?.display == nil { entries[source]?.display = Self.display(term.source, key: source) }
        }
        // Over the cap, names no two pages agreed on (mostly one-page noise) go first, then the longest unseen.
        if entries.count > Self.maximumEntries {
            func kept(_ entry: Entry) -> Int { entry.votes.values.contains { $0 >= 2 } || entry.pinned != nil || entry.hidden == true ? 1 : 0 }
            let order = entries.sorted { (kept($0.value), $0.value.lastPage) < (kept($1.value), $1.value.lastPage) }
            for (source, _) in order.prefix(entries.count - Self.maximumEntries) { entries[source] = nil }
        }
    }

    /// The user's form for a name (nil returns it to the vote); a pinned name the glossary had not seen is added.
    mutating func pin(_ source: String, _ target: String?) {
        let written = source
        let source = Self.normalized(source)
        let target = target?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard source.count >= 1 else { return }
        entries[source, default: Entry()].pinned = target?.isEmpty == false ? target : nil
        if entries[source]?.display == nil { entries[source]?.display = Self.display(written, key: source) }
        entries[source]?.hidden = nil
        if entries[source]?.pinned == nil, entries[source]?.votes.isEmpty == true { entries[source] = nil }
    }

    mutating func hide(_ source: String, _ hidden: Bool) {
        let source = Self.normalized(source)
        guard entries[source] != nil else { return }
        entries[source]?.hidden = hidden ? true : nil
        if hidden { entries[source]?.pinned = nil }
        // A name only the user had added has nothing left to show once hidden.
        if entries[source]?.votes.isEmpty == true, entries[source]?.pinned == nil { entries[source] = nil }
    }

    /// Settled names found in a page's sources, most voted first. A name inside a longer one sent with it is
    /// left out when the longer form already spells it (浦島 and 景太郎 go with 浦島景太郎 → 우라시마 케이타로).
    func page(_ sources: [String]) -> [RemoteTranslationTerm] {
        let text = sources.map(Self.normalized).joined(separator: "\n")
        let found = entries.compactMap { source, entry -> (RemoteTranslationTerm, Int)? in
            guard text.contains(source), let settled = settled(entry, source: source) else { return nil }
            return (RemoteTranslationTerm(source: source, target: settled.target), settled.votes)
        }
        let kept = found.filter { term, _ in
            !found.contains { other, _ in
                other.source != term.source && other.source.contains(term.source)
                    && Self.unspaced(other.target).contains(Self.unspaced(term.target))
            }
        }
        return kept.sorted { ($0.1, $1.0.source) > ($1.1, $0.0.source) }.prefix(Self.maximumPerPage).map(\.0)
    }
}
