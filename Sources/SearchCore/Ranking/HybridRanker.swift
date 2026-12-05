import Foundation

/// Which signals a search may use. `hybrid` is what the App gets from `fullSearch`.
public enum SearchMode: String, Sendable, CaseIterable, Codable {
    case lexical, semantic, hybrid
}

/// Pure fusion of the per-signal rank lists into final results (no I/O, unit-testable).
public enum HybridRanker {
    public struct SemanticHit: Sendable, Hashable {
        public let itemID: String
        public let cosine: Double
        /// File hits: the hubness-corrected score the file list is ranked by (see `ChunkIndex`).
        public let score: Double?
        /// File hits: the page the best chunk starts on (see `ScoreBreakdown.page`).
        public let page: Int?
        /// Item hits: the cosine's standard score among the query's cosines to every item
        /// (`ScoreBreakdown.semanticZ`); nil when unknown (then only `minSemanticCosine` applies).
        public let z: Double?
        public init(itemID: String, cosine: Double, score: Double? = nil, page: Int? = nil, z: Double? = nil) {
            self.itemID = itemID
            self.cosine = cosine
            self.score = score
            self.page = page
            self.z = z
        }
    }

    /// A file whose text has the query's words (see `IndexStore.keywordMatches`).
    public struct KeywordHit: Sendable, Hashable {
        public let itemID: String
        /// IDF-weighted share of the query's tokens in the file's best chunk, 0…1.
        public let coverage: Double
        /// The page that chunk starts on.
        public let page: Int?
        public init(itemID: String, coverage: Double, page: Int? = nil) {
            self.itemID = itemID
            self.coverage = coverage
            self.page = page
        }
    }

    public struct Input: Sendable {
        public var analysis: QueryAnalysis
        /// Ranked lexical hits (best first).
        public var lexical: [LexicalHit]
        /// Ranked semantic hits (best first); nil when semantic search did not run.
        public var semantic: [SemanticHit]?
        /// Ranked file-content matches (best first), already past `minFileScore`; `hybrid` only.
        public var fileSemantic: [SemanticHit]
        /// Ranked file keyword matches (best first), already past `minFileKeywordCoverage`; `hybrid` only.
        public var fileKeyword: [KeywordHit]
        public var kinds: [String: ItemKind]
        public var frecency: [String: Double]
        public var memory: [String: Double]

        public init(analysis: QueryAnalysis, lexical: [LexicalHit], semantic: [SemanticHit]?,
                    fileSemantic: [SemanticHit] = [], fileKeyword: [KeywordHit] = [], kinds: [String: ItemKind],
                    frecency: [String: Double] = [:], memory: [String: Double] = [:]) {
            self.analysis = analysis
            self.lexical = lexical
            self.semantic = semantic
            self.fileSemantic = fileSemantic
            self.fileKeyword = fileKeyword
            self.kinds = kinds
            self.frecency = frecency
            self.memory = memory
        }
    }

    public struct Ranked: Sendable, Hashable {
        public let itemID: String
        public let score: Double
        public let signals: Set<MatchSignal>
        public let breakdown: ScoreBreakdown
    }

    public static func rrf(rank: Int, k: Double) -> Double { 1 / (k + Double(rank)) }

    public static func rank(_ input: Input, mode: SearchMode, config: RankingConfig, limit: Int) -> [Ranked] {
        rank(analysis: input.analysis, lexical: input.lexical, semantic: input.semantic, fileSemantic: input.fileSemantic,
             fileKeyword: input.fileKeyword, kind: { input.kinds[$0] }, frecency: input.frecency, memory: input.memory, mode: mode, config: config,
             limit: limit)
    }

    /// `rank` with item kinds looked up on demand (the engine keeps no id → kind dictionary).
    static func rank(analysis: QueryAnalysis, lexical: [LexicalHit], semantic inputSemantic: [SemanticHit]?,
                     fileSemantic: [SemanticHit] = [], fileKeyword: [KeywordHit] = [], kind: (String) -> ItemKind?,
                     frecency: [String: Double],
                     memory: [String: Double], mode: SearchMode, config: RankingConfig, limit: Int) -> [Ranked] {
        struct Acc {
            let id: String
            var lexRank: Int?
            var lexScore: Double?
            var lexTier: MatchTier?
            var semRank: Int?
            var fileRank: Int?
            var fileMargin: Double = 0
            var keywordRank: Int?
            var keywordCoverage: Double?
            var filePage: Int?
            var keywordPage: Int?
            var cosine: Double?
            var semanticZ: Double?
            var frecency: Double = 0
            var memory: Double = 0
        }
        // Candidates live in an array; the dictionary only maps an id to its slot.
        var accs: [Acc] = []
        let weakLexical = config.adaptiveFusion && mode == .hybrid && inputSemantic != nil
            && !Hangul.isChoseongQuery(analysis.normalized)
            && (lexical.map(\.score).max() ?? 0) < config.confidentLexicalScore
        let lexicalRRFWeight = config.lexicalRRFWeight * (weakLexical ? 0.25 : 1)
        let lexicalScoreWeight = weakLexical ? 0 : config.lexicalScoreWeight
        // File lists have their own calibrated score scale; don't boost item-only semantics over them.
        let emphasizeSemantic = weakLexical && fileSemantic.isEmpty && fileKeyword.isEmpty
        let semanticRRFWeight = config.semanticRRFWeight * (emphasizeSemantic ? 1.25 : 1)
        let cosineWeight = emphasizeSemantic ? max(config.cosineWeight, 0.1) : config.cosineWeight
        var slots: [String: Int] = [:]
        let capacity = lexical.count + (inputSemantic?.count ?? 0) + fileSemantic.count + fileKeyword.count + memory.count
        accs.reserveCapacity(capacity)
        slots.reserveCapacity(capacity)
        func slot(_ id: String) -> Int {
            if let s = slots[id] { return s }
            slots[id] = accs.count
            accs.append(Acc(id: id))
            return accs.count - 1
        }

        if mode != .semantic {
            // A file name matched only loosely (initials, fuzzy: below `minFileNameScore`) is noise,
            // not a match: it is left out, as if it had not matched, rather than scored.
            var r = 0
            for hit in lexical.prefix(max(0, config.lexicalCandidates))
            where kind(hit.itemID) != .file || hit.score >= config.minFileNameScore {
                r += 1
                let s = slot(hit.itemID)
                accs[s].lexRank = r
                accs[s].lexScore = hit.score
                accs[s].lexTier = hit.tier
            }
        }
        let semantic = mode == .lexical ? [] : (inputSemantic ?? [])
        for (i, hit) in semantic.enumerated() {
            let inCandidates = i < config.semanticCandidates
            // Semantic evidence counts when it stands out among all items, or backs a name match.
            // The 10th-closest item to "모자 쓴 여자" is as unrelated as the 500th, and its rank must
            // not lift a stray name match ("다크 모드 전환", lexical 0.018) above the pictures of a
            // woman in a cap; but "시스템 설정" sits among hundreds of similar settings, so its
            // standard score stays low (1.7) while its rank still tells it from them.
            let standsOut = mode == .semantic || hit.z.map { $0 >= config.minSemanticZ } ?? true
            if let s = slots[hit.itemID] {
                accs[s].cosine = hit.cosine
                accs[s].semanticZ = hit.z
                if inCandidates, standsOut || (accs[s].lexScore ?? 0) >= config.minLexicalForSemanticRank {
                    accs[s].semRank = i + 1
                }
            } else if inCandidates, standsOut, mode == .semantic || hit.cosine >= config.minSemanticCosine {
                let s = slot(hit.itemID)
                accs[s].semRank = i + 1
                accs[s].cosine = hit.cosine
                accs[s].semanticZ = hit.z
            }
        }
        if mode == .hybrid {
            for (i, hit) in fileSemantic.prefix(max(0, config.fileCandidates)).enumerated() {
                let s = slot(hit.itemID)
                accs[s].fileRank = i + 1
                accs[s].fileMargin = max(0, (hit.score ?? config.minFileScore) - config.minFileScore)
                accs[s].filePage = hit.page
                if accs[s].cosine == nil { accs[s].cosine = hit.cosine }
            }
            for (i, hit) in fileKeyword.prefix(max(0, config.fileKeywordCandidates)).enumerated() {
                let s = slot(hit.itemID)
                accs[s].keywordRank = i + 1
                accs[s].keywordCoverage = hit.coverage
                accs[s].keywordPage = hit.page
            }
        }
        if mode != .semantic, config.useUsageSignals {
            for (id, m) in memory where m > 0 && kind(id) != nil {
                accs[slot(id)].memory = m
            }
            for s in accs.indices { accs[s].frecency = frecency[accs[s].id] ?? 0 }
        }

        // A stray name match — fuzzy (letters scattered across a long title), weak, and unrelated
        // in meaning — is noise once the embedding has had its say: "회의록" matched "헤드 포인터" at
        // 0.19 with a semantic standard score of −0.4, while typos that mean the item ("게산기",
        // "blutooth") stand at 2.9 and above. Only the fuzzy tier: one exact word of a two-word
        // query also scores below 0.25 ("orca 워크트리" → Orca, 0.19) and is a real match. Initials
        // queries keep their matches (their meaning is not in the letters), and so does anything
        // used before.
        let vetsWeakNames = mode == .hybrid && inputSemantic != nil && !Hangul.isChoseongQuery(analysis.normalized)
        func isStray(_ a: Acc) -> Bool {
            guard vetsWeakNames, a.fileRank == nil, a.keywordRank == nil, a.memory == 0,
                  a.frecency == 0, a.lexTier == .fuzzy, let lexScore = a.lexScore, lexScore < config.weakLexicalScore,
                  let z = a.semanticZ else { return false }
            return z < config.minSemanticZForWeakLexical
        }

        // Score every candidate with a kind, then keep the best `limit` under the same total order
        // as a full sort (score desc, lexical rank, id).
        var scores = [Double](repeating: 0, count: accs.count)
        var signalBits = [UInt8](repeating: 0, count: accs.count)
        var scored: [Int] = []
        scored.reserveCapacity(accs.count)
        for (s, a) in accs.enumerated() {
            guard let kind = kind(a.id), !isStray(a) else { continue }
            var score = 0.0
            var bits: UInt8 = 0
            if mode == .semantic {
                score = a.cosine ?? 0
                bits = Signals.semantic
            } else {
                if let r = a.lexRank {
                    score += lexicalRRFWeight * rrf(rank: r, k: config.rrfK)
                    score += lexicalScoreWeight * (a.lexScore ?? 0)
                    bits |= Signals.lexical
                }
                if let r = a.semRank {
                    score += semanticRRFWeight * rrf(rank: r, k: config.rrfK)
                    score += cosineWeight * max(0, (a.cosine ?? 0) - config.cosineFloor)
                    score += config.semanticZWeight * max(0, (a.semanticZ ?? 0) - config.minSemanticZ)
                    bits |= Signals.semantic
                }
                if let r = a.fileRank {
                    score += config.fileSemanticRRFWeight * rrf(rank: r, k: config.rrfK)
                    score += config.fileScoreWeight * a.fileMargin
                    bits |= Signals.semantic
                }
                if let r = a.keywordRank {
                    score += config.fileKeywordRRFWeight * rrf(rank: r, k: config.rrfK)
                    score += config.fileKeywordScoreWeight * max(0, (a.keywordCoverage ?? 0) - config.minFileKeywordCoverage)
                    bits |= Signals.lexical
                }
                if a.frecency > 0 { score += a.frecency; bits |= Signals.frecency }
                if a.memory > 0 { score += a.memory; bits |= Signals.memory }
                score += config.kindPrior[kind] ?? 0
                score += config.intentWeight * (analysis.intents[kind] ?? 0)
            }
            scores[s] = score
            signalBits[s] = bits
            scored.append(s)
        }
        let before = { (x: Int, y: Int) -> Bool in
            if scores[x] != scores[y] { return scores[x] > scores[y] }
            let lx = accs[x].lexRank ?? .max, ly = accs[y].lexRank ?? .max
            if lx != ly { return lx < ly }
            return accs[x].id < accs[y].id
        }
        let best: [Int]
        if limit >= scored.count {
            best = scored.sorted(by: before)
        } else {
            var heap = TopK<Int>(capacity: max(0, limit), before: before)
            for s in scored { heap.offer(s) }
            best = heap.sortedDescending()
        }
        return best.map { s in
            let a = accs[s]
            return Ranked(itemID: a.id, score: scores[s], signals: Signals.sets[Int(signalBits[s])],
                          breakdown: ScoreBreakdown(lexicalRank: a.lexRank, lexicalScore: a.lexScore, semanticRank: a.semRank ?? a.fileRank,
                                                    cosine: a.cosine, keywordRank: a.keywordRank, keywordCoverage: a.keywordCoverage,
                                                    frecencyBoost: a.frecency + a.memory, final: scores[s],
                                                    page: a.keywordPage ?? a.filePage, semanticZ: a.semanticZ))
        }
    }

    /// Signal sets as bits, mapped to one shared `Set` per combination (no set allocated per result).
    private enum Signals {
        static let lexical: UInt8 = 1, semantic: UInt8 = 2, frecency: UInt8 = 4, memory: UInt8 = 8
        static let sets: [Set<MatchSignal>] = (0..<16).map { bits in
            Set(zip([lexical, semantic, frecency, memory], [MatchSignal.lexical, .semantic, .frecency, .memory])
                .compactMap { bits & Int($0.0) != 0 ? $0.1 : nil })
        }
    }
}
