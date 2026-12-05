import Accelerate
import Foundation

/// File content vectors, several per item (PDF text chunks, recognized text, the image itself).
/// Rows stay as stored, one byte per value plus a scale per row (`Int8Vector`: a quarter of
/// float32), and are widened a block at a time per query.
///
/// An item's score is its best chunk's cosine minus `hubWeight` × that chunk's hubness: its mean
/// cosine to a fixed set of generic queries (`SearchEngine.hubProbes`). Without it, long documents
/// and text in the query's language come close to every query, and images, whose cosines to text
/// run lower, never surface.
public struct ChunkIndex: Sendable {
    public struct Hit: Sendable, Equatable {
        public let itemID: String
        /// The best chunk's cosine minus its weighted hubness.
        public let score: Float
        /// That chunk's cosine.
        public let cosine: Float
        public let kind: ChunkKind
        /// The PDF page that chunk starts on.
        public let page: Int?
    }

    public let dimensions: Int
    /// Row-major codes, `rowCount × dimensions`, and each row's scale (`Int8Vector`).
    private var codes: [Int8] = []
    private var scales: [Float] = []
    private var rowSlot: [Int32] = []
    private var rowKind: [UInt8] = []
    private var rowHub: [Float] = []
    /// 0: no page.
    private var rowPage: [Int32] = []
    private var slotIDs: [String] = []
    private var slotOf: [String: Int32] = [:]
    private var slotRows: [Int32] = []

    /// Rows widened per block when scoring.
    static let block = 1024

    public init(dimensions: Int) {
        precondition(dimensions > 0)
        self.dimensions = dimensions
    }

    public var rowCount: Int { rowSlot.count }
    public var itemCount: Int { slotIDs.count }
    public func chunkCount(of itemID: String) -> Int { slotOf[itemID].map { Int(slotRows[Int($0)]) } ?? 0 }

    /// Appends a chunk of `itemID` as stored (`Int8Vector.data`: a scale, then `dimensions` codes).
    public mutating func append(itemID: String, kind: ChunkKind, hub: Float, page: Int? = nil,
                                int8 bytes: UnsafeRawBufferPointer) {
        precondition(bytes.count >= Int8Vector.byteCount(dimensions: dimensions), "chunk has fewer than \(dimensions) values")
        let slot = slot(for: itemID)
        scales.append(Int8Vector.scale(of: bytes))
        let start = MemoryLayout<Float>.size
        codes.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[start..<(start + dimensions)]).bindMemory(to: Int8.self))
        appendRow(slot: slot, kind: kind, hub: hub, page: page)
    }

    /// Appends a chunk of `itemID`, encoded like the store does (`Int8Vector`).
    public mutating func append(itemID: String, kind: ChunkKind, hub: Float, page: Int? = nil, vector: [Float]) {
        precondition(vector.count == dimensions, "dimension mismatch \(vector.count) vs \(dimensions)")
        let slot = slot(for: itemID)
        let start = codes.count
        codes.append(contentsOf: repeatElement(0, count: dimensions))
        let scale = codes.withUnsafeMutableBufferPointer { c in
            vector.withUnsafeBufferPointer { Int8Vector.encode($0, into: c.baseAddress! + start) }
        }
        scales.append(scale)
        appendRow(slot: slot, kind: kind, hub: hub, page: page)
    }

    private mutating func appendRow(slot: Int32, kind: ChunkKind, hub: Float, page: Int?) {
        rowSlot.append(slot)
        rowKind.append(kind.rawValue)
        rowHub.append(hub)
        rowPage.append(Int32(clamping: page ?? 0))
        slotRows[Int(slot)] += 1
    }

    /// Makes room for `rows` more chunks before a bulk load. Growing one append at a time doubles
    /// the arrays, which left 40 MiB reserved for 16 MB of vectors (measured).
    public mutating func reserveCapacity(forAdditionalRows rows: Int) {
        guard rows > 0 else { return }
        let total = rowSlot.count + rows
        codes.reserveCapacity(total * dimensions)
        scales.reserveCapacity(total)
        rowSlot.reserveCapacity(total)
        rowKind.reserveCapacity(total)
        rowHub.reserveCapacity(total)
        rowPage.reserveCapacity(total)
    }

    /// Gives back the room that growth and removals left, once it is over an eighth of the rows
    /// and 64 KB (malloc's size classes round small arrays up anyway).
    public mutating func shrinkToFit() {
        let spare = codes.capacity - codes.count
        guard spare > codes.count / 8, spare >= 64 * 1024 else { return }
        codes = Self.exactCopy(codes)
        scales = Self.exactCopy(scales)
        rowSlot = Self.exactCopy(rowSlot)
        rowKind = Self.exactCopy(rowKind)
        rowHub = Self.exactCopy(rowHub)
        rowPage = Self.exactCopy(rowPage)
    }

    private static func exactCopy<T>(_ array: [T]) -> [T] {
        var copy: [T] = []
        copy.reserveCapacity(array.count)
        copy.append(contentsOf: array)
        return copy
    }

    /// Bytes reserved for the vectors (tests).
    var vectorCapacityBytes: Int { codes.capacity * MemoryLayout<Int8>.size }

    private mutating func slot(for itemID: String) -> Int32 {
        if let s = slotOf[itemID] { return s }
        let s = Int32(slotIDs.count)
        slotOf[itemID] = s
        slotIDs.append(itemID)
        slotRows.append(0)
        return s
    }

    /// Removes every chunk of the items for which `shouldRemove` is true, keeping row order.
    public mutating func removeAll(where shouldRemove: (String) -> Bool) {
        let drop = slotIDs.map(shouldRemove)
        guard drop.contains(true) else { return }
        var newSlot = [Int32](repeating: -1, count: slotIDs.count)
        var ids: [String] = []
        var rows: [Int32] = []
        for s in slotIDs.indices where !drop[s] {
            newSlot[s] = Int32(ids.count)
            ids.append(slotIDs[s])
            rows.append(slotRows[s])
        }
        let d = dimensions
        var kept = 0
        codes.withUnsafeMutableBufferPointer { h in
            for r in rowSlot.indices {
                let s = newSlot[Int(rowSlot[r])]
                guard s >= 0 else { continue }
                if kept != r {
                    (h.baseAddress! + kept * d).update(from: h.baseAddress! + r * d, count: d)
                    scales[kept] = scales[r]
                    rowKind[kept] = rowKind[r]
                    rowHub[kept] = rowHub[r]
                    rowPage[kept] = rowPage[r]
                }
                rowSlot[kept] = s
                kept += 1
            }
        }
        codes.removeLast(codes.count - kept * d)
        scales.removeLast(scales.count - kept)
        rowSlot.removeLast(rowSlot.count - kept)
        rowKind.removeLast(rowKind.count - kept)
        rowHub.removeLast(rowHub.count - kept)
        rowPage.removeLast(rowPage.count - kept)
        slotIDs = ids
        slotRows = rows
        slotOf = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, Int32($0)) })
    }

    /// Lifts images that stand out among the images (see `RankingConfig.minImageZ`): an image row
    /// whose score is at least `minZ` standard deviations above the image rows' mean scores
    /// `floor + slope × (z − minZ)` when that is more. Off with fewer than `minRows` image rows.
    public struct ImageCalibration: Sendable {
        public var minZ: Float
        public var floor: Float
        public var slope: Float
        public var minRows: Int
        public init(minZ: Float, floor: Float, slope: Float, minRows: Int) {
            self.minZ = minZ
            self.floor = floor
            self.slope = slope
            self.minRows = minRows
        }
    }

    /// The `k` best items, best first (ties: the item added first).
    public func search(_ query: [Float], k: Int, hubWeight: Float, images: ImageCalibration? = nil) -> [Hit] {
        precondition(query.count == dimensions, "dimension mismatch \(query.count) vs \(dimensions)")
        guard k > 0, !rowSlot.isEmpty else { return [] }
        var best = [Float](repeating: -.infinity, count: slotIDs.count)
        var bestRow = [Int32](repeating: -1, count: slotIDs.count)
        var cosines = [Float](repeating: 0, count: slotIDs.count)
        let d = dimensions, rows = rowSlot.count, block = min(Self.block, rows)
        let image = (ChunkKind.image.rawValue, ChunkKind.pageImage.rawValue)
        // Every row's cosine first (4 bytes a row), then the images' statistics, then the best row per item.
        var all = [Float](repeating: 0, count: rows)
        withUnsafeTemporaryAllocation(of: Float.self, capacity: block * d) { scratch in
            codes.withUnsafeBufferPointer { c in
                scales.withUnsafeBufferPointer { scale in
                    query.withUnsafeBufferPointer { q in
                        all.withUnsafeMutableBufferPointer { out in
                            for start in stride(from: 0, to: rows, by: block) {
                                let n = min(block, rows - start)
                                vDSP_vflt8(c.baseAddress! + start * d, 1, scratch.baseAddress!, 1, vDSP_Length(n * d))
                                vDSP_mmul(scratch.baseAddress!, 1, q.baseAddress!, 1, out.baseAddress! + start, 1,
                                          vDSP_Length(n), 1, vDSP_Length(d))
                                vDSP_vmul(out.baseAddress! + start, 1, scale.baseAddress! + start, 1,
                                          out.baseAddress! + start, 1, vDSP_Length(n))
                            }
                        }
                    }
                }
            }
        }
        var lift: (mean: Float, deviation: Float, calibration: ImageCalibration)?
        if let images {
            var count = 0
            var sum: Double = 0, squares: Double = 0
            for r in 0..<rows where rowKind[r] == image.0 || rowKind[r] == image.1 {
                let s = Double(all[r] - hubWeight * rowHub[r])
                guard s.isFinite else { continue }
                count += 1
                sum += s
                squares += s * s
            }
            if count >= max(2, images.minRows) {
                let mean = sum / Double(count)
                let deviation = (max(0, squares / Double(count) - mean * mean)).squareRoot()
                // Near-identical images (copies) would make any difference look huge.
                if deviation > 1e-3 { lift = (Float(mean), Float(deviation), images) }
            }
        }
        for r in 0..<rows {
            let s = Int(rowSlot[r])
            var adjusted = all[r] - hubWeight * rowHub[r]
            guard adjusted.isFinite else { continue }
            if let lift, rowKind[r] == image.0 || rowKind[r] == image.1 {
                let z = (adjusted - lift.mean) / lift.deviation
                if z >= lift.calibration.minZ {
                    adjusted = max(adjusted, lift.calibration.floor + lift.calibration.slope * (z - lift.calibration.minZ))
                }
            }
            if adjusted > best[s] {
                best[s] = adjusted
                bestRow[s] = Int32(r)
                cosines[s] = all[r]
            }
        }
        return VectorIndex.topK(best, k: k).compactMap { s in
            let row = Int(bestRow[s])
            guard row >= 0 else { return nil }
            return Hit(itemID: slotIDs[s], score: best[s], cosine: cosines[s],
                       kind: ChunkKind(rawValue: rowKind[row]) ?? .text, page: rowPage[row] > 0 ? Int(rowPage[row]) : nil)
        }
    }
}
