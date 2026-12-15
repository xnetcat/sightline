import Foundation
import simd

// MARK: - Small dense linear algebra (row-major, n ≲ 20)

public enum SmallLinearAlgebra {
    /// Solves `A x = b` for every right-hand side in `rhs`, where `A` (n×n, row-major) is symmetric positive
    /// definite, by Cholesky factorisation. Returns nil when `A` is not positive definite.
    public static func choleskySolve(_ a: [Double], n: Int, rhs: [[Double]]) -> [[Double]]? {
        precondition(a.count == n * n)
        var l = [Double](repeating: 0, count: n * n)
        for i in 0..<n {
            for j in 0...i {
                var s = a[i * n + j]
                for k in 0..<j { s -= l[i * n + k] * l[j * n + k] }
                if i == j {
                    guard s > 1e-300, s.isFinite else { return nil }
                    l[i * n + i] = s.squareRoot()
                } else {
                    l[i * n + j] = s / l[j * n + j]
                }
            }
        }
        return rhs.map { b in
            var y = b
            for i in 0..<n {
                var s = y[i]
                for k in 0..<i { s -= l[i * n + k] * y[k] }
                y[i] = s / l[i * n + i]
            }
            for i in stride(from: n - 1, through: 0, by: -1) {
                var s = y[i]
                for k in (i + 1)..<n { s -= l[k * n + i] * y[k] }
                y[i] = s / l[i * n + i]
            }
            return y
        }
    }

    /// Ridge solve: `(A + diag(penalty)) x = b`.
    public static func ridgeSolve(_ a: [Double], n: Int, penalty: [Double], rhs: [[Double]]) -> [[Double]]? {
        var m = a
        for i in 0..<n { m[i * n + i] += penalty[i] }
        return choleskySolve(m, n: n, rhs: rhs)
    }

    /// Eigen-decomposition of a symmetric n×n matrix (row-major) by cyclic Jacobi rotations.
    /// Returns eigenvalues in descending order and the matching unit eigenvectors.
    public static func symmetricEigen(_ a: [Double], n: Int) -> (values: [Double], vectors: [[Double]]) {
        var m = a
        var v = [Double](repeating: 0, count: n * n)
        for i in 0..<n { v[i * n + i] = 1 }
        let scale = max(a.map { abs($0) }.max() ?? 0, 1e-300)
        for _ in 0..<60 {
            var off = 0.0
            for p in 0..<n { for q in (p + 1)..<n { off += m[p * n + q] * m[p * n + q] } }
            if off <= 1e-26 * scale * scale { break }
            for p in 0..<(n - 1) {
                for q in (p + 1)..<n {
                    let apq = m[p * n + q]
                    if abs(apq) < 1e-300 { continue }
                    let theta = (m[q * n + q] - m[p * n + p]) / (2 * apq)
                    let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
                    let c = 1 / (t * t + 1).squareRoot(), s = t * c
                    for k in 0..<n {
                        let mkp = m[k * n + p], mkq = m[k * n + q]
                        m[k * n + p] = c * mkp - s * mkq
                        m[k * n + q] = s * mkp + c * mkq
                    }
                    for k in 0..<n {
                        let mpk = m[p * n + k], mqk = m[q * n + k]
                        m[p * n + k] = c * mpk - s * mqk
                        m[q * n + k] = s * mpk + c * mqk
                    }
                    for k in 0..<n {
                        let vkp = v[k * n + p], vkq = v[k * n + q]
                        v[k * n + p] = c * vkp - s * vkq
                        v[k * n + q] = s * vkp + c * vkq
                    }
                }
            }
        }
        let order = (0..<n).sorted { m[$0 * n + $0] > m[$1 * n + $1] }
        return (order.map { m[$0 * n + $0] }, order.map { j in (0..<n).map { v[$0 * n + j] } })
    }
}

// MARK: - Robust statistics

public enum RobustStats {
    public static func median(_ x: [Double]) -> Double {
        guard !x.isEmpty else { return .nan }
        let s = x.sorted()
        let m = s.count / 2
        return s.count % 2 == 1 ? s[m] : 0.5 * (s[m - 1] + s[m])
    }

    /// Median absolute deviation, unscaled.
    public static func mad(_ x: [Double], center: Double? = nil) -> Double {
        let c = center ?? median(x)
        return median(x.map { abs($0 - c) })
    }

    /// MAD scaled to estimate the standard deviation of a normal distribution.
    public static func robustSigma(_ x: [Double]) -> Double { 1.4826 * mad(x) }

    public static func quantile(_ x: [Double], _ q: Double) -> Double {
        guard !x.isEmpty else { return .nan }
        let s = x.sorted()
        let pos = max(0, min(1, q)) * Double(s.count - 1)
        let i = Int(pos.rounded(.down)), f = pos - Double(i)
        return i + 1 < s.count ? s[i] * (1 - f) + s[i + 1] * f : s[i]
    }

    public static func mean(_ x: [Double]) -> Double { x.isEmpty ? .nan : x.reduce(0, +) / Double(x.count) }

    public static func rms(_ x: [Double]) -> Double { x.isEmpty ? .nan : (x.reduce(0) { $0 + $1 * $1 } / Double(x.count)).squareRoot() }

    /// Pearson correlation of two equally long series; 0 when either is constant.
    public static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let n = min(a.count, b.count)
        guard n > 2 else { return 0 }
        let ma = mean(Array(a.prefix(n))), mb = mean(Array(b.prefix(n)))
        var sab = 0.0, saa = 0.0, sbb = 0.0
        for i in 0..<n {
            let da = a[i] - ma, db = b[i] - mb
            sab += da * db; saa += da * da; sbb += db * db
        }
        guard saa > 0, sbb > 0 else { return 0 }
        return sab / (saa * sbb).squareRoot()
    }
}

// MARK: - Angles and quaternions

@inline(__always) public func degrees(_ radians: Double) -> Double { radians * 180 / .pi }
@inline(__always) public func radians(_ degrees: Double) -> Double { degrees * .pi / 180 }

extension simd_quatd {
    public static let identity = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)

    /// Rotation by |v| radians about v.
    public init(rotationVector v: Vec3) {
        let angle = simd_length(v)
        if angle < 1e-12 {
            self = simd_normalize(simd_quatd(ix: v.x / 2, iy: v.y / 2, iz: v.z / 2, r: 1))
        } else {
            self = simd_quatd(angle: angle, axis: v / angle)
        }
    }

    /// Axis·angle of the shortest equivalent rotation (logarithm map).
    public var rotationVector: Vec3 {
        var q = simd_normalize(self)
        if q.real < 0 { q = simd_quatd(vector: -q.vector) }
        let s = simd_length(q.imag)
        if s < 1e-12 { return 2 * q.imag }
        return q.imag / s * (2 * atan2(s, q.real))
    }

    /// Angle in radians of the rotation taking `self` to `other`.
    public func angle(to other: simd_quatd) -> Double {
        let d = abs(simd_dot(simd_normalize(self), simd_normalize(other)))
        return 2 * acos(min(1, d))
    }

    /// `other` flipped onto the same hemisphere as `self` (q and -q are the same rotation).
    public func sameHemisphere(_ other: simd_quatd) -> simd_quatd {
        simd_dot(self, other) < 0 ? simd_quatd(vector: -other.vector) : other
    }

    /// Shortest-path spherical interpolation.
    public func slerpShortest(to other: simd_quatd, _ t: Double) -> simd_quatd {
        simd_normalize(simd_slerp(self, sameHemisphere(other), t))
    }
}
