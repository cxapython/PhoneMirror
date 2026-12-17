import Foundation

public struct ToolOverrides: Sendable {
    public var adb: String
    public var ideviceID: String
    public var ideviceInfo: String
    public var ideviceScreenshot: String
    public var ideviceSyslog: String
    public var ideviceInstaller: String
    public var iproxy: String

    public init(adb: String = "", ideviceID: String = "", ideviceInfo: String = "", ideviceScreenshot: String = "",
                ideviceSyslog: String = "", ideviceInstaller: String = "", iproxy: String = "") {
        self.adb = adb
        self.ideviceID = ideviceID
        self.ideviceInfo = ideviceInfo
        self.ideviceScreenshot = ideviceScreenshot
        self.ideviceSyslog = ideviceSyslog
        self.ideviceInstaller = ideviceInstaller
        self.iproxy = iproxy
    }
}

public struct DeviceScanner: Sendable {
    let overrides: ToolOverrides
    private let directories: [String]
    private let bundledADB: URL?
    private static let identifier = #/^[A-Za-z0-9\[][A-Za-z0-9_.:\[\]%-]{0,159}$/#

    private static let hardwareSerial = #/^[A-Za-z0-9][A-Za-z0-9_.-]{1,127}$/#

    public init(overrides: ToolOverrides = .init(), environment: [String: String] = ProcessInfo.processInfo.environment,
                home: String = NSHomeDirectory(), bundledADB: URL? = Bundle.main.url(forResource: "adb", withExtension: nil)) {
        self.overrides = overrides
        self.bundledADB = bundledADB
        let sdkBins = [environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"]]
            .compactMap { $0 }.filter { $0.hasPrefix("/") }.map { $0 + "/platform-tools" }
        directories = sdkBins + [home + "/Library/Android/sdk/platform-tools", "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
            + (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
    }

    public func scan(preferWireless: Set<String> = []) async -> ScanReport {
        async let android = scanAndroid(preferWireless)
        async let ios = scanIOS()
        let results = await [android, ios]
        return ScanReport(devices: results.flatMap { $0.0 }, tools: results.map { $0.1 }, timestamp: Date())
    }

    func tool(_ name: String, override: String) throws -> String {
        let bundled = name == "adb" ? [bundledADB?.path, AndroidTools.adb.path].compactMap { $0 } : []
        let candidates = override.isEmpty ? directories.map { $0 + "/" + name } + bundled : [override]
        if let found = candidates.first(where: { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
                && FileManager.default.isExecutableFile(atPath: path)
        }) { return found }
        throw CommandError.failed(override.isEmpty ? "未找到 \(name)" : "所选的 \(name) 路径不可执行")
    }

    public func androidToolPath() throws -> String { try tool("adb", override: overrides.adb) }

    /// A failed adb query is not evidence of a disconnect. Never reconnect an
    /// app window or substitute the device's wireless transport for its USB cable.
    public func usbPresence(_ device: Device) async -> Bool? {
        guard device.isUSBAndroid, let adb = try? androidToolPath(),
              let output = try? Command.run(adb, ["devices", "-l"], timeout: 2).requireSuccess() else { return nil }
        return Self.androidDevices(output.text).contains {
            $0.isUSBAndroid && $0.serial == device.serial && $0.connection == .connected
        }
    }

    private func scanAndroid(_ preferWireless: Set<String>) async -> ([Device], ToolStatus) {
        var paths: [String] = []
        do {
            let adb = try tool("adb", override: overrides.adb)
            paths.append(adb)
            let output = try Command.run(adb, ["devices", "-l"]).requireSuccess()
            var devices = Self.androidDevices(output.text)
            for start in stride(from: 0, to: devices.count, by: 4) {
                let limit = min(start + 4, devices.count)
                let batch = await withTaskGroup(of: (Int, Device).self, returning: [(Int, Device)].self) { group in
                    for index in start..<limit where devices[index].connection == .connected {
                        let device = devices[index]
                        group.addTask { (index, Self.readAndroidProperties(device, adb: adb)) }
                    }
                    var updates: [(Int, Device)] = []
                    for await result in group { updates.append(result) }
                    return updates
                }
                for (index, device) in batch { devices[index] = device }
            }
            return (Self.preferredAndroidTransports(devices, preferWireless: preferWireless), .init(platform: .android, paths: paths, failure: nil))
        } catch {
            return ([], .init(platform: .android, paths: paths, failure: error.localizedDescription))
        }
    }

    private func scanIOS() async -> ([Device], ToolStatus) {
        var paths: [String] = []
        do {
            let list = try tool("idevice_id", override: overrides.ideviceID)
            paths.append(list)
            let ids = Self.iosIdentifiers(try Command.run(list, ["-l"]).requireSuccess().text)
            let info: String
            do { info = try tool("ideviceinfo", override: overrides.ideviceInfo) }
            catch {
                return (ids.map { Self.iosDevice(id: $0, properties: [:], fallback: .unavailable) },
                        .init(platform: .ios, paths: paths, failure: error.localizedDescription))
            }
            paths.append(info)
            if let capture = try? tool("idevicescreenshot", override: overrides.ideviceScreenshot) { paths.append(capture) }
            var devices: [Device] = []
            // Limit concurrent USB queries so one refresh does not spawn a process per iPhone at once.
            for start in stride(from: 0, to: ids.count, by: 4) {
                let slice = ids[start..<min(start + 4, ids.count)]
                let batch = await withTaskGroup(of: Device.self, returning: [Device].self) { group in
                    for id in slice {
                        group.addTask { Self.readIOS(id: id, tool: info) }
                    }
                    var batch: [Device] = []
                    for await device in group { batch.append(device) }
                    return batch
                }
                devices.append(contentsOf: batch.sorted { $0.serial < $1.serial })
            }
            return (devices, .init(platform: .ios, paths: paths, failure: nil))
        } catch {
            return ([], .init(platform: .ios, paths: paths, failure: error.localizedDescription))
        }
    }

    private static func wirelessADB(_ serial: String) -> Bool {
        serial.contains(":") || serial.contains("._adb-tls-connect._tcp")
    }

    private static func readAndroidProperties(_ device: Device, adb: String) -> Device {
        let wireless = wirelessADB(device.serial)
        let command = wireless ? ["getprop ro.build.version.release; getprop ro.serialno"] : ["getprop", "ro.build.version.release"]
        let output = try? Command.run(adb, ["-s", device.serial, "shell"] + command,
                                      timeout: 1.5, maximumOutput: 4096).requireSuccess()
        let fields = output?.text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? []
        let version = fields.first.flatMap { value in
            !value.isEmpty && value.utf8.count <= 40 && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) ? value : nil
        }
        var serial = device.serial
        if wireless, fields.count >= 2 {
            let hardware = fields[1]
            if hardware.wholeMatch(of: hardwareSerial) != nil, !hardware.allSatisfy({ $0 == "0" }),
               !["unknown", "null", "0123456789abcdef"].contains(hardware.lowercased()) {
                serial = hardware
            }
        }
        return Device(platform: device.platform, serial: serial, name: device.name, model: device.model,
                      systemVersion: version, connection: device.connection, hint: device.hint,
                      androidTransport: serial != device.serial ? device.serial : nil, androidUSB: device.isUSBAndroid)
    }

    private static func preferredAndroidTransports(_ devices: [Device], preferWireless: Set<String>) -> [Device] {
        func rank(_ device: Device) -> Int {
            (device.connection == .connected ? 2 : 0) + (wirelessADB(device.adbSerial) == preferWireless.contains(device.serial) ? 1 : 0)
        }
        var bySerial: [String: Device] = [:]
        for device in devices {
            if let current = bySerial[device.serial], rank(current) >= rank(device) { continue }
            bySerial[device.serial] = device
        }
        return bySerial.values.sorted { $0.serial < $1.serial }
    }

    static func androidDevices(_ text: String) -> [Device] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[0].wholeMatch(of: identifier) != nil else { return nil }
            let connection: Connection
            let hint: String?
            switch fields[1] {
            case "device": (connection, hint) = (.connected, nil)
            case "unauthorized": (connection, hint) = (.authorizationRequired, "解锁手机，在弹窗中允许 USB 调试。")
            case "offline": (connection, hint) = (.offline, "检查数据线或 ADB 连接，然后刷新。")
            case "recovery", "sideload", "bootloader", "rescue":
                (connection, hint) = (.unavailable, "手机当前处于 \(fields[1]) 模式。")
            case "no" where fields.count > 2 && fields[2] == "permissions":
                (connection, hint) = (.unavailable, "ADB 未获得设备访问权限。")
            default: return nil
            }
            let serial = String(fields[0])
            guard seen.insert(serial).inserted else { return nil }
            let model = fields.dropFirst(2).first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)) }.flatMap { $0.isEmpty ? nil : $0 }
            // Newer macOS libusb builds may emit a bare bus-port path (e.g. 1-1).
            let usb = !wirelessADB(serial) && !serial.hasPrefix("emulator-") && fields.dropFirst(2).contains {
                ($0.hasPrefix("usb:") && $0.count > 4) || $0.wholeMatch(of: #/^[0-9]+-[0-9]+(\.[0-9]+)*$/#) != nil
            }
            return Device(platform: .android, serial: serial, name: model?.replacingOccurrences(of: "_", with: " ") ?? "Android 设备",
                          model: model, systemVersion: nil, connection: connection, hint: hint, androidUSB: usb)
        }.sorted { $0.serial < $1.serial }
    }

    static func iosIdentifiers(_ text: String) -> [String] {
        Array(Set(text.split(whereSeparator: \.isNewline).map(String.init).filter { id in
            id.utf8.count >= 24 && id.utf8.count <= 64 && id.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 45 }
        })).sorted()
    }

    static func iosDevice(id: String, properties: [String: Any], fallback: Connection) -> Device {
        let version = properties["ProductVersion"] as? String
        let model = properties["ProductType"] as? String
        let name = (properties["DeviceName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let state: Connection = version != nil || model != nil ? .connected : fallback
        let hint: String? = state == .connected ? nil : "解锁设备并确认「信任此电脑」；如果已信任，重新连接后刷新。"
        return Device(platform: .ios, serial: id, name: name ?? "iOS 设备", model: model, systemVersion: version,
                      connection: state, hint: hint)
    }

    private static func readIOS(id: String, tool: String) -> Device {
        do {
            // Simple queries don't initiate a new pairing with the device.
            let output = try Command.run(tool, ["-u", id, "-s", "-x"]).requireSuccess()
            let plist = try PropertyListSerialization.propertyList(from: output.stdout, options: [], format: nil)
            return iosDevice(id: id, properties: plist as? [String: Any] ?? [:], fallback: .unavailable)
        } catch {
            let detail = error.localizedDescription.lowercased()
            let needsTrust = ["pair", "trust", "passcode", "locked"].contains { detail.contains($0) }
            return iosDevice(id: id, properties: [:], fallback: needsTrust ? .authorizationRequired : .unavailable)
        }
    }
}
