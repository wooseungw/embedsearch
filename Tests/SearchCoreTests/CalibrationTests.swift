import Foundation
import Testing
@testable import SearchCore

/// Semantic evidence is judged by how far it stands out among the query's scores (standard score),
/// not by a fixed cosine: EmbeddingGemma 2 puts any two texts at cosine ~0.55–0.8.
@Suite("Score calibration")
struct CalibrationTests {
    private let kinds: [String: ItemKind] = ["a": .application, "b": .systemSetting, "c": .command]

    @Test func aSemanticOnlyItemMustStandOut() {
        let input = HybridRanker.Input(analysis: QueryAnalyzer.analyze("회의록"), lexical: [], semantic: [
            .init(itemID: "a", cosine: 0.67, z: 3.2), .init(itemID: "b", cosine: 0.66, z: 3.0)
        ], kinds: kinds)
        #expect(HybridRanker.rank(input, mode: .hybrid, config: .default, limit: 5).isEmpty)

        let strong = HybridRanker.Input(analysis: QueryAnalyzer.analyze("블루투스"), lexical: [], semantic: [
            .init(itemID: "b", cosine: 0.78, z: 5.5), .init(itemID: "a", cosine: 0.70, z: 3.0)
        ], kinds: kinds)
        let ranked = HybridRanker.rank(strong, mode: .hybrid, config: .default, limit: 5)
        #expect(ranked.map(\.itemID) == ["b"])
        #expect(ranked.first?.breakdown.semanticZ == 5.5)
    }

    @Test func hitsWithoutAStandardScoreKeepTheCosineRule() {
        let input = HybridRanker.Input(analysis: QueryAnalyzer.analyze("calc"), lexical: [], semantic: [
            .init(itemID: "a", cosine: 0.5), .init(itemID: "b", cosine: 0.2)
        ], kinds: kinds)
        #expect(HybridRanker.rank(input, mode: .hybrid, config: .default, limit: 5).map(\.itemID) == ["a"])
    }

    @Test func aStrongerSemanticMatchScoresHigher() {
        var config = RankingConfig.default
        config.semanticZWeight = 0.006
        func score(_ z: Double) -> Double {
            let input = HybridRanker.Input(analysis: QueryAnalyzer.analyze("와이파이"), lexical: [], semantic: [
                .init(itemID: "a", cosine: 0.77, z: z)
            ], kinds: kinds)
            return HybridRanker.rank(input, mode: .hybrid, config: config, limit: 1).first?.score ?? 0
        }
        #expect(abs(score(6.5) - score(4.5) - 2 * 0.006) < 1e-9)
    }

    @Test func aStrayNameMatchWithNoMeaningInCommonIsLeftOut() {
        // "회의록" matched "헤드 포인터" by scattered letters (0.19) at a standard score of −0.4.
        let input = HybridRanker.Input(analysis: QueryAnalyzer.analyze("회의록"), lexical: [
            LexicalHit(itemID: "b", score: 0.19, tier: .fuzzy),
            LexicalHit(itemID: "c", score: 0.29, tier: .fuzzy)
        ], semantic: [
            .init(itemID: "b", cosine: 0.59, z: -0.4), .init(itemID: "c", cosine: 0.59, z: -0.4)
        ], kinds: kinds)
        #expect(HybridRanker.rank(input, mode: .hybrid, config: .default, limit: 5).map(\.itemID) == ["c"])
        // Lexical-only search shows what the letters match.
        #expect(HybridRanker.rank(input, mode: .lexical, config: .default, limit: 5).count == 2)
    }

    @Test func anExactWordOfATwoWordQueryIsNotStray() {
        // "orca 워크트리": only "orca" names the app, exactly, so the score is low (0.19) though
        // the match is real; the model may not know the name (low z).
        let input = HybridRanker.Input(analysis: QueryAnalyzer.analyze("orca 워크트리"), lexical: [
            LexicalHit(itemID: "a", score: 0.19, tier: .exact)
        ], semantic: [.init(itemID: "a", cosine: 0.6, z: 0.5)], kinds: kinds)
        #expect(HybridRanker.rank(input, mode: .hybrid, config: .default, limit: 5).map(\.itemID) == ["a"])
    }

    @Test func aTypoThatMeansTheItemStays() {
        let input = HybridRanker.Input(analysis: QueryAnalyzer.analyze("게산기"), lexical: [
            LexicalHit(itemID: "a", score: 0.2, tier: .fuzzy)
        ], semantic: [.init(itemID: "a", cosine: 0.69, z: 2.9)], kinds: kinds)
        #expect(HybridRanker.rank(input, mode: .hybrid, config: .default, limit: 5).map(\.itemID) == ["a"])
    }

    @Test func initialsKeepTheirWeakMatches() {
        let input = HybridRanker.Input(analysis: QueryAnalyzer.analyze("ㄱㅅㄱ"), lexical: [
            LexicalHit(itemID: "a", score: 0.2, tier: .initials)
        ], semantic: [.init(itemID: "a", cosine: 0.63, z: 0.3)], kinds: kinds)
        #expect(HybridRanker.rank(input, mode: .hybrid, config: .default, limit: 5).map(\.itemID) == ["a"])
    }

    @Test func aStrayNameMatchGetsNoSemanticRank() {
        // The 10th-closest item to "모자 쓴 여자" is as unrelated as the 500th: its rank does not
        // add to a name match of 0.018.
        let input = HybridRanker.Input(analysis: QueryAnalyzer.analyze("모자 쓴 여자"), lexical: [
            LexicalHit(itemID: "c", score: 0.018, tier: .fuzzy)
        ], semantic: [.init(itemID: "c", cosine: 0.61, z: 2.0)], kinds: kinds)
        let ranked = HybridRanker.rank(input, mode: .hybrid, config: .default, limit: 5)
        #expect(ranked.first?.breakdown.semanticRank == nil)
    }

    @Test func aSettingWhoseMeaningStandsOutKeepsItsPlaceAmongFiles() {
        let analysis = QueryAnalyzer.analyze("블루투스")
        func result(_ id: String, _ kind: ItemKind, z: Double?) -> SearchResult {
            SearchResult(item: SearchItem(id: id, kind: kind, title: id, subtitle: nil, keywords: [],
                                          embeddingTitle: nil, embeddingText: id, action: .builtinCommand(id: "noop"),
                                          icon: .systemSymbol("gear")),
                         score: 0, signals: [.semantic], breakdown: ScoreBreakdown(semanticZ: z))
        }
        let arranged = ResultSections.arrange([
            result("file:/a.pdf", .file, z: nil), result("bluetooth", .systemSetting, z: 5.5),
            result("sharing", .systemSetting, z: 4.6)
        ], analysis: analysis, config: .default)
        #expect(arranged.map(\.item.id) == ["file:/a.pdf", "bluetooth", "sharing"])
        #expect(arranged.map(\.section) == [.main, .main, .settings])
    }

    @Test func anImageThatStandsOutAmongTheImagesIsLifted() {
        // 60 images; one (the answer) stands out among them, yet its plain score stays under the
        // minimum because every image scores low against text.
        var index = ChunkIndex(dimensions: 2)
        let angle: (Float) -> [Float] = { [cos($0), sin($0)] }
        for i in 0..<60 {
            index.append(itemID: "img\(i)", kind: .image, hub: 0, vector: angle(1.45 + Float(i % 7) * 0.002))
        }
        index.append(itemID: "answer", kind: .image, hub: 0, vector: angle(1.40))
        index.append(itemID: "doc", kind: .text, hub: 0, vector: angle(1.47))
        let query: [Float] = [1, 0]
        let floor: Float = 0.2
        let calibration = ChunkIndex.ImageCalibration(minZ: 5, floor: floor, slope: 0.01, minRows: 50)
        let plain = index.search(query, k: 3, hubWeight: 0)
        #expect(plain.first?.itemID == "answer")
        #expect(plain.first.map { $0.score < floor } == true)
        let lifted = index.search(query, k: 3, hubWeight: 0, images: calibration)
        #expect(lifted.first?.itemID == "answer")
        #expect(lifted.first.map { $0.score >= floor } == true)
        // The text chunk and the ordinary images are untouched.
        #expect(lifted.first { $0.itemID == "doc" }?.score == plain.first { $0.itemID == "doc" }?.score)

        // Too few images for statistics: no lift.
        var few = ChunkIndex(dimensions: 2)
        for i in 0..<5 { few.append(itemID: "img\(i)", kind: .image, hub: 0, vector: angle(1.45 + Float(i) * 0.002)) }
        few.append(itemID: "answer", kind: .image, hub: 0, vector: angle(1.40))
        #expect(few.search(query, k: 1, hubWeight: 0, images: calibration).first.map { $0.score < floor } == true)
    }
}
