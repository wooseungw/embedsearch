import Accelerate
import Foundation

/// File chunk vectors as stored and held in memory: one signed byte per value plus a Float32 scale,
/// `4 + dimensions` bytes — half of float16. The codes are the vector scaled so its largest
/// magnitude is 127 and rounded; the scale is 1 / ‖codes‖, so `codes × scale` is exactly unit
/// length and a dot product with it is still a cosine (`minFileScore`, the hubness and the image
/// statistics keep their meaning).
///
/// Measured 2026-11-30 on the live index (15,424 chunks, 768 dimensions) with the file, content,
/// deep and image query sets: every file-list MRR equal to float16 at three decimals.
public enum Int8Vector {
    public static func byteCount(dimensions: Int) -> Int { MemoryLayout<Float>.size + dimensions }

    /// Codes of `v` into `codes` (`v.count` of them); returns the scale.
    @discardableResult
    static func encode(_ v: UnsafeBufferPointer<Float>, into codes: UnsafeMutablePointer<Int8>) -> Float {
        let n = v.count
        guard n > 0, let base = v.baseAddress else { return 0 }
        var maxMagnitude: Float = 0
        vDSP_maxmgv(base, 1, &maxMagnitude, vDSP_Length(n))
        let factorValue = 127 / maxMagnitude
        guard maxMagnitude > 0, maxMagnitude.isFinite, factorValue.isFinite else {
            codes.update(repeating: 0, count: n)
            return 0
        }
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: n) { scaled in
            var factor = factorValue
            vDSP_vsmul(base, 1, &factor, scaled.baseAddress!, 1, vDSP_Length(n))
            vDSP_vfixr8(scaled.baseAddress!, 1, codes, 1, vDSP_Length(n))
            // ‖codes‖ from the rounded values.
            vDSP_vflt8(codes, 1, scaled.baseAddress!, 1, vDSP_Length(n))
            var squares: Float = 0
            vDSP_svesq(scaled.baseAddress!, 1, &squares, vDSP_Length(n))
            return squares > 0 ? 1 / squares.squareRoot() : 0
        }
    }

    /// The stored bytes: the scale (little endian), then the codes.
    public static func data(_ v: [Float]) -> Data {
        var out = Data(count: byteCount(dimensions: v.count))
        out.withUnsafeMutableBytes { raw in
            v.withUnsafeBufferPointer { src in
                let codes = raw.baseAddress!.advanced(by: MemoryLayout<Float>.size).assumingMemoryBound(to: Int8.self)
                let scale = encode(src, into: codes)
                raw.storeBytes(of: scale.bitPattern.littleEndian, toByteOffset: 0, as: UInt32.self)
            }
        }
        return out
    }

    /// The scale stored at the start of `bytes`.
    static func scale(of bytes: UnsafeRawBufferPointer) -> Float {
        Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self)))
    }

    public static func floats(_ data: Data) -> [Float] {
        let n = max(0, data.count - MemoryLayout<Float>.size)
        return data.withUnsafeBytes { raw in
            [Float](unsafeUninitializedCapacity: n) { buf, count in
                if n > 0 {
                    let codes = raw.baseAddress!.advanced(by: MemoryLayout<Float>.size).assumingMemoryBound(to: Int8.self)
                    vDSP_vflt8(codes, 1, buf.baseAddress!, 1, vDSP_Length(n))
                    var scale = Self.scale(of: raw)
                    vDSP_vsmul(buf.baseAddress!, 1, &scale, buf.baseAddress!, 1, vDSP_Length(n))
                }
                count = n
            }
        }
    }

    /// `v` as it reads back from the store.
    public static func storedPrecision(_ v: [Float]) -> [Float] { floats(data(v)) }
}
