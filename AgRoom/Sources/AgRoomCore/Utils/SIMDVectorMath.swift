import Accelerate

enum SIMDVectorMath {
    static func normalize(_ vector: [Float], minimumNorm: Double = 0) -> [Float]? {
        guard !vector.isEmpty, vector.allSatisfy(\.isFinite) else { return nil }
        // Scaling first avoids overflow for finite values close to Float.greatestFiniteMagnitude.
        var scale = vDSP.maximumMagnitude(vector)
        guard scale > 0 else { return nil }
        var scaled = [Float](repeating: 0, count: vector.count)
        vDSP_vsdiv(vector, 1, &scale, &scaled, 1, vDSP_Length(vector.count))
        let norm = vDSP.sumOfSquares(scaled).squareRoot()
        guard norm.isFinite, Double(scale) * Double(norm) > minimumNorm else { return nil }
        return vDSP.divide(scaled, norm)
    }

    static func dot(_ lhs: [Float], _ rhs: [Float]) -> Float? {
        rhs.withUnsafeBufferPointer { dot(lhs, $0) }
    }

    static func dot(_ lhs: [Float], _ rhs: UnsafeBufferPointer<Float>) -> Float? {
        guard !lhs.isEmpty, lhs.count == rhs.count, let base = rhs.baseAddress else { return nil }
        // Every element contributes, so NaN or infinity makes the result non-finite.
        var result: Float = 0
        vDSP_dotpr(lhs, 1, base, 1, &result, vDSP_Length(lhs.count))
        return result.isFinite ? result : nil
    }

    static func cosine(_ lhs: [Float], _ rhs: [Float]) -> Float? {
        guard lhs.count == rhs.count, let x = normalize(lhs), let y = normalize(rhs) else { return nil }
        return dot(x, y)
    }

    @discardableResult
    static func accumulateWeighted(_ vector: [Float], weight: Float = 1, into sum: inout [Float]) -> Bool {
        guard !vector.isEmpty, vector.count == sum.count, weight.isFinite else { return false }
        let next = vDSP.add(multiplication: (vector, weight), sum)
        guard next.allSatisfy(\.isFinite) else { return false }
        sum = next
        return true
    }
}
