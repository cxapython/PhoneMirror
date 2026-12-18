import Foundation

/// The controller derives Android pointer indices itself. A finger's ID must
/// remain stable even when another finger with a lower index is lifted.
struct AndroidGameTouches {
    private var last = HIDGameInput.Frame(repeating: nil, count: 5)
    private var size: AndroidMirrorSize?

    mutating func update(_ frame: HIDGameInput.Frame, size: AndroidMirrorSize) -> Data? {
        guard frame.count == last.count, self.size == nil || self.size == size else { return nil }
        var bytes = Data()
        // Lift vacancies before filling new slots, using the last known position.
        for i in last.indices where last[i] != nil && frame[i] == nil {
            guard let point = last[i], let up = MirrorInput.touch(1, at: point, size: size, pointerID: UInt64(i)) else { return nil }
            bytes.append(up)
        }
        for i in frame.indices where last[i] != frame[i] {
            guard let point = frame[i] else { continue }
            let action: UInt8 = last[i] == nil ? 0 : 2
            guard let packet = MirrorInput.touch(action, at: point, size: size, pointerID: UInt64(i)) else { return nil }
            bytes.append(packet)
        }
        last = frame
        self.size = frame.contains(where: { $0 != nil }) ? size : nil
        return bytes
    }

    mutating func release() -> Data {
        guard let size else { return Data() }
        return update(.init(repeating: nil, count: last.count), size: size) ?? Data()
    }
}
