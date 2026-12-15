import Foundation
import SightlineTypes
import simd

/// MediaPipe face-mesh indices used by the pipeline (verified geometrically on the fixtures, see tools/HANDOFF.md).
enum MeshIndex {
    // User's RIGHT eye appears on the image left.
    static let rightEyeOuter = 33, rightEyeInner = 133, rightLidUpper = 159, rightLidLower = 145
    static let leftEyeInner = 362, leftEyeOuter = 263, leftLidUpper = 386, leftLidLower = 374
    /// Iris centre, then edge points in the order (+x, −y, −x, +y) around it.
    static let rightIris = 468, leftIris = 473
    /// ptgaze's ETH-XGaze face centre: both eyes' corners and two nose points.
    static let ethFaceCenter = [33, 133, 362, 263, 240, 460]
    /// Rigid points for the head-pose fit: forehead, nose bridge and tip, cheekbones, temples, eye corners.
    /// Excludes mouth, jaw, eyelids and eyebrows.
    static let rigid: [Int] = [
        10, 151, 9, 8, 168, 6, 197, 195, 5, 4, 1,          // midline forehead → nose tip
        109, 338, 67, 297, 103, 332, 54, 284, 21, 251,     // forehead / temples
        127, 356, 162, 389, 234, 454, 93, 323,             // face sides above the jaw
        116, 345, 117, 346, 118, 347, 123, 352, 50, 280,   // cheekbones
        101, 330, 36, 266, 129, 358, 98, 327, 49, 279,     // nose sides / upper cheeks
        33, 133, 362, 263,                                 // eye corners
    ]
}

/// The MediaPipe canonical face (468 vertices) in head-frame millimetres.
struct CanonicalFace {
    let vertices: [SIMD3<Double>]

    init(url: URL) throws {
        struct File: Decodable { let vertices: [[Double]] }
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        guard file.vertices.count == 468, file.vertices.allSatisfy({ $0.count == 3 }) else {
            throw OrtError(description: "canonical_face.json: expected 468 vertices")
        }
        vertices = file.vertices.map { SIMD3($0[0], $0[1], $0[2]) }
    }
}

struct RigidPose {
    /// Head → camera.
    var rotation: simd_double3x3
    /// Camera-frame position (mm) of the canonical model origin, at the canonical face's size.
    var translation: SIMD3<Double>

    func apply(_ p: SIMD3<Double>) -> SIMD3<Double> { rotation * p + translation }
}

enum PoseSolver {
    /// Fits the canonical model to the landmarks: Horn/Umeyama similarity on the weak-perspective mesh
    /// (x, y, z pixels) for the rotation, then Gauss-Newton on the perspective reprojection error.
    static func fit(model: [SIMD3<Double>], landmarks: [SIMD3<Double>], indices: [Int],
                    intrinsics k: CameraIntrinsics, iterations: Int = 6) -> RigidPose {
        let m = indices.map { model[$0] }
        let p = indices.map { landmarks[$0] }
        let n = Double(m.count)
        let mc = m.reduce(.zero, +) / n
        let pc = p.reduce(.zero, +) / n
        var s = simd_double3x3()  // S_ab = Σ m'_a p'_b
        var mVar = 0.0
        for i in m.indices {
            let a = m[i] - mc, b = p[i] - pc
            s += simd_double3x3(columns: (a * b.x, a * b.y, a * b.z))  // (row i, col j) = a_i b_j
            mVar += simd_length_squared(a)
        }
        var rot = hornRotation(s)
        var scale = 0.0
        for i in m.indices { scale += simd_dot(p[i] - pc, rot * (m[i] - mc)) }
        scale /= mVar  // pixels per mm

        // Perspective initialisation: put the rotated model centroid on the ray through the mesh centroid.
        let z0 = (k.fx + k.fy) / 2 / scale
        let centroid = k.ray(SIMD2(pc.x, pc.y)) * z0
        var t = centroid - rot * mc

        let obs = p.map { SIMD2($0.x, $0.y) }
        for _ in 0..<iterations {
            var jtj = [Double](repeating: 0, count: 36)
            var jtr = [Double](repeating: 0, count: 6)
            jtj.withUnsafeMutableBufferPointer { h in
                jtr.withUnsafeMutableBufferPointer { g in
                    for i in m.indices {
                        let rm = rot * m[i]
                        let x = rm + t
                        let iz = 1 / x.z
                        let ru = k.fx * x.x * iz + k.cx - obs[i].x, rv = k.fy * x.y * iz + k.cy - obs[i].y
                        // d(u,v)/dX, and dX/dω = −[rm]× for the left perturbation R ← exp(ω)·R, so row·dX/dω = rm × row.
                        let du = SIMD3(k.fx * iz, 0, -k.fx * x.x * iz * iz)
                        let dv = SIMD3(0, k.fy * iz, -k.fy * x.y * iz * iz)
                        let wu = simd_cross(rm, du), wv = simd_cross(rm, dv)
                        let gu = (wu.x, wu.y, wu.z, du.x, du.y, du.z), gv = (wv.x, wv.y, wv.z, dv.x, dv.y, dv.z)
                        withUnsafeBytes(of: gu) { ub in
                            withUnsafeBytes(of: gv) { vb in
                                let u = ub.bindMemory(to: Double.self), v = vb.bindMemory(to: Double.self)
                                for a in 0..<6 {
                                    g[a] += u[a] * ru + v[a] * rv
                                    for b in a..<6 { h[a * 6 + b] += u[a] * u[b] + v[a] * v[b] }
                                }
                            }
                        }
                    }
                }
            }
            for a in 0..<6 { for b in 0..<a { jtj[a * 6 + b] = jtj[b * 6 + a] } }
            for a in 0..<6 { jtj[a * 6 + a] *= 1 + 1e-6 }
            guard let delta = solve6(jtj, jtr.map { -$0 }) else { break }
            let w = SIMD3(delta[0], delta[1], delta[2])
            rot = rodrigues(w) * rot
            t += SIMD3(delta[3], delta[4], delta[5])
            if simd_length(w) < 1e-7 && abs(delta[5]) < 1e-4 { break }
        }
        return RigidPose(rotation: orthonormalize(rot), translation: t)
    }

    /// Optimal rotation R minimising Σ |p' − R m'|² given S_ab = Σ m'_a p'_b (Horn 1987).
    static func hornRotation(_ s: simd_double3x3) -> simd_double3x3 {
        // s[col][row]: S_ab = s[b][a]
        func S(_ a: Int, _ b: Int) -> Double { s[b][a] }
        let sxx = S(0, 0), sxy = S(0, 1), sxz = S(0, 2)
        let syx = S(1, 0), syy = S(1, 1), syz = S(1, 2)
        let szx = S(2, 0), szy = S(2, 1), szz = S(2, 2)
        var n: [[Double]] = [
            [sxx + syy + szz, syz - szy, szx - sxz, sxy - syx],
            [syz - szy, sxx - syy - szz, sxy + syx, szx + sxz],
            [szx - sxz, sxy + syx, -sxx + syy - szz, syz + szy],
            [sxy - syx, szx + sxz, syz + szy, -sxx - syy + szz],
        ]
        let (vals, vecs) = jacobiEigen4(&n)
        let best = vals.indices.max { vals[$0] < vals[$1] }!
        let q = simd_quatd(ix: vecs[1][best], iy: vecs[2][best], iz: vecs[3][best], r: vecs[0][best])
        return simd_double3x3(simd_normalize(q))
    }

    /// Eigen-decomposition of a symmetric 4×4 matrix (cyclic Jacobi). Columns of the returned vectors are eigenvectors.
    static func jacobiEigen4(_ a: inout [[Double]]) -> ([Double], [[Double]]) {
        var v = (0..<4).map { i in (0..<4).map { j in i == j ? 1.0 : 0.0 } }
        for _ in 0..<50 {
            var off = 0.0
            for i in 0..<4 { for j in (i + 1)..<4 { off += a[i][j] * a[i][j] } }
            if off < 1e-22 { break }
            for p in 0..<3 {
                for q in (p + 1)..<4 where abs(a[p][q]) > 1e-300 {
                    let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
                    let t = (theta >= 0 ? 1 : -1) / (abs(theta) + (theta * theta + 1).squareRoot())
                    let c = 1 / (t * t + 1).squareRoot(), s = t * c
                    for k in 0..<4 {
                        let akp = a[k][p], akq = a[k][q]
                        a[k][p] = c * akp - s * akq
                        a[k][q] = s * akp + c * akq
                    }
                    for k in 0..<4 {
                        let apk = a[p][k], aqk = a[q][k]
                        a[p][k] = c * apk - s * aqk
                        a[q][k] = s * apk + c * aqk
                    }
                    for k in 0..<4 {
                        let vkp = v[k][p], vkq = v[k][q]
                        v[k][p] = c * vkp - s * vkq
                        v[k][q] = s * vkp + c * vkq
                    }
                }
            }
        }
        return ((0..<4).map { a[$0][$0] }, v)
    }

    static func rodrigues(_ w: SIMD3<Double>) -> simd_double3x3 {
        let angle = simd_length(w)
        if angle < 1e-12 { return matrix_identity_double3x3 }
        return simd_double3x3(simd_quatd(angle: angle, axis: w / angle))
    }

    static func orthonormalize(_ m: simd_double3x3) -> simd_double3x3 {
        simd_double3x3(simd_normalize(simd_quatd(m)))
    }

    /// Solves the 6×6 system a·x = b (row-major) by Gaussian elimination with partial pivoting.
    static func solve6(_ a: [Double], _ b: [Double]) -> [Double]? {
        var m = a, r = b
        for c in 0..<6 {
            var piv = c
            for k in (c + 1)..<6 where abs(m[k * 6 + c]) > abs(m[piv * 6 + c]) { piv = k }
            if abs(m[piv * 6 + c]) < 1e-15 { return nil }
            if piv != c {
                for j in 0..<6 { m.swapAt(c * 6 + j, piv * 6 + j) }
                r.swapAt(c, piv)
            }
            for k in (c + 1)..<6 {
                let f = m[k * 6 + c] / m[c * 6 + c]
                if f == 0 { continue }
                for j in c..<6 { m[k * 6 + j] -= f * m[c * 6 + j] }
                r[k] -= f * r[c]
            }
        }
        var x = [Double](repeating: 0, count: 6)
        for c in stride(from: 5, through: 0, by: -1) {
            var acc = r[c]
            for j in (c + 1)..<6 { acc -= m[c * 6 + j] * x[j] }
            x[c] = acc / m[c * 6 + c]
        }
        return x
    }
}
