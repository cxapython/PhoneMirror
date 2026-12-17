import CryptoKit
import Foundation
import Security
import LocalAuthentication

/// Only public signing metadata. Xcode manages account access, registration and signing.
public struct WDASigning: Sendable, Equatable {
    public let team: String
    public var bundleID: String { "com.cxapython.phonemirror.wda.\(team.lowercased())" }

    public init?(_ input: String) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.wholeMatch(of: #/[a-zA-Z0-9]{10}/#) != nil else { return nil }
        team = value.uppercased()
    }

    public struct Environment: Sendable {
        public let xcode: URL?
        public let iproxy: String?
        public let teams: [String]
    }

    public static func inspect(scanner: DeviceScanner) async -> Environment {
        Environment(xcode: xcodeApp(), iproxy: try? scanner.tool("iproxy", override: scanner.overrides.iproxy),
                    teams: certificateTeams())
    }

    // The active toolchain may be Command Line Tools, even with a full Xcode installed.
    static func xcodeApp() -> URL? {
        let fm = FileManager.default
        var apps: [URL] = []
        if let selected = try? Command.run("/usr/bin/xcode-select", ["-p"]).requireSuccess() {
            let developer = URL(fileURLWithPath: selected.text.trimmingCharacters(in: .whitespacesAndNewlines))
            apps.append(developer.deletingLastPathComponent().deletingLastPathComponent())
        }
        for folder in fm.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask]) {
            let contents = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            apps += contents.filter { $0.lastPathComponent.hasPrefix("Xcode") && $0.pathExtension == "app" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
        }
        return apps.first { app in
            Bundle(url: app)?.bundleIdentifier == "com.apple.dt.Xcode" &&
                fm.isExecutableFile(atPath: app.appendingPathComponent("Contents/Developer/usr/bin/xcodebuild").path)
        }
    }

    // Development certificate common names may contain a user ID, not the signing team. Use the subject OU.
    private static func certificateTeams() -> [String] {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [CFString: Any] = [kSecClass: kSecClassCertificate, kSecMatchLimit: kSecMatchLimitAll,
                                      kSecReturnRef: true, kSecUseAuthenticationContext: context]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let certificates = result as? [SecCertificate] else { return [] }
        var teams = Set<String>()
        for certificate in certificates {
            guard let name = SecCertificateCopySubjectSummary(certificate) as String?,
                  name.hasPrefix("Apple Development:") || name.hasPrefix("iPhone Developer:"),
                  let values = SecCertificateCopyValues(certificate, [kSecOIDX509V1SubjectName] as CFArray, nil) as? [String: Any],
                  let subject = values[kSecOIDX509V1SubjectName as String] as? [String: Any],
                  let fields = subject[kSecPropertyKeyValue as String] as? [[String: Any]] else { continue }
            for field in fields where field[kSecPropertyKeyLabel as String] as? String == kSecOIDOrganizationalUnitName as String {
                if let value = field[kSecPropertyKeyValue as String] as? String, let signing = WDASigning(value) {
                    teams.insert(signing.team)
                }
            }
        }
        return teams.sorted()
    }
}

protocol WDARunning: Sendable {
    var signing: WDASigning { get }
    func checkRunning() throws
    func expiration() -> Date?
    func stop() async
}

/// One private build per selected device. Never modify the app bundle, an existing Appium project or xcode-select.
final class IOSWDARunner: WDARunning {
    static let archiveName = "appium-webdriveragent-11.1.6"
    static let digest = "44f7ac974c0821dac459de7a6a55cd4723d359aef595c7169d44c7eddb2c045e"
    private let process = Process()
    private let directory: URL
    private let log: URL
    let signing: WDASigning

    static func archive() throws -> URL {
        if let url = Bundle.main.url(forResource: archiveName, withExtension: "tgz") { return url }
        #if DEBUG
        let root = (0..<3).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        return root.appendingPathComponent("vendor/wda/\(archiveName).tgz")
        #else
        throw CommandError.failed("安装包缺少 WDA 源码，请重新安装当前应用。")
        #endif
    }

    static func prepare(archive: URL, directory: URL, signing: WDASigning) throws -> URL {
        let data = try Data(contentsOf: archive)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw CommandError.failed("WDA 源码校验失败，请重新安装当前应用。")
        }
        let copy = directory.appendingPathComponent("wda.tgz")
        try data.write(to: copy)
        _ = try Command.run("/usr/bin/tar", ["-xzf", copy.path, "-C", directory.path], timeout: 20).requireSuccess()
        let source = directory.appendingPathComponent("package")
        func replace(_ path: String, _ old: String, _ new: String) throws {
            let file = source.appendingPathComponent(path)
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains(old) else { throw CommandError.failed("WDA 工程版本不匹配。") }
            try text.replacingOccurrences(of: old, with: new).write(to: file, atomically: true, encoding: .utf8)
        }
        // A global PRODUCT_BUNDLE_IDENTIFIER override would also rename the library target.
        try replace("WebDriverAgent.xcodeproj/project.pbxproj", "PRODUCT_BUNDLE_IDENTIFIER = com.facebook.WebDriverAgentRunner;",
                    "PRODUCT_BUNDLE_IDENTIFIER = \(signing.bundleID);")
        let server = "WebDriverAgentLib/Routing/FBWebServer.m"
        try replace(server, "NSString *bindingIP = FBConfiguration.bindingIPAddress;", "NSString *bindingIP = @\"127.0.0.1\";")
        try replace(server, "[self initScreenshotsBroadcaster];", "// USB capture only; no MJPEG server.")
        return source.appendingPathComponent("WebDriverAgent.xcodeproj")
    }

    static func arguments(project: URL, device: Device, signing: WDASigning) throws -> [String] {
        try DeviceScanner.requireIOSDevice(device)
        return ["-quiet", "-project", project.path, "-scheme", "WebDriverAgentRunner",
                "-destination", "platform=iOS,id=\(device.serial)", "-derivedDataPath", project.deletingLastPathComponent().appendingPathComponent("DerivedData").path,
                "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration", "DEVELOPMENT_TEAM=\(signing.team)",
                "CODE_SIGN_STYLE=Automatic", "USE_PORT=8100", "USE_IP=127.0.0.1",
                "WDA_PRODUCT_BUNDLE_IDENTIFIER=\(signing.bundleID)", "test"]
    }

    init(device: Device, signing: WDASigning) throws {
        let fm = FileManager.default
        guard let app = WDASigning.xcodeApp() else { throw CommandError.failed("请安装并首次打开完整 Xcode，登录自己的 Apple 账户。") }
        let developer = app.appendingPathComponent("Contents/Developer")
        self.signing = signing
        directory = fm.temporaryDirectory.appendingPathComponent("phone-wda-\(UUID())", isDirectory: true)
        log = directory.appendingPathComponent("xcodebuild.log")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let project = try Self.prepare(archive: Self.archive(), directory: directory, signing: signing)
            process.executableURL = developer.appendingPathComponent("usr/bin/xcodebuild")
            process.environment = ProcessInfo.processInfo.environment.merging(["DEVELOPER_DIR": developer.path]) { _, new in new }
            process.arguments = try Self.arguments(project: project, device: device, signing: signing)
            process.currentDirectoryURL = project.deletingLastPathComponent()
            process.standardInput = FileHandle.nullDevice
            try Data().write(to: log)
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            process.standardOutput = output
            process.standardError = output
            try Task.checkCancellation()
            try process.run()
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    func checkRunning() throws {
        guard !process.isRunning else { return }
        let data = (try? Data(contentsOf: log, options: .mappedIfSafe)) ?? Data()
        throw CommandError.failed(Self.failureMessage(log: String(decoding: data.suffix(32768), as: UTF8.self), signing: signing))
    }

    static func failureMessage(log: String, signing: WDASigning) -> String {
        // Xcode can report a missing profile before the underlying account error.
        if log.localizedCaseInsensitiveContains("No Accounts: Add a new account") ||
            log.localizedCaseInsensitiveContains("No Account for Team") {
            return "WDA 签名失败：Xcode 没有可用于团队 \(signing.team) 的账户。请在 Xcode → Settings → Apple Accounts 登录或重新验证，回到「WDA 设置」核对 Team ID 后重试。"
        }
        let lines = log.split(whereSeparator: \.isNewline)
        let reason = lines.first { $0.localizedCaseInsensitiveContains("error:") } ?? lines.last ?? "Xcode 已停止测试"
        return "WDA 启动失败：\(reason.prefix(320))。请检查 Xcode 账户、Team ID、设备信任及开发者模式。"
    }

    func expiration() -> Date? {
        let products = directory.appendingPathComponent("package/DerivedData/Build/Products/Debug-iphoneos")
        guard let app = try? FileManager.default.contentsOfDirectory(at: products, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "app" && $0.lastPathComponent.hasPrefix("WebDriverAgentRunner") }),
              let decoded = try? Command.run("/usr/bin/security", ["cms", "-D", "-i", app.appendingPathComponent("embedded.mobileprovision").path]).requireSuccess(),
              let plist = try? PropertyListSerialization.propertyList(from: decoded.stdout, format: nil) as? [String: Any] else { return nil }
        return plist["ExpirationDate"] as? Date
    }

    func stop() async {
        await Task.detached { [process] in
            guard process.isRunning else { return }
            process.interrupt()
            for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            if process.isRunning { process.terminate() }
        }.value
    }

    deinit {
        let process = self.process, directory = self.directory
        if process.isRunning { process.interrupt() }
        DispatchQueue.global(qos: .utility).async {
            if process.isRunning { process.waitUntilExit() }
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
