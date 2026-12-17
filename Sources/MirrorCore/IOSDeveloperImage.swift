import Foundation

/// The normal HID connection only inspects the device. Replacing a mounted image
/// requires a separate per-device confirmation, never a stored preference.
public enum IOSDeveloperImage: String, LocalizedError, Sendable {
    case legacy = "LEGACY_17C529"
    case empty = "EMPTY"

    public var errorDescription: String? {
        switch self {
        case .legacy: return "当前镜像 17C529 不支持免签控制。点「修复免签控制」并确认后，才会尝试切换到 27B52。"
        case .empty: return "手机尚未挂载开发者镜像。请点「修复免签控制」准备 iOS 27 开发服务。"
        }
    }

    public var confirmation: String {
        let change = self == .legacy
            ? "将卸载此 iPhone 的 17C529 开发者镜像并挂载 27B52，会中断调试。请先结束 Xcode、Appium 和 StikDebug 的调试或 JIT 会话。若挂载失败，可能需要重启手机或用 Xcode 恢复开发服务。"
            : "将在所选 iPhone 上挂载 27B52 开发者镜像。"
        return "\(change)\n\n从 GitHub 的 doronz88/DeveloperDiskImage 下载约 17 MiB，校验 SHA-256 后向 Apple 提交设备个性化标识申请签名。不会安装 WDA 或升级 iOS。成功后尝试开启鼠标控制，请保持解锁和 USB 连接。"
    }

    private static let revision = "a9ae4c1c47105d195d860badf04c0e2a835b99d8"
    private static let files = ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache", "Image.dmg.cryptex_info", "Image.dmg.root_hash"]

    private static func mountedCode(serial: String, helper: URL) throws -> String {
        let output = try Command.run(helper.path, ["--ddi-info", serial], timeout: 21)
        let code = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if output.status == 0 { return code }
        switch code {
        case "DDI_OS": throw CommandError.failed("此镜像仅适用于 iOS 27。请使用兼容的 Xcode 或 WDA。")
        case "DEV_MODE": throw CommandError.failed("请在 iPhone 的隐私与安全性设置中开启开发者模式。")
        default: throw IOSHIDControl.failure(code)
        }
    }

    static func inspect(serial: String, helper: URL) throws -> Self {
        let code = try mountedCode(serial: serial, helper: helper)
        if let supported = Self(rawValue: code) { return supported }
        switch code {
        case "CURRENT_27B52": throw CommandError.failed("已挂载 27B52，但控制服务尚未就绪。请稍后重连。")
        case "OTHER": throw CommandError.failed("检测到其他开发者镜像，未替换。请用兼容的 Xcode 检查开发服务。")
        default: throw IOSHIDControl.failure(code)
        }
    }

    static func verify(folder: URL, helper: URL) throws -> Bool {
        let output = try Command.run(helper.path, ["--verify-ddi", folder.path], timeout: 12)
        return output.status == 0 && output.text.trimmingCharacters(in: .whitespacesAndNewlines) == "VERIFIED"
    }

    static func fetch(helper: URL, cacheRoot: URL? = nil) async throws -> URL {
        let fm = FileManager.default
        let root = try cacheRoot ?? fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("com.cxapython.phonemirror/DDI", isDirectory: true)
        let cache = root.appendingPathComponent(revision, isDirectory: true)
        if try verify(folder: cache, helper: helper) { return cache }
        let temp = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 120
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        for name in files {
            try Task.checkCancellation()
            let url = URL(string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/\(revision)/PersonalizedImages/Xcode_iOS_DDI_Cryptex/\(name)")!
            let (file, response) = try await session.download(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw CommandError.failed("开发者镜像下载失败（\(name)），未修改手机。请检查 GitHub 连接。")
            }
            try fm.moveItem(at: file, to: temp.appendingPathComponent(name))
        }
        guard try verify(folder: temp, helper: helper) else { throw CommandError.failed("开发者镜像校验失败，未修改手机。") }
        if try verify(folder: cache, helper: helper) { return cache }
        if fm.fileExists(atPath: cache.path) { try fm.removeItem(at: cache) }
        try fm.moveItem(at: temp, to: cache)
        return cache
    }

    private func signingFailure(_ code: String) -> CommandError? {
        let reason: String
        switch code {
        case "DDI_TSS_TLS": reason = "无法验证与 Apple 签名服务的安全连接，请检查 Mac 时间和网络证书。"
        case "DDI_TSS_NETWORK": reason = "无法连接 Apple 签名服务，请检查网络后重试。"
        case "DDI_TSS_TIMEOUT": reason = "连接 Apple 签名服务超时，请稍后重试。"
        case "DDI_TSS_HTTP": reason = "Apple 签名服务返回异常 HTTP 状态，请稍后重试。"
        case "DDI_TSS_REJECTED": reason = "Apple 拒绝了 27B52 的签名请求，请用兼容的 Xcode 准备开发服务。"
        case "DDI_TSS_FORMAT": reason = "无法解析 Apple 签名服务的响应。"
        case "DDI_TSS_REQUEST": reason = "无法生成 27B52 的设备签名请求。"
        case "DDI_TSS_CLIENT": reason = "无法运行 macOS 系统签名请求工具（/usr/bin/curl）。"
        case "DDI_TSS_TICKET", "DDI_TSS": reason = "Apple 未返回有效的开发者镜像签名。"
        default: return nil
        }
        return .failed(reason + (self == .legacy ? "未卸载原镜像。" : "未挂载新镜像。"))
    }

    // A lost reply is ambiguous: the phone may have accepted the image already.
    // Reconnect for inspection only; never issue a second installation here.
    private static func reconcile(_ code: String, serial: String, helper: URL) throws {
        let reason: String
        switch code {
        case "DDI_MOUNT_OPEN": reason = "无法连接 iPhone 的镜像安装服务。"
        case "DDI_MOUNT_BUSY", "DDI_IN_USE": reason = "开发服务正忙，请先结束其他调试任务。"
        case "DDI_MOUNT_SPACE": reason = "iPhone 存储空间不足。"
        case "DDI_MOUNT_ARGUMENT": reason = "iPhone 拒绝了 27B52 的挂载参数（EINVAL）。"
        case "DDI_MOUNT_DENIED": reason = "iPhone 未授权挂载，请检查开发者模式。"
        case "DDI_MOUNT_REJECTED": reason = "iPhone 的镜像服务拒绝安装 27B52。"
        case "DDI_MOUNT_TRANSPORT": reason = "传输镜像或等待 iPhone 确认时连接中断。"
        case "DDI_MOUNT_REPLY": reason = "无法确认 iPhone 的镜像安装响应。"
        case "TIMEOUT": reason = "等待镜像准备结果超时。"
        case "USB", "PAIR", "DISCONNECTED": reason = "准备镜像时设备连接中断。"
        default: reason = "未能确认 27B52 的挂载结果。"
        }
        let status: String
        switch try? mountedCode(serial: serial, helper: helper) {
        case "CURRENT_27B52": return // Continue with the separate service readiness check.
        case Self.empty.rawValue: status = "当前未挂载开发者镜像。请保持解锁和 USB 连接，重新开启鼠标控制并确认挂载。"
        case Self.legacy.rawValue: status = "当前仍挂载 17C529。请结束调试后重试。"
        case "OTHER": status = "检测到其他镜像，已停止操作。"
        default: status = "暂时无法读取挂载状态，请解锁并重新连接 USB。"
        }
        throw CommandError.failed(reason + status)
    }

    func mount(serial: String, folder: URL, helper: URL) throws {
        guard try Self.inspect(serial: serial, helper: helper) == self else {
            throw CommandError.failed("设备挂载状态已改变，请重新检查。")
        }
        let output: CommandOutput
        do {
            output = try Command.run(helper.path, ["--prepare-ddi", serial, folder.path, rawValue], timeout: 110)
        } catch CommandError.timeout {
            return try Self.reconcile("TIMEOUT", serial: serial, helper: helper)
        }
        let code = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if output.status == 0 && code == "PREPARED" { return }
        if let failure = signingFailure(code) { throw failure }
        switch code {
        case "DDI_FILES": throw CommandError.failed("镜像文件异常，未修改手机。")
        case "DDI_OTHER", "DDI_CHANGED": throw CommandError.failed("设备镜像已改变，未替换。请重新检查。")
        default: try Self.reconcile(code, serial: serial, helper: helper)
        }
    }

    func repair(serial: String, helper: URL) async throws {
        let folder = try await Self.fetch(helper: helper)
        try Task.checkCancellation()
        // Do not terminate an in-flight replacement between unmount and install.
        try await Task.detached { try mount(serial: serial, folder: folder, helper: helper) }.value
        try Task.checkCancellation()
        // Service registration is asynchronous. Reopen the USB tunnel each time;
        // do not let an older Xcode remount its image while we wait for iOS.
        for _ in 0..<6 {
            try await Task.sleep(for: .seconds(1))
            let check = try Command.run(helper.path, ["--check", serial], timeout: 20)
            let status = check.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if check.status == 0 && status == "AVAILABLE" { return }
            if status == "USB" { throw IOSHIDControl.failure(status) }
        }
        try Self.reconcile("DDI_MOUNT_REPLY", serial: serial, helper: helper)
        throw CommandError.failed("已挂载 27B52，但控制服务尚未就绪。请保持解锁，稍后重试。")
    }
}
