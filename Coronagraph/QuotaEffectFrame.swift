import SwiftUI

enum QuotaEffect: String, CaseIterable, Sendable {
    case corona = "Corona"
    case meteorShower = "Meteor Shower"
    case constellations = "Constellations"
    case confetti = "Confetti"
    case fireworks = "Fireworks"
}

/// Time-based positions keep the same trajectory when the display skips a frame.
struct QuotaEffectFrame: View {
    nonisolated static let duration: TimeInterval = 2
    let effect: QuotaEffect
    let elapsed: TimeInterval

    var body: some View {
        Canvas { context, size in
            guard elapsed > 0, elapsed < Self.duration, size.width > 0, size.height > 0 else { return }
            let scale = min(size.height / 800, size.width / 900)
            context.scaleBy(x: scale, y: scale)
            context.opacity = min(1, elapsed * 10, (Self.duration - elapsed) * 2.5)
            let scene = Scene(context: context, width: size.width / scale, height: size.height / scale, t: elapsed)
            switch effect {
            case .corona: scene.corona()
            case .meteorShower: scene.meteors()
            case .constellations: scene.constellations()
            case .confetti: scene.confetti()
            case .fireworks: scene.fireworks()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // Replay the same particle attributes at every frame without keeping particles alive.
    private struct Scatter {
        var seed: UInt32 = 17

        mutating func next() -> Double {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return Double(seed) / Double(UInt32.max)
        }
    }

    private struct Scene {
        let context: GraphicsContext
        let width: Double
        let height: Double
        let t: Double

        private let gold = Color(red: 1, green: 0.68, blue: 0.21)
        private let ice = Color(red: 0.28, green: 0.77, blue: 1)

        func line(_ a: CGPoint, _ b: CGPoint, _ color: Color, _ thickness: Double) {
            let path = Path { $0.move(to: a); $0.addLine(to: b) }
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: thickness, lineCap: .round))
        }

        func glow(_ p: CGPoint, _ radius: Double, _ color: Color) {
            let rect = CGRect(x: p.x - radius, y: p.y - radius, width: 2 * radius, height: 2 * radius)
            context.fill(Path(ellipseIn: rect), with: .radialGradient(
                Gradient(colors: [color, color.opacity(0)]), center: p, startRadius: 0, endRadius: radius))
        }

        func star(_ p: CGPoint, _ radius: Double, _ color: Color) {
            glow(p, radius * 2, color.opacity(0.55))
            for angle in [0.0, Double.pi / 2] {
                let x = cos(angle) * radius, y = sin(angle) * radius
                line(CGPoint(x: p.x - x, y: p.y - y), CGPoint(x: p.x + x, y: p.y + y), .white, 1.4)
            }
            glow(p, radius * 0.55, .white)
        }

        func corona() {
            let center = CGPoint(x: width / 2, y: 0)
            let extent = min(height, width * 0.8)
            let radius = extent * (0.05 + 0.24 * (1 - exp(-4.8 * t)) + 0.024 * t)
            let fade = pow(max(0, 1 - t / QuotaEffectFrame.duration), 1.3)
            var scatter = Scatter()
            for i in 0..<480 {
                let angle = Double(i) * .pi / 480
                let length = extent * (0.045 + 0.22 * pow(scatter.next(), 3)) * (0.6 + 0.4 * pow(sin(11 * angle + 2 * t), 2))
                let start = radius + extent * 0.032 * pow(scatter.next(), 2)
                let x = cos(angle), y = sin(angle)
                func point(_ r: Double) -> CGPoint { CGPoint(x: center.x + r * x, y: r * y) }
                line(point(start), point(start + length), gold.opacity(fade * 0.53), 1.45)
                if i.isMultiple(of: 4) {
                    let distance = start + length * (1 + 1.9 * t) * scatter.next()
                    line(point(distance), point(distance + 1), .yellow.opacity(fade), 3)
                }
            }
            var rim = Path()
            rim.addArc(center: center, radius: radius, startAngle: .zero, endAngle: .degrees(180), clockwise: false)
            let halo = Gradient(colors: [.clear, gold.opacity(0.12 * fade), gold.opacity(0.68 * fade),
                                         gold.opacity(0.12 * fade), .clear])
            context.stroke(rim, with: .radialGradient(halo, center: center, startRadius: radius - 38,
                                                      endRadius: radius + 38), lineWidth: 76)
            context.stroke(rim, with: .color(gold.opacity(fade)), lineWidth: 7)
            context.stroke(rim, with: .color(.white.opacity(fade)), lineWidth: 3)
            let sweep = .pi * (0.94 - 0.86 * (1 - exp(-3.9 * t)))
            let flare = CGPoint(x: center.x + radius * cos(sweep), y: radius * sin(sweep))
            glow(flare, 102, gold.opacity(fade))
            glow(flare, 25, .white.opacity(fade))
            glow(flare, 8, .white.opacity(fade))
        }

        func meteors() {
            var scatter = Scatter()
            for i in 0..<24 {
                let start = scatter.next() * 1.25
                let x = width * ((Double(i) + scatter.next()) / 24) + 245
                let y = height * scatter.next() * 0.43
                let size = 0.5 + scatter.next()
                let progress = (t - start) / (0.46 + 0.29 * size)
                guard progress > 0, progress < 1 else { continue }
                let tint = i.isMultiple(of: 5) ? gold : ice
                let fade = sin(.pi * progress)
                let head = CGPoint(x: x - 500 * progress, y: y + 404 * progress)
                let tail = CGPoint(x: head.x + 182 * size * fade, y: head.y - 147 * size * fade)
                let path = Path { $0.move(to: tail); $0.addLine(to: head) }
                let trail = Gradient(colors: [.clear, tint.opacity(0.72 * fade), tint.opacity(fade), .white.opacity(fade)])
                context.stroke(path, with: .linearGradient(trail, startPoint: tail, endPoint: head), lineWidth: 2.8 * size)
                glow(head, 21 * size, tint.opacity(fade))
                glow(head, 5 * size, .white.opacity(fade))
            }
        }

        func constellations() {
            var scatter = Scatter()
            for i in 0..<80 {
                let side = i.isMultiple(of: 2) ? 0.0 : 1.0
                let x = side * (width - 440) + scatter.next() * 440
                let y = (0.08 + 0.27 * side) * height + scatter.next() * 340
                let light = 0.42 + 0.36 * sin(4 * t + Double(i))
                line(CGPoint(x: x, y: y), CGPoint(x: x, y: y + 1), (side == 0 ? ice : gold).opacity(light), 2.5)
            }
            // The Big Dipper and Cassiopeia trace in from opposite edges.
            let patterns: [[CGPoint]] = [
                [CGPoint(x: 0, y: 66), CGPoint(x: 86, y: 22), CGPoint(x: 170, y: 40), CGPoint(x: 231, y: 96),
                 CGPoint(x: 384, y: 115), CGPoint(x: 345, y: 215), CGPoint(x: 221, y: 191), CGPoint(x: 231, y: 96)],
                [CGPoint(x: 0, y: 39), CGPoint(x: 98, y: 159), CGPoint(x: 174, y: 55),
                 CGPoint(x: 256, y: 174), CGPoint(x: 340, y: 0)]
            ]
            for (index, points) in patterns.enumerated() {
                let tint = index == 0 ? ice : gold
                let origin = index == 0 ? CGPoint(x: width * 0.064, y: height * 0.16)
                    : CGPoint(x: width * 0.936 - 340, y: height * 0.44)
                let progress = min(1, max(0, (t - Double(index) * 0.23) / 0.99)) * Double(points.count - 1)
                guard progress > 0 else { continue }
                var previous = origin
                for (i, point) in points.enumerated() {
                    let now = CGPoint(x: origin.x + point.x, y: origin.y + point.y)
                    let phase = progress - Double(i)
                    if i > 0 {
                        let end = CGPoint(x: now.x + (now.x - previous.x) * min(0, phase),
                                          y: now.y + (now.y - previous.y) * min(0, phase))
                        line(previous, end, tint.opacity(0.23), 6)
                        line(previous, end, tint, 1.6)
                    }
                    if phase < 0 { break }
                    if !points[..<i].contains(point) {
                        star(now, 10 + 8 * exp(-4 * phase) + 2 * cos(6 * t + Double(i)), tint)
                    }
                    previous = now
                }
            }
        }

        func confetti() {
            let colors: [Color] = [gold, .pink, ice, .mint, .purple, .yellow, .orange]
            var scatter = Scatter()
            for i in 0..<166 {
                let side = i.isMultiple(of: 2) ? 1.0 : -1.0
                let age = t - scatter.next() * 0.16
                let phase = scatter.next() * 2 * .pi
                let reach = 0.09 + scatter.next() * 0.53
                let lift = 0.95 + scatter.next() * 0.62
                let spin = 9 + scatter.next() * 13
                let size = 0.7 + scatter.next() * 0.8
                guard age > 0 else { continue }
                let travel = 1 - exp(-1.8 * age)
                let x = reach * width * travel + sin(8 * age + phase) * age * 22
                let y = height * (0.98 - lift * travel + 0.49 * age * age) + sin(11 * age + phase) * age * 10
                let fold = cos(phase + spin * age)
                var piece = context
                piece.translateBy(x: side > 0 ? x : width - x, y: y)
                piece.rotate(by: .radians(phase + sin(age * 4 + phase) + side * 4 * age))
                piece.scaleBy(x: size, y: size)
                let ink = GraphicsContext.Shading.color(colors[i % colors.count].opacity(fold < 0 ? 0.72 : 1))
                if i.isMultiple(of: 8) {
                    var ribbon = Path()
                    ribbon.move(to: CGPoint(x: -24, y: 0))
                    ribbon.addCurve(to: CGPoint(x: 24, y: 0), control1: CGPoint(x: -8, y: -26 * fold),
                                    control2: CGPoint(x: 10, y: 26 * fold))
                    piece.stroke(ribbon, with: ink, lineWidth: 4.5)
                } else {
                    piece.fill(Path(CGRect(x: -8, y: -3.5 * abs(fold), width: 16, height: 7 * abs(fold))), with: ink)
                }
            }
        }

        func fireworks() {
            let bursts = [(0.21, 0.37, 0.29, 0.3, gold), (0.79, 0.45, 0.31, 0.48, ice),
                          (0.62, 0.27, 0.16, 0.72, Color.pink)]
            for (u, v, radius, start, color) in bursts {
                let x = u * width, y = v * height
                let age = t - start
                let extent = min(radius * height, width * 0.19)
                if age < 0 {
                    guard age >= -0.3 else { continue }
                    let remaining = -age / 0.3
                    let p = CGPoint(x: x + (u - 0.5) * 0.14 * width * remaining, y: y + (height - y) * remaining * remaining)
                    line(p, CGPoint(x: p.x + (u - 0.5) * 10, y: p.y + 55), color.opacity(0.75), 3)
                    glow(p, 15, color)
                    continue
                }
                guard age < 1.27 else { continue }
                let center = CGPoint(x: x, y: y)
                glow(center, extent, color.opacity(0.22 * exp(-4 * age)))
                glow(center, 31, color.opacity(0.85 * exp(-11 * age)))
                var scatter = Scatter(seed: UInt32(u * 1000))
                for i in 0..<96 {
                    let angle = 2 * .pi * (Double(i) + scatter.next() * 0.8) / 96
                    let length = extent * ((i.isMultiple(of: 3) ? 0.27 : 0.71) + 0.32 * scatter.next())
                    let speed = 2.7 + scatter.next() * 1.3
                    let fade = 1 - age * age * (0.7 + scatter.next() * 0.68)
                    let delay = 0.085 + 0.12 * scatter.next()
                    guard fade > 0 else { continue }
                    func point(_ time: Double) -> CGPoint {
                        let r = length * (1 - exp(-speed * time))
                        return CGPoint(x: x + cos(angle) * r, y: y + sin(angle) * r + 86 * time * time)
                    }
                    let head = point(age)
                    line(head, point(max(0, age - delay)), color.opacity(fade), 2.2)
                    if i.isMultiple(of: 4) { glow(head, 10, color.opacity(0.58 * fade)) }
                    line(head, CGPoint(x: head.x, y: head.y + 1), .white.opacity(fade), 3)
                }
            }
        }
    }
}
