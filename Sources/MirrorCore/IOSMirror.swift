import AVFoundation
import CoreMediaIO
import Foundation

// One clock per USB capture. A silent AVFoundation session can still report isRunning.
struct IOSUSBProgress {
    enum Action { case wait, reconnect, failed }
    private var opened: TimeInterval = 0
    private var lastFrame: TimeInterval?
    private var lastAudio: TimeInterval?
    private var retries = 0

    mutating func begin(at now: TimeInterval) {
        opened = now
        lastFrame = nil
        lastAudio = nil
    }

    mutating func frame(at now: TimeInterval) {
        if let lastFrame, now - lastFrame < 5, now - opened >= 30 { retries = 0 }
        lastFrame = now
    }

    mutating func audio(at now: TimeInterval) { lastAudio = now }

    mutating func check(at now: TimeInterval) -> Action {
        // The phone may suppress unchanged pictures. A live audio tap is a heartbeat,
        // but must never mask a missing first frame.
        if let lastFrame {
            let quiet = now - lastFrame
            guard quiet >= 5 else { return .wait }
            if let lastAudio, now - lastAudio < 5, quiet < 15 { return .wait }
        } else if now - opened < 8 { return .wait }
        guard retries < 2 else { return .failed }
        retries += 1
        return .reconnect
    }
}

public final class IOSMirrorSession: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    public enum Event {
        /// The callback runs on the capture queue. Consume or drop the frame promptly.
        case frame(CMSampleBuffer, width: Int, height: Int)
        case ended(String)
    }

    private static let enableUSBScreenDevices: OSStatus = {
        var value: UInt32 = 1
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        return CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil,
                                         UInt32(MemoryLayout.size(ofValue: value)), &value)
    }()

    private let queue = DispatchQueue(label: "com.cxapython.phonemirror.ios-mirror", qos: .userInitiated)
    private var capture = AVCaptureSession()
    private var videoOutput: AVCaptureVideoDataOutput?
    private var progress = IOSUSBProgress()
    private let serial: String
    private let callback: @Sendable (Event) -> Void
    private var discovery: AVCaptureDevice.DiscoverySession?
    private let audioTap = MirrorMovieAudio()
    private var audioOutput: AVCaptureAudioDataOutput?
    private var audioPreview: AVCaptureAudioPreviewOutput?
    private var observers: [NSObjectProtocol] = []
    private var stopped = false
    private let reconnecting: @Sendable () -> Void

    public static func start(device: Device, reconnecting: @escaping @Sendable () -> Void = {}, callback: @escaping @Sendable (Event) -> Void) throws -> IOSMirrorSession {
        guard device.platform == .ios, device.connection == .connected else {
            throw CommandError.failed("请选择已连接并信任这台 Mac 的 iPhone。")
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw CommandError.failed("请在 Mac「系统设置 → 隐私与安全性 → 相机」允许 PhoneMirror，然后重试。")
        }
        let session = IOSMirrorSession(serial: device.serial, reconnecting: reconnecting, callback: callback)
        session.queue.async { session.discover(until: .now() + .seconds(8)) }
        return session
    }

    private init(serial: String, reconnecting: @escaping @Sendable () -> Void, callback: @escaping @Sendable (Event) -> Void) {
        self.reconnecting = reconnecting
        self.serial = serial
        self.callback = callback
    }

    /// USB screen sources report the iPhone UDID as their unique ID. Never fall back to another source.
    static func matches(_ uniqueID: String, serial: String) -> Bool {
        !serial.isEmpty && uniqueID.caseInsensitiveCompare(serial) == .orderedSame
    }

    private static func usbDiscovery() -> AVCaptureDevice.DiscoverySession {
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14, *) { types = [.external] } else { types = [.externalUnknown] }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .muxed, position: .unspecified)
    }

    // Manual USB discovery stays separate from the automatic device list.
    public static func localSources() async throws -> [Device] {
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw CommandError.failed("请在系统设置的「隐私与安全性 → 相机」允许读取 iPhone 画面。")
        }
        guard enableUSBScreenDevices == noErr else { throw CommandError.failed("无法启用 USB 屏幕来源。") }
        let discovery = usbDiscovery()
        for attempt in 0...24 {
            try Task.checkCancellation()
            let sources = discovery.devices.compactMap { source -> Device? in
                let id = source.uniqueID
                guard source.isConnected, source.hasMediaType(.muxed), Self.isPhoneID(id) else { return nil }
                return Device(platform: .ios, serial: id, name: source.localizedName, model: nil,
                              systemVersion: nil, connection: .connected, hint: nil)
            }
            if !sources.isEmpty || attempt == 24 { return sources }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        return []
    }

    static func isPhoneID(_ id: String) -> Bool {
        id.wholeMatch(of: #/^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{8}-[0-9a-fA-F]{16})$/#) != nil
    }

    private func discover(until deadline: DispatchTime) {
        guard !stopped else { return }
        let result = Self.enableUSBScreenDevices
        guard result == noErr else {
            finish("macOS 无法启用 USB 投屏来源（\(result)）。")
            return
        }
        if discovery == nil {
            discovery = Self.usbDiscovery()
        }
        if let device = discovery?.devices.first(where: { $0.isConnected && Self.matches($0.uniqueID, serial: serial) }) {
            open(device)
        } else if DispatchTime.now() < deadline {
            queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in self?.discover(until: deadline) }
        } else {
            finish("macOS 未发现这台 iPhone 的 USB 投屏来源。请用数据线连接、解锁并确认信任；如果其他应用正在采集它，请先关闭。")
        }
    }

    private func open(_ device: AVCaptureDevice) {
        do {
            let input = try AVCaptureDeviceInput(device: device)
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            // Ask AVFoundation for decoded pixels, so a late frame can be dropped independently.
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            guard capture.canAddInput(input) else { throw CommandError.failed("无法连接该 iPhone 的视频来源。") }
            capture.addInput(input)
            guard capture.canAddOutput(output) else { throw CommandError.failed("无法从该 iPhone 读取视频画面。") }
            capture.addOutput(output)
            videoOutput = output
            output.setSampleBufferDelegate(self, queue: queue)
            let current = capture
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] notification in
                    guard let self, let source = notification.object as? AVCaptureDevice,
                          Self.matches(source.uniqueID, serial: self.serial) else { return }
                    self.end(current, "iPhone 已断开；重新连接并解锁后可重试。")
                },
                center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: capture, queue: nil) { [weak self] notification in
                    let detail = (notification.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription
                    self?.end(current, detail.map { "iPhone 投屏已停止：\($0)" } ?? "iPhone 投屏已停止。")
                }
            ]
            capture.startRunning()
            progress.begin(at: ProcessInfo.processInfo.systemUptime)
            monitor(current)
        } catch {
            finish(error.localizedDescription)
        }
    }

    private func monitor(_ current: AVCaptureSession) {
        queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
            guard let self, !self.stopped, self.capture === current else { return }
            switch self.progress.check(at: ProcessInfo.processInfo.systemUptime) {
            case .wait: self.monitor(current)
            case .failed:
                self.finish("USB 画面中断，自动重连未恢复。请解锁 iPhone 后重试，或改用 CoreDevice 投屏。")
            case .reconnect:
                self.reconnecting()
                self.closeCapture()
                self.capture = AVCaptureSession()
                self.queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
                    self?.discover(until: .now() + .seconds(8))
                }
            }
        }
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !stopped else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if output === audioOutput { progress.audio(at: now); audioTap.offer(sample); return }
        guard output === videoOutput, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        progress.frame(at: now)
        sample.markForImmediateDisplay()
        callback(.frame(sample, width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels)))
    }

    private func end(_ current: AVCaptureSession, _ message: String) {
        queue.async { if self.capture === current { self.finish(message) } }
    }

    public func setAudioPlayback(_ enabled: Bool) async throws -> MirrorMovieAudio? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MirrorMovieAudio?, Error>) in
            queue.async {
                continuation.resume(with: Result {
                    try self.updateAudioPlayback(enabled)
                    return self.audioOutput == nil ? nil : self.audioTap
                })
            }
        }
    }

    private func updateAudioPlayback(_ enabled: Bool) throws {
        guard enabled else {
            if let audioOutput {
                audioOutput.setSampleBufferDelegate(nil, queue: nil)
                capture.removeOutput(audioOutput)
                self.audioOutput = nil
            }
            if let audioPreview {
                audioPreview.volume = 0
                capture.removeOutput(audioPreview)
                self.audioPreview = nil
            }
            return
        }
        guard !stopped, capture.isRunning else { throw CommandError.failed("iPhone 投屏已停止。") }
        guard audioPreview == nil else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw CommandError.failed("请在 Mac「系统设置 → 隐私与安全性 → 麦克风」允许 PhoneMirror，然后重试。")
        }

        // Use the selected USB iPhone's audio on the Mac's default output. Never open another input.
        let preview = AVCaptureAudioPreviewOutput()
        preview.volume = 1
        guard capture.canAddOutput(preview) else {
            throw CommandError.failed("macOS 无法启用这台 iPhone 的 USB 声音，画面仍可使用。")
        }
        capture.addOutput(preview)
        guard preview.connection(with: .audio) != nil else {
            capture.removeOutput(preview)
            throw CommandError.failed("这台 iPhone 没有提供可播放的 USB 音频，画面仍可使用。")
        }
        audioPreview = preview
        // Only the selected phone's muxed input is in this session. If macOS
        // cannot add a second output, preserve preview and record video only.
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Int(MirrorMovieAudio.rate),
            AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        guard capture.canAddOutput(output) else { return }
        capture.addOutput(output)
        guard output.connection(with: .audio) != nil else { capture.removeOutput(output); return }
        audioOutput = output
        output.setSampleBufferDelegate(self, queue: queue)
    }

    public func stop() {
        queue.async { self.finish(nil) }
    }

    public func stopAndWait() async {
        await withCheckedContinuation { done in
            queue.async {
                self.finish(nil)
                done.resume()
            }
        }
    }

    private func finish(_ message: String?) {
        guard !stopped else { return }
        stopped = true
        closeCapture()
        if let message { callback(.ended(message)) }
    }

    private func closeCapture() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        videoOutput?.setSampleBufferDelegate(nil, queue: nil)
        videoOutput = nil
        audioOutput?.setSampleBufferDelegate(nil, queue: nil)
        audioOutput = nil
        if capture.isRunning { capture.stopRunning() }
        for input in capture.inputs { capture.removeInput(input) }
        for output in capture.outputs { capture.removeOutput(output) }
        audioPreview = nil
        discovery = nil
    }
}
