import MirrorCore
import AppKit
import AVFoundation
import Combine
import SwiftUI

/// Keep at most one pending frame while the main thread is busy resizing or switching Spaces.
private final class IOSMirrorFrames: @unchecked Sendable {
    private struct Frame {
        let sample: CMSampleBuffer
        let width: Int
        let height: Int
    }
    private let lock = NSLock()
    private var latest: Frame?
    private var scheduled = false
    private let display: @MainActor (CMSampleBuffer, Int, Int) -> Void

    init(display: @escaping @MainActor (CMSampleBuffer, Int, Int) -> Void) { self.display = display }

    func offer(_ sample: CMSampleBuffer, width: Int, height: Int) {
        lock.lock()
        latest = Frame(sample: sample, width: width, height: height)
        if scheduled { lock.unlock(); return }
        scheduled = true
        lock.unlock()
        DispatchQueue.main.async { [self] in
            lock.lock()
            let frame = latest
            latest = nil
            scheduled = false
            lock.unlock()
            if let frame { display(frame.sample, frame.width, frame.height) }
        }
    }
}

@MainActor
private final class IOSMirrorModel: ObservableObject {
    @Published private(set) var frameSize: CGSize?
    @Published private(set) var failure: String?
    @Published private(set) var audioEnabled = false
    @Published private(set) var audioBusy = false
    @Published private(set) var audioError: String?
    @Published private(set) var controlEnabled = false
    @Published private(set) var controlBusy = false
    @Published private(set) var controlError: String?
    @Published private(set) var managed = false
    var canCancel: Bool { connecting != nil && connecting?.isCancelled == false }
    @Published private(set) var sendingGesture = false
    var resolution: String? { frameSize.map { "\(Int($0.width)) × \(Int($0.height))" } }
    let layer = AVSampleBufferDisplayLayer()
    let media = MirrorMedia()
    private var session: IOSMirrorSession?
    private var attempt: Task<Void, Never>?
    private var revision = 0
    private var pendingRelease: Task<Void, Never>?
    @Published var useHID = false { didSet { controlError = nil; repairOption = nil; streamConflict = nil } }
    @Published private(set) var repairOption: IOSDeveloperImage?
    @Published private(set) var streamConflict: IOSHIDStreamConflict?
    @Published private(set) var releasingStream = false
    @Published private(set) var repairing = false
    let game = IOSGameMode()
    @Published var portOnRight = true {
        didSet { hid?.orientation = hidOrientation }
    }
    var hidOrientation: IOSHIDOrientation {
        IOSHIDOrientation(frame: frameSize ?? .zero, portOnRight: portOnRight)
    }
    private var hid: IOSHIDControl?
    private var control: IOSWDAControl?
    private var controlRevision = 0
    private var connecting: Task<Void, Never>?
    private var gestureTask: Task<Void, Never>?
    private var disconnecting: Task<Void, Never>?

    init(pendingRelease: Task<Void, Never>?) {
        self.pendingRelease = pendingRelease
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    func start(_ device: Device) {
        let previous = stop()
        failure = nil
        controlError = nil
        let expected = revision
        attempt = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
            }
            guard let self, self.revision == expected, !Task.isCancelled else { return }
            let frames = IOSMirrorFrames { [weak self] sample, width, height in
                guard let self, self.revision == expected else { return }
                self.display(sample, width: width, height: height)
            }
            do {
                self.session = try IOSMirrorSession.start(device: device) { [weak self] event in
                    switch event {
                    case let .frame(sample, width, height): frames.offer(sample, width: width, height: height)
                    case .ended(let message):
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.revision == expected else { return }
                            self.fail(message)
                        }
                    }
                }
            } catch {
                self.fail(error.localizedDescription)
            }
        }
    }

    private func display(_ sample: CMSampleBuffer, width: Int, height: Int) {
        let (renderer, status, error) = layer.mirrorRenderer
        if status == .failed {
            fail(error?.localizedDescription ?? "Mac 无法显示 iPhone 投屏画面。")
            return
        }
        guard renderer.isReadyForMoreMediaData else { return }
        renderer.enqueue(sample)
        media.display(sample)
        let size = CGSize(width: width, height: height)
        if frameSize != size {
            // Release any held fingers before changing the picture geometry. Keep
            // the USB session alive so rotating into a game needs no reconnect.
            game.exit()
            hid?.cancelInput()
            frameSize = size
            hid?.orientation = hidOrientation
        }
    }

    private func fail(_ message: String) {
        stop()
        failure = message
    }

    @discardableResult
    func stop() -> Task<Void, Never>? {
        let pending = stopControl()
        revision += 1
        attempt?.cancel()
        attempt = nil
        media.stop()
        if let session {
            pendingRelease = Task {
                await session.stopAndWait()
                await pending?.value
            }
        } else if let pending {
            pendingRelease = pending
        }
        session = nil
        audioEnabled = false
        audioBusy = false
        audioError = nil
        layer.clearMirrorImage()
        frameSize = nil
        return pendingRelease
    }

    func setAudio(_ enabled: Bool) {
        guard frameSize != nil, session != nil, !audioBusy, audioEnabled != enabled else { return }
        let expected = revision
        audioError = nil
        audioBusy = true
        Task { [weak self] in
            if enabled, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
            guard let self, self.revision == expected, let session = self.session else { return }
            defer { if self.revision == expected { self.audioBusy = false } }
            do {
                try await session.setAudioPlayback(enabled)
                if self.revision == expected { self.audioEnabled = enabled }
            } catch {
                if self.revision == expected { self.audioError = error.localizedDescription }
            }
        }
    }

    func setControl(_ enabled: Bool, for device: Device, scanner: DeviceScanner, repair: IOSDeveloperImage? = nil,
                    releasing: IOSHIDStreamConflict? = nil) {
        guard repair == nil || (useHID && repairOption == repair) else { return }
        guard releasing == nil || (enabled && useHID && streamConflict == releasing) else { return }
        streamConflict = nil
        repairOption = nil
        controlError = nil
        if !enabled { stopControl(); return }
        guard frameSize != nil, !controlEnabled, !controlBusy else { return }
        let expected = controlRevision
        if useHID {
            controlBusy = true
            repairing = repair != nil
            releasingStream = releasing != nil
            connecting = Task { [weak self] in
                let controller = IOSHIDControl()
                do {
                    try await controller.connect(device: device, repair: repair, releasing: releasing) { [weak self] in
                        guard let self, self.controlRevision == expected else { return }
                        self.controlError = "免签控制已断开，USB 画面保持只读。"
                        self.stopControl()
                    }
                    if let self, self.controlRevision == expected {
                        controller.orientation = self.hidOrientation
                        self.hid = controller
                        self.controlEnabled = true
                    } else { await controller.disconnect() }
                } catch {
                    if let self, self.controlRevision == expected {
                        self.controlError = error.localizedDescription
                        self.repairOption = error as? IOSDeveloperImage
                        self.streamConflict = error as? IOSHIDStreamConflict
                    }
                }
                self?.repairing = false
                self?.releasingStream = false
                self?.connecting = nil
                self?.controlBusy = false
            }
            return
        }
        controlBusy = true
        let signing = WDASettings.signing(device)
        connecting = Task { [weak self] in
            guard self?.controlRevision == expected else {
                self?.connecting = nil
                self?.controlBusy = false
                return
            }
            do {
                let controller = try await IOSWDAControl.connect(to: device, scanner: scanner, signing: signing)
                let managed = await controller.managesRunner
                let expiration = await controller.signingExpiration()
                if let self, self.controlRevision == expected {
                    self.managed = managed
                    if managed, let signing { WDASettings.record(expiration, for: device, signing: signing) }
                    self.control = controller
                    self.controlEnabled = true
                } else {
                    await controller.disconnect()
                }
            } catch {
                if let self, self.controlRevision == expected { self.controlError = error.localizedDescription }
            }
            self?.connecting = nil
            self?.controlBusy = false
        }
    }

    func editGame() {
        guard let hid, controlEnabled, hidOrientation != .portrait else { return }
        game.edit(using: hid)
    }

    func startGame() {
        guard let hid, controlEnabled, let frameSize else { return }
        game.start(using: hid, size: frameSize)
    }

    func beginPointer(_ point: CGPoint) -> MirrorPointer? {
        game.mode == .idle ? hid?.beginPointer(at: point) : nil
    }
    func cancelHIDInput() { hid?.cancelInput() }

    func gesture(_ gesture: MirrorGesture, source: CGSize) {
        guard frameSize == source, game.mode == .idle else { return }
        if let hid { hid.perform(gesture); return }
        _ = submit { control in
            try await control.perform(gesture, frameWidth: Int(source.width), frameHeight: Int(source.height))
        }
    }

    @discardableResult
    func send(_ input: IOSWDAControl.Input) -> Bool {
        submit { try await $0.perform(input) }
    }

    private func submit(_ action: @escaping (IOSWDAControl) async throws -> Void) -> Bool {
        guard controlEnabled, let control, gestureTask == nil else { return false }
        let expected = controlRevision
        controlError = nil
        sendingGesture = true
        gestureTask = Task { [weak self] in
            defer {
                if let self, self.controlRevision == expected {
                    self.gestureTask = nil
                    self.sendingGesture = false
                }
            }
            do {
                try await action(control)
            } catch {
                guard let self, self.controlRevision == expected, !Task.isCancelled else { return }
                self.controlError = error.localizedDescription
                if case IOSWDAError.wrongOrientation = error { return }
                if case IOSWDAError.command = error { return }
                self.stopControl()
            }
        }
        return true
    }

    @discardableResult
    private func stopControl() -> Task<Void, Never>? {
        game.exit()
        controlRevision += 1
        streamConflict = nil
        repairOption = nil
        connecting?.cancel()
        managed = false
        controlEnabled = false
        sendingGesture = false
        let gesture = gestureTask
        gestureTask?.cancel()
        gestureTask = nil
        if let controller = hid {
            hid = nil
            controller.cancelInput()
            controlBusy = true
            disconnecting = Task { [weak self] in
                await controller.disconnect()
                self?.disconnecting = nil
                self?.controlBusy = false
            }
        } else if let controller = control {
            control = nil
            controlBusy = true
            disconnecting = Task { [weak self] in
                if let gesture { await gesture.value }
                await controller.disconnect()
                self?.disconnecting = nil
                self?.controlBusy = false
            }
        }
        return disconnecting ?? connecting
    }
}

// Route events only from this mirror, without system-wide keyboard hooks.
private final class IOSPlaybackWindow: NSWindow {
    weak var game: IOSGameMode?
    override func sendEvent(_ event: NSEvent) {
        if isKeyWindow, game?.handle(event) == true { return }
        if event.type == .mouseMoved, NSEvent.pressedMouseButtons == 0,
           let mirror = delegate as? IOSMirrorWindow, mirror.isFullScreen,
           let view = contentView {
            let point = view.convert(event.locationInWindow, from: nil)
            let distance = view.isFlipped ? point.y - view.bounds.minY : view.bounds.maxY - point.y
            if (0...52).contains(distance) { mirror.topEdge.send() }
        }
        super.sendEvent(event)
    }
}

@MainActor
final class IOSMirrorWindow: NSObject, ObservableObject, NSWindowDelegate {
    fileprivate let topEdge = PassthroughSubject<Void, Never>()
    private(set) var window: NSWindow?
    private var model: IOSMirrorModel?
    @Published private(set) var pinned = false
    func pin() {
        pinned.toggle()
        window?.level = pinned ? .floating : .normal
    }
    @Published private(set) var isFullScreen = false
    @Published private(set) var transitioning = false
    var onClose: ((Task<Void, Never>?) -> Void)?

    func show(device: Device, scanner: DeviceScanner, pendingRelease: Task<Void, Never>?) {
        let model = IOSMirrorModel(pendingRelease: pendingRelease)
        let window = IOSPlaybackWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "本机实时投屏 · \(device.name)"
        window.minSize = NSSize(width: 560, height: 320)
        window.collectionBehavior = [.fullScreenPrimary]
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.game = model.game
        window.contentView = NSHostingView(rootView: IOSMirrorView(device: device, scanner: scanner, model: model, controller: self, game: model.game))
        window.delegate = self
        self.window = window
        self.model = model
        window.center()
        window.makeKeyAndOrderFront(nil)
        model.start(device)
    }

    func toggleFullScreen() { if !transitioning { window?.toggleFullScreen(nil) } }
    func close() { window?.performClose(nil) }
    func windowDidResignKey(_ notification: Notification) {
        if model?.game.mode == .playing { model?.game.exit() }
        model?.cancelHIDInput()
    }
    func windowWillEnterFullScreen(_ notification: Notification) { model?.game.exit(); transitioning = true }
    func windowWillExitFullScreen(_ notification: Notification) { model?.game.exit(); transitioning = true }
    func windowDidEnterFullScreen(_ notification: Notification) { isFullScreen = true; transitioning = false }
    func windowDidExitFullScreen(_ notification: Notification) { isFullScreen = false; transitioning = false }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { transitioning = false }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { transitioning = false }

    func finishBeforeQuit() -> Task<Void, Never>? { model?.stop() }

    func windowWillClose(_ notification: Notification) {
        onClose?(model?.stop())
        model = nil
        window = nil
        isFullScreen = false
        transitioning = false
    }
}

private struct IOSMirrorView: View {
    let device: Device
    let scanner: DeviceScanner
    @ObservedObject var model: IOSMirrorModel
    @ObservedObject var controller: IOSMirrorWindow
    @ObservedObject var game: IOSGameMode
    @State private var settingsVisible = false
    @State private var confirmRepair = false
    @State private var confirmRelease = false
    @State private var toolbarHidden = false
    @State private var hoveringToolbar = false
    @State private var revealToolbar = 0

    private struct ToolbarActivity: Equatable {
        let reveal: Int
        let held: Bool
        let controlError: String?
        let audioError: String?
    }

    private var livePointer: ((CGPoint) -> MirrorPointer?)? {
        guard model.useHID else { return nil }
        let frame = model.frameSize, orientation = model.hidOrientation
        return { point in
            guard model.frameSize == frame, model.hidOrientation == orientation else { return nil }
            return model.beginPointer(point)
        }
    }

    private var modeTitle: String {
        guard model.controlEnabled else { return "USB · 只读" }
        return model.useHID ? "USB · HID" : "USB · WDA"
    }

    var body: some View {
        VStack(spacing: 0) {
            if !controller.isFullScreen && game.mode == .idle {
                HStack {
                    Label(modeTitle, systemImage: "iphone")
                    controlSwitch
                    audioSwitch
                    Spacer()
                    Button { controller.pin() } label: { Image(systemName: controller.pinned ? "pin.fill" : "pin") }.help("窗口置顶")
                    Button("全屏") { controller.toggleFullScreen() }.disabled(controller.transitioning)
                    Button("关闭") { controller.close() }
                }
                .padding(12)
                HStack {
                    tools
                    Spacer()
                    if let resolution = model.resolution {
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                Text(resolution).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                MirrorFrameRate(media: model.media)
                            }
                            MirrorFrameRate(media: model.media)
                        }
                    }
                }.padding(.horizontal, 12).padding(.bottom, 8)
                accessoryErrors.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12)
            }
            ZStack(alignment: .topTrailing) {
                MirrorGestureSurface(layer: model.layer, source: model.frameSize,
                                     controlEnabled: model.controlEnabled && !controller.transitioning && game.mode == .idle,
                                     inputOrientation: model.useHID ? model.hidOrientation : nil,
                                     beginPointer: livePointer,
                                     onGesture: model.gesture)
                if game.mode == .editing, let picture = model.frameSize {
                    GameLayoutOverlay(game: game, picture: picture)
                } else if game.mode == .playing {
                    Text("\(game.profile)  ·  Esc 释放鼠标")
                        .font(.caption).foregroundStyle(.white).padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule()).padding(6)
                        .frame(maxWidth: .infinity, alignment: .center).allowsHitTesting(false)
                } else if controller.isFullScreen { fullScreenToolbar }
            }
            .overlay {
                // Keep the black viewport's appearance local, even before the first frame.
                Group {
                    if let failure = model.failure {
                        VStack(spacing: 12) {
                            Text(failure).multilineTextAlignment(.center).textSelection(.enabled)
                            Button("重试") { model.start(device) }
                        }.padding(24)
                    } else if model.resolution == nil {
                        ProgressView("正在连接 iPhone 画面…")
                    }
                }
                .environment(\.colorScheme, .dark)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
            if game.mode == .editing { GameEditorBar(game: game, start: startGame) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            if game.mode == .playing { game.exit() }
        }
        .onDisappear { game.exit() }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: model.repairOption) { option in
            // The switch only checks availability. Ask before replacing any image.
            confirmRepair = option != nil
        }
        .alert("为 \(device.name) 准备免签控制？", isPresented: $confirmRepair, presenting: model.repairOption) { option in
            Button("取消", role: .cancel) {}
            Button("准备并开启控制", role: .destructive) {
                model.setControl(true, for: device, scanner: scanner, repair: option)
            }
        } message: { option in
            Text(option.confirmation)
        }
        .alert("释放 \(device.name) 的 CoreDevice 屏幕流？", isPresented: $confirmRelease, presenting: model.streamConflict) { conflict in
            Button("取消", role: .cancel) {}
            Button("释放占用并重新连接", role: .destructive) {
                model.setControl(true, for: device, scanner: scanner, releasing: conflict)
            }
        } message: { conflict in
            Text((conflict.errorDescription ?? "") + "\n\n将结束这台 iPhone 上的所有 CoreDevice 音视频流，其他应用的投屏也可能中断。随后会重新连接免签 HID。")
        }
        .sheet(isPresented: $settingsVisible) {
            WDASettings(device: device, scanner: scanner, connected: model.controlEnabled, managed: model.managed) {
                model.setControl(true, for: device, scanner: scanner)
            }
        }
        .onExitCommand {
            if game.mode != .idle { game.exit() }
            else if controller.isFullScreen { controller.toggleFullScreen() }
        }
    }

    private func startGame() {
        guard controller.window?.isKeyWindow == true, !controller.transitioning else { return }
        model.startGame()
    }

    private var fullScreenToolbar: some View {
        let activity = ToolbarActivity(
            reveal: revealToolbar,
            held: hoveringToolbar || settingsVisible || confirmRepair || confirmRelease || model.streamConflict != nil || model.controlBusy || model.audioBusy,
            controlError: model.controlError, audioError: model.audioError
        )
        return VStack(alignment: .trailing, spacing: 6) {
            HStack {
                controlSwitch
                audioSwitch
                Button("退出全屏") { controller.toggleFullScreen() }.disabled(controller.transitioning)
            }
            HStack { tools }
            accessoryErrors.frame(maxWidth: 320, alignment: .trailing)
        }
        .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8)).padding(12)
        .onHover { hoveringToolbar = $0 }
        .onReceive(controller.topEdge) {
            if toolbarHidden { revealToolbar &+= 1 }
        }
        // Keep the toolbar mounted for keyboard shortcuts and popovers while hidden.
        .opacity(toolbarHidden ? 0 : 1)
        .allowsHitTesting(!toolbarHidden)
        .accessibilityHidden(toolbarHidden)
        .animation(.easeInOut(duration: 0.18), value: toolbarHidden)
        .task(id: activity) {
            toolbarHidden = false
            guard !activity.held else { return }
            let hasMessage = activity.controlError != nil || activity.audioError != nil
            do { try await Task.sleep(for: .milliseconds(hasMessage ? 6000 : 2500)) }
            catch { return }
            guard !Task.isCancelled else { return }
            toolbarHidden = true
        }
        .onDisappear { hoveringToolbar = false; toolbarHidden = false }
    }

    @ViewBuilder private var tools: some View {
        MirrorMediaButtons(media: model.media, available: model.frameSize != nil)
        if !model.controlEnabled && !model.canCancel {
            Picker("控制方式", selection: $model.useHID) {
                Text("WDA").tag(false)
                Text("免签 HID").tag(true)
            }.labelsHidden().frame(width: 108).disabled(model.controlBusy)
                .help("免签 HID（实验）：需要兼容的 iOS 27 开发者服务、USB 信任和开发者模式。横屏时按充电口位置选择方向，无需安装 WDA。")
        }
        if model.useHID, model.hidOrientation != .portrait {
            Picker("横屏方向", selection: $model.portOnRight) {
                Text("充电口朝右").tag(true)
                Text("充电口朝左").tag(false)
            }
            .labelsHidden().frame(width: 116)
            .accessibilityIdentifier("hidLandscapeDirection")
            .help("按 iPhone 充电口的位置选择。若点击落在对角，切换方向即可，无需重新连接。")
            if model.controlEnabled {
                Button("游戏模式") { model.editGame() }
                    .help("编辑游戏键位，按 Esc 退出游戏模式")
                    .accessibilityIdentifier("hidGameEditor")
                Button(action: startGame) { Image(systemName: "play.fill") }
                    .keyboardShortcut("g", modifiers: .option)
                    .help("使用已保存的键位立即锁定鼠标（⌥G），按 Esc 释放")
                    .accessibilityLabel("使用已保存的游戏键位")
            }
        }
        if model.repairOption != nil {
            Button("修复免签控制") { confirmRepair = true }.disabled(model.controlBusy)
        } else if model.canCancel && !model.repairing {
            Button("取消连接") { model.setControl(false, for: device, scanner: scanner) }
        } else if !model.useHID {
            Button("WDA 设置") { settingsVisible = true }.disabled(model.controlBusy || model.frameSize == nil)
        }
        if model.controlEnabled && !model.useHID {
            Group {
                Button("主页") { model.send(.home) }
                Button("收起键盘") { model.send(.dismissKeyboard) }
                MirrorTextInput(limit: 512) { model.send(.text($0)) }
            }.disabled(model.sendingGesture)
        }
    }

    private var audioSwitch: some View {
        Toggle("手机声音", isOn: Binding(get: { model.audioEnabled }, set: { model.setAudio($0) }))
            .toggleStyle(.switch).controlSize(.small)
            .disabled(model.frameSize == nil || model.audioBusy)
            .help("在 Mac 的默认音频输出播放这台 iPhone 的 USB 声音")
    }

    @ViewBuilder private var accessoryErrors: some View {
        if model.canCancel || model.controlError != nil || model.audioError != nil {
            VStack(alignment: .leading, spacing: 4) {
                if model.canCancel {
                    if model.releasingStream {
                        Text("正在核对并释放占用的屏幕流，随后重新连接免签 HID…")
                    } else if model.repairing {
                        Text("正在校验并准备开发者镜像、连接控制服务，请保持手机解锁，勿拔线。")
                    } else if model.useHID {
                        Text("正在检查 CoreDevice 屏幕流和触摸服务，请保持手机解锁…")
                    } else {
                        Text(WDASettings.signing(device) == nil ? "正在连接 WDA…" : "正在连接 WDA，如未启动将由 Xcode 签名安装。请保持手机解锁。")
                    }
                }
                if let error = model.controlError { Text(error).textSelection(.enabled) }
                if model.streamConflict != nil {
                    HStack {
                        Button("重新检测") { model.setControl(true, for: device, scanner: scanner) }
                        Button("释放占用并重新连接") { confirmRelease = true }
                            .accessibilityIdentifier("releaseHIDStreams")
                    }.controlSize(.small).disabled(model.controlBusy || model.frameSize == nil)
                }
                if let error = model.audioError { Text(error) }
            }
            .font(.caption).foregroundStyle(.secondary).padding(.bottom, 8)
        }
    }

    private var controlSwitch: some View {
        HStack(spacing: 6) {
            Toggle("允许鼠标控制", isOn: Binding(get: { model.controlEnabled },
                                               set: { model.setControl($0, for: device, scanner: scanner) }))
                .toggleStyle(.switch).controlSize(.small)
                .accessibilityLabel("允许鼠标控制")
                .disabled(model.frameSize == nil || model.controlBusy)
                .help(model.useHID ? "免签 HID：横竖屏实时拖动、长按、滚动和捏合；额外建立本地开发者音视频流，不保存或播放该流。" : "WDA：松开后回放拖动或长按；滚轮滑动，触控板捏合或 ⌘ + 滚轮缩放")
            if model.controlBusy || model.sendingGesture { ProgressView().controlSize(.small) }
        }
    }

}
