import EmbedCore
import Foundation
import Testing
@testable import SearchCore

@Suite("Int8 chunk vectors")
struct Int8VectorTests {
    @Test func readsBackAsAUnitVectorCloseToTheOriginal() {
        var generator = SystemRandomNumberGenerator()
        for d in [4, 128, 768] {
            let v = VectorMath.normalized((0..<d).map { _ in Float.random(in: -1...1, using: &generator) })
            let data = Int8Vector.data(v)
            #expect(data.count == 4 + d)
            let back = Int8Vector.floats(data)
            #expect(back.count == d)
            #expect(abs(VectorMath.dot(back, back) - 1) < 1e-5)
            #expect(VectorMath.dot(back, v) > (d == 4 ? 0.999 : 0.9998))
            // Encoding what was read back changes nothing.
            #expect(Int8Vector.storedPrecision(back) == back)
        }
        #expect(Int8Vector.floats(Int8Vector.data([0, 0, 0])) == [0, 0, 0])
    }

    @Test func theIndexScoresLikeTheStoredVectors() {
        let d = 16
        let a = VectorMath.normalized((0..<d).map { Float($0 % 5) - 2 })
        let q = VectorMath.normalized((0..<d).map { Float(($0 * 3) % 7) - 3 })
        var fromVector = ChunkIndex(dimensions: d)
        fromVector.append(itemID: "a", kind: .text, hub: 0, vector: a)
        var fromBytes = ChunkIndex(dimensions: d)
        Int8Vector.data(a).withUnsafeBytes { fromBytes.append(itemID: "a", kind: .text, hub: 0, int8: $0) }
        let expected = VectorMath.dot(Int8Vector.storedPrecision(a), q)
        #expect(abs((fromVector.search(q, k: 1, hubWeight: 0).first?.cosine ?? 0) - expected) < 1e-6)
        #expect(fromBytes.search(q, k: 1, hubWeight: 0) == fromVector.search(q, k: 1, hubWeight: 0))
    }

    @Test func subnormalVectorsAndNaNScoresDoNotOverflowOrCrash() {
        // Tiny subnormal vector where 127 / maxMagnitude overflows Float to +infinity.
        let sub = Float.leastNormalMagnitude * 0.5
        let tiny: [Float] = [sub, 0, -sub, 0]
        let back = Int8Vector.floats(Int8Vector.data(tiny))
        #expect(back == [0, 0, 0, 0])

        // NaN query or hubness must not crash ChunkIndex.search (`bestRow == -1`) or VectorIndex.topK.
        var index = ChunkIndex(dimensions: 4)
        index.append(itemID: "bad", kind: .text, hub: .nan, vector: [1, 0, 0, 0])
        index.append(itemID: "good", kind: .text, hub: 0, vector: [1, 0, 0, 0])
        let hits = index.search([1, 0, 0, 0], k: 2, hubWeight: 1)
        #expect(hits.map(\.itemID) == ["good"])
        #expect(index.search([.nan, 0, 0, 0], k: 2, hubWeight: 0).isEmpty)

        let top = VectorIndex.topK([.nan, 0.2, .nan, 0.9, 0.5], k: 3)
        #expect(top.prefix(3).map { $0 } == [3, 4, 1])
    }
}
