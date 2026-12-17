import Foundation

/// 史瓦西黑洞的光线弯曲反查表，长度单位是引力半径 M。
/// 对光线方程 u'' = -u + 3u²（u = 1/r）数值积分，得到「盘上半径 r 的点、光线转过 φ 角到达它」时的碰撞参数 b：
/// 主像 φ = ψ，从黑洞另一侧绕过来的次像 φ = 2π − ψ。近似公式（Beloborodov 2002）算不出次像，所以用积分。
nonisolated final class BlackHoleLens: Sendable {
    static let shared = BlackHoleLens()
    /// 临界碰撞参数 3√3 M，也就是阴影半径
    static let shadowRadius = 3 * 3.0.squareRoot()

    private static let phiSteps = 360
    private static let radiusStart = 4.0
    private static let radiusStep = 0.25
    private static let radiusCount = 161
    private let table: [Float]

    init() {
        let rays = LensRays()
        var table = [Float](repeating: 0, count: (Self.phiSteps + 1) * Self.radiusCount)
        for p in 0...Self.phiSteps {
            let phi = Double(p) / Double(Self.phiSteps) * 2 * .pi
            for q in 0..<Self.radiusCount {
                let target = 1 / (Self.radiusStart + Double(q) * Self.radiusStep)
                var low = 0.001
                var high = LensRays.maxImpact - 0.05
                // b 越小光线弯得越狠；被吞掉也算「还没到」，往大处找
                for _ in 0..<26 {
                    let mid = (low + high) / 2
                    let u = rays.u(impact: mid, phi: phi)
                    if u == LensRays.captured || u > target { low = mid } else { high = mid }
                }
                table[p * Self.radiusCount + q] = Float((low + high) / 2)
            }
        }
        self.table = table
    }

    /// 半径 r 的点、光线转过 phi 角时的碰撞参数（双线性插值）
    func impact(phi: Double, radius: Double) -> Double {
        let x = min(max(phi / (2 * .pi) * Double(Self.phiSteps), 0), Double(Self.phiSteps) - 0.001)
        let y = min(max((radius - Self.radiusStart) / Self.radiusStep, 0), Double(Self.radiusCount) - 1.001)
        let i = Int(x)
        let j = Int(y)
        let s = Float(x - Double(i))
        let t = Float(y - Double(j))
        let row = i * Self.radiusCount + j
        let next = row + Self.radiusCount
        let near = table[row] + (table[row + 1] - table[row]) * t
        let far = table[next] + (table[next + 1] - table[next]) * t
        return Double(near + (far - near) * s)
    }

    /// 盘上半径 r、方位角 az 的点在天空上的像（单位 M，Y 向上）。ci、si 是观察倾角的余弦和正弦
    func image(radius r: Double, azimuth az: Double, cos ci: Double, sin si: Double, secondary: Bool = false) -> (x: Double, y: Double) {
        Self.project(impact: impact(radius: r, azimuth: az, sin: si, secondary: secondary), azimuth: az, cos: ci, sin: si,
                     secondary: secondary)
    }

    /// 盘上一点的碰撞参数：随方位角变化很平滑，可以先在粗网格上算好再插值
    func impact(radius r: Double, azimuth az: Double, sin si: Double, secondary: Bool) -> Double {
        let psi = acos(min(1, max(-1, -sin(az) * si)))
        return impact(phi: secondary ? 2 * .pi - psi : psi, radius: r)
    }

    /// 已知碰撞参数，按方位角算出像的位置
    static func project(impact b: Double, azimuth az: Double, cos ci: Double, sin si: Double, secondary: Bool) -> (x: Double, y: Double) {
        let s = sin(az)
        let cosPsi = min(1, max(-1, -s * si))
        let k = (secondary ? -b : b) / max(1e-5, (1 - cosPsi * cosPsi).squareRoot())
        return (cos(az) * k, s * ci * k)
    }
}

/// 一组从远处射来的光线：碰撞参数 b 从 0 到 60 M，b < 12 时更密（临界值附近变化剧烈）
nonisolated private struct LensRays {
    static let captured = -1.0
    static let maxImpact = 60.0
    private static let step = 0.01
    private static let phiMax = 3 * Double.pi + 0.3
    private static let split = 12.0
    private static let fine = 0.01
    private static let coarse = 0.1
    private static let fineCount = 1200
    private static let count = fineCount + 481
    private let samples: [[Float]]
    private let swallowed: [Bool]

    init() {
        var samples: [[Float]] = []
        var swallowed: [Bool] = []
        samples.reserveCapacity(Self.count)
        let force = { (u: Double) in -u + 3 * u * u }
        for j in 0..<Self.count {
            let b = max(j < Self.fineCount ? Double(j) * Self.fine : Self.split + Double(j - Self.fineCount) * Self.coarse, 0.001)
            var u = 0.0
            var w = 1 / b
            var phi = 0.0
            var ray: [Float] = [0]
            var caught = false
            let h = Self.step
            while phi < Self.phiMax {
                let k1u = w
                let k1w = force(u)
                let k2u = w + 0.5 * h * k1w
                let k2w = force(u + 0.5 * h * k1u)
                let k3u = w + 0.5 * h * k2w
                let k3w = force(u + 0.5 * h * k2u)
                let k4u = w + h * k3w
                let k4w = force(u + h * k3u)
                u += h / 6 * (k1u + 2 * k2u + 2 * k3u + k4u)
                w += h / 6 * (k1w + 2 * k2w + 2 * k3w + k4w)
                phi += h
                if u >= 0.5 { caught = true; break }
                if u <= 0 { break }
                ray.append(Float(u))
            }
            samples.append(ray)
            swallowed.append(caught)
        }
        self.samples = samples
        self.swallowed = swallowed
    }

    /// 第 j 条光线转过 phi 时的 1/r；已被吞掉返回 captured，已经飞远返回 0
    private func u(ray j: Int, phi: Double) -> Double {
        let ray = samples[j]
        let x = phi / Self.step
        let last = ray.count - 1
        guard x < Double(last) else { return swallowed[j] ? Self.captured : 0 }
        let i = Int(x)
        return Double(ray[i] + (ray[i + 1] - ray[i]) * Float(x - Double(i)))
    }

    func u(impact b: Double, phi: Double) -> Double {
        let index = b < Self.split ? b / Self.fine : Double(Self.fineCount) + (b - Self.split) / Self.coarse
        guard index < Double(Self.count - 1) else { return u(ray: Self.count - 1, phi: phi) }
        let j = Int(index)
        let t = index - Double(j)
        let a = u(ray: j, phi: phi)
        let c = u(ray: j + 1, phi: phi)
        if a == Self.captured || c == Self.captured {
            if a == c { return a }
            return t < 0.5 ? a : c
        }
        return a + (c - a) * t
    }
}
