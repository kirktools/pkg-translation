import Foundation
import XCTest
@testable import KirkTranslation

final class AntigravityCLITests: XCTestCase {
    func testResolveExecutablePrefersExplicitPathAndFallsBackToHomeAndPATH() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let homeBin = root.appendingPathComponent(".local/bin", isDirectory: true)
        let customBin = root.appendingPathComponent("custom", isDirectory: true)
        try FileManager.default.createDirectory(at: homeBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customBin, withIntermediateDirectories: true)

        let homeExecutable = homeBin.appendingPathComponent("agy")
        let customExecutable = customBin.appendingPathComponent("agy")
        try makeExecutable(at: homeExecutable, body: "#!/bin/sh\nexit 0\n")
        try makeExecutable(at: customExecutable, body: "#!/bin/sh\nexit 0\n")

        XCTAssertEqual(
            AntigravityCLI.resolveExecutable(explicitPath: customExecutable.path, environment: [:], homeDirectory: root),
            customExecutable
        )
        XCTAssertNil(
            AntigravityCLI.resolveExecutable(explicitPath: root.appendingPathComponent("missing").path, environment: [:], homeDirectory: root)
        )
        XCTAssertEqual(
            AntigravityCLI.resolveExecutable(environment: [:], homeDirectory: root),
            homeExecutable
        )
        XCTAssertEqual(
            AntigravityCLI.resolveExecutable(
                environment: ["PATH": customBin.path],
                homeDirectory: root.appendingPathComponent("empty-home", isDirectory: true)
            ),
            customExecutable
        )
    }

    func testDecodeModelsHandlesSpinnerFramesANSIAndDeduplication() {
        let raw = "\r⠋ Fetching available models...\r\u{001B}[32mgemini-4-neon-low\u{001B}[0m              Gemini 4 Neon (Low)\n"
            + "gemini-4-neon-high             Gemini 4 Neon (High)\n"
            + "gemini-4-neon-low              Duplicate Entry\n"
            + "Fetching available models...\n"
            + "not a valid line\n"
        let models = AntigravityCLI.decodeModels(Data(raw.utf8))
        XCTAssertEqual(models, [
            AntigravityCLI.Model(slug: "gemini-4-neon-low", displayName: "Gemini 4 Neon (Low)"),
            AntigravityCLI.Model(slug: "gemini-4-neon-high", displayName: "Gemini 4 Neon (High)")
        ])
    }

    func testPrintArgumentsUsesLowEffortByDefaultAndExplicitModelWhenProvided() {
        let defaultArgs = AntigravityCLI.printArguments(prompt: "hello", model: "", timeoutSeconds: 45)
        XCTAssertTrue(defaultArgs.contains("--effort"))
        XCTAssertTrue(defaultArgs.contains("low"))
        XCTAssertFalse(defaultArgs.contains("--model"))
        XCTAssertTrue(defaultArgs.contains("--disable-slash-commands"))
        XCTAssertTrue(defaultArgs.contains("stream-json"))
        XCTAssertTrue(defaultArgs.contains("45s"))

        let explicitArgs = AntigravityCLI.printArguments(prompt: "hello", model: "gemini-4-neon-low", timeoutSeconds: 30)
        XCTAssertTrue(explicitArgs.contains("--model"))
        XCTAssertTrue(explicitArgs.contains("gemini-4-neon-low"))
        XCTAssertFalse(explicitArgs.contains("--effort"))
    }

    func testStreamParserEmitsReadyDeltasAndCompletedResult() throws {
        var parser = AntigravityCLI.StreamParser()
        let lines = [
            "I1208 noise log line",
            #"{"event":"init","conversation_id":"c1","init":{"model":"gemini-4-neon-low"}}"#,
            #"{"event":"step_update","step_update":{"step_index":0,"state":"DONE","step_type":"user_input"}}"#,
            #"{"event":"step_update","step_update":{"step_index":1,"state":"ACTIVE","step_type":"agent_response","text_delta":"你好，"}}"#,
            #"{"event":"step_update","step_update":{"step_index":1,"state":"DONE","step_type":"agent_response","text_delta":"世界\n"}}"#,
            #"{"event":"result","result":{"status":"SUCCESS","response":"你好，世界\n"}}"#
        ]

        var events: [AntigravityCLI.StreamEvent] = []
        for line in lines {
            if let event = try parser.consume(line) {
                events.append(event)
            }
        }
        XCTAssertEqual(events, [
            .ready,
            .text("你好，"),
            .text("你好，世界\n"),
            .completed("你好，世界")
        ])
    }

    func testStreamParserClassifiesFailedResultErrors() {
        let quota = #"{"event":"result","result":{"status":"FAILED","error":"quota exceeded"}}"#
        XCTAssertThrowsError(try AntigravityCLI.translation(from: Data(quota.utf8))) { error in
            XCTAssertEqual(error as? AntigravityCLI.Failure, .usageLimit)
        }

        let auth = #"{"event":"error","error":"Unauthenticated: please sign in"}"#
        XCTAssertThrowsError(try AntigravityCLI.translation(from: Data(auth.utf8))) { error in
            XCTAssertEqual(error as? AntigravityCLI.Failure, .signInRequired)
        }

        let empty = #"{"event":"result","result":{"status":"SUCCESS","response":"   "}}"#
        XCTAssertThrowsError(try AntigravityCLI.translation(from: Data(empty.utf8))) { error in
            XCTAssertEqual(error as? AntigravityCLI.Failure, .invalidResponse)
        }
    }

    func testTranslateAndModelsRunFakeExecutableWithStreamingCallbacks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let script = root.appendingPathComponent("fake-agy")
        try makeExecutable(at: script, body: """
        #!/bin/sh
        if [ "$1" = "models" ]; then
          printf 'gemini-4-neon-low              Gemini 4 Neon (Low)\\n'
          exit 0
        fi
        printf '{"event":"init","init":{"model":"gemini-4-neon-low"}}\\n'
        printf '{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"译"}}\\n'
        printf '{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"文"}}\\n'
        printf '{"event":"result","result":{"status":"SUCCESS","response":"译文\\n"}}\\n'
        """)

        let cli = AntigravityCLI(executableURL: script)
        let models = try await cli.models()
        XCTAssertEqual(models, [AntigravityCLI.Model(slug: "gemini-4-neon-low", displayName: "Gemini 4 Neon (Low)")])

        var readyCalled = false
        var partials: [String] = []
        let translated = try await cli.translate(
            "Hello world",
            target: "Simplified Chinese",
            model: "gemini-4-neon-low",
            onReady: { readyCalled = true },
            onText: { partials.append($0) }
        )
        XCTAssertTrue(readyCalled)
        XCTAssertEqual(partials, ["译", "译文"])
        XCTAssertEqual(translated, "译文")
    }

    func testAnalyzeWritesTemporaryPNGAndCleansUpAfterCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let markerFile = root.appendingPathComponent("observed-cwd.txt")
        let script = root.appendingPathComponent("fake-agy-image")
        try makeExecutable(at: script, body: """
        #!/bin/sh
        pwd > "\(markerFile.path)"
        if [ ! -f "./input.png" ]; then
          echo "missing input.png" >&2
          exit 2
        fi
        printf '{"event":"result","result":{"status":"SUCCESS","response":"图片分析结果"}}\\n'
        """)

        let analysis = try ImageAnalysis(png: Data([0x89, 0x50, 0x4E, 0x47]), question: "这是什么", instructions: "Answer in Chinese.")
        let cli = AntigravityCLI(executableURL: script)
        let answer = try await cli.analyze(analysis)
        XCTAssertEqual(answer, "图片分析结果")

        let scratchPath = try String(contentsOf: markerFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratchPath))
    }

    func testTranslateRejectsInputOverLimitAndMapsNonZeroExit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let script = root.appendingPathComponent("fake-agy-fail")
        try makeExecutable(at: script, body: """
        #!/bin/sh
        echo "not authenticated: sign in required" >&2
        exit 1
        """)

        let cli = AntigravityCLI(executableURL: script)
        do {
            _ = try await cli.translate(String(repeating: "a", count: 12_001), target: "zh-Hans")
            XCTFail("Expected inputTooLong")
        } catch let error as CloudTranslation.Failure {
            guard case .inputTooLong = error else {
                XCTFail("Unexpected CloudTranslation.Failure: \(error)")
                return
            }
        }

        do {
            _ = try await cli.translate("hello", target: "zh-Hans")
            XCTFail("Expected signInRequired")
        } catch let error as AntigravityCLI.Failure {
            XCTAssertEqual(error, .signInRequired)
        }
    }

    private func makeExecutable(at url: URL, body: String) throws {
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
