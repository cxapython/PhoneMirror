import Darwin
import Foundation

/// Convert top-left picture coordinates to the physical digitizer's portrait axes.
/// The USB frame gives us aspect ratio, not which end of the phone is on the right.
public enum IOSHIDOrientation: Sendable {
    case portrait, portLeft, portRight

    public init(frame: CGSize, portOnRight: Bool) {
        self = frame.width > frame.height ? (portOnRight ? .portRight : .portLeft) : .portrait
    }

    func digitizerPoint(_ point: CGPoint) -> CGPoint {
        switch self {
        case .portrait: return point
        case .portLeft: return CGPoint(x: point.y, y: 1 - point.x)
        case .portRight: return CGPoint(x: 1 - point.y, y: point.x)
        }
    }
}

/// One child and one private local socket per selected USB iPhone. No WDA fallback or account access.
@MainActor
public final class IOSHIDControl {
    private static let recentKey = "mirror.hid.recentSessionIDs"
    private let process = Process()
    public let streamAudio = IOSStreamAudio()
    private var writer: FileHandle?
    private var replies: FileHandle?
    private var readingClipboard = false
    private var input: Task<Void, Never>?
    private var generation = 0
    private var gameTouches = false

    // The helper may sample a static orientation before connect() returns.
    private var latestOrientation: IOSHIDEvent?
    public var onEvent: (@MainActor (IOSHIDEvent) -> Void)? {
        didSet {
            if let onEvent, let latestOrientation {
                onEvent(latestOrientation)
            }
        }
    }

    private func receive(_ event: IOSHIDEvent) {
        guard writer != nil else { return }
        if case .orientation = event { latestOrientation = event }
        onEvent?(event)
    }

    public var orientation: IOSHIDOrientation = .portrait {
        willSet { if newValue != orientation { cancelInput() } }
    }

    public init() {}

    nonisolated static func executable() throws -> URL {
        #if DEBUG
        let root = (0..<3).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let url = root.appendingPathComponent(".build/coredevice/debug/phone-hid")
        #else
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/phone-hid")
        #endif
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw CommandError.failed("缺少 phone-hid。请使用完整安装包或先构建 HID 助手。")
        }
        return url
    }

    nonisolated static func failure(_ status: String) -> CommandError {
        switch status {
        case "WIFI_MISSING": return .failed("没有找到已配对的 iPhone，请确认同一 Wi-Fi、允许本地网络、解锁手机，或重新通过 USB 配置。")
        case "WIFI_KEY": return .failed("无法读取本机无线配对，请检查钥匙串或重新通过 USB 配置。")
        case "WIFI": return .failed("无线设备验证或连接失败，请检查网络、开发者模式和 USB 配对。")
        case "USB": return .failed("未找到所选 USB iPhone，请检查数据线和设备信任。")
        case "PAIR": return .failed("无法连接 CoreDevice，请解锁并信任这台 Mac，确认已开启开发者模式。")
        case "NO_SERVICES", "NO_DISPLAY", "NO_HID":
            let missing = status == "NO_SERVICES" ? "DisplayService 和 UniversalHID" : (status == "NO_HID" ? "UniversalHID" : "DisplayService")
            return .failed("当前设备开发服务缺少 \(missing)。请用支持该 iOS 版本的 Xcode 准备设备，或手动切换到 WDA。")
        case "NO_TOUCH": return .failed("CoreDevice 未提供主触摸屏，已保持只读。")
        case "BUSY": return .failed("CoreDevice 屏幕流已占用，无法核实会话标识。请结束原投屏会话后重试。")
        case "RELEASE_FAILED": return .failed("设备未能释放 CoreDevice 屏幕流。请在原应用中结束投屏后重试。")
        case "RELEASE_PENDING": return .failed("已请求释放，但设备仍报告占用。请稍后重新检测。")
        case "STREAM", "TIMEOUT": return .failed("CoreDevice 屏幕流未就绪。请保持手机解锁，检查是否正在通话或被其他应用占用。")
        default: return .failed("CoreDevice 连接中断，请检查设备和开发者模式。")
        }
    }

    nonisolated static func prepare(serial: String, helper: URL) throws {
        let check = try Command.run(helper.path, ["--check", serial], timeout: 20)
        let status = check.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if check.status == 0 && status == "AVAILABLE" { return }
        guard ["NO_SERVICES", "NO_HID", "NO_DISPLAY"].contains(status) else { throw failure(status) }
        if let xcode = WDASigning.xcodeApp(),
           let version = Bundle(url: xcode)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           let component = version.split(separator: ".").first, let major = Int(component), major >= 27 {
            let tool = xcode.appendingPathComponent("Contents/Developer/usr/bin/devicectl")
            let prepared = try Command.run(tool.path, ["device", "info", "ddiServices", "--device", serial, "--timeout", "20"], timeout: 25)
            if prepared.status == 0 {
                let retry = try Command.run(helper.path, ["--check", serial], timeout: 20)
                if retry.status == 0 && retry.text.trimmingCharacters(in: .whitespacesAndNewlines) == "AVAILABLE" { return }
            }
        }
        let option = try IOSDeveloperImage.inspect(serial: serial, helper: helper)
        throw option
    }

    // An unknown version still gets the real service check at connection time.
    public nonisolated static func supportsVersion(_ device: Device) -> Bool {
        guard let version = device.systemVersion?.split(separator: ".").first, let major = Int(version) else { return true }
        return major >= 27
    }

    public func connect(device: Device, repair: IOSDeveloperImage? = nil,
                        releasing: IOSHIDStreamConflict? = nil, onExit: @escaping @MainActor () -> Void) async throws {
        guard device.platform == .ios, device.connection == .connected, !device.serial.isEmpty else { throw Self.failure("USB") }
        guard Self.supportsVersion(device) else {
            throw CommandError.failed("此实验模式需要 iOS 27 或更高版本的开发服务，请选择 WDA。")
        }
        let helper = try Self.executable()
        let prepare = Task.detached {
            if let repair { try await repair.repair(serial: device.serial, helper: helper) }
            else { try Self.prepare(serial: device.serial, helper: helper) }
        }
        try await withTaskCancellationHandler { try await prepare.value } onCancel: { prepare.cancel() }
        try Task.checkCancellation()
        try await start(helper: helper, serial: device.serial, releasing: releasing, onExit: onExit)
    }

    func start(helper: URL, serial: String, releasing: IOSHIDStreamConflict? = nil,
               video: (@Sendable (IOSMirrorSession.Event) -> Void)? = nil, videoOptions: [String] = [], onExit: @escaping @MainActor () -> Void) async throws {
        if let releasing, releasing.serial != serial { throw Self.failure("BUSY") }
        let arguments: [String]
        if video != nil {
            guard !videoOptions.isEmpty else { throw Self.failure("WIFI_MISSING") }
            let releaseOptions = releasing.map { ["--release", $0.fingerprint] } ?? []
            arguments = [videoOptions.count == 1 ? "--usb-video" : "--wifi-mirror", serial] + releaseOptions + videoOptions
        } else if let releasing {
            arguments = ["--release-and-control", serial, releasing.fingerprint]
        } else {
            arguments = ["--control", serial]
        }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw Self.failure("USB") }
        let output = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        let reader = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        var yes: Int32 = 1
        guard setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(pair[0], F_SETFD, FD_CLOEXEC) == 0 else { throw Self.failure("DISCONNECTED") }
        let status = Pipe()
        process.executableURL = helper
        process.arguments = arguments
        process.standardInput = reader
        process.standardOutput = status
        let events = Pipe()
        process.standardError = events
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in if self?.writer != nil { onExit() } }
        }
        try process.run()
        try? reader.close()
        let response = await withTaskCancellationHandler {
            await Task.detached {
                let bytes = status.fileHandleForReading.availableData
                return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }.value
        } onCancel: {
            // EOF lets the helper unwind even a partially negotiated stream.
            shutdown(output.fileDescriptor, SHUT_WR)
        }
        let readyID = response.hasPrefix("READY ") ? UUID(uuidString: String(response.dropFirst(6))) : nil
        let recent = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
        guard !Task.isCancelled, response == "READY" || readyID != nil, process.isRunning else {
            try? output.close()
            await disconnect()
            try Task.checkCancellation()
            if let conflict = IOSHIDStreamConflict(response, serial: serial, recent: recent, changed: releasing != nil) {
                throw conflict
            }
            throw Self.failure(response)
        }
        if let readyID {
            // Only remember random client IDs, not device identifiers or stream configuration.
            UserDefaults.standard.set([readyID.uuidString] + recent.prefix(15), forKey: Self.recentKey)
        }
        if let video {
            let fd = fcntl(output.fileDescriptor, F_DUPFD_CLOEXEC, 0)
            guard fd >= 0 else { try? output.close(); await disconnect(); throw Self.failure("STREAM") }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            let request: @Sendable () -> Void = { [weak self] in
                // Serialize recovery with gestures; never interleave two socket records.
                DispatchQueue.main.async { [weak self] in _ = self?.send(Data([0x38]) + Data(count: 8)) }
            }
            let audio = streamAudio
            DispatchQueue.global(qos: .userInteractive).async {
                IOSVideoReader.run(file, requestKeyframe: request, audio: { audio.offer($0) }, deliver: video)
            }
        }
        replies = status.fileHandleForReading
        writer = output
        DispatchQueue.global(qos: .utility).async { [weak self, file = events.fileHandleForReading] in
            var parser = IOSHIDEventReader()
            while true {
                let chunk = file.availableData
                guard !chunk.isEmpty else { return }
                for event in parser.read(chunk) {
                    DispatchQueue.main.async { [weak self] in self?.receive(event) }
                }
            }
        }
    }

    nonisolated static func record(_ points: [CGPoint], orientation: IOSHIDOrientation = .portrait) -> Data? {
        guard points.count <= 2 else { return nil }
        var result = Data([UInt8(points.count)])
        for point in points {
            guard encode(point, orientation: orientation, into: &result) else { return nil }
        }
        result.append(Data(count: 9 - result.count))
        return result
    }

    nonisolated private static func encode(_ point: CGPoint, orientation: IOSHIDOrientation, into data: inout Data) -> Bool {
        guard (0...1).contains(point.x), (0...1).contains(point.y) else { return false }
        let p = orientation.digitizerPoint(point)
        for value in [p.x, p.y] {
            let n = UInt16((value * 65535).rounded())
            data.append(UInt8(truncatingIfNeeded: n))
            data.append(UInt8(n >> 8))
        }
        return true
    }

    nonisolated static func gameRecord(_ frame: HIDGameInput.Frame, orientation: IOSHIDOrientation) -> Data? {
        guard frame.count == 5 else { return nil }
        var packet = Data([0x80])
        for (identity, point) in frame.enumerated() {
            if let point {
                packet[0] |= 1 << identity
                guard encode(point, orientation: orientation, into: &packet) else { return nil }
            } else { packet.append(Data(count: 4)) }
        }
        return packet
    }

    public func sendGameFrame(_ frame: HIDGameInput.Frame) -> Bool {
        guard input == nil, let packet = Self.gameRecord(frame, orientation: orientation), send(packet) else { return false }
        gameTouches = packet[0] != 0x80
        return true
    }

    private func write(_ points: [CGPoint]) -> Bool {
        guard let packet = Self.record(points, orientation: orientation) else { return false }
        return send(packet)
    }

    func send(_ packet: Data) -> Bool {
        guard let writer else { return false }
        let count = packet.withUnsafeBytes { Darwin.send(writer.fileDescriptor, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        guard count == packet.count else {
            // A partial record cannot be retried as a fresh frame. EOF releases held contacts.
            shutdown(writer.fileDescriptor, SHUT_WR)
            return false
        }
        return true
    }

    public func beginPointer(at point: CGPoint) -> MirrorPointer? {
        guard input == nil, !gameTouches, write([point]) else { return nil }
        let pointer = MirrorPointer(start: point)
        let expected = generation
        input = Task { [weak self] in
            var last = point
            while let self, expected == self.generation {
                let sample = pointer.sample()
                if sample.point != last && !self.write([sample.point]) { break }
                last = sample.point
                if sample.ended { break }
                try? await Task.sleep(for: .milliseconds(8))
            }
            if self?.generation == expected { self?.cancelInput() }
        }
        return pointer
    }

    public func perform(_ gesture: MirrorGesture) {
        guard input == nil, !gameTouches, let start = gesture.steps.first, write(start.points) else { return }
        let expected = generation
        input = Task { [weak self] in
            defer { if self?.generation == expected { self?.cancelInput() } }
            var previous = start.points
            for step in gesture.steps.dropFirst() {
                let count = max(1, step.milliseconds / 16)
                for i in 1...count {
                    try? await Task.sleep(for: .milliseconds(step.milliseconds / count))
                    guard let self, self.generation == expected else { return }
                    let t = CGFloat(i) / CGFloat(count)
                    let points = zip(previous, step.points).map { a, b in
                        CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                    }
                    guard self.write(points) else { return }
                }
                previous = step.points
            }
        }
    }

    public func cancelInput() {
        generation += 1
        if input != nil || gameTouches { _ = write([]) }
        gameTouches = false
        input?.cancel()
        input = nil
    }

    public func readClipboard(_ action: PhoneClipboardRead, reply: @escaping PhoneClipboardReply) -> Bool {
        guard let replies, !readingClipboard,
              send(Data([0x35, action.rawValue]) + Data(count: 7)) else { return false }
        readingClipboard = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = IOSClipboardPacket.read(replies)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.replies === replies else { return }
                self.readingClipboard = false
                reply(result)
            }
        }
        return true
    }

    public func selectAll() -> Bool { send(Data([0x36]) + Data(count: 8)) }

    public func disconnect() async {
        streamAudio.stop()
        replies = nil
        onEvent = nil
        latestOrientation = nil
        cancelInput()
        if let writer { shutdown(writer.fileDescriptor, SHUT_WR) }
        try? writer?.close()
        writer = nil
        await Task.detached { [process] in
            // Allow the helper to release contacts and verify stream ownership before stopping.
            for _ in 0..<100 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }.value
    }
}
