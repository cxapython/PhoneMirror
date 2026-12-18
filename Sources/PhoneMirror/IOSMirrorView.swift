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
final class IOSMirrorModel: ObservableObject {
    @Published private(set) var frameSize: CGSize?
    @Published private(set) var failure: String?
    @Published private(set) var videoStreamConflict: IOSHIDStreamConflict?
    @Published private(set) var releasingVideoStream = false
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
    private var wantsAudio = true
    private var deviceID: Device.ID?
    private static let playingWindows = NSHashTable<IOSMirrorModel>.weakObjects()
    private var streaming: IOSHIDControl?
    private var panelFilter: IOSVideoFilter?
    private var firstFrameTimeout: Task<Void, Never>?
    private(set) var wireless = false
    @Published private(set) var settings = IOSVideoSettings()
    var coreVideo: Bool { wireless || settings.bitrate > 0 }
    func apply(_ value: IOSVideoSettings, to device: Device) {
        guard !media.recording else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: "ios.video." + device.id)
        start(device)
    }
    func press(_ action: IOSDeviceButton) {
        guard controlEnabled, let hid, game.mode == .idle else { return }
        hid.cancelInput(); controlError = nil
        if action == .power { endTyping() }
        if action == .softwareKeyboard && !typing { toggleTyping() }
        if !hid.press(action) { controlError = "系统按键发送失败。" }
    }
    func panel(_ controlCenter: Bool) {
        guard let frameSize, controlEnabled else { return }
        cancelHIDInput()
        gesture(.systemPanel(controlCenter: controlCenter), source: frameSize)
    }
    private var attempt: Task<Void, Never>?
    private var revision = 0
    private var pendingRelease: Task<Void, Never>?
    @Published var useHID = false { didSet { controlError = nil; repairOption = nil; streamConflict = nil } }
    @Published private(set) var repairOption: IOSDeveloperImage?
    @Published private(set) var streamConflict: IOSHIDStreamConflict?
    @Published private(set) var releasingStream = false
    @Published private(set) var repairing = false
    let game = MirrorGameMode()
    let clipboard: MirrorClipboard
    @Published var landscapeMode = IOSLandscapeMode.automatic { didSet { applyOrientation() } }
    @Published private(set) var detected: IOSHIDOrientation?
    private var lastLandscape: IOSHIDOrientation?
    @Published private(set) var typing = false
    @Published private(set) var dimmed = false
    @Published private(set) var changingBrightness = false
    @Published private(set) var copying = false
    private var pasteOnReady = false
    private var keyboard = IOSKeyboard()

    var hidOrientation: IOSHIDOrientation {
        landscapeMode.resolve(frame: frameSize ?? .zero, detected: lastLandscape)
    }
    var automaticTitle: String {
        guard controlEnabled || panelFilter != nil else { return "自动识别" }
        switch detected {
        case .portRight: return "自动 · 朝右"
        case .portLeft: return "自动 · 朝左"
        default:
            if hidOrientation == .portrait { return "自动识别" }
            return lastLandscape == .portLeft ? "自动 · 暂用左" : "自动 · 暂用右"
        }
    }
    private func applyOrientation() {
        if let panelFilter {
            let direction: IOSHIDOrientation
            switch landscapeMode {
            case .automatic: direction = lastLandscape ?? .portrait
            case .left: direction = .portLeft
            case .right: direction = .portRight
            }
            panelFilter.setPanelOrientation(detected == .portrait ? .portrait : direction)
        }
        guard let hid, let frameSize, hid.orientation != hidOrientation else { return }
        hid.orientation = hidOrientation
        game.resetAfterRotation(size: frameSize)
    }

    func endTyping() {
        clipboard.cancelQueuedAction()
        pasteOnReady = false
        if typing { hid?.endKeyboard() }
        typing = false
        keyboard = IOSKeyboard()
    }

    func toggleTyping() {
        guard game.mode == .idle, controlEnabled, hid != nil else { return }
        if typing { endTyping() } else { typing = true; controlError = nil }
    }

    func handleKeyboard(_ event: NSEvent) -> Bool {
        guard typing, game.mode == .idle, let hid,
              event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged else { return false }
        if event.type == .keyDown {
            if event.keyCode == 53 { endTyping(); return true }
            if !event.modifierFlags.intersection([.command, .option]).isEmpty { return false }
            if event.isARepeat { return true } // iOS handles held keys.
        }
        if let report = keyboard.report(code: event.keyCode, type: event.type, flags: event.modifierFlags) {
            pasteOnReady = false
            if !hid.sendKeys(report) { endTyping(); controlError = "键盘发送失败，请重新开启控制。" }
        }
        return event.type != .flagsChanged && event.modifierFlags.intersection([.command, .option]).isEmpty
    }

    private func sendClipboard(_ text: String, insert: Bool) -> Bool {
        guard !copying, game.mode == .idle, controlEnabled, let hid else { return false }
        if insert && typing { keyboard = IOSKeyboard(); _ = hid.sendKeys([]) }
        guard hid.writeClipboard(text) else { return false }
        if insert { controlError = nil }
        copying = true
        pasteOnReady = insert
        return true
    }

    func toggleBrightness() {
        guard !changingBrightness, let hid else { return }
        guard hid.setDimmed(!dimmed) else { controlError = "无法发送调光指令。"; return }
        controlError = nil
        changingBrightness = true
    }

    private func receive(_ event: IOSHIDEvent) {
        switch event {
        case .orientation(let value):
            // Never flip an active game just because a poll timed out.
            if let value { lastLandscape = value == .portrait ? nil : value }
            detected = value
            applyOrientation()
        case .dimmed(let value):
            changingBrightness = false
            dimmed = value
        case .brightnessError:
            changingBrightness = false
            controlError = "iPhone 未完成调光，请检查手机亮度。"
        case .buttonError: controlError = "iPhone 未接受系统按键。"
        case .keyboardError:
            endTyping()
            controlError = "iPhone 未接受 HID 键盘输入，请检查开发者服务。"
        case .clipboardReady:
            copying = false
            if pasteOnReady && game.mode == .idle && hid?.pasteClipboard() != true {
                controlError = "文本已写入手机剪贴板，请在手机上粘贴。"
            }
            pasteOnReady = false
        case .clipboardError:
            copying = false
            pasteOnReady = false
            controlError = "iPhone 剪贴板服务不可用，未发送粘贴快捷键。"
        }
    }

    private(set) var hid: IOSHIDControl?
    private var control: IOSWDAControl?
    private var controlRevision = 0
    private var connecting: Task<Void, Never>?
    private var gestureTask: Task<Void, Never>?
    private var disconnecting: Task<Void, Never>?

    init(pendingRelease: Task<Void, Never>?, board: NSPasteboard = .general) {
        clipboard = MirrorClipboard(limit: IOSHIDControl.clipboardLimit, board: board)
        self.pendingRelease = pendingRelease
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    func start(_ device: Device, wireless: Bool? = nil, releasing: IOSHIDStreamConflict? = nil) {
        guard releasing == nil || (wireless == nil && videoStreamConflict == releasing) else { return }
        let previous = stop(ending: false)
        deviceID = device.id.lowercased()
        if let wireless { self.wireless = wireless }
        let data = UserDefaults.standard.data(forKey: "ios.video." + device.id)
        settings = data.flatMap { try? JSONDecoder().decode(IOSVideoSettings.self, from: $0) } ?? IOSVideoSettings()
        media.recordingMbps = settings.bitrate
        if coreVideo { useHID = true }
        let advanced = coreVideo
        releasingVideoStream = advanced && releasing != nil
        let filter = IOSVideoFilter(settings)
        failure = nil
        controlError = nil
        let expected = revision
        attempt = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            if !advanced && AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
            }
            guard let self, self.revision == expected, !Task.isCancelled else { return }
            let frames = IOSMirrorFrames { [weak self] sample, width, height in
                guard let self, self.revision == expected else { return }
                self.display(sample, width: width, height: height)
            }
            let callback: @Sendable (IOSMirrorSession.Event) -> Void = { [weak self] event in
                switch event {
                case let .frame(sample, _, _):
                    do {
                        guard let output = try filter.process(sample) else { return }
                        guard let pixels = output.imageBuffer else { return }
                        frames.offer(output, width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
                    } catch {
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.revision == expected else { return }
                            self.fail("无法处理 iPhone 画面，请恢复默认画质后重试。")
                        }
                    }
                case .ended(let message):
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.revision == expected else { return }
                        self.fail(message)
                    }
                }
            }
            do {
                if advanced {
                    let controller = IOSHIDControl()
                    let ended: @MainActor () -> Void = { [weak self] in
                        guard let self, self.revision == expected else { return }
                        self.fail("iPhone 屏幕连接已断开，请检查设备和网络。")
                    }
                    if self.wireless {
                        try await controller.mirrorWiFi(device, settings: self.settings, releasing: releasing,
                                                        video: callback, onExit: ended)
                    } else {
                        try await controller.mirrorUSB(device, settings: self.settings, releasing: releasing,
                                                        video: callback, onExit: ended)
                    }
                    guard self.revision == expected else { await controller.disconnect(); return }
                    self.releasingVideoStream = false
                    self.attachStream(controller, filter: filter)
                    self.firstFrameTimeout = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(10))
                        guard !Task.isCancelled, let self, self.revision == expected, self.frameSize == nil else { return }
                        self.fail("未收到可解码的 HEVC 画面。请检查手机，或恢复默认画质后使用 USB。")
                    }
                } else {
                    self.session = try IOSMirrorSession.start(device: device, callback: callback)
                }
            } catch {
                guard self.revision == expected else { return }
                self.fail(error.localizedDescription, conflict: error as? IOSHIDStreamConflict)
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
        let firstFrame = frameSize == nil
        updateFrameSize(CGSize(width: width, height: height))
        if firstFrame && wantsAudio && !coreVideo { setAudio(true) }
    }

    func updateFrameSize(_ size: CGSize) {
        if frameSize == nil { Self.playingWindows.add(self) }
        if frameSize != size {
            if panelFilter == nil && size.width <= size.height { lastLandscape = nil; detected = nil }
            // Release any held fingers before changing the picture geometry. Keep
            // the USB session alive so rotating into a game needs no reconnect.
            game.exit()
            hid?.cancelInput()
            frameSize = size
            hid?.orientation = hidOrientation
        }
    }

    private func fail(_ message: String, conflict: IOSHIDStreamConflict? = nil) {
        stop()
        failure = message
        videoStreamConflict = conflict
    }

    @discardableResult
    func stop(ending: Bool = true) -> Task<Void, Never>? {
        Self.playingWindows.remove(self)
        // Read-only mirrors must stay read-only. Pause is idempotent; volume
        // keys can adjust the ringer instead of the media stream on iPhone.
        let pause = ending && frameSize != nil && hid != nil &&
            !Self.playingWindows.allObjects.contains { $0.deviceID == deviceID }
        if pause { _ = hid?.press(.pauseMedia) }
        firstFrameTimeout?.cancel(); firstFrameTimeout = nil
        let remote = streaming
        let attached = remote != nil && remote === hid
        streaming = nil
        panelFilter = nil
        let pending = stopControl()
        let opening = attempt
        revision += 1
        attempt?.cancel()
        attempt = nil
        videoStreamConflict = nil
        releasingVideoStream = false
        media.stop()
        if let remote {
            pendingRelease = Task {
                await pending?.value
                if !attached { await remote.disconnect() }
            }
        } else if let session {
            pendingRelease = Task {
                if pause { await pending?.value }
                await session.stopAndWait()
                if !pause { await pending?.value }
            }
        } else if let pending {
            pendingRelease = pending
        } else if let opening {
            pendingRelease = Task { await opening.value }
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
        wantsAudio = enabled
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
                let tap = try await session.setAudioPlayback(enabled)
                if self.revision == expected {
                    self.audioEnabled = enabled
                    self.media.movieAudio = tap
                    if enabled && tap == nil { self.audioError = "可播放声音，但当前 USB 来源不支持录音。" }
                }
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
        if let streaming {
            guard frameSize != nil else { return }
            if enabled { attachHID(streaming) }
            else {
                if dimmed || changingBrightness { _ = streaming.setDimmed(false) }
                streaming.cancelInput(); endTyping(); streaming.endKeyboard()
                hid = nil; _ = stopControl()
            }
            return
        }
        if coreVideo { return }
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
                        self.attachHID(controller)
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

    // The stream needs interface orientation even while input is disabled.
    func attachStream(_ controller: IOSHIDControl, filter: IOSVideoFilter) {
        streaming = controller
        panelFilter = filter
        observe(controller)
    }

    private func observe(_ controller: IOSHIDControl) {
        controller.onEvent = { [weak self, weak controller] event in
            guard let self, let controller else { return }
            if self.hid === controller { self.receive(event) }
            else if self.streaming === controller, case .orientation = event { self.receive(event) }
        }
    }

    func attachHID(_ controller: IOSHIDControl) {
        hid = controller
        controller.orientation = hidOrientation
        clipboard.connect(read: { [weak self] action, reply in
            guard let self, !self.copying, self.game.mode == .idle, let hid = self.hid else { return false }
            if action != .current && self.typing { self.keyboard = IOSKeyboard(); _ = hid.sendKeys([]) }
            return hid.readClipboard(action, reply: reply)
        }, write: { [weak self] text, insert in
            self?.sendClipboard(text, insert: insert) == true
        }, select: { [weak self] in
            guard let self, self.game.mode == .idle, let hid = self.hid else { return false }
            self.keyboard = IOSKeyboard()
            return hid.selectAll()
        })
        if controller !== streaming { observe(controller) }
        controlEnabled = true
    }

    func editGame() {
        guard let hid, controlEnabled, hidOrientation != .portrait else { return }
        endTyping()
        game.edit(using: hid)
    }

    func startGame() {
        guard let hid, controlEnabled, let frameSize else { return }
        endTyping()
        game.start(using: hid, size: frameSize)
    }

    func beginPointer(_ point: CGPoint) -> MirrorPointer? {
        pasteOnReady = false
        return game.mode == .idle ? hid?.beginPointer(at: point) : nil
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
        endTyping()
        clipboard.disconnect()
        if streaming == nil { detected = nil; lastLandscape = nil }
        dimmed = false
        changingBrightness = false
        copying = false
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
private final class IOSPlaybackWindow: MirrorPlaybackWindow {
    override var allowsWindowShortcuts: Bool { model?.game.mode == .idle }
    weak var model: IOSMirrorModel?
    private var routesInput: Bool {
        isKeyWindow && !ignoresMouseEvents && attachedSheet == nil && !(firstResponder is NSTextView)
    }
    override func sendEvent(_ event: NSEvent) {
        if isKeyWindow, model?.game.handle(event) == true { return }
        if routesInput, model?.handleKeyboard(event) == true { return }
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
    private(set) var window: MirrorPlaybackWindow?
    private var model: IOSMirrorModel?
    @Published private(set) var isFullScreen = false
    @Published private(set) var transitioning = false
    var onClose: ((Task<Void, Never>?) -> Void)?

    func show(device: Device, scanner: DeviceScanner, pendingRelease: Task<Void, Never>?, wireless: Bool = false) {
        let model = IOSMirrorModel(pendingRelease: pendingRelease)
        let window = IOSPlaybackWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = (wireless ? "Wi-Fi 投屏 · " : "本机实时投屏 · ") + device.name
        window.minSize = NSSize(width: 560, height: 320)
        window.collectionBehavior = [.fullScreenPrimary]
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.clipboard = model.clipboard
        window.model = model
        window.onPassThrough = { [weak model] in
            model?.game.exit()
            model?.endTyping()
            model?.cancelHIDInput()
        }
        window.contentView = NSHostingView(rootView: IOSMirrorView(device: device, scanner: scanner, model: model, effects: window.effects, controller: self, game: model.game))
        window.delegate = self
        self.window = window
        self.model = model
        window.center()
        window.makeKeyAndOrderFront(nil)
        model.start(device, wireless: wireless)
    }

    func toggleFullScreen() { if !transitioning { window?.toggleFullScreen(nil) } }
    func close() { window?.performClose(nil) }
    func windowDidResignKey(_ notification: Notification) {
        if model?.game.mode == .playing { model?.game.exit() }
        model?.endTyping()
        model?.cancelHIDInput()
    }
    func windowWillEnterFullScreen(_ notification: Notification) {
        transitioning = true
        model?.game.exit()
        window?.effects.setFullScreen(true)
    }
    func windowWillExitFullScreen(_ notification: Notification) { model?.game.exit(); transitioning = true }
    func windowDidEnterFullScreen(_ notification: Notification) { isFullScreen = true; transitioning = false }
    func windowDidExitFullScreen(_ notification: Notification) {
        window?.effects.setFullScreen(false)
        isFullScreen = false
        transitioning = false
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { self.window?.effects.setFullScreen(false); transitioning = false }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { transitioning = false }

    var canPauseMedia: Bool { model?.hid != nil && model?.frameSize != nil }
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
    @ObservedObject var effects: MirrorWindowEffects
    @ObservedObject var controller: IOSMirrorWindow
    @ObservedObject var game: MirrorGameMode
    @State private var settingsVisible = false
    @State private var qualityVisible = false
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
        if model.wireless { return model.controlEnabled ? "Wi-Fi · HID" : "Wi-Fi · 只读" }
        guard model.controlEnabled else { return "USB · 只读" }
        return model.useHID ? "USB · HID" : "USB · WDA"
    }

    var body: some View {
        VStack(spacing: 0) {
            if !controller.isFullScreen && game.mode == .idle {
                HStack {
                    Label(modeTitle, systemImage: "iphone")
                    controlSwitch
                    if !model.coreVideo { audioSwitch }
                    Spacer()
                    MirrorWindowButtons(effects: effects).disabled(controller.transitioning)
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
                }.controlSize(.small).padding(.horizontal, 12).padding(.bottom, 8)
                accessoryErrors.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12)
            }
            ZStack(alignment: .topTrailing) {
                MirrorGestureSurface(layer: model.layer, source: model.frameSize,
                                     controlEnabled: model.controlEnabled && !effects.appearance.ignoresMouse && !controller.transitioning && game.mode == .idle,
                                     inputOrientation: model.useHID ? model.hidOrientation : nil,
                                     beginPointer: livePointer,
                                     onGesture: model.gesture)
                if model.typing && game.mode == .idle {
                    Text("键盘直输 · Esc 退出")
                        .font(.caption).foregroundStyle(.white).padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.black.opacity(0.6), in: Capsule()).padding(6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).allowsHitTesting(false)
                }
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
                            if model.videoStreamConflict != nil {
                                HStack {
                                    Button("重新检测") { model.start(device) }
                                    Button("释放占用并重新连接") { confirmRelease = true }
                                        .accessibilityIdentifier("releaseVideoStreams")
                                }
                            } else {
                                Button("重试") { model.start(device) }
                            }
                        }.padding(24)
                    } else if model.resolution == nil {
                        ProgressView(model.releasingVideoStream ? "正在核对并释放占用的屏幕流…" : "正在连接 iPhone 画面…")
                    }
                }
                .environment(\.colorScheme, .dark)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
            .overlay(alignment: .top) { ClipboardNotice(clipboard: model.clipboard) }
            if game.mode == .editing { GameEditorBar(game: game, start: startGame) }
        }
        .modifier(IOSShareDrop(device: device, scanner: scanner, wireless: model.wireless))
        .sheet(isPresented: $qualityVisible) {
            IOSVideoSheet(wireless: model.wireless, settings: model.settings) { model.apply($0, to: device) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            model.endTyping()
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
        .alert("释放 \(device.name) 的 CoreDevice 屏幕流？", isPresented: $confirmRelease, presenting: model.videoStreamConflict ?? model.streamConflict) { conflict in
            Button("取消", role: .cancel) {}
            Button("释放占用并重新连接", role: .destructive) {
                if model.videoStreamConflict == conflict { model.start(device, releasing: conflict) }
                else { model.setControl(true, for: device, scanner: scanner, releasing: conflict) }
            }
        } message: { conflict in
            let reconnect = model.videoStreamConflict == conflict ? "随后会重新连接投屏。" : "随后会重新连接免签 HID。"
            Text((conflict.errorDescription ?? "") + "\n\n将结束这台 iPhone 上的所有 CoreDevice 音视频流，其他应用的投屏也可能中断。" + reconnect)
        }
        .sheet(isPresented: $settingsVisible) {
            WDASettings(device: device, scanner: scanner, connected: model.controlEnabled, managed: model.managed) {
                model.setControl(true, for: device, scanner: scanner)
            }
        }
        .onExitCommand {
            if model.typing { model.endTyping() }
            else if game.mode != .idle { game.exit() }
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
                if !model.coreVideo { audioSwitch }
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
        Button { qualityVisible = true } label: { Image(systemName: "slider.horizontal.3") }
            .help("画质、帧率和码率").disabled(model.controlBusy || model.media.recording)
        if model.controlEnabled {
            Menu {
                if model.useHID {
                    Button("唤醒 / 锁屏") { model.press(.power) }.keyboardShortcut("l", modifiers: .option)
                    Button("主页") { model.press(.home) }
                    Button("显示 / 隐藏软键盘") { model.press(.softwareKeyboard) }.keyboardShortcut("k", modifiers: .command)
                    Divider()
                }
                Button("通知中心") { model.panel(false) }
                Button("控制中心") { model.panel(true) }
            } label: { Image(systemName: "switch.2") }.fixedSize().help("iPhone 系统操作")
        }
        if !model.coreVideo && !model.controlEnabled && !model.canCancel {
            Picker("控制方式", selection: $model.useHID) {
                Text("WDA").tag(false)
                Text("免签 HID").tag(true)
            }.labelsHidden().frame(width: 108).disabled(model.controlBusy)
                .help("免签 HID（实验）：需要兼容的 iOS 27 开发者服务、USB 信任和开发者模式。横屏方向自动识别，无需安装 WDA。")
        }
        if model.useHID, model.controlEnabled {
            Button { model.toggleTyping() } label: {
                Image(systemName: model.typing ? "keyboard.fill" : "keyboard")
                    .foregroundStyle(model.typing ? Color.accentColor : Color.primary)
            }
            .keyboardShortcut("k", modifiers: .option)
            .accessibilityLabel(model.typing ? "关闭键盘输入" : "开启键盘输入")
            .help("键盘直输（⌥K）：先点击手机输入框，使用 iPhone 的硬件键盘布局。Esc 退出。")
            MirrorClipboardMenu(clipboard: model.clipboard)
            Button { model.toggleBrightness() } label: {
                Image(systemName: model.changingBrightness ? "hourglass" : model.dimmed ? "sun.max.fill" : "sun.min")
            }
            .keyboardShortcut("d", modifiers: .option).disabled(model.changingBrightness)
            .accessibilityLabel(model.dimmed ? "调亮手机" : "调暗手机")
            .help(model.dimmed ? "调亮 iPhone 四档（⌥D），不恢复精确原值" : "调暗 iPhone（⌥D），不改变 Mac 画面亮度")
        }
        if model.useHID, model.hidOrientation != .portrait || (model.coreVideo && model.detected == nil) {
            Picker("横屏方向", selection: $model.landscapeMode) {
                Text(model.automaticTitle).tag(IOSLandscapeMode.automatic)
                Text("充电口朝右").tag(IOSLandscapeMode.right)
                Text("充电口朝左").tag(IOSLandscapeMode.left)
            }
            .labelsHidden().frame(width: 116)
            .accessibilityIdentifier("hidLandscapeDirection")
            .help("自动跟随 iPhone 界面方向。未识别时沿用上次横屏方向，首次默认朝右，也可手动选择。")
            if model.controlEnabled, model.hidOrientation != .portrait {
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
            .help("默认在 Mac 播放 USB 声音。关闭最后一个窗口时，已开启的免签 HID 会尝试暂停媒体，不改变 iPhone 音量。")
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
                .help(model.coreVideo ? "在当前 CoreDevice 投屏会话上启用键鼠操作。" : model.useHID ? "免签 HID：横竖屏实时拖动、长按、滚动和捏合；额外建立本地开发者音视频流，不保存或播放该流。" : "WDA：松开后回放拖动或长按；滚轮滑动，触控板捏合或 ⌘ + 滚轮缩放")
            if model.controlBusy || model.sendingGesture { ProgressView().controlSize(.small) }
        }
    }

}
