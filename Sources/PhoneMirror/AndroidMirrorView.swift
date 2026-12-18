import MirrorCore
import AppKit
import AVFoundation
import SwiftUI

@MainActor
final class AndroidMirrorModel: ObservableObject {
    @Published private(set) var profile: AndroidVideoSettings
    let app: String?
    var codec: MirrorVideoCodec { profile.codec }
    var quality: MirrorQuality { profile.quality }
    @Published private(set) var fellBack = false
    @Published private(set) var size: AndroidMirrorSize?
    @Published private(set) var error: String?
    @Published private(set) var inputAvailable = true
    @Published private(set) var inputEnabled = false
    @Published private(set) var waitingForUSB = false
    private var reconnect: Task<Void, Never>?
    @Published private(set) var typing = false
    @Published private(set) var displayOffRequested = false
    @Published private(set) var inputHint: String?
    @Published var audioRoute: AndroidAudioRoute = .mac
    let canDuplicateAudio: Bool
    @Published private(set) var audioState = AndroidMirrorAudioState.off
    var audioEnabled: Bool { audioState == .starting || audioState == .playing }
    var audioError: String? {
        if case let .unavailable(message) = audioState {
            return audioRoute == .both ? "双端播放不可用，请检查 Android 版本与应用的音频共享权限，或切换为「仅 Mac」。" : message
        }
        return nil
    }
    let layer = AVSampleBufferDisplayLayer()
    let media = MirrorMedia()
    let game: MirrorGameMode
    private var openingGame: Task<Void, Never>?
    var preparingGame: Bool { openingGame != nil }
    @Published private(set) var changingBrightness = false
    let clipboard = MirrorClipboard(limit: 4096)
    private var session: AndroidMirrorSession?
    private let deviceID: Device.ID
    private var wantsAudio = true
    // Android routes all media on the phone, not per virtual display.
    private static let playingWindows = NSHashTable<AndroidMirrorModel>.weakObjects()
    private var peers: [AndroidMirrorModel] {
        Self.playingWindows.allObjects.filter { $0 !== self && $0.deviceID == deviceID }
    }

    init(device: Device, app: String?) {
        self.app = app
        deviceID = device.id
        game = MirrorGameMode(scope: "android.\(device.id).\(app ?? "main")")
        let version = device.systemVersion?.split(separator: ".").first.flatMap { Int($0) }
        canDuplicateAudio = version.map { $0 >= 13 } ?? true
        let data = UserDefaults.standard.data(forKey: "android.video." + device.id)
        profile = data.flatMap { try? JSONDecoder().decode(AndroidVideoSettings.self, from: $0) } ?? AndroidVideoSettings()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    func start(device: Device, scanner: DeviceScanner, quality: MirrorQuality? = nil, codec: MirrorVideoCodec? = nil, settings: AndroidVideoSettings? = nil, fallback: Bool = false) {
        stop(ending: false)
        if let settings { profile = settings }
        if let quality { profile.quality = quality; profile.custom = false }
        if let codec { profile.codec = codec; profile.encoder = nil }
        if !fallback && (quality != nil || codec != nil || settings != nil) {
            UserDefaults.standard.set(try? JSONEncoder().encode(profile), forKey: "android.video." + device.id)
        }
        fellBack = fallback
        inputAvailable = true
        error = nil
        do {
            session = try scanner.startAndroidMirror(of: device, settings: profile, app: app) { [weak self] event in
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
                    let firstFrame = self.size == nil
                    if self.size != size { self.size = size }
                    if firstFrame {
                        Self.playingWindows.add(self)
                        if self.wantsAudio && self.peers.isEmpty { self.setAudio(true) }
                    }
                case .inputReset: self.exitGame()
                case .inputUnavailable:
                    self.inputAvailable = false
                    self.setInput(false)
                case .audio(let state):
                    self.audioState = state
                    self.media.movieAudio = state == .playing ? self.session?.movieAudio : nil
                case .ended(let message):
                    if self.size == nil && (self.codec == .h265 || self.profile.encoder != nil) {
                        self.start(device: device, scanner: scanner, codec: .h264, fallback: true)
                    } else if self.size != nil, device.isUSBAndroid, self.app == nil {
                        self.waitForUSB(device, scanner: scanner, message: message)
                    } else {
                        self.finish(message)
                    }
                }
            }
        } catch {
            finish(error.localizedDescription)
        }
    }

    // Retry only after observing a real unplug. Decoder failures and an attached
    // but busy phone must not create an endless restart loop.
    private func waitForUSB(_ device: Device, scanner: DeviceScanner, message: String) {
        finish(message)
        reconnect = Task { [weak self] in
            guard await scanner.usbPresence(device) == false, !Task.isCancelled else { return }
            self?.waitingForUSB = true
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                let present = await scanner.usbPresence(device)
                guard !Task.isCancelled else { return }
                if present == true {
                    self?.start(device: device, scanner: scanner)
                    return
                }
            }
            self?.waitingForUSB = false
        }
    }

    func cancelReconnect() {
        reconnect?.cancel(); reconnect = nil
        waitingForUSB = false
    }

    private func finish(_ message: String) {
        stop()
        error = message
    }

    func stop(ending: Bool = true) {
        exitGame()
        changingBrightness = false
        let wasMirroring = size != nil
        Self.playingWindows.remove(self)
        let others = peers
        cancelReconnect()
        endTyping()
        displayOffRequested = false
        clipboard.disconnect()
        media.stop()
        if ending && wasMirroring && others.isEmpty {
            session?.stopMutingMedia()
        } else {
            session?.stop()
            if wasMirroring && audioEnabled, let next = others.first {
                next.audioRoute = audioRoute
                next.setAudio(true)
            }
        }
        session = nil
        audioState = .off
        inputEnabled = false
        size = nil
        layer.clearMirrorImage()
    }

    func setAudio(_ enabled: Bool) {
        guard size != nil, audioState != .stopping else { return }
        if enabled && peers.contains(where: { $0.audioEnabled || $0.audioState == .stopping }) {
            audioState = .unavailable("这台手机已在另一个投屏窗口转发声音。")
            return
        }
        wantsAudio = enabled
        session?.setAudioPlayback(enabled, route: audioRoute)
    }

    func endTyping() {
        typing = false
        inputHint = nil
    }

    @discardableResult func perform(_ action: AndroidKeyboard) -> Bool {
        if action == .toggleAudio { setAudio(!audioEnabled); return true }
        guard game.mode == .idle else { return false }
        guard inputEnabled else { return false }
        switch action {
        case .toggleAudio: break
        case .startGame: openGame(edit: false)
        case .toggleTyping: if typing { endTyping() } else { typing = true; inputHint = nil }
        case .endTyping: endTyping()
        case .unsupported: inputHint = "中文和表情请用 ⌘V 粘贴或点击键盘图标。"
        case .toggleDisplay:
            guard app == nil else { return false }
            if send(.display(on: displayOffRequested)) { displayOffRequested.toggle() }
        case .send(let command):
            if case .key(let key, _) = command, [.power, .sleep].contains(key) { endTyping() }
            _ = send(command)
        }
        return true
    }

    private func send(_ command: AndroidControl) -> Bool {
        let sent = session?.sendCommand(command) == true
        inputHint = sent ? nil : "当前无法发送，请结束拖动或回到手机主屏投屏窗口。"
        return sent
    }

    var canPlay: Bool { inputEnabled && (size.map { $0.width > $0.height } ?? false) }

    func openGame(edit: Bool) {
        guard canPlay, let session, game.mode == .idle, openingGame == nil else { return }
        endTyping()
        openingGame = Task { [weak self] in
            let package = await session.gamePackage()
            guard !Task.isCancelled, let self else { return }
            self.openingGame = nil
            guard self.session === session, self.canPlay, self.game.mode == .idle else { return }
            self.game.useScope("android.\(self.deviceID).\(package ?? "main")")
            if edit { self.game.edit(using: session) } else { self.startGame() }
        }
    }

    func startGame() {
        guard canPlay, let size, let session else { return }
        endTyping()
        game.start(using: session, size: CGSize(width: size.width, height: size.height))
    }

    func exitGame(keepEditor: Bool = false) {
        openingGame?.cancel()
        openingGame = nil
        if !keepEditor || game.mode != .editing { game.exit() }
    }

    func setBrightness(_ percent: Int) {
        guard let session, inputEnabled, !changingBrightness else { return }
        changingBrightness = true
        inputHint = nil
        Task { [weak self] in
            let success = (try? await session.setBrightness(percent: percent)) != nil
            guard let self, self.session === session else { return }
            self.changingBrightness = false
            if !success && self.inputEnabled { self.inputHint = "手机未接受亮度设置，熄屏投屏仍可单独使用。" }
        }
    }

    func setInput(_ enabled: Bool) {
        if !enabled { exitGame() }
        inputEnabled = enabled && inputAvailable && size != nil
        session?.setManualInput(inputEnabled)
        guard inputEnabled, let session else {
            endTyping(); displayOffRequested = false; clipboard.disconnect(); return
        }
        clipboard.connect(read: { [weak session] action, reply in
            session?.readClipboard(action, reply: reply) == true
        }, write: { [weak session] text, insert in
            session?.paste(text, insert: insert) == true
        }, select: { [weak session] in session?.selectAll() == true })
    }

    func beginPointer(_ point: CGPoint, size: AndroidMirrorSize) -> MirrorPointer? {
        guard game.mode == .idle, inputEnabled, self.size == size else { return nil }
        return session?.beginPointer(at: point, displayedSize: size)
    }

    func gesture(_ gesture: MirrorGesture, size: AndroidMirrorSize) {
        guard game.mode == .idle, inputEnabled, self.size == size else { return }
        session?.send(gesture, displayedSize: size)
    }

    func paste(_ text: String) -> Bool { inputEnabled && session?.paste(text) == true }

    func key(_ key: AndroidMirrorKey) {
        perform(.send(.key(key)))
    }
}

private final class AndroidPlaybackWindow: MirrorPlaybackWindow {
    weak var model: AndroidMirrorModel?
    override var allowsWindowShortcuts: Bool { model?.game.mode == .idle }

    private func route(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, isKeyWindow, !ignoresMouseEvents, attachedSheet == nil,
              !(firstResponder is NSTextView), let model, model.game.mode == .idle,
              let action = AndroidKeyboard.action(code: event.keyCode, flags: event.modifierFlags,
                                                  characters: event.characters, typing: model.typing) else { return false }
        guard model.inputEnabled || action == .toggleAudio else { return false }
        if event.isARepeat && !action.canRepeat { return true }
        return model.perform(action)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        route(event) || super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if isKeyWindow, attachedSheet == nil, model?.game.handle(event) == true { return }
        if !route(event) { super.sendEvent(event) }
    }
    override func resignKey() {
        model?.exitGame(keepEditor: true)
        model?.endTyping()
        super.resignKey()
    }
}

/// A standalone resizable window lets AppKit enter native macOS full screen
/// without replacing the SwiftUI view or restarting the video session.
@MainActor
final class AndroidMirrorWindow: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var isFullScreen = false
    @Published private(set) var transitioning = false
    private(set) var window: MirrorPlaybackWindow?
    private var model: AndroidMirrorModel?
    var onClose: (() -> Void)?
    var forwardingAudio: Bool { model?.audioEnabled == true }
    func stop() { model?.stop() }

    func show(device: Device, scanner: DeviceScanner, app: String? = nil) {
        let model = AndroidMirrorModel(device: device, app: app)
        let window = AndroidPlaybackWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 690),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.model = model
        window.acceptsMouseMovedEvents = true
        window.onPassThrough = { [weak model] in model?.exitGame(); model?.endTyping() }
        window.clipboard = model.clipboard
        window.title = "\(app ?? "本机实时投屏") · \(device.name)"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.minSize = NSSize(width: 610, height: 530)
        window.contentView = NSHostingView(rootView: AndroidMirrorView(device: device, scanner: scanner,
                                                                      model: model, effects: window.effects, controller: self, game: model.game))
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

    func windowWillEnterFullScreen(_ notification: Notification) {
        model?.exitGame()
        transitioning = true
        window?.effects.setFullScreen(true)
    }
    func windowWillExitFullScreen(_ notification: Notification) { model?.exitGame(); transitioning = true }
    func windowDidEnterFullScreen(_ notification: Notification) {
        isFullScreen = true
        transitioning = false
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        window?.effects.setFullScreen(false)
        isFullScreen = false
        transitioning = false
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { self.window?.effects.setFullScreen(false); transitioning = false }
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
    @ObservedObject var effects: MirrorWindowEffects
    @ObservedObject var controller: AndroidMirrorWindow
    @ObservedObject var game: MirrorGameMode
    @State private var recording = false
    @State private var showVideo = false
    @State private var showFiles = false
    @State private var floatingAnchor = FloatingAnchor(edge: .trailing, fraction: 0.2)
    @GestureState private var floatingDrag = CGSize.zero
    @State private var showsMenu = false
    @State private var fillLandscape = false

    private var landscape: Bool { model.size.map { $0.width > $0.height } ?? false }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 10) {
                if !controller.isFullScreen && game.mode == .idle {
                    HStack {
                        Text("\(model.app ?? "本机实时投屏") · \(device.name)").font(.title2.bold()).lineLimit(1)
                        Spacer()
                        MirrorMediaButtons(media: model.media, available: model.size != nil)
                        MirrorWindowButtons(effects: effects).disabled(controller.transitioning)
                        audioSwitch
                        fullScreenButton
                    }
                    HStack {
                        Button { showFiles = true } label: { Image(systemName: "folder") }.help("管理手机文件，也可拖入文件或 APK")
                        Button { showVideo = true } label: { Image(systemName: "slider.horizontal.3") }.help("自定义参数与检测编码器").disabled(recording)
                        Picker("画质", selection: Binding(get: { model.profile.custom ? nil : model.quality }, set: { preset in
                            if let preset { model.start(device: device, scanner: scanner, quality: preset) }
                            else { showVideo = true }
                        })) {
                            ForEach(MirrorQuality.allCases, id: \.self) { item in Text(item.rawValue).tag(Optional(item)) }
                            Text("自定义").tag(MirrorQuality?.none)
                        }.labelsHidden().fixedSize().disabled(recording)
                        .help("切换会重连，需重新开启控制")
                        Picker("编码", selection: Binding(get: { model.codec }, set: {
                            if $0 != model.codec { model.start(device: device, scanner: scanner, codec: $0) }
                        })) {
                            ForEach(MirrorVideoCodec.allCases, id: \.self) { Text($0.label) }
                        }.labelsHidden().fixedSize().disabled(recording)
                        .help("H.265 未能启动时自动重试 H.264；切换会重连并关闭控制")
                        if device.isWiFiAndroid { Image(systemName: "wifi").help("无线 ADB") }
                        Spacer()
                        extraControls
                    }
                    if model.fellBack { Text("所选编码器启动失败，本次已切回默认 H.264。").font(.caption).foregroundStyle(.secondary) }
                    audioError
                }
                viewport.overlay(alignment: .top) { ClipboardNotice(clipboard: model.clipboard) }
                    .overlay(alignment: .bottom) {
                        if model.typing || model.displayOffRequested || model.inputHint != nil {
                            VStack(spacing: 3) {
                                if let hint = model.inputHint { Text(hint) }
                                if model.typing { Text("键盘直输 · Esc 退出") }
                                if model.displayOffRequested { Text("熄屏投屏 · ⌥D 恢复手机屏幕") }
                            }.font(.caption).foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 6)
                                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
                                .padding(8).allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: .top) {
                        if game.mode == .playing {
                            Text("\(game.profile)  ·  Esc 释放鼠标").font(.caption).foregroundStyle(.white)
                                .padding(6).background(.black.opacity(0.55), in: Capsule()).padding(6).allowsHitTesting(false)
                        }
                    }
                if game.mode == .editing { GameEditorBar(game: game, start: startGame) }
                else if !controller.isFullScreen && game.mode == .idle { controls }
            }
            .padding(controller.isFullScreen ? 0 : 20)

            if controller.isFullScreen && game.mode == .idle { floatingMenu }
        }
        .background { if controller.isFullScreen { Color.black.ignoresSafeArea() } }
        .frame(minWidth: 610, idealWidth: 720, minHeight: 530, idealHeight: 690)
        .modifier(AndroidDrop(device: device, scanner: scanner))
        .sheet(isPresented: $showFiles) { AndroidFilesSheet(device: device, scanner: scanner) }
        .sheet(isPresented: $showVideo) {
            AndroidVideoSheet(device: device, scanner: scanner, profile: model.profile) {
                model.start(device: device, scanner: scanner, settings: $0)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            model.exitGame(keepEditor: true)
        }
        .onDisappear { model.exitGame() }
        .onExitCommand {
            if game.mode != .idle || model.preparingGame { model.exitGame() }
            else if model.typing { model.endTyping() }
            else if showsMenu { showsMenu = false }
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
                .help("在 Mac 播放手机声音（⌥M）。关闭最后一个窗口时将暂停媒体并将手机媒体音量设为 0。")
            Menu {
                Picker("声音输出", selection: $model.audioRoute) {
                    Text("仅 Mac").tag(AndroidAudioRoute.mac)
                    Text("手机和 Mac（Android 13+）").tag(AndroidAudioRoute.both).disabled(!model.canDuplicateAudio)
                }.pickerStyle(.inline)
            } label: {
                Image(systemName: model.audioRoute == .both ? "hifispeaker.2" : "speaker.wave.2")
            }.fixedSize().disabled(model.audioEnabled || model.audioState == .stopping)
                .help("声音输出：\(model.audioRoute.rawValue)。关闭声音后可切换；部分应用不支持双端播放。")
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

    private func startGame() {
        guard controller.window?.isKeyWindow == true, !controller.transitioning else { return }
        model.startGame()
    }

    private var gameButtons: some View {
        HStack(spacing: 5) {
            Button {
                showsMenu = false
                model.openGame(edit: true)
            } label: { Label("游戏模式", systemImage: "gamecontroller") }
            .accessibilityIdentifier("androidGameEditor")
            Button {
                showsMenu = false
                model.openGame(edit: false)
            } label: { Image(systemName: "play.fill") }
            .accessibilityLabel("开始游戏").help("开始游戏（⌥G），按 Esc 释放鼠标")
        }
        .disabled(!model.canPlay || controller.transitioning)
        .help("横屏并开启鼠标控制后，编辑游戏键位或使用已保存的布局。")
    }

    private var extraControls: some View {
        HStack {
            Button { model.perform(.toggleTyping) } label: {
                Image(systemName: "character.cursor.ibeam").foregroundStyle(model.typing ? Color.accentColor : .primary)
            }.help("键盘直输（⌥K），按 Esc 退出。中文和表情请用 ⌘V。")
            MirrorTextInput(limit: 4096, send: model.paste)
            Button { model.key(.volumeDown) } label: { Image(systemName: "speaker.minus") }.help("音量减（⌥↓）")
            Button { model.key(.volumeUp) } label: { Image(systemName: "speaker.plus") }.help("音量加（⌥↑）")
            Menu("按键") {
                Button(model.typing ? "退出键盘直输   ⌥K" : "键盘直输   ⌥K") { model.perform(.toggleTyping) }
                Button("撤销   ⌘Z") { model.perform(.send(.undo)) }
                Button("重做   ⇧⌘Z") { model.perform(.send(.redo)) }
                Divider()
                Button("回车") { model.key(.enter) }
                Button("退格") { model.key(.backspace) }
                Button("上") { model.key(.up) }
                Button("下") { model.key(.down) }
                Button("左") { model.key(.left) }
                Button("右") { model.key(.right) }
                Divider()
                if model.app == nil {
                    Button("通知栏   ⌥N") { model.perform(.send(.notifications)) }
                    Button("快捷设置   ⌥Q") { model.perform(.send(.quickSettings)) }
                    Button("收起面板") { model.perform(.send(.collapse)) }
                    Menu("手机亮度") {
                        ForEach([5, 15, 30, 50, 75, 100], id: \.self) { percent in
                            Button("\(percent)%") { model.setBrightness(percent) }
                        }
                    }.disabled(model.changingBrightness || model.displayOffRequested)
                    Button("旋转手机屏幕   ⌥R") { model.perform(.send(.rotate)) }
                    Divider()
                    Button(model.displayOffRequested ? "恢复手机屏幕   ⌥D" : "熄屏投屏   ⌥D") { model.perform(.toggleDisplay) }
                    Button("唤醒   ⌥U") { model.key(.wake) }
                    Button("休眠") { model.key(.sleep) }
                    Button("电源键   ⌥L") { model.key(.power) }
                    Divider()
                }
                Button("播放 / 暂停") { model.key(.playPause) }
                Button("静音切换") { model.key(.mute) }
            }.fixedSize()
        }.disabled(!model.inputEnabled)
    }

    private var fullScreenControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                MirrorMediaButtons(media: model.media, available: model.size != nil)
                MirrorClipboardMenu(clipboard: model.clipboard).disabled(!model.inputEnabled)
            }
            extraControls
            gameButtons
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
                MirrorClipboardMenu(clipboard: model.clipboard).disabled(!model.inputEnabled)
                Button("返回") { model.key(.back) }.help("返回（⌥←）").disabled(!model.inputEnabled)
                Button("主页") { model.key(.home) }.disabled(!model.inputEnabled)
                Button("最近应用") { model.key(.overview) }.help("最近应用（⌥S）").disabled(!model.inputEnabled)
                Spacer()
                if model.error != nil || !model.inputAvailable { Button("重新连接") { model.start(device: device, scanner: scanner) } }
                Button("关闭") { controller.close() }
            }
            HStack {
                if let size = model.size {
                    MirrorFrameRate(media: model.media)
                    Text(verbatim: "\(size.width) × \(size.height)").monospacedDigit().accessibilityLabel(Text(verbatim: "实时画面 \(size.width) × \(size.height)"))
                }
                gameButtons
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
                    let fills = controller.isFullScreen && landscape && fillLandscape && game.mode == .idle
                    let scale = fills ? max(xScale, yScale) : min(xScale, yScale)
                    let displayed = CGSize(width: CGFloat(size.width) * scale, height: CGFloat(size.height) * scale)
                    picture(size: size, displayed: displayed)
                        .overlay {
                            if game.mode == .editing {
                                GameLayoutOverlay(game: game, picture: CGSize(width: size.width, height: size.height))
                            }
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                } else if model.waitingForUSB {
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text("USB 已断开，正在等待原手机重新连接…")
                        Button("停止等待") { model.cancelReconnect() }
                    }.foregroundStyle(.white).environment(\.colorScheme, .dark)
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
                             controlEnabled: game.mode == .idle && model.inputEnabled && !effects.appearance.ignoresMouse && !controller.transitioning,
                             beginPointer: { model.beginPointer($0, size: size) },
                             onGesture: { gesture, _ in model.gesture(gesture, size: size) })
        .frame(width: displayed.width, height: displayed.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Android 实时画面")
    }
}
