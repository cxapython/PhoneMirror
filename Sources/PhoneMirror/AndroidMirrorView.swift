import MirrorCore
import AppKit
import AVFoundation
import SwiftUI

@MainActor
private final class AndroidMirrorModel: ObservableObject {
    @Published private(set) var codec = MirrorVideoCodec.h264
    @Published private(set) var fellBack = false
    @Published private(set) var quality = MirrorQuality.balanced
    @Published private(set) var size: AndroidMirrorSize?
    @Published private(set) var error: String?
    @Published private(set) var inputAvailable = true
    @Published private(set) var inputEnabled = false
    @Published private(set) var audioState = AndroidMirrorAudioState.off
    var audioEnabled: Bool { audioState == .starting || audioState == .playing }
    var audioError: String? {
        if case let .unavailable(message) = audioState { return message }
        return nil
    }
    let layer = AVSampleBufferDisplayLayer()
    let media = MirrorMedia()
    private var session: AndroidMirrorSession?

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    func start(device: Device, scanner: DeviceScanner, quality: MirrorQuality? = nil, codec: MirrorVideoCodec? = nil, fallback: Bool = false) {
        stop()
        if let quality { self.quality = quality }
        if let codec { self.codec = codec }
        fellBack = fallback
        inputAvailable = true
        error = nil
        do {
            session = try scanner.startAndroidMirror(of: device, quality: self.quality, codec: self.codec) { [weak self] event in
                guard let self else { return }
                switch event {
                case let .frame(sample, size, _):
                    let (renderer, status, error) = self.layer.mirrorRenderer
                    if status == .failed {
                        self.finish(error?.localizedDescription ?? "Mac 无法渲染 Android 投屏画面。")
                        return
                    }
                    if self.size != size { self.layer.clearMirrorImage() }
                    guard renderer.isReadyForMoreMediaData else { return }
                    renderer.enqueue(sample)
                    self.media.display(sample)
                    if self.size != size { self.size = size }
                case .inputUnavailable:
                    self.inputAvailable = false
                    self.setInput(false)
                case .audio(let state): self.audioState = state
                case .ended(let message):
                    if self.size == nil && self.codec == .h265 {
                        self.start(device: device, scanner: scanner, codec: .h264, fallback: true)
                    } else {
                        self.finish(message)
                    }
                }
            }
        } catch {
            finish(error.localizedDescription)
        }
    }

    private func finish(_ message: String) {
        stop()
        error = message
    }

    func stop() {
        media.stop()
        session?.stop()
        session = nil
        audioState = .off
        inputEnabled = false
        size = nil
        layer.clearMirrorImage()
    }

    func setAudio(_ enabled: Bool) { session?.setAudioPlayback(enabled) }

    func setInput(_ enabled: Bool) {
        inputEnabled = enabled && inputAvailable && size != nil
        session?.setManualInput(inputEnabled)
    }

    func beginPointer(_ point: CGPoint, size: AndroidMirrorSize) -> MirrorPointer? {
        guard inputEnabled, self.size == size else { return nil }
        return session?.beginPointer(at: point, displayedSize: size)
    }

    func gesture(_ gesture: MirrorGesture, size: AndroidMirrorSize) {
        guard inputEnabled, self.size == size else { return }
        session?.send(gesture, displayedSize: size)
    }

    func paste(_ text: String) -> Bool { inputEnabled && session?.paste(text) == true }

    func key(_ key: AndroidMirrorKey) {
        if inputEnabled { session?.sendKey(key) }
    }
}

/// A standalone resizable window lets AppKit enter native macOS full screen
/// without replacing the SwiftUI view or restarting the video session.
@MainActor
final class AndroidMirrorWindow: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var isFullScreen = false
    @Published private(set) var transitioning = false
    private(set) var window: NSWindow?
    private var model: AndroidMirrorModel?
    @Published private(set) var pinned = false
    func pin() {
        pinned.toggle()
        window?.level = pinned ? .floating : .normal
    }
    var onClose: (() -> Void)?
    func stop() { model?.stop() }

    func show(device: Device, scanner: DeviceScanner) {
        let model = AndroidMirrorModel()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 690),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "本机实时投屏 · \(device.name)"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.minSize = NSSize(width: 610, height: 530)
        window.contentView = NSHostingView(rootView: AndroidMirrorView(device: device, scanner: scanner,
                                                                      model: model, controller: self))
        window.delegate = self
        self.window = window
        self.model = model
        window.center()
        window.makeKeyAndOrderFront(nil)
        model.start(device: device, scanner: scanner)
    }

    func toggleFullScreen() {
        guard !transitioning, let window else { return }
        window.toggleFullScreen(nil)
    }

    func close() { window?.performClose(nil) }

    func windowWillEnterFullScreen(_ notification: Notification) { transitioning = true }
    func windowWillExitFullScreen(_ notification: Notification) { transitioning = true }
    func windowDidEnterFullScreen(_ notification: Notification) {
        isFullScreen = true
        transitioning = false
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        isFullScreen = false
        transitioning = false
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { transitioning = false }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { transitioning = false }

    func windowWillClose(_ notification: Notification) {
        model?.stop()
        onClose?()
        model = nil
        window = nil
        isFullScreen = false
        transitioning = false
    }
}

private struct AndroidMirrorView: View {
    let device: Device
    let scanner: DeviceScanner
    @ObservedObject var model: AndroidMirrorModel
    @ObservedObject var controller: AndroidMirrorWindow
    @State private var recording = false
    @State private var floatingAnchor = FloatingAnchor(edge: .trailing, fraction: 0.2)
    @GestureState private var floatingDrag = CGSize.zero
    @State private var showsMenu = false
    @State private var fillLandscape = false

    private var landscape: Bool { model.size.map { $0.width > $0.height } ?? false }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 10) {
                if !controller.isFullScreen {
                    HStack {
                        Text("本机实时投屏 · \(device.name)").font(.title2.bold()).lineLimit(1)
                        Spacer()
                        MirrorMediaButtons(media: model.media, available: model.size != nil)
                        Button { controller.pin() } label: { Image(systemName: controller.pinned ? "pin.fill" : "pin") }.help("窗口置顶")
                        audioSwitch
                        fullScreenButton
                    }
                    HStack {
                        Picker("画质", selection: Binding(get: { model.quality }, set: {
                            if $0 != model.quality { model.start(device: device, scanner: scanner, quality: $0) }
                        })) {
                            ForEach(MirrorQuality.allCases, id: \.self) { Text($0.rawValue) }
                        }.fixedSize().disabled(recording)
                        .help("切换会重连，声音和控制将关闭")
                        Picker("编码", selection: Binding(get: { model.codec }, set: {
                            if $0 != model.codec { model.start(device: device, scanner: scanner, codec: $0) }
                        })) {
                            ForEach(MirrorVideoCodec.allCases, id: \.self) { Text($0.label) }
                        }.labelsHidden().fixedSize().disabled(recording)
                        .help("H.265 未能启动时自动重试 H.264；切换会重连并关闭声音和控制")
                        Text(device.isWiFiAndroid ? "无线 ADB" : "ADB").foregroundStyle(.secondary)
                        Spacer()
                        extraControls
                    }
                    if model.fellBack { Text("H.265 未能启动，已切回 H.264。").font(.caption).foregroundStyle(.secondary) }
                    audioError
                }
                viewport
                if !controller.isFullScreen { controls }
            }
            .padding(controller.isFullScreen ? 0 : 20)

            if controller.isFullScreen { floatingMenu }
        }
        .background { if controller.isFullScreen { Color.black.ignoresSafeArea() } }
        .frame(minWidth: 610, idealWidth: 720, minHeight: 530, idealHeight: 690)
        .onExitCommand {
            if showsMenu { showsMenu = false }
            else if controller.isFullScreen { controller.toggleFullScreen() }
            else if !controller.transitioning { controller.close() }
        }
        .onReceive(model.media.$recording) { recording = $0 }
        .onChange(of: controller.isFullScreen) { _ in showsMenu = false }
    }

    private var audioSwitch: some View {
        HStack(spacing: 6) {
            Toggle("手机声音", isOn: Binding(get: { model.audioEnabled }, set: { model.setAudio($0) }))
                .toggleStyle(.switch).controlSize(.small)
                .disabled(model.size == nil || model.audioState == .stopping)
                .help("开启后把 Android 的声音转到 Mac 播放；关闭后停止采集")
            if model.audioState == .starting || model.audioState == .stopping {
                ProgressView().controlSize(.small)
            }
        }
    }

    @ViewBuilder private var audioError: some View {
        if let error = model.audioError { Text(error).font(.caption).foregroundStyle(.secondary) }
    }

    private var fullScreenButton: some View {
        Button { controller.toggleFullScreen() } label: {
            Image(systemName: controller.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 16, weight: .medium))
                .padding(5)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(controller.isFullScreen ? "退出全屏" : "全屏")
        .help(controller.isFullScreen ? "退出全屏（Esc）" : "全屏观看")
        .disabled(controller.transitioning)
    }

    private var floatingMenu: some View {
        GeometryReader { geometry in
            let anchor = floatingAnchor.point(in: geometry.size)
            let point = FloatingAnchor.clamp(CGPoint(x: anchor.x + floatingDrag.width,
                                                     y: anchor.y + floatingDrag.height), to: geometry.size)
            Button { showsMenu.toggle() } label: {
                Image(systemName: recording ? "record.circle.fill" : "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(recording ? Color.red : Color.white)
                    .frame(width: 32, height: 32)
                    .background(.black.opacity(0.66), in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(0.45)) }
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("投屏悬浮菜单")
            .help("点击显示操作，拖动可停靠到任一屏幕边缘")
            .highPriorityGesture(DragGesture(minimumDistance: 5, coordinateSpace: .named("mirrorOverlay"))
                .updating($floatingDrag) { value, state, _ in state = value.translation }
                .onChanged { _ in showsMenu = false }
                .onEnded { value in
                    floatingAnchor = .nearest(to: CGPoint(x: anchor.x + value.translation.width,
                                                          y: anchor.y + value.translation.height),
                                              in: geometry.size)
                })
            .popover(isPresented: $showsMenu, arrowEdge: floatingAnchor.edge) {
                fullScreenControls
            }
            .position(point)
        }
        .coordinateSpace(name: "mirrorOverlay")
    }

    private var extraControls: some View {
        HStack {
            MirrorTextInput(limit: 4096, send: model.paste)
            Button { model.key(.volumeDown) } label: { Image(systemName: "speaker.minus") }.help("音量减")
            Button { model.key(.volumeUp) } label: { Image(systemName: "speaker.plus") }.help("音量加")
            Menu("按键") {
                Button("回车") { model.key(.enter) }
                Button("退格") { model.key(.backspace) }
                Button("上") { model.key(.up) }
                Button("下") { model.key(.down) }
                Button("左") { model.key(.left) }
                Button("右") { model.key(.right) }
                Divider()
                Button("通知栏") { model.key(.notifications) }
                Button("播放 / 暂停") { model.key(.playPause) }
                Button("静音切换") { model.key(.mute) }
                Button("电源键") { model.key(.power) }
            }.fixedSize()
        }.disabled(!model.inputEnabled)
    }

    private var fullScreenControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { MirrorMediaButtons(media: model.media, available: model.size != nil) }
            extraControls
            audioSwitch
            audioError
            Toggle("允许鼠标控制", isOn: Binding(get: { model.inputEnabled }, set: { model.setInput($0) }))
                .disabled(model.size == nil || !model.inputAvailable)
            ControlGroup {
                Button("返回") { model.key(.back) }
                Button("主页") { model.key(.home) }
                Button("最近应用") { model.key(.overview) }
            }.disabled(!model.inputEnabled)
            if landscape {
                Toggle("铺满屏幕（裁边）", isOn: $fillLandscape)
                    .help("横屏比例不同时，铺满会裁掉部分画面；关闭可完整显示")
            }
            Divider()
            if model.error != nil { Button("重新连接") { model.start(device: device, scanner: scanner) } }
            Button("退出全屏") {
                showsMenu = false
                controller.toggleFullScreen()
            }.disabled(controller.transitioning)
        }
        .padding(14)
        .frame(width: 272)
    }

    private struct FloatingAnchor {
        var edge: Edge
        var fraction: CGFloat
        // The ball has a 16 pt radius plus an 8 pt margin from the screen edge.
        private static let inset: CGFloat = 24

        func point(in size: CGSize) -> CGPoint {
            let w = max(0, size.width - Self.inset * 2)
            let h = max(0, size.height - Self.inset * 2)
            switch edge {
            case .top: return CGPoint(x: Self.inset + w * fraction, y: Self.inset)
            case .bottom: return CGPoint(x: Self.inset + w * fraction, y: Self.inset + h)
            case .leading: return CGPoint(x: Self.inset, y: Self.inset + h * fraction)
            case .trailing: return CGPoint(x: Self.inset + w, y: Self.inset + h * fraction)
            }
        }

        static func clamp(_ point: CGPoint, to size: CGSize) -> CGPoint {
            CGPoint(x: min(max(inset, point.x), max(inset, size.width - inset)),
                    y: min(max(inset, point.y), max(inset, size.height - inset)))
        }

        static func nearest(to point: CGPoint, in size: CGSize) -> Self {
            let p = clamp(point, to: size)
            let distances: [(Edge, CGFloat)] = [(.top, p.y), (.bottom, size.height - p.y),
                                               (.leading, p.x), (.trailing, size.width - p.x)]
            let edge = distances.min { $0.1 < $1.1 }?.0 ?? .trailing
            let horizontal = edge == .top || edge == .bottom
            let fraction = ((horizontal ? p.x : p.y) - inset) / max(1, (horizontal ? size.width : size.height) - inset * 2)
            return Self(edge: edge, fraction: fraction)
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Toggle("允许鼠标控制", isOn: Binding(get: { model.inputEnabled }, set: { model.setInput($0) }))
                    .disabled(model.size == nil || !model.inputAvailable)
                Button("返回") { model.key(.back) }.disabled(!model.inputEnabled)
                Button("主页") { model.key(.home) }.disabled(!model.inputEnabled)
                Button("最近应用") { model.key(.overview) }.disabled(!model.inputEnabled)
                Spacer()
                if model.error != nil || !model.inputAvailable { Button("重新连接") { model.start(device: device, scanner: scanner) } }
                Button("关闭") { controller.close() }
            }
            HStack {
                if let size = model.size {
                    MirrorFrameRate(media: model.media)
                    Text(verbatim: "\(size.width) × \(size.height)").monospacedDigit().accessibilityLabel(Text(verbatim: "实时画面 \(size.width) × \(size.height)"))
                }
                Spacer()
                Text(model.inputAvailable ? (model.inputEnabled ? "实时拖动 · 滚轮滑动 · 捏合或 ⌘+滚轮缩放" : "默认仅观看") : "控制通道已断开，可继续观看")
            }.font(.caption).foregroundStyle(.secondary)
        }
    }

    private var viewport: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                if let size = model.size {
                    let xScale = geometry.size.width / CGFloat(size.width)
                    let yScale = geometry.size.height / CGFloat(size.height)
                    let fills = controller.isFullScreen && landscape && fillLandscape
                    let scale = fills ? max(xScale, yScale) : min(xScale, yScale)
                    let displayed = CGSize(width: CGFloat(size.width) * scale, height: CGFloat(size.height) * scale)
                    picture(size: size, displayed: displayed)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                } else if let error = model.error {
                    Text(error).foregroundStyle(.white).multilineTextAlignment(.center).textSelection(.enabled).padding(24)
                } else {
                    ProgressView("等待设备画面…").tint(.white).foregroundStyle(.white)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: controller.isFullScreen ? 0 : 7))
    }

    private func picture(size: AndroidMirrorSize, displayed: CGSize) -> some View {
        MirrorGestureSurface(layer: model.layer, source: CGSize(width: size.width, height: size.height),
                             controlEnabled: model.inputEnabled && !controller.transitioning,
                             beginPointer: { model.beginPointer($0, size: size) },
                             onGesture: { gesture, _ in model.gesture(gesture, size: size) })
        .frame(width: displayed.width, height: displayed.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Android 实时画面")
    }
}
