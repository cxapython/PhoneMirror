import Foundation

/// Top-left, normalized picture coordinates. All fingers share the same timeline.
public struct MirrorGesture: Sendable {
    struct Step: Sendable {
        let points: [CGPoint]
        let milliseconds: Int
    }
    let steps: [Step]

    private static func valid(_ p: CGPoint) -> Bool {
        (0...1).contains(p.x) && (0...1).contains(p.y)
    }

    public struct Stroke {
        private var steps: [Step]
        private var elapsed = 0
        private var moved = false
        private let picture: CGSize

        public init?(start: CGPoint, picture: CGSize) {
            guard MirrorGesture.valid(start), picture.width > 0, picture.height > 0 else { return nil }
            self.picture = picture
            steps = [Step(points: [start], milliseconds: 0)]
        }

        public mutating func sample(_ point: CGPoint, elapsed seconds: Double) {
            sample(point, elapsed: seconds, final: false)
        }

        private mutating func sample(_ point: CGPoint, elapsed seconds: Double, final: Bool) {
            guard MirrorGesture.valid(point), seconds.isFinite, seconds >= 0 else { return }
            let time = Int(min(3, seconds) * 1000)
            let dt = time - elapsed
            let last = steps.last!.points[0]
            let distance = hypot((point.x - last.x) * picture.width, (point.y - last.y) * picture.height)
            guard (final || dt >= 40), distance >= (moved ? 1 : 6) else { return }
            // Hold still before dragging a long-pressed icon rather than slowly moving to the first sample.
            if dt >= 400 { steps.append(Step(points: [last], milliseconds: dt - 40)) }
            let step = Step(points: [point], milliseconds: dt >= 400 ? 40 : max(10, dt))
            if dt <= 0 && moved { steps[steps.count - 1] = Step(points: [point], milliseconds: steps.last!.milliseconds) }
            else { steps.append(step) }
            moved = true
            elapsed = time
        }

        public mutating func finish(_ point: CGPoint, elapsed seconds: Double) -> MirrorGesture? {
            guard MirrorGesture.valid(point), seconds.isFinite, seconds >= 0 else { return nil }
            sample(point, elapsed: seconds, final: true)
            let hold = Int(min(seconds, 3) * 1000) - elapsed
            if !moved || hold >= 100 {
                steps.append(Step(points: steps.last!.points, milliseconds: !moved && hold < 350 ? 55 : max(10, hold)))
            }
            return MirrorGesture(steps: steps)
        }
    }

    /// Move the content in the same direction as the Mac's scroll, clamping the entire path inside the picture.
    public static func scroll(at anchor: CGPoint, delta: CGPoint) -> Self? {
        guard valid(anchor), delta.x.isFinite, delta.y.isFinite else { return nil }
        let magnitude = max(abs(delta.x), abs(delta.y))
        guard magnitude >= 0.01 else { return nil }
        let factor = min(0.55, max(0.1, magnitude)) / magnitude
        let dx = delta.x * factor, dy = delta.y * factor
        let x = min(0.96 - max(0, dx), max(0.04 - min(0, dx), anchor.x))
        let y = min(0.96 - max(0, dy), max(0.04 - min(0, dy), anchor.y))
        return Self(steps: [Step(points: [CGPoint(x: x, y: y)], milliseconds: 0),
                            Step(points: [CGPoint(x: x + dx, y: y + dy)], milliseconds: 180)])
    }

    public static func pinch(at anchor: CGPoint, amount: CGFloat) -> Self? {
        guard valid(anchor), amount.isFinite, abs(amount) >= 0.01 else { return nil }
        let small: CGFloat = 0.085
        let large = small + min(0.28, max(0.065, abs(amount) * 0.48))
        let x = min(0.97 - large, max(0.03 + large, anchor.x)), y = max(0.05, min(0.95, anchor.y))
        func pair(_ radius: CGFloat) -> [CGPoint] { [CGPoint(x: x - radius, y: y), CGPoint(x: x + radius, y: y)] }
        return Self(steps: [Step(points: pair(amount > 0 ? small : large), milliseconds: 0),
                            Step(points: pair(amount > 0 ? large : small), milliseconds: 240)])
    }
}

/// One live pointer per live mirror surface. A release supersedes any pending move.
public final class MirrorPointer: @unchecked Sendable {
    private let lock = NSLock()
    let start: CGPoint
    private var latest: CGPoint
    private var ended = false

    init(start: CGPoint) { self.start = start; latest = start }

    public func move(to point: CGPoint) {
        lock.withLock { if !ended { latest = point } }
    }

    public func end(at point: CGPoint? = nil) {
        lock.withLock {
            guard !ended else { return }
            if let point { latest = point }
            ended = true
        }
    }

    func sample() -> (point: CGPoint, ended: Bool) { lock.withLock { (latest, ended) } }

    func stream(size: AndroidMirrorSize, active: () -> Bool, write: (Data) throws -> Void) throws {
        guard active(), let down = MirrorInput.touch(0, at: start, size: size) else { return }
        try write(down)
        var last = start
        defer { if let up = MirrorInput.touch(1, at: last, size: size) { try? write(up) } }
        while active() {
            let (point, done) = sample()
            if last != point, let move = MirrorInput.touch(2, at: point, size: size) {
                try write(move)
                last = point
            }
            if done { return }
            Thread.sleep(forTimeInterval: 0.008)
        }
    }
}

extension MirrorGesture {
    func play(size: AndroidMirrorSize, active: () -> Bool, write: (Data) throws -> Void) throws {
        var last = [CGPoint]()
        defer {
            for i in last.indices.reversed() {
                if let up = MirrorInput.touch(1, at: last[i], size: size, secondFinger: i == 1) { try? write(up) }
            }
        }
        for point in steps[0].points {
            guard active(), let down = MirrorInput.touch(0, at: point, size: size, secondFinger: !last.isEmpty) else { return }
            try write(down)
            last.append(point)
        }
        for step in steps.dropFirst() {
            let initial = last
            let count = max(1, step.milliseconds / 16)
            for n in 1...count {
                Thread.sleep(forTimeInterval: Double(step.milliseconds) / Double(1000 * count))
                let fraction = CGFloat(n) / CGFloat(count)
                for i in initial.indices {
                    let a = initial[i], b = step.points[i]
                    let point = CGPoint(x: a.x + (b.x - a.x) * fraction, y: a.y + (b.y - a.y) * fraction)
                    guard active(), let move = MirrorInput.touch(2, at: point, size: size, secondFinger: i == 1) else { return }
                    try write(move)
                    last[i] = point
                }
            }
        }
    }
}
