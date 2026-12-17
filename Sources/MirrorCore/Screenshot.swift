import Foundation
import ImageIO
import UniformTypeIdentifiers

extension DeviceScanner {
    public func captureScreenshot(of device: Device) async throws -> Data {
        guard device.connection == .connected else { throw CommandError.failed("设备尚未连接或授权") }
        let limit = 32 << 20
        let raw: Data
        switch device.platform {
        case .android:
            let adb = try tool("adb", override: overrides.adb)
            raw = try Command.run(adb, ["-s", device.adbSerial, "exec-out", "screencap", "-p"],
                                  timeout: 8, maximumOutput: limit).requireSuccess().stdout
        case .ios:
            let capture = try tool("idevicescreenshot", override: overrides.ideviceScreenshot)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("phone-capture-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: dir) }
            // idevicescreenshot treats a filename without an extension as a prefix.
            let file = dir.appendingPathComponent("screen.png")
            let output = try Command.run(capture, ["-u", device.serial, file.path], timeout: 8)
            if output.status != 0 && (output.text + output.stderr).localizedCaseInsensitiveContains("screenshotr service") {
                throw CommandError.failed("iPhone 的开发者截图服务未就绪。当前仍可查看设备信息。")
            }
            _ = try output.requireSuccess()
            let source = try FileHandle(forReadingFrom: file)
            defer { try? source.close() }
            raw = try source.read(upToCount: limit + 1) ?? Data()
        }
        guard !raw.isEmpty, raw.count <= limit else { throw CommandError.failed("截图为空或超过 32 MB") }
        return try Self.normalizeScreenshot(raw)
    }

    static func normalizeScreenshot(_ raw: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(raw as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 20_000_000,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw CommandError.failed("设备没有返回有效的截图")
        }
        if CGImageSourceGetType(source).map({ $0 as String }) == UTType.png.identifier { return raw }
        let data = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CommandError.failed("无法创建 PNG")
        }
        CGImageDestinationAddImage(encoder, image, nil)
        guard CGImageDestinationFinalize(encoder) else { throw CommandError.failed("无法转换截图") }
        return data as Data
    }
}
