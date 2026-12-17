import Darwin
import Foundation

public struct IOSWDAPoint: Equatable, Sendable {
    let x: Double
    let y: Double

    /// Coordinates relative to the visible phone picture, not the whole Mac window.
    public init?(x: Double, y: Double) {
        guard (0...1).contains(x), (0...1).contains(y) else { return nil }
        self.x = x
        self.y = y
    }
}

public enum IOSWDAError: LocalizedError {
    case unavailable, occupied, invalidResponse, wrongOrientation, command(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable: return "这台 iPhone 的 WDA 未响应。请点「WDA 设置」配置本机签名，或先自行启动 WDA（端口 8100）。"
        case .occupied: return "这台 iPhone 的 WDA 正有其他会话。请先结束其他 WDA 或 Appium 会话。"
        case .invalidResponse: return "WDA 没有返回有效的会话或屏幕尺寸。"
        case .wrongOrientation: return "画面与 WDA 的屏幕方向暂未对齐。等画面旋转完成后再操作。"
        case .command(let detail): return "iPhone 触控失败：\(detail)"
        }
    }
}

public actor IOSWDAControl {
    struct Request: Sendable {
        let method: String
        let path: String
        var body: Data? = nil
    }

    struct Reply: Decodable, Sendable {
        struct Value: Decodable, Sendable {
            var ready: Bool?
            var sessionId: String?
            var error: String?
            var message: String?
            var width: Int?
            var height: Int?
            var build: Build?

            struct Build: Decodable, Sendable {
                var productBundleIdentifier: String?
            }
        }

        let sessionId: String?
        let value: Value?
    }

    typealias Send = @Sendable (Request) async throws -> Reply
    private let send: Send
    private let closeTransport: @Sendable () -> Void
    private let path: String
    private var open = true

    private let runner: (any WDARunning)?
    public var managesRunner: Bool { runner != nil }
    public func signingExpiration() -> Date? { runner?.expiration() }

    /// Reuse an external runner first. Only an opted-in, offline phone may trigger Xcode.
    public static func connect(to device: Device, scanner: DeviceScanner, signing: WDASigning? = nil) async throws -> IOSWDAControl {
        try DeviceScanner.requireIOSDevice(device)
        let iproxy = try scanner.tool("iproxy", override: scanner.overrides.iproxy)
        let proxy = try await IOSWDAUSBProxy.start(executable: iproxy, serial: device.serial)
        let transport = IOSWDAHTTP(proxy: proxy)
        return try await connect(send: { try await transport.send($0) }, close: { transport.close() }) {
            guard let signing, proxy.isRunning else { throw IOSWDAError.unavailable }
            return try IOSWDARunner(device: device, signing: signing)
        }
    }

    static func connect(send: @escaping Send, close: @escaping @Sendable () -> Void,
                        startIfOffline: () throws -> any WDARunning = { throw IOSWDAError.unavailable }) async throws -> IOSWDAControl {
        var session: IOSWDAControl?
        var runner: (any WDARunning)?
        do {
            let request = Request(method: "GET", path: "/status")
            let status: Reply
            do {
                status = try await send(request)
            } catch let error as URLError where [.networkConnectionLost, .cannotConnectToHost].contains(error.code) {
                try Task.checkCancellation()
                let started = try startIfOffline()
                runner = started
                let deadline = ContinuousClock.now.advanced(by: .seconds(240))
                while true {
                    try Task.checkCancellation()
                    try started.checkRunning()
                    guard ContinuousClock.now < deadline else {
                        throw CommandError.failed("等待 WDA 超时，请解锁手机，确认开发者模式并检查 Xcode 设备支持。")
                    }
                    do {
                        status = try await send(request)
                        break
                    } catch let retry as URLError where [.networkConnectionLost, .cannotConnectToHost, .timedOut].contains(retry.code) {
                        try await Task.sleep(for: .seconds(1))
                    }
                }
                guard status.value?.build?.productBundleIdentifier == started.signing.bundleID else {
                    throw IOSWDAError.invalidResponse
                }
            }
            try Task.checkCancellation()
            // Require WDA's own status shape, not a generic ready response from an Appium server.
            guard status.value?.ready == true, status.value?.build?.productBundleIdentifier?.isEmpty == false else {
                throw IOSWDAError.unavailable
            }
            guard status.sessionId == nil, status.value?.sessionId == nil else { throw IOSWDAError.occupied }
            let body = try JSONSerialization.data(withJSONObject: ["capabilities": ["alwaysMatch": [String: String]()]])
            let response = try await send(Request(method: "POST", path: "/session", body: body))
            guard let id = response.value?.sessionId ?? response.sessionId, UUID(uuidString: id) != nil else {
                throw IOSWDAError.invalidResponse
            }
            let connected = IOSWDAControl(path: "/session/\(id)", send: send, close: close, runner: runner)
            session = connected
            _ = try await connected.screenSize()
            return connected
        } catch {
            if let session { await session.disconnect() } else { close(); await runner?.stop() }
            throw error
        }
    }

    private init(path: String, send: @escaping Send, close: @escaping @Sendable () -> Void, runner: (any WDARunning)?) {
        self.runner = runner
        self.path = path
        self.send = send
        self.closeTransport = close
    }

    private func screenSize() async throws -> (width: Int, height: Int) {
        let reply = try await send(Request(method: "GET", path: path + "/window/size"))
        guard let width = reply.value?.width, let height = reply.value?.height,
              (2...8192).contains(width), (2...8192).contains(height) else {
            throw IOSWDAError.invalidResponse
        }
        return (width, height)
    }

    public func gesture(from: IOSWDAPoint, to: IOSWDAPoint?, frameWidth: Int, frameHeight: Int) async throws {
        let start = CGPoint(x: from.x, y: from.y)
        let end = to.map { CGPoint(x: $0.x, y: $0.y) } ?? start
        let gesture = MirrorGesture(steps: [.init(points: [start], milliseconds: 0),
                                            .init(points: [end], milliseconds: to == nil ? 55 : 260)])
        try await perform(gesture, frameWidth: frameWidth, frameHeight: frameHeight)
    }

    public func perform(_ gesture: MirrorGesture, frameWidth: Int, frameHeight: Int) async throws {
        guard open else { throw CancellationError() }
        let size = try await screenSize()
        try Task.checkCancellation()
        guard open else { throw CancellationError() }
        let scale = (Double(frameWidth) / Double(max(1, frameHeight))) / (Double(size.width) / Double(size.height))
        guard (0.78...1.28).contains(scale), (frameWidth > frameHeight) == (size.width > size.height) else {
            throw IOSWDAError.wrongOrientation
        }
        let body = try Self.gestureBody(gesture, width: size.width, height: size.height)
        _ = try await send(Request(method: "POST", path: path + "/actions", body: body))
    }

    static func gestureBody(_ gesture: MirrorGesture, width: Int, height: Int) throws -> Data {
        let fingers = gesture.steps[0].points.indices.map { finger -> [String: Any] in
            var actions = [[String: Any]]()
            var previous: CGPoint?
            for step in gesture.steps {
                let point = step.points[finger]
                if previous == point {
                    actions.append(["type": "pause", "duration": step.milliseconds])
                } else {
                    actions.append(["type": "pointerMove", "origin": "viewport", "duration": step.milliseconds,
                                    "x": min(width - 1, Int(point.x * CGFloat(width))),
                                    "y": min(height - 1, Int(point.y * CGFloat(height)))])
                }
                if previous == nil { actions.append(["type": "pointerDown", "button": 0]) }
                previous = point
            }
            actions.append(["type": "pointerUp", "button": 0])
            return ["type": "pointer", "id": "finger\(finger)", "parameters": ["pointerType": "touch"], "actions": actions]
        }
        return try JSONSerialization.data(withJSONObject: ["actions": fingers])
    }

    public enum Input: Sendable {
        case home, dismissKeyboard, text(String)
    }

    public func perform(_ input: Input) async throws {
        guard open else { throw CancellationError() }
        try Task.checkCancellation()
        let endpoint: String
        var body = Data("{}".utf8)
        switch input {
        case .home: endpoint = "/wda/homescreen"
        case .dismissKeyboard: endpoint = path + "/wda/keyboard/dismiss"
        case let .text(text):
            guard !text.isEmpty, text.utf8.count <= 512, !text.contains("\0") else {
                throw IOSWDAError.command("请发送 1–512 字节的文本。")
            }
            endpoint = path + "/wda/keys"
            body = try JSONEncoder().encode(["value": [text]])
        }
        _ = try await send(Request(method: "POST", path: endpoint, body: body))
    }

    public func disconnect() async {
        guard open else { return }
        open = false
        _ = try? await send(Request(method: "DELETE", path: path))
        closeTransport()
        await runner?.stop()
    }
}

private final class IOSWDAHTTP: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let proxy: IOSWDAUSBProxy
    private let session: URLSession

    init(proxy: IOSWDAUSBProxy) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 6
        configuration.httpShouldSetCookies = false
        self.proxy = proxy
        self.session = URLSession(configuration: configuration)
    }

    func send(_ request: IOSWDAControl.Request) async throws -> IOSWDAControl.Reply {
        guard proxy.isRunning else { throw IOSWDAError.unavailable }
        let url = URL(string: "http://127.0.0.1:\(proxy.port)\(request.path)")!
        var message = URLRequest(url: url)
        message.httpMethod = request.method
        message.httpBody = request.body
        if request.body != nil { message.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: message, delegate: self)
        guard let http = response as? HTTPURLResponse, data.count <= 1 << 20 else {
            throw IOSWDAError.invalidResponse
        }
        let reply = try? JSONDecoder().decode(IOSWDAControl.Reply.self, from: data)
        if let error = reply?.value?.error {
            throw IOSWDAError.command(String((reply?.value?.message ?? error).prefix(220)))
        }
        guard (200..<300).contains(http.statusCode), let reply else { throw IOSWDAError.invalidResponse }
        return reply
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func close() {
        session.invalidateAndCancel()
        proxy.stop()
    }
}

private final class IOSWDAUSBProxy: @unchecked Sendable {
    let port: UInt16
    private let process: Process
    var isRunning: Bool { process.isRunning }

    private init(port: UInt16, process: Process) { self.port = port; self.process = process }

    static func start(executable: String, serial: String) async throws -> IOSWDAUSBProxy {
        let port = try temporaryPort()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--local", "--source", "127.0.0.1", "--udid", serial, "\(port):8100"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let proxy = IOSWDAUSBProxy(port: port, process: process)
        do {
            // Verify the listener belongs to this USB-pinned process, not a pre-existing local server.
            for _ in 0..<8 {
                try Task.checkCancellation()
                guard proxy.isRunning else { break }
                let listener = try? Command.run("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(process.processIdentifier)",
                    "-iTCP:\(port)", "-sTCP:LISTEN", "-Fn"], timeout: 1, maximumOutput: 2048)
                if listener?.text.split(whereSeparator: \.isNewline).contains("n127.0.0.1:\(port)") == true { return proxy }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            throw IOSWDAError.command("无法启动所选 iPhone 的本地 USB 转发，请检查 iproxy。")
        } catch {
            proxy.stop()
            throw error
        }
    }

    func stop() { if process.isRunning { process.terminate() } }
    deinit { stop() }

    private static func temporaryPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IOSWDAError.command("无法分配本地转发端口。") }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.bind(fd, $0, length) == 0 else { return Int32(-1) }
                return Darwin.getsockname(fd, $0, &length)
            }
        }
        guard result == 0 else { throw IOSWDAError.command("无法分配本地转发端口。") }
        return UInt16(bigEndian: address.sin_port)
    }
}
