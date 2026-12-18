import AVFoundation
import MirrorCore
import SwiftUI

/// The overlay and the event surface share the aspect-fit rectangle. Letterboxing is not editable.
struct GameLayoutOverlay: View {
    @ObservedObject var game: MirrorGameMode
    let picture: CGSize
    @State private var moving: String?

    var body: some View {
        GeometryReader { proxy in
            let rect = AVMakeRect(aspectRatio: picture, insideRect: CGRect(origin: .zero, size: proxy.size))
            if rect.width > 0, rect.height > 0 {
                canvas(rect.size)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
    }

    private func canvas(_ size: CGSize) -> some View {
        ZStack {
            if game.layout.isVisible(.stick) {
                let diameter = game.layout.stickRadius * size.height * 2
                let center = game.layout[.stick]
                Circle().stroke(.cyan.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .frame(width: diameter, height: diameter)
                    .position(x: center.x * size.width, y: center.y * size.height)
                    .allowsHitTesting(false)
            }
            ForEach(game.layout.markers.filter(\.visible)) { marker in
                badge(marker)
                    .position(x: marker.point.x * size.width, y: marker.point.y * size.height)
                    .zIndex(moving == marker.id ? 1 : 0)
            }
            if let capture = game.capture {
                Color.black.opacity(0.22)
                Text("?").font(.headline).foregroundStyle(.black)
                    .frame(width: 32, height: 32).background(.yellow, in: Circle())
                    .position(x: capture.point.x * size.width, y: capture.point.y * size.height)
            }
            GamePointerSurface(game: game, moving: $moving).zIndex(2)
        }
    }

    private func badge(_ marker: HIDGameLayout.Marker) -> some View {
        let tint: Color = marker.isButton ? .white : .cyan
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return Text(marker.label).font(.system(size: 12, weight: .bold, design: .rounded))
            .foregroundStyle(moving == marker.id ? .black : tint)
            .frame(width: marker.badgeWidth, height: 27)
            .background(moving == marker.id ? Color.cyan : .black.opacity(0.64), in: shape)
            .overlay(shape.strokeBorder(tint, lineWidth: 1.4))
            .shadow(radius: 3)
    }
}

private extension HIDGameLayout.Marker {
    var badgeWidth: CGFloat {
        max(27, ceil((label as NSString).size(withAttributes: [.font: NSFont.boldSystemFont(ofSize: 12)]).width) + 14)
    }
}

/// Keep pointer capture in the picture, not in a global event monitor. A single
/// surface also keeps a drag alive while the marker underneath it moves.
private struct GamePointerSurface: NSViewRepresentable {
    let game: MirrorGameMode
    @Binding var moving: String?
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {
        view.game = game
        view.moving = $moving
    }

    final class Surface: NSView {
        weak var game: MirrorGameMode?
        var moving: Binding<String?>?
        private var origin: CGPoint?
        private var selected: HIDGameLayout.Marker?
        override var isFlipped: Bool { true }

        private func marker(at point: CGPoint) -> HIDGameLayout.Marker? {
            game?.layout.markers.last { marker in
                marker.visible && abs(point.y - marker.point.y * bounds.height) <= 13.5 &&
                    abs(point.x - marker.point.x * bounds.width) <= marker.badgeWidth / 2
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard let game else { return }
            if game.capture != nil { game.bind(.leftMouse); return }
            let point = convert(event.locationInWindow, from: nil)
            origin = point
            selected = marker(at: point)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let origin, let selected, bounds.width > 0, bounds.height > 0 else { return }
            let point = convert(event.locationInWindow, from: nil)
            let dx = point.x - origin.x, dy = point.y - origin.y
            guard moving?.wrappedValue != nil || hypot(dx, dy) >= 3 else { return }
            moving?.wrappedValue = selected.id
            game?.layout.move(selected.id, to: CGPoint(x: selected.point.x + dx / bounds.width,
                                                       y: selected.point.y + dy / bounds.height))
        }

        override func mouseUp(with event: NSEvent) {
            guard let origin else { return }
            self.origin = nil
            if moving?.wrappedValue != nil {
                moving?.wrappedValue = nil
                game?.save()
                return
            }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point), hypot(point.x - origin.x, point.y - origin.y) < 3 else { return }
            if let selected {
                game?.beginCapture(at: selected.point, replacing: selected)
            } else {
                game?.beginCapture(at: CGPoint(x: point.x / bounds.width, y: point.y / bounds.height))
            }
        }

        override func rightMouseDown(with event: NSEvent) {
            if game?.capture != nil { game?.bind(.rightMouse); return }
            guard let marker = marker(at: convert(event.locationInWindow, from: nil)) else { return }
            selected = marker
            let menu = NSMenu()
            if marker.isButton { menu.addItem(withTitle: "改绑「\(marker.label)」", action: #selector(rebind), keyEquivalent: "") }
            menu.addItem(withTitle: "隐藏并停用", action: #selector(hideMarker), keyEquivalent: "")
            if marker.isButton { menu.addItem(withTitle: "删除按键", action: #selector(removeMarker), keyEquivalent: "") }
            for item in menu.items { item.target = self }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }

        @objc private func rebind() {
            if let selected { game?.beginCapture(at: selected.point, replacing: selected) }
        }
        @objc private func hideMarker() {
            if let selected { game?.setVisible(false, id: selected.id) }
        }
        @objc private func removeMarker() {
            if let selected { game?.remove(selected.id) }
        }
        override func otherMouseDown(with event: NSEvent) {
            if let (key, _) = GameKeyEvent.input(event) { game?.bind(key) }
        }
    }
}
