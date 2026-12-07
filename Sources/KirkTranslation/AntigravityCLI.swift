import Foundation

/// 通过本机 Antigravity CLI (`agy`) 调用已登录订阅额度进行翻译或图片分析。
public struct AntigravityCLI: Sendable {
    public static let defaultTranslationTimeoutSeconds = 60
    public static let defaultImageAnalysisTimeoutSeconds = 90
    public static let defaultModelListTimeoutSeconds = 20

    public enum Failure: LocalizedError, Equatable, Sendable {
        case executableNotFound
        case launchFailed(String)
        case signInRequired
        case usageLimit
        case timedOut
        case invalidResponse
        case executionFailed(exitCode: Int32, detail: String)

        public var errorDescription: String? {
            switch self {
            case .executableNotFound:
                return "Antigravity CLI (agy) was not found. Install it or specify its path."
            case .launchFailed(let detail):
                return detail.isEmpty ? "Failed to launch Antigravity CLI (agy)." : "Failed to launch Antigravity CLI: \(detail)"
            case .signInRequired:
                return "Sign in to Antigravity CLI (agy) first."
            case .usageLimit:
                return "Antigravity CLI usage limit reached."
            case .timedOut:
                return "Antigravity CLI timed out."
            case .invalidResponse:
                return "Antigravity CLI returned no usable response."
            case .executionFailed(let exitCode, let detail):
                if detail.isEmpty { return "Antigravity CLI exited with status \(exitCode)." }
                return "Antigravity CLI failed (\(exitCode)): \(detail)"
            }
        }
    }

    public struct Model: Identifiable, Hashable, Sendable {
        public var id: String { slug }
        public let slug: String
        public let displayName: String

        public init(slug: String, displayName: String) {
            self.slug = slug
            self.displayName = displayName
        }
    }

    public let executableURL: URL

    public init(executableURL: URL) {
        self.executableURL = executableURL
    }

    public init(executablePath: String? = nil) throws {
        guard let resolved = Self.resolveExecutable(explicitPath: executablePath) else {
            throw Failure.executableNotFound
        }
        self.executableURL = resolved
    }

    public static var isAvailable: Bool {
        resolveExecutable() != nil
    }

    /// 查找本机 `agy` 可执行文件。GUI 应用通常不继承交互式 Shell 的 PATH，因此优先检查常见安装路径。
    public static func resolveExecutable(
        explicitPath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> URL? {
        if let raw = explicitPath?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            return fileManager.isExecutableFile(atPath: expanded) ? URL(fileURLWithPath: expanded) : nil
        }

        var candidates: [String] = [
            homeDirectory.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ]
        if let pathValue = environment["PATH"] {
            for directory in pathValue.split(separator: ":") where !directory.isEmpty {
                candidates.append(URL(fileURLWithPath: String(directory)).appendingPathComponent("agy").path)
            }
        }

        var seen = Set<String>()
        for path in candidates where seen.insert(path).inserted {
            if fileManager.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    public func models(timeoutSeconds: Int = defaultModelListTimeoutSeconds) async throws -> [Model] {
        let workingDirectory = try Self.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: workingDirectory) }

        let result = try await runProcess(
            arguments: ["models"],
            workingDirectory: workingDirectory,
            timeoutSeconds: max(1, timeoutSeconds),
            onLine: nil
        )
        let models = Self.decodeModels(result.stdout)
        if result.exitCode != 0, models.isEmpty {
            throw Self.classifyFailure(exitCode: result.exitCode, detail: Self.errorDetail(from: result.stderr, stdout: result.stdout))
        }
        return models
    }

    public func translate(
        _ text: String,
        target: String,
        model: String = "",
        segmentMarker: String? = nil,
        timeoutSeconds: Int = defaultTranslationTimeoutSeconds,
        onReady: (() -> Void)? = nil,
        onText: ((String) -> Void)? = nil
    ) async throws -> String {
        guard text.utf8.count <= 12_000 else { throw CloudTranslation.Failure.inputTooLong }

        let workingDirectory = try Self.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: workingDirectory) }

        let prompt = Self.translationPrompt(text, target: target, segmentMarker: segmentMarker)
        let arguments = Self.printArguments(prompt: prompt, model: model, timeoutSeconds: max(1, timeoutSeconds))
        return try await streamPrint(
            arguments: arguments,
            workingDirectory: workingDirectory,
            timeoutSeconds: max(1, timeoutSeconds) + 10,
            onReady: onReady,
            onText: onText
        )
    }

    /// 将图片写入临时隔离目录（0600 权限）供本机 `agy` 读取分析，结束后立即清理。
    public func analyze(
        _ analysis: ImageAnalysis,
        model: String = "",
        timeoutSeconds: Int = defaultImageAnalysisTimeoutSeconds,
        onReady: (() -> Void)? = nil,
        onText: ((String) -> Void)? = nil
    ) async throws -> String {
        let workingDirectory = try Self.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: workingDirectory) }

        let imageFile = workingDirectory.appendingPathComponent("input.png")
        try analysis.pngData.write(to: imageFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: imageFile.path)

        let prompt = Self.imageAnalysisPrompt(analysis, imageFilename: imageFile.lastPathComponent)
        let arguments = Self.printArguments(prompt: prompt, model: model, timeoutSeconds: max(1, timeoutSeconds))
        return try await streamPrint(
            arguments: arguments,
            workingDirectory: workingDirectory,
            timeoutSeconds: max(1, timeoutSeconds) + 10,
            onReady: onReady,
            onText: onText
        )
    }

    // MARK: - Prompt & Arguments

    static func translationPrompt(_ text: String, target: String, segmentMarker: String? = nil) -> String {
        """
        \(CloudTranslation.instructions(target: target, segmentMarker: segmentMarker))
        Do not call any tools, read any files, or add explanations. Output only the translation.

        <source_text>
        \(text)
        </source_text>
        """
    }

    static func imageAnalysisPrompt(_ analysis: ImageAnalysis, imageFilename: String) -> String {
        """
        \(analysis.instructions)
        Inspect the PNG image at ./\(imageFilename) in the current working directory. Do not access any other files or run shell commands.

        <user_question>
        \(analysis.question)
        </user_question>
        """
    }

    static func printArguments(prompt: String, model: String, timeoutSeconds: Int) -> [String] {
        var args = [
            "-p", prompt,
            "--disable-slash-commands",
            "--output-format", "stream-json",
            "--print-timeout", "\(max(1, timeoutSeconds))s"
        ]
        let selected = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if selected.isEmpty {
            args.append(contentsOf: ["--effort", "low"])
        } else {
            args.append(contentsOf: ["--model", selected])
        }
        return args
    }

    // MARK: - Parsing

    static func decodeModels(_ data: Data) -> [Model] {
        let raw = String(decoding: data, as: UTF8.self)
        var models: [Model] = []
        var seen = Set<String>()

        for rawLine in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let latestFrame = rawLine.split(separator: "\r", omittingEmptySubsequences: false).last ?? rawLine
            let cleaned = stripANSI(String(latestFrame)).trimmingCharacters(in: .whitespaces)
            guard !cleaned.isEmpty else { continue }
            guard let separatorRange = cleaned.range(of: #"\s{2,}"#, options: .regularExpression) else { continue }

            let slug = String(cleaned[..<separatorRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let displayName = String(cleaned[separatorRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard !slug.isEmpty, !displayName.isEmpty, isValidModelSlug(slug), seen.insert(slug).inserted else {
                continue
            }
            models.append(Model(slug: slug, displayName: displayName))
        }
        return models
    }

    private static func isValidModelSlug(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "." || scalar == "_"
        }
    }

    private static func stripANSI(_ string: String) -> String {
        string.replacingOccurrences(of: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
    }

    enum StreamEvent: Equatable {
        case ready
        case text(String)
        case completed(String)
    }

    struct StreamParser {
        private(set) var text = ""
        private(set) var finished = false

        mutating func consume(_ line: String) throws -> StreamEvent? {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any],
                  let event = object["event"] as? String else {
                return nil
            }

            switch event {
            case "init":
                return .ready

            case "step_update":
                guard let update = object["step_update"] as? [String: Any],
                      (update["step_type"] as? String) == "agent_response",
                      let delta = update["text_delta"] as? String, !delta.isEmpty else {
                    return nil
                }
                text += delta
                return .text(text)

            case "result":
                finished = true
                let result = object["result"] as? [String: Any]
                let status = (result?["status"] as? String ?? "").uppercased()
                if status == "SUCCESS" {
                    let candidate = (result?["response"] as? String) ?? text
                    let final = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !final.isEmpty else { throw Failure.invalidResponse }
                    return .completed(final)
                }
                let detail = (result?["error"] as? String)
                    ?? (result?["message"] as? String)
                    ?? (object["error"] as? String)
                    ?? status
                throw AntigravityCLI.classifyFailure(exitCode: 1, detail: detail)

            case "error":
                finished = true
                let detail = (object["error"] as? String)
                    ?? (object["message"] as? String)
                    ?? ""
                throw AntigravityCLI.classifyFailure(exitCode: 1, detail: detail)

            default:
                return nil
            }
        }
    }

    static func translation(from data: Data) throws -> String {
        var parser = StreamParser()
        for line in String(decoding: data, as: UTF8.self).components(separatedBy: .newlines) {
            if case .completed(let final) = try parser.consume(line) {
                return final
            }
        }
        throw Failure.invalidResponse
    }

    static func classifyFailure(exitCode: Int32, detail: String) -> Failure {
        let trimmed = String(detail.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        let lower = trimmed.lowercased()
        if lower.contains("not authenticated") || lower.contains("unauthenticated")
            || lower.contains("sign in") || lower.contains("login required")
            || lower.contains("unauthorized") {
            return .signInRequired
        }
        if lower.contains("quota") || lower.contains("rate limit")
            || lower.contains("usage limit") || lower.contains("resource_exhausted") {
            return .usageLimit
        }
        if lower.contains("timed out") || lower.contains("timeout") || lower.contains("deadline exceeded") {
            return .timedOut
        }
        return .executionFailed(exitCode: exitCode, detail: trimmed)
    }

    // MARK: - Process Execution

    private struct ProcessOutput {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
    }

    private func streamPrint(
        arguments: [String],
        workingDirectory: URL,
        timeoutSeconds: Int,
        onReady: (() -> Void)?,
        onText: ((String) -> Void)?
    ) async throws -> String {
        var parser = StreamParser()
        var completed: String?
        var parseError: Error?

        let output = try await runProcess(
            arguments: arguments,
            workingDirectory: workingDirectory,
            timeoutSeconds: timeoutSeconds
        ) { line in
            guard parseError == nil, completed == nil else { return }
            do {
                switch try parser.consume(line) {
                case .ready:
                    onReady?()
                case .text(let current):
                    onText?(current)
                case .completed(let final):
                    completed = final
                case nil:
                    break
                }
            } catch {
                parseError = error
            }
        }

        try Task.checkCancellation()
        if let parseError { throw parseError }
        if let completed { return completed }
        if output.timedOut { throw Failure.timedOut }

        if output.exitCode == 0 {
            let fallback = parser.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !fallback.isEmpty { return fallback }
            throw Failure.invalidResponse
        }

        throw Self.classifyFailure(
            exitCode: output.exitCode,
            detail: Self.errorDetail(from: output.stderr, stdout: output.stdout)
        )
    }

    private func runProcess(
        arguments: [String],
        workingDirectory: URL,
        timeoutSeconds: Int,
        onLine: ((String) -> Void)?
    ) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.environment = Self.processEnvironment()

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let controller = ProcessController(process: process)
        process.terminationHandler = { finished in
            controller.finish(status: finished.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            throw Failure.launchFailed(error.localizedDescription)
        }

        // 关闭父进程侧写端，避免 EOF 悬挂。
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(1, timeoutSeconds)) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            controller.markTimedOutAndTerminate()
        }

        let stderrTask = Task.detached(priority: .utility) {
            Self.readBounded(stderrPipe.fileHandleForReading, limit: 64 * 1024)
        }

        return try await withTaskCancellationHandler {
            defer {
                timeoutTask.cancel()
                try? stdoutPipe.fileHandleForReading.close()
                try? stderrPipe.fileHandleForReading.close()
            }

            let maxBytes = 4 * 1024 * 1024
            var collectedStdout = Data()
            var lineBuffer = Data()
            var totalRead = 0

            for try await byte in stdoutPipe.fileHandleForReading.bytes {
                totalRead += 1
                if totalRead > maxBytes {
                    controller.terminate()
                    throw Failure.invalidResponse
                }
                if onLine == nil {
                    collectedStdout.append(byte)
                } else {
                    if byte == 10 {
                        let line = String(decoding: lineBuffer, as: UTF8.self)
                        lineBuffer.removeAll(keepingCapacity: true)
                        onLine?(line)
                    } else {
                        lineBuffer.append(byte)
                    }
                }
            }
            if onLine != nil, !lineBuffer.isEmpty {
                onLine?(String(decoding: lineBuffer, as: UTF8.self))
            }

            let exitCode = await controller.waitForExit()
            let stderrData = await stderrTask.value
            return ProcessOutput(
                exitCode: exitCode,
                stdout: collectedStdout,
                stderr: stderrData,
                timedOut: controller.wasTimedOut
            )
        } onCancel: {
            timeoutTask.cancel()
            controller.terminate()
        }
    }

    private static func readBounded(_ handle: FileHandle, limit: Int) -> Data {
        var result = Data()
        while result.count < limit {
            let chunk = (try? handle.read(upToCount: min(4096, limit - result.count))) ?? nil
            guard let chunk, !chunk.isEmpty else { break }
            result.append(chunk)
        }
        return result
    }

    private static func errorDetail(from stderr: Data, stdout: Data) -> String {
        let stderrText = stripANSI(String(decoding: stderr, as: UTF8.self)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !stderrText.isEmpty { return stderrText }
        return stripANSI(String(decoding: stdout, as: UTF8.self)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func makeScratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KirkTranslation-agy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func processEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String: String] {
        var env = base
        let extraPaths = [
            homeDirectory.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin"
        ]
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var merged: [String] = []
        var seen = Set<String>()
        for entry in extraPaths + existing where !entry.isEmpty && seen.insert(entry).inserted {
            merged.append(entry)
        }
        env["PATH"] = merged.joined(separator: ":")
        return env
    }
}

private final class ProcessController: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private var timedOut = false
    private var exitStatus: Int32?
    private var exitContinuation: CheckedContinuation<Int32, Never>?

    init(process: Process) {
        self.process = process
    }

    var wasTimedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }

    func finish(status: Int32) {
        lock.lock()
        exitStatus = status
        let continuation = exitContinuation
        exitContinuation = nil
        lock.unlock()
        continuation?.resume(returning: status)
    }

    func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let status = exitStatus {
                lock.unlock()
                continuation.resume(returning: status)
                return
            }
            exitContinuation = continuation
            lock.unlock()
        }
    }

    func markTimedOutAndTerminate() {
        lock.lock()
        timedOut = true
        let running = process.isRunning
        lock.unlock()
        if running { process.terminate() }
    }

    func terminate() {
        lock.lock()
        let running = process.isRunning
        lock.unlock()
        if running { process.terminate() }
    }
}
