import Foundation

struct ModelCatalogEntry: Codable, Sendable, Equatable {
    let id: String
    let provider: String
    let family: String
    let inputPerMTok: Double
    let outputPerMTok: Double
    let cacheReadPerMTok: Double
    let cacheWritePerMTok: Double
    let contextWindow: Int
}

/// Canonicalises vendor/cloud-prefixed and date-suffixed model ids.
enum ModelIdNormalizer {
    private static let prefixes = ["anthropic/", "anthropic.", "openai/", "openai.", "azure/", "vertex_ai/",
                                   "gemini/", "bedrock/", "bedrock_mantle/", "global.", "us.", "eu.", "au.", "jp."]
    static let families = ["fable", "mythos", "opus", "sonnet", "haiku", "gpt", "codex", "gemini"]

    static func normalize(_ raw: String) -> String {
        var id = raw.lowercased()
        var changed = true
        while changed {                       // "azure/eu/gpt-…", "bedrock_mantle/openai.gpt-…"
            changed = false
            for p in prefixes where id.hasPrefix(p) { id.removeFirst(p.count); changed = true }
            if let slash = id.firstIndex(of: "/") { id = String(id[id.index(after: slash)...]); changed = true }
        }
        if let at = id.firstIndex(of: "@") { id = String(id[..<at]) }                 // claude-opus-4-5@20251101
        if let r = id.range(of: #"-\d{8}$"#, options: .regularExpression) { id = String(id[..<r.lowerBound]) }
        if let r = id.range(of: #"-\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) { id = String(id[..<r.lowerBound]) }
        return id
    }

    static func family(of raw: String) -> String? {
        let id = normalize(raw)
        return families.first { id.contains($0) }   // "fable" before "opus": order matters for "claude-fable-…"
    }

    /// First numeric run after the family name, "4-8" / "4.8" / "5" → 4.8 / 4.8 / 5.0. Segments after the minor are ignored.
    static func version(of raw: String) -> Double? {
        let id = normalize(raw)
        let parts = id.split(whereSeparator: { $0 == "-" || $0 == "." || $0 == "_" }).map(String.init)
        guard let familyIdx = parts.firstIndex(where: { families.contains($0) }) else { return nil }
        // Version digits may sit before ("claude-3-7-sonnet") or after ("claude-opus-4-8") the family token.
        let after = parts[(familyIdx + 1)...].prefix { $0.allSatisfy(\.isNumber) }
        let before = parts[..<familyIdx].reversed().prefix { $0.allSatisfy(\.isNumber) }.reversed()
        let digits = after.isEmpty ? Array(before) : Array(after)
        // A generation is at most two digits; anything longer is a date or build number, not a minor.
        guard let majorText = digits.first, majorText.count <= 2, let major = Double(majorText) else { return nil }
        // Azure's spelling of 3.5
        if majorText == "35", parts[familyIdx] == "gpt" { return 3.5 }
        let minorText = digits.dropFirst().first
        let minor = (minorText?.count ?? 0) <= 2 ? (minorText.flatMap(Double.init) ?? 0) : 0
        return major + minor / 10
    }
}

struct ModelCatalog: Codable, Sendable {
    let generatedAt: Date
    let entries: [String: ModelCatalogEntry]

    struct Resolution: Sendable {
        let entry: ModelCatalogEntry
        let isEstimated: Bool
        let basedOn: String?
    }

    func resolve(_ modelId: String) -> Resolution? {
        if let e = entries[modelId] { return Resolution(entry: e, isEstimated: false, basedOn: nil) }
        let normalized = ModelIdNormalizer.normalize(modelId)
        if let e = entries[normalized] { return Resolution(entry: e, isEstimated: false, basedOn: nil) }
        guard let family = ModelIdNormalizer.family(of: normalized) else { return nil }
        let provider = family == "gpt" || family == "codex" ? "openai" : family == "gemini" ? "gemini" : "anthropic"
        let candidates = entries.values.filter { $0.family == family && $0.provider == provider }
        guard let best = candidates.max(by: { a, b in
            let va = ModelIdNormalizer.version(of: a.id) ?? 0, vb = ModelIdNormalizer.version(of: b.id) ?? 0
            if va != vb { return va < vb }
            guard provider == "anthropic" else { return a.id < b.id }
            // One version's entries: the plain model's, not a longer id's (a fast mode, a variant) nor
            // "opus-5.5", a reseller's spelling and price beside Anthropic's own "opus-5-5" ("-" < ".").
            // The others' newest versions have no plain id to prefer.
            return a.id.count != b.id.count ? a.id.count > b.id.count : a.id > b.id
        }) else { return nil }
        return Resolution(entry: best, isEstimated: true, basedOn: best.id)
    }
}

extension ModelCatalog {
    static func bundled() throws -> ModelCatalog {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ModelCatalog.self, from: Data(ModelCatalogSnapshot.json.utf8))
    }
}
