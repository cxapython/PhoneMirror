import MirrorCore
import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class MirrorMedia: ObservableObject {
    private static var pending = [UUID: Task<Void, Never>]()
    var recordingMbps = 0
    @Published var movieAudio: MirrorMovieAudio?
    private var latest: CVPixelBuffer?
    @Published private(set) var recording = false
    @Published private(set) var saving = false
    @Published private(set) var seconds = 0
    @Published private(set) var recognizing = false
    @Published private(set) var recognitionStatus: String?
    private var recognition: Task<Void, Never>?
    private var revision = 0
    private var panel: NSSavePanel?

    private var submitted = [TimeInterval]()

    func display(_ frame: CMSampleBuffer) {
        latest = frame.imageBuffer
        let now = ProcessInfo.processInfo.systemUptime
        submitted.removeFirst(submitted.prefix { $0 <= now - 1 }.count)
        submitted.append(now)
    }

    var submittedFPS: Int {
        let cutoff = ProcessInfo.processInfo.systemUptime - 1
        return submitted.lazy.filter { $0 > cutoff }.count
    }

    static func finishBeforeQuit() -> [Task<Void, Never>] { Array(pending.values) }

    func stop() {
        movieAudio = nil
        latest = nil
        submitted.removeAll()
        recognition?.cancel()
        recognition = nil
        recognitionStatus = nil
        recognizing = false
        revision += 1
        panel?.cancel(nil)
        panel = nil
        if recording { recording = false; saving = true }
    }

    private func pixels() throws -> CVPixelBuffer {
        if let latest { return latest }
        throw MediaError("暂时读不到投屏画面，请恢复窗口并重试。")
    }

    private func report(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "本机画面保存失败"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    private func stillImage() throws -> CGImage {
        let image = CIImage(cvPixelBuffer: try pixels())
        guard let cg = CIContext().createCGImage(image, from: image.extent) else { throw MediaError("截图失败。") }
        return cg
    }

    func copyText() {
        guard !recognizing else { return }
        let expected = revision
        let clipboard = NSPasteboard.general.changeCount
        recognition?.cancel()
        recognizing = true
        recognitionStatus = nil
        recognition = Task { [weak self] in
            guard let self, self.revision == expected else { return }
            do {
                let image = try self.stillImage()
                let text = try await Task.detached(priority: .userInitiated) { try MirrorOCR.text(in: image) }.value
                guard self.revision == expected, !Task.isCancelled else { return }
                if text.isEmpty { self.recognitionStatus = "未识别到文字" }
                else if clipboard != NSPasteboard.general.changeCount { self.recognitionStatus = "剪贴板已更改，未覆盖" }
                else {
                    NSPasteboard.general.clearContents()
                    self.recognitionStatus = NSPasteboard.general.setString(text, forType: .string) ? "已复制 \(text.count) 字" : "复制失败"
                }
            } catch {
                guard self.revision == expected else { return }
                self.recognitionStatus = "文字识别失败"
            }
            self.recognizing = false
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self.recognitionStatus = nil }
        }
    }

    func snapshot(copy: Bool) {
        do {
            let cg = try stillImage()
            if copy {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([NSImage(cgImage: cg, size: .zero)])
            } else {
                guard let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
                    throw MediaError("无法生成 PNG。")
                }
                choose(.png) { try png.write(to: $0, options: .atomic) }
            }
        } catch { report(error) }
    }

    private func choose(_ type: UTType, accessory: NSView? = nil, action: @escaping (URL) throws -> Void) {
        guard panel == nil else { return }
        let dialog = NSSavePanel()
        panel = dialog
        dialog.allowedContentTypes = [type]
        dialog.accessoryView = accessory
        dialog.nameFieldStringValue = "PhoneMirror-\(Int(Date().timeIntervalSince1970)).\(type.preferredFilenameExtension ?? "mov")"
        let expected = revision
        dialog.begin { [weak self] response in
            guard let self, self.revision == expected else { return }
            self.panel = nil
            guard response == .OK, let url = dialog.url else { return }
            do { try action(url) } catch { self.report(error) }
        }
    }

    func toggleRecording() {
        if recording { recording = false; saving = true; return }
        guard !saving else { return }
        let sound = NSButton(checkboxWithTitle: "同时录制手机声音", target: nil, action: nil)
        sound.isEnabled = movieAudio != nil
        sound.state = sound.isEnabled ? .on : .off
        if !sound.isEnabled { sound.title = "仅录制画面（当前窗口没有可用的手机音频）" }
        sound.sizeToFit()
        choose(.quickTimeMovie, accessory: sound) { [weak self] url in
            guard let self else { return }
            let first = try pixels()
            let audio = sound.state == .on ? movieAudio : nil
            if sound.state == .on && audio == nil { throw MediaError("手机声音已断开，请重新选择录制方式。") }
            let movie = try MirrorMovie(destination: url, first: first, mbps: recordingMbps, audio: audio)
            let id = UUID()
            seconds = 0
            recording = true
            Self.pending[id] = Task { [self] in
                defer { Self.pending[id] = nil; self.saving = false; self.recording = false }
                func elapsed() -> Double { ProcessInfo.processInfo.systemUptime - movie.start }
                do {
                    try await movie.append(first, elapsed: 0)
                    while self.recording {
                        try await Task.sleep(nanoseconds: 40_000_000)
                        guard self.recording else { break }
                        if Int(elapsed()) != self.seconds { self.seconds = Int(elapsed()) }
                        if let frame = try? self.pixels() { try await movie.append(frame, elapsed: elapsed()) }
                    }
                } catch {
                    await movie.cancel()
                    self.report(error)
                    return
                }
                do { try await movie.finish(elapsed: elapsed()) } catch { self.report(error) }
            }
        }
    }
}

struct MirrorFrameRate: View {
    let media: MirrorMedia
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            Text(verbatim: "\(media.submittedFPS) FPS").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.help("过去一秒投屏窗口送给渲染器的帧数，并非屏幕刷新率。静止画面可能减少发帧。")
    }
}

struct MirrorMediaButtons: View {
    @ObservedObject var media: MirrorMedia
    let available: Bool
    var body: some View {
        Menu {
            Button("保存当前画面为 PNG…") { media.snapshot(copy: false) }
            Button("复制画面到剪贴板") { media.snapshot(copy: true) }
        } label: { Image(systemName: "camera") }
        .fixedSize().disabled(!available).help("截取投屏画面，不含窗口和工具栏")
        Button { media.copyText() } label: {
            Image(systemName: media.recognizing ? "hourglass" : "text.viewfinder")
        }
        .keyboardShortcut("c", modifiers: [.option])
        .disabled(!available || media.recognizing)
        .accessibilityLabel("识别并复制画面文字")
        .help("在本机识别并复制当前手机画面文字（⌥C）")
        .overlay(alignment: .top) {
            if let status = media.recognitionStatus {
                Text(status).font(.caption).fixedSize().padding(6)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6)).offset(y: 28)
                    .allowsHitTesting(false)
            }
        }.zIndex(1)
        Button { media.toggleRecording() } label: {
            if media.recording {
                Label(String(format: "%02d:%02d", media.seconds / 60, media.seconds % 60), systemImage: "stop.circle.fill")
                    .monospacedDigit().foregroundStyle(.red)
            } else { Image(systemName: media.saving ? "hourglass" : "record.circle") }
        }
        .disabled(media.saving || (!available && !media.recording))
        .help(media.recording ? "停止并保存录屏" : (media.movieAudio == nil ? "录制画面（无声 MOV）" : "录制画面和手机声音（MOV）"))
    }
}

private struct MediaError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

extension AVSampleBufferDisplayLayer {
    var mirrorRenderer: (AVQueuedSampleBufferRendering, AVQueuedSampleBufferRenderingStatus, Error?) {
        if #available(macOS 14, *) {
            let native = sampleBufferRenderer
            return (native, native.status, native.error)
        }
        return (self, status, error)
    }

    func clearMirrorImage() {
        if #available(macOS 14, *) { sampleBufferRenderer.flush(removingDisplayedImage: true) }
        else { flushAndRemoveImage() }
    }
}
