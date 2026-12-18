import CoreMedia
import Darwin
import Foundation

public enum AndroidMirrorAudioState: Equatable, Sendable {
    case off, starting, playing, stopping, unavailable(String)
}

public enum AndroidMirrorEvent {
    case frame(CMSampleBuffer, AndroidMirrorSize, keyFrame: Bool)
    case inputReset, inputUnavailable
    case audio(AndroidMirrorAudioState)
    case ended(String)
}

public enum MirrorVideoCodec: String, Codable, CaseIterable, Sendable {
    case h264, h265
    public var label: String { self == .h264 ? "H.264" : "H.265" }
}

public enum MirrorQuality: String, Codable, CaseIterable, Sendable {
    case economy = "省流", balanced = "均衡", high = "高清", smooth = "高帧率", ultra = "120 FPS"

    var options: [String] { options(codec: .h264) }

    func options(codec: MirrorVideoCodec) -> [String] {
        let settings: (Int, Int, Int)
        switch self {
        case .economy: settings = (800, 20, 1_500_000)
        case .balanced: settings = (1280, 24, 4_000_000)
        case .high: settings = (1920, 30, 8_000_000)
        case .smooth: settings = (1280, 60, 8_000_000)
        case .ultra: settings = (1280, 120, 16_000_000)
        }
        return ["video_codec=\(codec.rawValue)", "max_size=\(settings.0)", "max_fps=\(settings.1)", "video_bit_rate=\(settings.2)"]
    }
}

extension DeviceScanner {
    @MainActor public func startAndroidMirror(of device: Device, server: URL? = nil, quality: MirrorQuality = .balanced,
        codec: MirrorVideoCodec = .h264,
        settings: AndroidVideoSettings? = nil, app: String? = nil,
        onEvent: @escaping @MainActor (AndroidMirrorEvent) -> Void) throws -> AndroidMirrorSession {
        guard device.platform == .android, device.connection == .connected else {
            throw CommandError.failed("请选择已连接并授权的 Android 设备")
        }
        let adb = try tool("adb", override: overrides.adb)
        let file = server ?? AndroidMirrorSession.locateServer()
        guard let file else { throw MirrorError.unavailable }
        if let app, !AndroidAppPackage.valid(app) { throw MirrorError.protocolError }
        var profile = AndroidVideoSettings()
        profile.codec = codec
        profile.quality = quality
        if let settings { profile = settings }
        let session = AndroidMirrorSession(adb: adb, serial: device.adbSerial, deviceID: device.id, video: try profile.options(), codec: profile.codec, app: app, server: file, onEvent: onEvent)
        try session.start()
        return session
    }
}

/// One main mirror and one window per application on each device. Stopped sessions never replay input.
public final class AndroidMirrorSession: @unchecked Sendable {
    public let movieAudio = MirrorMovieAudio()
    static let version = "5.1"
    static let serverName = "scrcpy-server-v\(version)"
    static let checksum = "7adb82c9634e015df3b34d7eef44a2a0fde4cd2a5d302a886e438e47f15c1739"
    static func locateServer() -> URL? {
        if let bundled = Bundle.main.url(forResource: serverName, withExtension: "jar") { return bundled }
        #if DEBUG
        let project = (0..<3).reduce(URL(fileURLWithPath: #filePath)) { path, _ in path.deletingLastPathComponent() }
        let local = project.appendingPathComponent("vendor/scrcpy/\(serverName).jar")
        if FileManager.default.isReadableFile(atPath: local.path) { return local }
        #endif
        return nil
    }

    private let videoQueue = DispatchQueue(label: "com.cxapython.phonemirror.android-mirror", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "com.cxapython.phonemirror.android-mirror.audio", qos: .userInitiated)
    @MainActor private static var active: [UUID: AndroidMirrorSession] = [:]
    private let id = UUID()
    private let pauseFinished = DispatchGroup()
    private var muteOnClose = false
    private let inputQueue = DispatchQueue(label: "com.cxapython.phonemirror.android-mirror.input", qos: .userInitiated)
    private let adb: String
    private let serial: String
    private let deviceID: Device.ID
    private var selector: [String] { ["-s", serial] }
    private let videoOptions: [String]
    private let app: String?
    private let codec: MirrorVideoCodec
    private let server: URL
    private let onEvent: @MainActor (AndroidMirrorEvent) -> Void
    private let lock = NSLock()
    private var stopped = false
    private var acceptingInput = false
    private var control: MirrorSocket?
    @MainActor private var readingClipboard = false
    @MainActor private var audioRun: MirrorAudioRun?
    private var currentSize: AndroidMirrorSize?
    private var sendingInput = false
    private var pendingCommands = 0
    private var displayOff = false // inputQueue only, after a successful socket write
    private var inputEpoch = 0
    private var gameTouches = AndroidGameTouches() // inputQueue only

    fileprivate init(adb: String, serial: String, deviceID: Device.ID, video: [String], codec: MirrorVideoCodec, app: String?, server: URL,
                     onEvent: @escaping @MainActor (AndroidMirrorEvent) -> Void) {
        self.adb = adb
        self.serial = serial
        self.deviceID = deviceID
        self.videoOptions = video
        self.app = app
        self.codec = codec
        self.server = server
        self.onEvent = onEvent
    }

    @MainActor fileprivate func start() throws {
        guard !Self.active.values.contains(where: {
            !$0.isStopped && $0.app == app && (deviceID == $0.deviceID || serial == $0.serial)
        }) else { throw MirrorError.busy }
        Self.active[id] = self
        videoQueue.async { [self] in
            do { try stream() }
            catch {
                if !isStopped { emit(.ended(error.localizedDescription)) }
            }
            stop()
            audioQueue.async { [self] in
                // Covers disabled, unavailable, and not-yet-started audio.
                muteIfRequested()
                DispatchQueue.main.async { Self.active[self.id] = nil }
            }
        }
    }

    /// Let the normal AppKit quit path wait for ADB forwarding and the staged file to be removed.
    @MainActor public static func finishBeforeQuit(_ reply: @escaping @MainActor () -> Void) -> Bool {
        guard !active.isEmpty else { return false }
        let group = DispatchGroup()
        for session in active.values {
            session.stop()
            group.enter()
            session.videoQueue.async { session.audioQueue.async { group.leave() } }
        }
        group.notify(queue: .main) { reply() }
        return true
    }

    /// The remote submix and the speaker may have independent volume levels.
    /// Pause media before returning the output to Android; never toggle mute.
    @MainActor public func stopMutingMedia() {
        pauseFinished.enter()
        lock.withLock { muteOnClose = true }
        stop()
        inputQueue.async { [self] in
            defer { pauseFinished.leave() }
            _ = try? adbCommand(["shell", "cmd", "media_session", "dispatch", "pause"], timeout: 1.5)
        }
    }

    private func muteIfRequested() {
        let requested = lock.withLock {
            defer { muteOnClose = false }
            return muteOnClose
        }
        guard requested else { return }
        pauseFinished.wait()
        if !Self.muteMedia(adb: adb, serial: serial) {
            NSLog("PhoneMirror: Android 未确认媒体静音，请检查手机音量。")
        }
    }

    static func muteMedia(adb: String, serial: String) -> Bool {
        // A rapid reopen may have already acquired a new remote submix. Never
        // zero its volume, or the next mirror will be silent on the Mac.
        let selector = ["-s", serial, "shell"]
        let route = "dumpsys audio | grep -A12 '^- STREAM_MUSIC:' | grep -m1 'Devices:'"
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        repeat {
            guard let output = try? Command.run(adb, selector + [route], timeout: 1).requireSuccess(),
                  output.text.contains("Devices:") else { return false }
            if !output.text.lowercased().contains("remote_submix") {
                let args = selector + ["cmd", "media_session", "volume", "--stream", "3", "--set", "0", "--get"]
                guard let result = try? Command.run(adb, args, timeout: 2).requireSuccess() else { return false }
                return result.text.contains("volume is 0 in range")
            }
            Thread.sleep(forTimeInterval: 0.08)
        } while ContinuousClock.now < deadline
        return false
    }

    public func stop() {
        lock.withLock {
            stopped = true
            acceptingInput = false
            inputEpoch += 1
            control = nil
            currentSize = nil
        }
    }

    @MainActor public func setAudioPlayback(_ enabled: Bool, route: AndroidAudioRoute = .mac) {
        guard !isStopped else { return }
        guard enabled else {
            if let audioRun {
                audioRun.cancel()
                onEvent(.audio(.stopping))
            }
            return
        }
        guard audioRun == nil else { return }
        let request = MirrorAudioRun()
        audioRun = request
        audioQueue.async { [self] in
            let state: AndroidMirrorAudioState
            do {
                try streamAudio(request, route: route)
                state = .off
            } catch let error as MirrorAudioError {
                state = .unavailable(error.localizedDescription)
            } catch {
                state = .unavailable("Android 声音未连接或已断开，画面仍可使用。")
            }
            DispatchQueue.main.async {
                guard self.audioRun === request else { return }
                self.audioRun = nil
                if !self.isStopped { self.onEvent(.audio(request.isCancelled ? .off : state)) }
            }
        }
        onEvent(.audio(.starting))
    }

    public func setManualInput(_ enabled: Bool) {
        let restore = lock.withLock { () -> MirrorSocket? in
            acceptingInput = enabled && !stopped
            inputEpoch += 1
            return acceptingInput ? nil : control
        }
        if let restore {
            inputQueue.async { [self] in
                releaseGameTouches(restore)
                guard displayOff, let packet = MirrorInput.command(.display(on: true)) else { return }
                do { try restore.write(packet); displayOff = false }
                catch { failControl(restore) }
            }
        }
    }

    public func sendKey(_ key: AndroidMirrorKey) {
        sendCommand(.key(key))
    }

    // Keep rapid keystrokes in order; never queue them behind a held pointer or
    // replay them after rotation, a reconnect, or disabling manual control.
    @discardableResult public func sendCommand(_ command: AndroidControl) -> Bool {
        guard app == nil || !command.requiresMainDisplay, let bytes = MirrorInput.command(command) else { return false }
        let task = lock.withLock { () -> (MirrorSocket, Int)? in
            guard !stopped, acceptingInput, !sendingInput, pendingCommands < 32,
                  let control, currentSize != nil else { return nil }
            pendingCommands += 1
            return (control, inputEpoch)
        }
        guard let (socket, epoch) = task else { return false }
        inputQueue.async { [self] in
            defer { lock.withLock { pendingCommands -= 1 } }
            guard lock.withLock({ !stopped && acceptingInput && control === socket && inputEpoch == epoch }) else { return }
            do {
                try socket.write(bytes)
                if case let .display(on) = command { displayOff = !on }
            } catch { failControl(socket) }
        }
        return true
    }

    public func selectAll() -> Bool {
        submit(expectedSize: nil) { socket, _, _ in try socket.write(MirrorInput.selectAll()) }
    }

    public func paste(_ text: String, insert: Bool = true) -> Bool {
        guard let packet = MirrorInput.paste(text, insert: insert) else { return false }
        return submit(expectedSize: nil) { socket, _, _ in try socket.write(packet) }
    }

    // Share the existing control socket. Serialize writes with touch reports,
    // but never make a drag wait for an empty clipboard to time out.
    @MainActor public func readClipboard(_ action: PhoneClipboardRead, reply: @escaping PhoneClipboardReply) -> Bool {
        guard !readingClipboard, let (socket, epoch) = lock.withLock({ () -> (MirrorSocket, Int)? in
            guard acceptingInput, !stopped, !sendingInput, let control, currentSize != nil else { return nil }
            return (control, inputEpoch)
        }) else { return false }
        readingClipboard = true
        let finish: @MainActor (PhoneClipboardResult) -> Void = { [self] result in
            readingClipboard = false
            let valid = lock.withLock { !stopped && acceptingInput && inputEpoch == epoch && control === socket }
            reply(valid ? result : .unavailable)
        }
        inputQueue.async { [self] in
            guard lock.withLock({ !stopped && acceptingInput && inputEpoch == epoch && control === socket }) else {
                DispatchQueue.main.async { finish(.unavailable) }
                return
            }
            do { try socket.write(AndroidClipboardPacket.request(action)) }
            catch {
                failControl(socket)
                DispatchQueue.main.async { finish(.unavailable) }
                return
            }
            DispatchQueue.global(qos: .utility).async { [self] in
                let result: PhoneClipboardResult
                var started = false
                do {
                    let deadline = MirrorSocket.now + 1
                    result = try AndroidClipboardPacket.read { count in
                        let data = try socket.read(count, deadline: started ? deadline + 2 : deadline, active: requireActive)
                        started = true
                        return data
                    }
                } catch MirrorError.connection where !started {
                    // With autosync disabled scrcpy omits replies for non-text clips.
                    result = .empty
                } catch {
                    // A partial frame cannot be safely treated as the next reply.
                    failControl(socket)
                    result = .unavailable
                }
                DispatchQueue.main.async { finish(result) }
            }
        }
        return true
    }

    /// Only look up the foreground package when the user enters game mode.
    public func gamePackage() async -> String? {
        if let app { return app }
        let query = "dumpsys window | grep 'mCurrentFocus=' | head -1"
        guard !isStopped, let line = try? adbCommand(["shell", query], timeout: 1.5).text else { return nil }
        return AndroidAppPackage.focused(in: line)
    }

    public func setBrightness(percent: Int) async throws {
        guard app == nil, (5...100).contains(percent), lock.withLock({ acceptingInput && !stopped }) else {
            throw CommandError.failed("请先在主屏投屏窗口开启控制。")
        }
        let value = String(Double(percent) / 100)
        let output = try adbCommand(["shell", "cmd", "display", "set-brightness", value], timeout: 2)
        guard output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && output.stderr.isEmpty else {
            throw CommandError.failed("设备不支持亮度调节。")
        }
    }

    /// Queue complete snapshots on the same writer as normal input. Reject a
    /// backed-up stream instead of silently dropping key-up or replaying a turn.
    public func sendGameFrame(_ frame: HIDGameInput.Frame) -> Bool {
        let task = lock.withLock { () -> (MirrorSocket, AndroidMirrorSize, Int)? in
            guard !stopped, acceptingInput, !sendingInput, pendingCommands < 12,
                  let control, let size = currentSize, size.width > size.height else { return nil }
            pendingCommands += 1
            return (control, size, inputEpoch)
        }
        guard let (socket, size, epoch) = task else { return false }
        inputQueue.async { [self] in
            defer { lock.withLock { pendingCommands -= 1 } }
            guard lock.withLock({ !stopped && acceptingInput && inputEpoch == epoch && control === socket }) else { return }
            guard let data = gameTouches.update(frame, size: size) else { failControl(socket); return }
            if !data.isEmpty {
                do { try socket.write(data) } catch { failControl(socket) }
            }
        }
        return true
    }

    public func cancelInput() {
        let socket = lock.withLock { () -> MirrorSocket? in
            inputEpoch += 1
            return control
        }
        if let socket { inputQueue.async { [self] in releaseGameTouches(socket) } }
    }

    private func releaseGameTouches(_ socket: MirrorSocket) {
        let bytes = gameTouches.release()
        guard !bytes.isEmpty else { return }
        do { try socket.write(bytes) } catch { failControl(socket) }
    }

    /// Hold a single writer slot from mouse-down through release. Slow sockets never queue stale moves.
    public func beginPointer(at point: CGPoint, displayedSize: AndroidMirrorSize) -> MirrorPointer? {
        guard displayedSize.pixel(point) != nil else { return nil }
        let pointer = MirrorPointer(start: point)
        let accepted = submit(expectedSize: displayedSize) { socket, size, active in
            try pointer.stream(size: size, active: active, write: socket.write)
        }
        return accepted ? pointer : nil
    }

    public func send(_ gesture: MirrorGesture, displayedSize: AndroidMirrorSize) {
        submit(expectedSize: displayedSize) { socket, size, active in
            try gesture.play(size: size, active: active, write: socket.write)
        }
    }

    @discardableResult
    private func submit(expectedSize: AndroidMirrorSize?,
                        _ send: @escaping @Sendable (MirrorSocket, AndroidMirrorSize, () -> Bool) throws -> Void) -> Bool {
        let task = lock.withLock { () -> (MirrorSocket, AndroidMirrorSize, Int)? in
            guard !stopped, acceptingInput, !sendingInput, let control, let currentSize,
                  (expectedSize == nil || expectedSize == currentSize) else { return nil }
            sendingInput = true
            return (control, currentSize, inputEpoch)
        }
        guard let (socket, size, epoch) = task else { return false }
        inputQueue.async { [self] in
            defer { lock.withLock { sendingInput = false } }
            let active = { self.lock.withLock { !self.stopped && self.acceptingInput && self.inputEpoch == epoch && self.currentSize == size } }
            guard active() else { return }
            do { try send(socket, size, active) }
            catch { failControl(socket) }
        }
        return true
    }

    private func failControl(_ socket: MirrorSocket) {
        let lost = lock.withLock {
            guard control === socket else { return false }
            control = nil
            acceptingInput = false
            inputEpoch += 1
            return true
        }
        if lost {
            socket.shutdown()
            emit(.inputUnavailable)
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func requireActive() throws {
        if isStopped { throw CancellationError() }
    }

    private func emit(_ event: AndroidMirrorEvent) {
        DispatchQueue.main.sync { [self] in
            if !isStopped { onEvent(event) }
        }
    }

    private func adbCommand(_ arguments: [String], timeout: TimeInterval) throws -> CommandOutput {
        try Command.run(adb, selector + arguments, timeout: timeout).requireSuccess()
    }

    private func withServer(video: Bool, control: Bool, route: AndroidAudioRoute = .mac, requireActive: () throws -> Void,
                            run: (MirrorSocket, UInt16, TimeInterval) throws -> Void) throws {
        try requireActive()
        let scid = String(format: "%08x", UInt32.random(in: 1...0x7fff_ffff))
        let remote = "/data/local/tmp/phone-scrcpy-\(scid).jar"
        defer { _ = try? adbCommand(["shell", "rm", "-f", remote], timeout: 1.5) }
        try Self.stageServer(server, adb: adb, serial: serial, remote: remote)
        try requireActive()
        let assigned = try adbCommand(["forward", "tcp:0", "localabstract:scrcpy_\(scid)"], timeout: 4)
        guard let port = UInt16(assigned.text.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
            throw MirrorError.connection
        }
        defer { _ = try? adbCommand(["forward", "--remove", "tcp:\(port)"], timeout: 1.5) }
        try requireActive()

        let finished = DispatchSemaphore(value: 0)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        let streamOptions = video
            ? videoOptions + (app == nil ? [] : ["new_display=1080x1920/360", "vd_system_decorations=false", "vd_destroy_content=true"])
            : route.options
        process.arguments = selector + ["shell", "CLASSPATH=\(remote)", "app_process", "/", "com.genymobile.scrcpy.Server",
            Self.version, "scid=\(scid)", "tunnel_forward=true", "video=\(video)", "audio=\(!video)", "control=\(control)",
            "send_device_meta=false", "send_dummy_byte=true", "send_stream_meta=true", "send_frame_meta=true",
            "clipboard_autosync=false", "power_on=false", "cleanup=\(control && app == nil)", "log_level=warn"] + streamOptions
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        // Mute as soon as the audio server exits, before ADB file/forward cleanup.
        defer { if !video { muteIfRequested() } }
        defer {
            // Let the controller consume the final lifts and EOF before
            // terminating the shell that owns the remote process.
            let didExit = video && process.isRunning && finished.wait(timeout: .now() + 0.15) == .success
            if !didExit && process.isRunning {
                process.terminate()
                if finished.wait(timeout: .now() + 0.6) == .timedOut, process.isRunning {
                    _ = Darwin.kill(process.processIdentifier, SIGKILL)
                    _ = finished.wait(timeout: .now() + 0.6)
                }
            }
        }

        let deadline = MirrorSocket.now + 10
        var firstConnection: MirrorSocket?
        while MirrorSocket.now < deadline, process.isRunning {
            try requireActive()
            do {
                let socket = try MirrorSocket(port: port, deadline: min(deadline, MirrorSocket.now + 0.7))
                if try socket.read(1, deadline: min(deadline, MirrorSocket.now + 0.7), active: requireActive) == Data([0]) {
                    firstConnection = socket
                    break
                }
            } catch { try requireActive() }
            Thread.sleep(forTimeInterval: 0.12)
        }
        guard let first = firstConnection else { throw MirrorError.connection }
        defer {
            if !video { pauseFinished.wait() }
            first.shutdown()
        }
        try run(first, port, deadline)
    }

    private func stream() throws {
        try withServer(video: true, control: true, requireActive: requireActive, run: streamVideo)
    }

    private func streamAudio(_ request: MirrorAudioRun, route: AndroidAudioRoute) throws {
        let active = {
            try self.requireActive()
            if request.isCancelled { throw CancellationError() }
        }
        // A short-lived audio-only server lets the UI stop capturing without restarting video or control.
        try withServer(video: false, control: false, route: route, requireActive: active) { socket, _, deadline in
            try MirrorAudioPCM.validateCodec(socket.read(4, deadline: deadline, active: active))
            let player = try MirrorAudioPlayer()
            defer { player.stop() }
            var first = true
            while true {
                let timeout = first ? deadline : nil
                let length = try MirrorAudioPCM.packetLength(socket.read(12, deadline: timeout, active: active))
                let pcm = try socket.read(length, deadline: timeout, active: active)
                try player.enqueue(pcm)
                movieAudio.offer(pcm)
                if first {
                    first = false
                    DispatchQueue.main.async {
                        if self.audioRun === request, !self.isStopped, !request.isCancelled {
                            self.onEvent(.audio(.playing))
                        }
                    }
                }
            }
        }
    }

    private func streamVideo(_ video: MirrorSocket, port: UInt16, deadline: TimeInterval) throws {
        let input = try MirrorSocket(port: port, deadline: min(deadline, MirrorSocket.now + 1.5))
        defer {
            lock.withLock { control = nil; currentSize = nil; inputEpoch += 1 }
            inputQueue.sync { releaseGameTouches(input) }
            input.shutdown()
        }
        try requireActive()
        if let app {
            // START_APP targets the newly created display, never the phone's default display.
            try input.write(Data([16, UInt8(app.utf8.count)]) + Data(app.utf8))
        }
        lock.withLock { if !stopped { control = input } }
        guard try video.read(4, deadline: deadline, active: requireActive) == Data(codec.rawValue.utf8) else { throw MirrorError.protocolError }
        var videoSize: AndroidMirrorSize?
        var firstFrame = true
        var parser = MirrorAnnexB(codec: codec)
        var decoder = MirrorPixelDecoder()
        while true {
            try requireActive()
            let timeout = firstFrame ? deadline : nil
            let packet = try MirrorPacket.parse(video.read(12, deadline: timeout, active: requireActive))
            switch packet {
            case .session(let size):
                lock.withLock { currentSize = nil; inputEpoch += 1 }
                if videoSize != nil {
                    inputQueue.async { [self] in releaseGameTouches(input) }
                    emit(.inputReset)
                }
                videoSize = size
                parser = MirrorAnnexB(codec: codec)
                decoder = MirrorPixelDecoder()
            case let .frame(length, pts, config, key):
                guard let videoSize else { throw MirrorError.protocolError }
                let data = try video.read(length, deadline: timeout, active: requireActive)
                if let sample = try parser.sample(data, presentationTime: pts, config: config, key: key) {
                    lock.withLock { if !stopped { currentSize = videoSize } }
                    let flags = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
                    let notSync = flags?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false
                    guard let frame = try decoder.displayFrame(sample, keyFrame: !notSync) else { continue }
                    emit(.frame(frame, videoSize, keyFrame: !notSync))
                    firstFrame = false
                }
            }
        }
    }
}

private final class MirrorSocket: @unchecked Sendable {
    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private let fd: Int32

    init(port: UInt16, deadline: TimeInterval) throws {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw MirrorError.connection }
        var ownsFD = true
        defer { if ownsFD { Darwin.close(fd) } }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw MirrorError.connection }
        var enable: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enable, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw MirrorError.connection
        }
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &enable, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) }
        }
        if result != 0 {
            guard errno == EINPROGRESS else { throw MirrorError.connection }
            try Self.pollFor(fd, Int16(POLLOUT), deadline: deadline)
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else { throw MirrorError.connection }
        }
        self.fd = fd
        ownsFD = false
    }

    deinit { Darwin.close(fd) }

    func shutdown() { _ = Darwin.shutdown(fd, SHUT_RDWR) }

    private static func pollFor(_ fd: Int32, _ events: Int16, deadline: TimeInterval?, active: () throws -> Void = {}) throws {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        while true {
            try active()
            if let deadline, Self.now >= deadline { throw MirrorError.connection }
            let result = poll(&descriptor, 1, 100)
            if result > 0 { return }
            if result < 0 && errno != EINTR { throw MirrorError.disconnected }
        }
    }

    func read(_ count: Int, deadline: TimeInterval?, active: () throws -> Void) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { raw in
            var offset = 0
            while offset < count {
                try Self.pollFor(fd, Int16(POLLIN), deadline: deadline, active: active)
                let n = recv(fd, raw.baseAddress!.advanced(by: offset), count - offset, 0)
                if n > 0 { offset += n }
                else if n == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) { throw MirrorError.disconnected }
            }
        }
        return data
    }

    func write(_ data: Data) throws {
        let deadline = Self.now + 0.45
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                try Self.pollFor(fd, Int16(POLLOUT), deadline: deadline)
                let n = send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                if n > 0 { offset += n }
                else if n == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) { throw MirrorError.disconnected }
            }
        }
    }
}
