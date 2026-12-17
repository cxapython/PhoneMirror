import Combine
import Foundation
import SystemConfiguration
import dnssd

/// Only browse services registered on this Mac. Never select a nearby Apple TV by name.
@MainActor
public final class AirPlayReceiver: ObservableObject {
    public static let shared = AirPlayReceiver()
    public let computerName = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "这台 Mac"
    @Published public private(set) var services = Set<String>()
    @Published public private(set) var discoveryFailed = false
    @Published public private(set) var windowName: String?
    @Published public private(set) var code: String?
    @Published public private(set) var error: String?
    @Published public private(set) var starting = false
    public var uxplay: String? { try? DeviceScanner().tool("uxplay", override: "") }
    private var browser: DNSServiceRef?
    private var child: Process?
    private var stopping: Task<Void, Never>?
    private var generation = 0

    public func observe() {
        guard browser == nil else { return }
        services = []
        discoveryFailed = false
        let result = DNSServiceBrowse(&browser, 0, kDNSServiceInterfaceIndexLocalOnly, "_airplay._tcp", "local.", {
            _, flags, _, status, name, _, _, context in
            guard let context else { return }
            let model = Unmanaged<AirPlayReceiver>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                guard status == 0, let name else { model.discoveryFailed = true; return }
                let service = String(cString: name)
                if flags & UInt32(kDNSServiceFlagsAdd) != 0 { model.services.insert(service) }
                else { model.services.remove(service) }
            }
        }, Unmanaged.passUnretained(self).toOpaque())
        if result != 0 || browser == nil || DNSServiceSetDispatchQueue(browser, .main) != 0 {
            discoveryFailed = true
            stopObserving()
        }
    }

    public func stopObserving() {
        if let browser { DNSServiceRefDeallocate(browser) }
        browser = nil
        services = []
    }

    // Optional user-installed renderer. Do not inherit recording, access or network settings
    // from ~/.uxplayrc, and do not persist a trusted-client list across sessions.
    public func startWindow() async {
        guard let uxplay else { error = "未找到 UxPlay，可使用系统接收器。"; return }
        await startWindow(executable: uxplay)
    }

    func startWindow(executable: String) async {
        guard child == nil, !starting else { return }
        error = nil
        starting = true
        let token = generation
        defer { if token == generation { starting = false } }
        await stopping?.value
        guard token == generation else { return }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("phone-airplay-\(UUID().uuidString)")
        do {
            let help = try await Task.detached {
                try Command.run(executable, ["-rc", "/dev/null", "-h"], timeout: 5).requireSuccess().text
            }.value
            guard token == generation, !Task.isCancelled else { return }
            guard ["-rc", "-pin", "-key", "-reg", "-nh"].allSatisfy(help.contains) else {
                throw CommandError.failed("此 UxPlay 缺少独立配置或配对功能，请更新后重试。")
            }
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let config = folder.appendingPathComponent("session.conf")
            let pin = String(Int.random(in: 1000...9999))
            try Data("pin \(pin)\n".utf8).write(to: config, options: .withoutOverwriting)
            let name = "PhoneMirror-\(UUID().uuidString.prefix(5))"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["-rc", config.path, "-n", name, "-nh", "-m", "-key", folder.appendingPathComponent("key.pem").path,
                                 "-reg", folder.appendingPathComponent("clients").path]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [weak self] finished in
                try? FileManager.default.removeItem(at: folder)
                Task { @MainActor in
                    guard let self, self.child === finished else { return }
                    self.child = nil
                    self.windowName = nil
                    self.code = nil
                    if finished.terminationStatus != 0 { self.error = "UxPlay 已退出，请检查 GStreamer 和本地网络权限。" }
                }
            }
            try process.run()
            child = process
            windowName = name
            code = pin
        } catch {
            try? fm.removeItem(at: folder)
            if token == generation { self.error = error.localizedDescription }
        }
    }

    @discardableResult public func stopWindow() -> Task<Void, Never>? {
        generation += 1
        starting = false
        code = nil
        windowName = nil
        guard let process = child else { return stopping }
        child = nil
        stopping = Task.detached {
            if process.isRunning { process.interrupt() }
            for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            if process.isRunning { process.terminate() }
            for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        return stopping
    }
}
