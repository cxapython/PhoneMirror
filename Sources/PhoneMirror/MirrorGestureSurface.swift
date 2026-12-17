import MirrorCore
import AppKit
import AVFoundation
import SwiftUI

/// Share hit testing and scroll/pinch handling. Android and HID take live moves; WDA submits a complete stroke.
struct MirrorGestureSurface: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    let source: CGSize?
    let controlEnabled: Bool
    var inputOrientation: IOSHIDOrientation? = nil
    var beginPointer: ((CGPoint) -> MirrorPointer?)? = nil
    let onGesture: (MirrorGesture, CGSize) -> Void

    func makeNSView(context: Context) -> HostView { HostView(layer: layer) }

    func updateNSView(_ view: HostView, context: Context) {
        if view.source != source || view.inputOrientation != inputOrientation || !controlEnabled { view.cancelGesture() }
        view.inputOrientation = inputOrientation
        view.source = source
        view.controlEnabled = controlEnabled
        view.beginPointer = beginPointer
        view.onGesture = onGesture
    }

    static func dismantleNSView(_ view: HostView, coordinator: ()) { view.cancelGesture() }

    final class HostView: NSView {
        private let video: AVSampleBufferDisplayLayer
        private var pointer: MirrorPointer?
        private var stroke: MirrorGesture.Stroke?
        private var pressedAt: TimeInterval = 0
        private var scrolling = CGPoint.zero
        private var magnification: CGFloat = 0
        private var pending: Task<Void, Never>?
        var source: CGSize?
        var inputOrientation: IOSHIDOrientation?
        var controlEnabled = false
        var beginPointer: ((CGPoint) -> MirrorPointer?)?
        var onGesture: ((MirrorGesture, CGSize) -> Void)?

        init(layer: AVSampleBufferDisplayLayer) {
            video = layer
            super.init(frame: .zero)
            wantsLayer = true
            self.layer?.addSublayer(layer)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            if video.frame != bounds {
                cancelGesture()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                video.frame = bounds
                CATransaction.commit()
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            cancelGesture()
            if let window { NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window) }
            if let newWindow {
                NotificationCenter.default.addObserver(self, selector: #selector(lostFocus(_:)), name: NSWindow.didResignKeyNotification, object: newWindow)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        @objc private func lostFocus(_ notification: Notification) { cancelGesture() }

        func cancelGesture() {
            pending?.cancel()
            pending = nil
            scrolling = .zero
            magnification = 0
            pointer?.end()
            pointer = nil
            stroke = nil
        }

        private func hit(_ event: NSEvent, clamp: Bool = false) -> (CGPoint, CGSize)? {
            guard controlEnabled, let source, bounds.width > 0, bounds.height > 0 else { return nil }
            let rect = AVMakeRect(aspectRatio: source, insideRect: bounds)
            let p = convert(event.locationInWindow, from: nil)
            guard clamp || rect.contains(p) else { return nil }
            return (CGPoint(x: min(1, max(0, (p.x - rect.minX) / rect.width)),
                            y: min(1, max(0, (rect.maxY - p.y) / rect.height))), rect.size)
        }

        override func mouseDown(with event: NSEvent) {
            cancelGesture()
            guard let (point, size) = hit(event) else { return }
            if let beginPointer { pointer = beginPointer(point) }
            else { stroke = MirrorGesture.Stroke(start: point, picture: size) }
            pressedAt = event.timestamp
        }

        override func mouseDragged(with event: NSEvent) {
            guard let (point, _) = hit(event, clamp: true) else { return }
            pointer?.move(to: point)
            stroke?.sample(point, elapsed: event.timestamp - pressedAt)
        }

        override func mouseUp(with event: NSEvent) {
            defer { cancelGesture() }
            guard let source, let (point, _) = hit(event, clamp: true) else { return }
            pointer?.end(at: point)
            if let gesture = stroke?.finish(point, elapsed: event.timestamp - pressedAt) { onGesture?(gesture, source) }
        }

        override func scrollWheel(with event: NSEvent) {
            guard event.momentumPhase.isEmpty, let (point, size) = hit(event), pointer == nil, stroke == nil else { return }
            if event.modifierFlags.contains(.command) {
                scrolling = .zero
                magnification += event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.16)
            } else {
                magnification = 0
                let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.35 : 85
                scrolling.x += event.scrollingDeltaX * scale / size.width
                scrolling.y -= event.scrollingDeltaY * scale / size.height
            }
            schedule(at: point, event: event)
        }

        override func magnify(with event: NSEvent) {
            guard let (point, _) = hit(event), pointer == nil, stroke == nil else { return }
            scrolling = .zero
            magnification += event.magnification
            schedule(at: point, event: event)
        }

        private func schedule(at point: CGPoint, event: NSEvent) {
            pending?.cancel()
            if event.phase.contains(.cancelled) { cancelGesture(); return }
            let ended = event.phase.contains(.ended)
            pending = Task { [weak self] in
                if !ended { try? await Task.sleep(for: .milliseconds(85)) }
                guard !Task.isCancelled, let self, self.controlEnabled, let source = self.source else { return }
                let gesture = self.magnification != 0 ? MirrorGesture.pinch(at: point, amount: self.magnification)
                                                     : MirrorGesture.scroll(at: point, delta: self.scrolling)
                self.scrolling = .zero
                self.magnification = 0
                if let gesture { self.onGesture?(gesture, source) }
            }
        }
    }
}
