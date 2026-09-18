import Foundation

// MARK: - DuplicateGroup

struct DuplicateGroup: Identifiable {
    let id = UUID()
    let entries: [Entry]
    let reason: Reason

    enum Reason {
        case sameURL(domain: String)
        case similarName
    }

    var displayTitle: String {
        switch reason {
        case .sameURL(let domain): return domain
        case .similarName:         return String(localized: "Similar names")
        }
    }
}

// MARK: - DuplicateDetector

struct DuplicateDetector {

    // MARK: - Public API

    /// Returns all duplicate groups found across a vault.
    nonisolated static func detect(in entries: [Entry]) -> [DuplicateGroup] {
        var groups: [DuplicateGroup] = []
        var groupedIDs = Set<UUID>()

        // 1. URL domain grouping (high confidence)
        var byDomain: [String: [Entry]] = [:]
        for entry in entries {
            for domain in Set(entry.websites.compactMap { extractDomain($0) }) {
                byDomain[domain, default: []].append(entry)
            }
        }
        for (domain, group) in byDomain.sorted(by: { $0.key < $1.key }) {
            var seen = Set<UUID>()
            let deduped = group.filter { seen.insert($0.id).inserted }
            guard deduped.count > 1 else { continue }
            groups.append(DuplicateGroup(entries: deduped, reason: .sameURL(domain: domain)))
            deduped.forEach { groupedIDs.insert($0.id) }
        }

        // 2. Name similarity — only for entries not already grouped by URL
        let ungrouped = entries.filter { !groupedIDs.contains($0.id) }
        if ungrouped.count > 1 {
            let pairs = findSimilarNamePairs(in: ungrouped)
            groups += clusterPairs(pairs, allEntries: ungrouped)
        }

        return groups
    }

    // MARK: - Persisted-cache API

    /// Reconstructs DuplicateGroups from stored DB pairs + entry lookup. The pairs table is
    /// always populated from `pairsForGroups(detect(in:))`'s own output (see
    /// EntryListViewModel's rescan pipeline) — never from independent per-entry pairwise
    /// comparisons — so this union-find just needs to recover groups that are already internally
    /// consistent by construction, not reconcile two different notions of "similar" (that used
    /// to be possible via the retired `detectPairs` API, and was the root cause of a real
    /// cross-platform duplicate-count mismatch found live 2026-09-18).
    nonisolated static func groupsFromPairs(_ pairs: [(UUID, UUID, String)],
                                             entries: [Entry]) -> [DuplicateGroup] {
        guard !pairs.isEmpty else { return [] }
        let entryMap = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })

        // Cluster connected IDs using union-find
        var parent: [UUID: UUID] = [:]
        var reasonForPair: [UUID: String] = [:]  // root → first reason (URL wins)

        func find(_ x: UUID) -> UUID {
            if parent[x] == nil { parent[x] = x }
            if parent[x]! != x { parent[x] = find(parent[x]!) }
            return parent[x]!
        }
        func union(_ x: UUID, _ y: UUID, reason: String) {
            let px = find(x), py = find(y)
            if px != py {
                parent[px] = py
                // prefer URL reason over name
                let existing = reasonForPair[py] ?? ""
                if reason.hasPrefix("url:") || existing.isEmpty {
                    reasonForPair[py] = reason
                }
            } else {
                let existing = reasonForPair[py] ?? ""
                if reason.hasPrefix("url:") && !existing.hasPrefix("url:") {
                    reasonForPair[py] = reason
                }
            }
        }

        for (a, b, reason) in pairs {
            union(a, b, reason: reason)
        }

        var clusters: [UUID: (entries: [Entry], reason: String)] = [:]
        for id in parent.keys {
            let root = find(id)
            guard let entry = entryMap[id] else { continue }
            let reason = reasonForPair[root] ?? "name"
            clusters[root, default: ([], reason)].entries.append(entry)
            clusters[root]?.reason = reason
        }

        return clusters.values
            .filter { $0.entries.count > 1 }
            .map { cluster in
                let reason: DuplicateGroup.Reason
                if cluster.reason.hasPrefix("url:") {
                    reason = .sameURL(domain: String(cluster.reason.dropFirst(4)))
                } else {
                    reason = .similarName
                }
                return DuplicateGroup(entries: cluster.entries, reason: reason)
            }
    }

    nonisolated private static func ordered(_ a: UUID, _ b: UUID) -> (UUID, UUID) {
        a.uuidString < b.uuidString ? (a, b) : (b, a)
    }

    /// Converts `detect(in:)`'s own output into a minimal spanning set of pairs — enough for
    /// `groupsFromPairs`' union-find to reconstruct the exact same groups it came from, tagged
    /// with the exact same reason. Persisting pairs derived from `detect(in:)` itself (rather
    /// than reconstructing groups independently from each entry's own pairwise similarity, as
    /// `detectPairs`/`groupsFromPairs` used to be combined to do) guarantees the persisted,
    /// cached result matches a fresh `detect(in:)` scan exactly, by construction — see
    /// EntryListViewModel's rescan pipeline. Found live 2026-09-18: the old independent
    /// reconstruction was NOT equivalent to `detect(in:)`'s two-pass exclusion rule (an entry
    /// already grouped by URL is excluded from the name-similarity pass entirely), so a single
    /// borderline name-similarity edge could transitively fuse two otherwise-unrelated
    /// URL-based groups — producing wildly different duplicate counts across platforms on the
    /// same 818-entry vault (55 vs. 305 vs. 317) despite all four running "the same" primitives.
    nonisolated static func pairsForGroups(_ groups: [DuplicateGroup]) -> [(UUID, UUID, String)] {
        var pairs: [(UUID, UUID, String)] = []
        for group in groups {
            let reasonString: String
            switch group.reason {
            case .sameURL(let domain): reasonString = "url:\(domain)"
            case .similarName: reasonString = "name"
            }
            let ids = group.entries.map(\.id)
            guard ids.count > 1 else { continue }
            for i in 1..<ids.count {
                let (a, b) = ordered(ids[0], ids[i])
                pairs.append((a, b, reasonString))
            }
        }
        return pairs
    }

    /// Returns entries similar to a given target, for use in the detail view.
    nonisolated static func similarEntries(to target: Entry, in all: [Entry]) -> [Entry] {
        let others = all.filter { $0.id != target.id }
        var result = Set<UUID>()

        let targetDomains = Set(target.websites.compactMap { extractDomain($0) })
        if !targetDomains.isEmpty {
            for entry in others {
                let domains = Set(entry.websites.compactMap { extractDomain($0) })
                if !targetDomains.isDisjoint(with: domains) {
                    result.insert(entry.id)
                }
            }
        }

        // Name similarity only for entries not already matched by URL
        let targetNorm = normalize(target.name)
        for entry in others where !result.contains(entry.id) {
            if isSimilar(targetNorm, normalize(entry.name)) {
                result.insert(entry.id)
            }
        }

        return others.filter { result.contains($0.id) }
    }

    // MARK: - Domain extraction

    /// Extracts the registrable domain (eTLD+1) from a URL string.
    /// "https://login.github.com/oauth" → "github.com"
    nonisolated static func extractDomain(_ url: String) -> String? {
        var s = url.lowercased().trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        // strip scheme
        if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
        // strip userinfo
        if let at = s.firstIndex(of: "@") { s = String(s[s.index(after: at)...]) }
        // strip path / query / fragment
        for ch: Character in ["/", "?", "#"] {
            if let idx = s.firstIndex(of: ch) { s = String(s[..<idx]) }
        }
        // strip port
        if let colon = s.lastIndex(of: ":"),
           s[s.index(after: colon)...].allSatisfy(\.isNumber) {
            s = String(s[..<colon])
        }
        // strip www.
        if s.hasPrefix("www.") { s = String(s.dropFirst(4)) }
        guard s.contains("."), !s.isEmpty,
              !s.hasPrefix("."), !s.hasSuffix(".") else { return nil }
        // keep last two components (strip subdomains)
        let parts = s.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        return parts.suffix(2).joined(separator: ".")
    }

    // MARK: - Name normalization & similarity

    nonisolated private static func normalize(_ name: String) -> String {
        // lowercase, letters+digits only, strip noise words
        var s = name.lowercased().filter { $0.isLetter || $0.isNumber }
        for word in ["login", "signin", "account", "password", "web", "app", "online", "portal"] {
            s = s.replacingOccurrences(of: word, with: "")
        }
        return s
    }

    nonisolated private static func isSimilar(_ a: String, _ b: String) -> Bool {
        // An empty normalized name carries no signal at all — e.g. "Web Portal" or "Login App
        // Online" fully dissolve into "" once every noise word is stripped. Without this guard,
        // `a == b` below would be trivially true for every such pair, silently clustering every
        // entry whose name is *entirely* made of noise words into one giant false "duplicate"
        // group. Found live 2026-09-17 via the Kotlin port's full-vault scan (which does a
        // complete O(n²) rescan every time, unlike this file's incremental pairs cache): an
        // 817-entry vault reported 303 duplicates instead of the real ~53, traced to exactly
        // this — the same bug exists here, just masked by the cache never re-scanning everything
        // at once.
        guard !a.isEmpty, !b.isEmpty else { return false }
        guard a.count >= 3 && b.count >= 3 else { return a == b }
        if a == b { return true }
        // one is a prefix of the other (e.g. "amazon" / "amazonaws")
        if a.hasPrefix(b) || b.hasPrefix(a) { return true }
        // very conservative edit distance: at most 1 per 5 characters
        let threshold = max(1, min(a.count, b.count) / 5)
        return levenshtein(a, b) <= threshold
    }

    nonisolated private static func levenshtein(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var dp = Array(0...b.count)
        for i in 1...a.count {
            let prev = dp
            dp[0] = i
            for j in 1...b.count {
                dp[j] = a[i-1] == b[j-1]
                    ? prev[j-1]
                    : 1 + min(prev[j], dp[j-1], prev[j-1])
            }
        }
        return dp[b.count]
    }

    // MARK: - Pair finding + union-find clustering

    nonisolated private static func findSimilarNamePairs(in entries: [Entry]) -> [(UUID, UUID)] {
        var pairs: [(UUID, UUID)] = []
        let norms = entries.map { (id: $0.id, norm: normalize($0.name)) }
        for i in 0..<norms.count {
            for j in (i+1)..<norms.count {
                if isSimilar(norms[i].norm, norms[j].norm) {
                    pairs.append((norms[i].id, norms[j].id))
                }
            }
        }
        return pairs
    }

    nonisolated private static func clusterPairs(_ pairs: [(UUID, UUID)],
                                                  allEntries: [Entry]) -> [DuplicateGroup] {
        var parent: [UUID: UUID] = [:]

        func find(_ x: UUID) -> UUID {
            if parent[x] == nil { parent[x] = x }
            if parent[x]! != x { parent[x] = find(parent[x]!) }
            return parent[x]!
        }
        func union(_ x: UUID, _ y: UUID) {
            let px = find(x), py = find(y)
            if px != py { parent[px] = py }
        }

        for (a, b) in pairs { union(a, b) }

        let entryMap = Dictionary(uniqueKeysWithValues: allEntries.map { ($0.id, $0) })
        var clusters: [UUID: [Entry]] = [:]
        for id in parent.keys {
            let root = find(id)
            if let entry = entryMap[id] {
                clusters[root, default: []].append(entry)
            }
        }
        return clusters.values
            .filter { $0.count > 1 }
            .map { DuplicateGroup(entries: $0, reason: .similarName) }
    }
}
