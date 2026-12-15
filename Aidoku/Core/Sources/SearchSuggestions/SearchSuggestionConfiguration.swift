import Foundation

/// Optional source-owned HTTP suggestions, independent of the source runner ABI.
struct SearchSuggestionConfiguration: Decodable, Sendable {
    enum Format: String, Decodable, Sendable {
        case objects, strings, tuples, openSearch
    }

    enum QueryMode: String, Decodable, Sendable {
        case query, token
    }

    struct JSONRequestBody: Decodable, Sendable {
        let queryField: String
        var namespaceField: String?
        var limitField: String?
        var limit: Int?
        /// Sends a typed namespace inside the query field as `namespace + separator + term`.
        var namespaceSeparator: String?
        /// Constant fields sent with every request, such as an API method name.
        var fields: [String: String]?
    }

    /// One key, or keys tried in order until one holds a string.
    struct FieldKeys: Decodable, Sendable {
        let keys: [String]

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            keys = try (try? container.decode([String].self)) ?? [container.decode(String.self)]
        }

        func value(in row: [String: Any]) -> String? {
            keys.lazy.compactMap { row[$0] as? String }.first
        }
    }

    struct ObjectFields: Decodable, Sendable {
        let text: FieldKeys
        var namespace: FieldKeys?
        var count: String?
        /// Dot-separated path to the rows; rows may be an array or an object keyed by id.
        var rows: String?
    }

    let urlTemplate: String
    let format: Format
    var namespaceURLTemplate: String?
    var queryMode: QueryMode?
    var defaultNamespace: String?
    var namespaces: [String]?
    var tokenSpaceReplacement: String?
    var queryCharacterReplacements: [String: String]?
    var lowercaseQuery: Bool?
    var headers: [String: String]?
    var minimumQueryLength: Int?
    var requestNamespaceMappings: [String: String]?
    var responseNamespaceMappings: [String: String]?
    var quoteTokens: Bool?
    /// Appended to an inserted token value (inside quotes) and removed when a token is read back.
    var tokenSuffix: String?
    var hideCounts: Bool?
    var jsonRequestBody: JSONRequestBody?
    var objectFields: ObjectFields?
    var minimumRequestIntervalMilliseconds: Int?

    static func load(sourceURL: URL?) -> Self? {
        struct Manifest: Decodable {
            struct Configuration: Decodable {
                let searchSuggestions: SearchSuggestionConfiguration?
            }
            let config: Configuration?
        }
        guard let sourceURL, sourceURL.isFileURL,
              let data = try? Data(contentsOf: sourceURL.appendingPathComponent("source.json")),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data)
        else { return nil }
        return manifest.config?.searchSuggestions
    }

    func request(for query: SearchSuggestionQuery) -> URLRequest? {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        }
        let term = lowercaseQuery == true ? query.term.lowercased() : query.term
        let path = term.map { character in
            encode(queryCharacterReplacements?[String(character)] ?? String(character))
        }.joined(separator: "/")
        let sourceNamespace = query.namespace ?? defaultNamespace ?? ""
        let namespace = requestNamespaceMappings?[sourceNamespace] ?? sourceNamespace
        if let namespaces, !sourceNamespace.isEmpty, !namespaces.contains(sourceNamespace) { return nil }
        // A namespace by itself requests its root index, without an empty path segment.
        let requestTemplate = query.term.isEmpty && query.namespace != nil
            ? namespaceURLTemplate ?? urlTemplate.replacingOccurrences(of: "/{queryPath}", with: "")
            : urlTemplate
        func fill(query: String, path: String, namespace: String) -> String {
            requestTemplate.replacingOccurrences(of: "{query}", with: query)
                .replacingOccurrences(of: "{queryPath}", with: path)
                .replacingOccurrences(of: "{namespace}", with: namespace)
        }
        let address = fill(query: encode(term), path: path, namespace: encode(namespace))
        let template = fill(query: "placeholder", path: "placeholder", namespace: "placeholder")
        guard let url = URL(string: address), let base = URL(string: template),
              url.scheme == "https", let host = url.host, !host.isEmpty,
              host == base.host, url.user == nil, url.password == nil,
              !address.contains("{"), !address.contains("}")
        else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in headers ?? [:] {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let body = jsonRequestBody {
            var values: [String: Any] = body.fields ?? [:]
            if let separator = body.namespaceSeparator {
                if !term.isEmpty { values[body.queryField] = namespace.isEmpty ? term : namespace + separator + term }
            } else {
                if !term.isEmpty { values[body.queryField] = term }
                if let field = body.namespaceField, !namespace.isEmpty { values[field] = namespace }
            }
            if let field = body.limitField { values[field] = max(1, min(50, body.limit ?? 10)) }
            guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]) else { return nil }
            request.httpMethod = "POST"
            request.httpBody = data
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }
}
