import Foundation
import Darwin

struct CommandOutput: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: String
    let reachedSampleDeadline: Bool

    init(status: Int32, stdout: Data, stderr: String, reachedSampleDeadline: Bool = false) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.reachedSampleDeadline = reachedSampleDeadline
    }

    var text: String { String(decoding: stdout, as: UTF8.self) }

    func requireSuccess() throws -> Self {
        guard status == 0 else {
            let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw CommandError.failed(message.isEmpty ? "工具退出，代码 \(status)" : String(message.prefix(300)))
        }
        return self
    }
}

enum CommandError: LocalizedError, Equatable {
    case timeout, outputTooLarge, failed(String)

    var errorDescription: String? {
        switch self {
        case .timeout: return "设备工具响应超时"
        case .outputTooLarge: return "设备工具输出超过大小限制"
        case .failed(let message): return message
        }
    }
}

enum Command {
    // Files avoid waiting on inherited pipe descriptors (adb may start a daemon).
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 4, maximumOutput: Int = 1_048_576, sampleUntilDeadline: Bool = false, inputLine: String? = nil) throws -> CommandOutput {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("phone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let stdoutURL = dir.appendingPathComponent("out")
        let stderrURL = dir.appendingPathComponent("err")
        try Data().write(to: stdoutURL)
        try Data().write(to: stderrURL)
        let output = try FileHandle(forWritingTo: stdoutURL)
        defer { try? output.close() }
        let errors = try FileHandle(forWritingTo: stderrURL)
        defer { try? errors.close() }
        let finished = DispatchSemaphore(value: 0)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // Pairing secrets never appear in process arguments or temporary files.
        let input = inputLine.map { _ in Pipe() }
        process.standardInput = input?.fileHandleForReading ?? FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        process.terminationHandler = { _ in finished.signal() }
        try Task.checkCancellation()
        if let input, let inputLine {
            guard inputLine.utf8.count <= 256 else { throw CommandError.failed("输入过长") }
            try input.fileHandleForWriting.write(contentsOf: Data((inputLine + "\n").utf8))
            try input.fileHandleForWriting.close()
        }
        try process.run()
        let deadline = DispatchTime.now() + timeout
        var reachedSampleDeadline = false
        while finished.wait(timeout: min(.now() + .milliseconds(100), deadline)) == .timedOut {
            let tooLarge = sampleUntilDeadline
                && ((try? output.offset()) ?? 0) + ((try? errors.offset()) ?? 0) > UInt64(maximumOutput)
            let expired = DispatchTime.now() >= deadline
            guard Task.isCancelled || expired || tooLarge else { continue }
            if !process.isRunning { break }
            process.terminate()
            if finished.wait(timeout: .now() + 0.3) == .timedOut, process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 1)
            }
            try Task.checkCancellation()
            if tooLarge { throw CommandError.outputTooLarge }
            guard sampleUntilDeadline else { throw CommandError.timeout }
            reachedSampleDeadline = true
            break
        }
        process.waitUntilExit()
        try Task.checkCancellation()
        let stdout = try FileHandle(forReadingFrom: stdoutURL)
        defer { try? stdout.close() }
        let stderr = try FileHandle(forReadingFrom: stderrURL)
        defer { try? stderr.close() }
        let data = try stdout.read(upToCount: maximumOutput + 1) ?? Data()
        guard data.count <= maximumOutput else { throw CommandError.outputTooLarge }
        return CommandOutput(status: reachedSampleDeadline ? 0 : process.terminationStatus,
                             stdout: data,
                             stderr: String(decoding: try stderr.read(upToCount: 8192) ?? Data(), as: UTF8.self),
                             reachedSampleDeadline: reachedSampleDeadline)
    }
}
