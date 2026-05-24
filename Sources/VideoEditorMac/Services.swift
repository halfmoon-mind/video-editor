import Foundation
import CoreText
import Speech

struct CommandResult {
    let terminationStatus: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
    let stoppedByFile: URL?

    var combinedOutput: String {
        [stdout, stderr]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n")
    }
}

final class LockedOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ newData: Data) {
        guard !newData.isEmpty else { return }
        lock.lock()
        data.append(newData)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        let snapshot = data
        lock.unlock()
        return String(data: snapshot, encoding: .utf8) ?? ""
    }
}

enum AppError: LocalizedError {
    case missingTool(String)
    case commandFailed(String)
    case invalidProbeData
    case noCaptionsGenerated(URL, String)

    var errorDescription: String? {
        switch self {
        case .missingTool(let name):
            "Missing tool: \(name)"
        case .commandFailed(let message):
            message
        case .invalidProbeData:
            "Could not read video metadata."
        case .noCaptionsGenerated(let jobURL, let detail):
            "Codex did not create usable captions. Job folder: \(jobURL.path)\n\(detail)"
        }
    }
}

enum CommandRunner {
    static func run(
        _ executablePath: String,
        arguments: [String],
        currentDirectory: URL? = nil,
        progressFile: URL? = nil,
        stopWhenAnyFileExists: [URL] = [],
        timeoutSeconds: TimeInterval? = nil,
        extraEnvironment: [String: String] = [:],
        progressHandler: (@Sendable (String) -> Void)? = nil
    ) async throws -> CommandResult {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            process.currentDirectoryURL = currentDirectory
            var environment = ProcessEnvironment.forLaunching(executablePath: executablePath)
            extraEnvironment.forEach { key, value in
                environment[key] = value
            }
            process.environment = environment

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            let stdoutBuffer = LockedOutputBuffer()
            let stderrBuffer = LockedOutputBuffer()
            let stdoutHandle = stdoutPipe.fileHandleForReading
            let stderrHandle = stderrPipe.fileHandleForReading
            stdoutHandle.readabilityHandler = { handle in
                stdoutBuffer.append(handle.availableData)
            }
            stderrHandle.readabilityHandler = { handle in
                stderrBuffer.append(handle.availableData)
            }
            defer {
                stdoutHandle.readabilityHandler = nil
                stderrHandle.readabilityHandler = nil
            }

            try process.run()

            let startedAt = Date()
            var timedOut = false
            var stoppedByFile: URL?
            while process.isRunning {
                if let progressFile,
                   let progressText = try? String(contentsOf: progressFile, encoding: .utf8),
                   !progressText.isEmpty {
                    progressHandler?(progressText)
                }
                if let completedFile = firstReadyFile(in: stopWhenAnyFileExists) {
                    stoppedByFile = completedFile
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    process.terminate()
                    break
                }
                if let timeoutSeconds,
                   Date().timeIntervalSince(startedAt) >= timeoutSeconds {
                    timedOut = true
                    process.terminate()
                    break
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            if let progressFile,
               let progressText = try? String(contentsOf: progressFile, encoding: .utf8),
               !progressText.isEmpty {
                progressHandler?(progressText)
            }

            process.waitUntilExit()
            stdoutHandle.readabilityHandler = nil
            stderrHandle.readabilityHandler = nil

            stdoutBuffer.append(stdoutHandle.readDataToEndOfFile())
            stderrBuffer.append(stderrHandle.readDataToEndOfFile())
            return CommandResult(
                terminationStatus: process.terminationStatus,
                stdout: stdoutBuffer.text,
                stderr: stderrBuffer.text,
                timedOut: timedOut,
                stoppedByFile: stoppedByFile
            )
        }.value
    }

    private static func firstReadyFile(in urls: [URL]) -> URL? {
        let fileManager = FileManager.default
        return urls.first { url in
            guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? NSNumber else {
                return false
            }
            return size.intValue > 0
        }
    }
}

enum ProcessEnvironment {
    static func forLaunching(executablePath: String) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = launchPath(executablePath: executablePath)
        return environment
    }

    private static func launchPath(executablePath: String) -> String {
        let currentEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        let executableDirectory = URL(fileURLWithPath: executablePath)
            .deletingLastPathComponent()
            .path
        let fixedEntries = [
            executableDirectory,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        return uniquePathEntries(fixedEntries + currentEntries)
            .joined(separator: ":")
    }

    private static func uniquePathEntries(_ entries: [String]) -> [String] {
        var seen = Set<String>()
        return entries.filter { entry in
            guard !entry.isEmpty, !seen.contains(entry) else { return false }
            seen.insert(entry)
            return true
        }
    }
}

final class SecurityScopedResourceAccess {
    private let url: URL
    private let didStartAccessing: Bool

    init(url: URL) {
        self.url = url
        self.didStartAccessing = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if didStartAccessing {
            url.stopAccessingSecurityScopedResource()
        }
    }
}

enum RecentFileBookmarks {
    private static let videoURLKey = "recent.video.url.bookmark"
    private static let outputDirectoryKey = "recent.output.directory.bookmark"
    private static let outputFileNameKey = "recent.output.fileName"

    struct RestoredOutput {
        let url: URL
        let directoryURL: URL
    }

    static func saveVideoURL(_ url: URL) {
        saveBookmark(for: url, key: videoURLKey)
    }

    static func restoreVideoURL() -> URL? {
        restoreBookmark(for: videoURLKey)
    }

    static func saveOutputURL(_ url: URL) {
        let directoryURL = url.deletingLastPathComponent()
        saveBookmark(for: directoryURL, key: outputDirectoryKey)
        UserDefaults.standard.set(url.lastPathComponent, forKey: outputFileNameKey)
    }

    static func restoreOutputURL() -> RestoredOutput? {
        guard let directoryURL = restoreBookmark(for: outputDirectoryKey),
              let fileName = UserDefaults.standard.string(forKey: outputFileNameKey),
              !fileName.isEmpty else {
            return nil
        }
        return RestoredOutput(
            url: directoryURL.appendingPathComponent(fileName),
            directoryURL: directoryURL
        )
    }

    private static func saveBookmark(for url: URL, key: String) {
        do {
            let bookmark = try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(bookmark, forKey: key)
        } catch {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private static func restoreBookmark(for key: String) -> URL? {
        guard let bookmark = UserDefaults.standard.data(forKey: key) else {
            return nil
        }

        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            if isStale {
                saveBookmark(for: url, key: key)
            }
            return url
        } catch {
            UserDefaults.standard.removeObject(forKey: key)
            return nil
        }
    }
}

enum ToolLocator {
    static func find(_ executableName: String) -> String? {
        let fileManager = FileManager.default
        let pathEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        let fixedCandidates = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin"
        ]

        for directory in pathEntries + fixedCandidates {
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent(executableName).path
            if fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }

        if executableName == "codex" {
            return findCodexInNVM()
        }
        return nil
    }

    private static func findCodexInNVM() -> String? {
        let fileManager = FileManager.default
        let nodeVersionsURL = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".nvm/versions/node", isDirectory: true)
        guard let versions = try? fileManager.contentsOfDirectory(
            at: nodeVersionsURL,
            includingPropertiesForKeys: nil
        ) else {
            return nil
        }

        return versions
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .map { $0.appendingPathComponent("bin/codex").path }
            .first { fileManager.isExecutableFile(atPath: $0) }
    }
}

enum TranscriptionToolAvailability {
    static let knownToolNames = [
        "whisper",
        "whisper-cpp",
        "whisper-cli",
        "whisper.cpp",
        "whisperx",
        "stable-ts",
        "mlx_whisper",
        "parakeet-mlx",
        "faster-whisper",
        "whisper-ctranslate2",
        "aeneas_execute_task",
        "pocketsphinx_continuous",
        "sherpa-onnx-offline",
        "vosk-transcriber"
    ]

    static var availableTools: [String] {
        knownToolNames.filter { ToolLocator.find($0) != nil }
    }

    static var hasKnownTool: Bool {
        !availableTools.isEmpty
    }
}

private struct LocalLyricToolchain {
    let pythonURL: URL
    let venvURL: URL
    let cacheURL: URL

    var environment: [String: String] {
        [
            "HF_HOME": cacheURL.appendingPathComponent("huggingface", isDirectory: true).path,
            "TORCH_HOME": cacheURL.appendingPathComponent("torch", isDirectory: true).path,
            "XDG_CACHE_HOME": cacheURL.path
        ]
    }

    var demucsAvailable: Bool {
        FileManager.default.fileExists(atPath: venvURL.appendingPathComponent("bin/demucs").path)
    }

    var mlxWhisperAvailable: Bool {
        FileManager.default.fileExists(atPath: venvURL.appendingPathComponent("bin/mlx_whisper").path)
    }

    var openAIWhisperAvailable: Bool {
        FileManager.default.fileExists(atPath: venvURL.appendingPathComponent("bin/whisper").path)
    }
}

private enum LocalLyricToolchainManager {
    static let modelName = "mlx-community/whisper-large-v3-mlx"

    static func ensureInstalled(progress: ProgressCallback?) async throws -> LocalLyricToolchain {
        let fileManager = FileManager.default
        let rootURL = try toolsRootURL()
        let venvURL = rootURL.appendingPathComponent("venv", isDirectory: true)
        let cacheURL = rootURL.appendingPathComponent("cache", isDirectory: true)
        let pythonURL = venvURL.appendingPathComponent("bin/python3")
        let toolchain = LocalLyricToolchain(pythonURL: pythonURL, venvURL: venvURL, cacheURL: cacheURL)

        if fileManager.isExecutableFile(atPath: pythonURL.path),
           toolchain.demucsAvailable,
           toolchain.mlxWhisperAvailable,
           toolchain.openAIWhisperAvailable {
            return toolchain
        }

        await progress?(
            OperationProgress(
                title: "Installing lyric tools",
                detail: "Creating the local Demucs + MLX Whisper environment.",
                fraction: 0.04,
                stepIndex: 1,
                stepCount: 7
            )
        )

        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: cacheURL, withIntermediateDirectories: true)

        let basePythonURL = try await compatiblePythonURL()
        if !fileManager.isExecutableFile(atPath: pythonURL.path) {
            let venvResult = try await CommandRunner.run(
                basePythonURL.path,
                arguments: ["-m", "venv", venvURL.path],
                currentDirectory: rootURL,
                timeoutSeconds: 180
            )
            guard venvResult.terminationStatus == 0 else {
                throw AppError.commandFailed("Could not create lyric sync Python environment.\n\(venvResult.combinedOutput)")
            }
        }

        await progress?(
            OperationProgress(
                title: "Installing lyric tools",
                detail: "Updating Python packaging tools.",
                fraction: 0.10,
                stepIndex: 2,
                stepCount: 7
            )
        )
        let pipUpgrade = try await CommandRunner.run(
            pythonURL.path,
            arguments: ["-m", "pip", "install", "--upgrade", "pip", "setuptools", "wheel"],
            currentDirectory: rootURL,
            timeoutSeconds: 600,
            extraEnvironment: toolchain.environment
        )
        guard pipUpgrade.terminationStatus == 0 else {
            throw AppError.commandFailed("Could not update lyric sync Python packaging tools.\n\(pipUpgrade.combinedOutput)")
        }

        await progress?(
            OperationProgress(
                title: "Installing lyric tools",
                detail: "Installing Demucs and MLX Whisper. This can take several minutes.",
                fraction: 0.18,
                stepIndex: 3,
                stepCount: 7
            )
        )
        let packageInstall = try await CommandRunner.run(
            pythonURL.path,
            arguments: ["-m", "pip", "install", "--upgrade", "demucs", "mlx-whisper", "openai-whisper", "torchcodec", "huggingface_hub[hf_xet]"],
            currentDirectory: rootURL,
            timeoutSeconds: 1_800,
            extraEnvironment: toolchain.environment
        )
        guard packageInstall.terminationStatus == 0 else {
            throw AppError.commandFailed("Could not install Demucs and MLX Whisper.\n\(packageInstall.combinedOutput)")
        }

        await progress?(
            OperationProgress(
                title: "Installing lyric tools",
                detail: "Checking installed lyric sync tools.",
                fraction: 0.40,
                stepIndex: 4,
                stepCount: 7
            )
        )
        guard fileManager.isExecutableFile(atPath: pythonURL.path),
              toolchain.demucsAvailable,
              toolchain.mlxWhisperAvailable,
              toolchain.openAIWhisperAvailable else {
            throw AppError.commandFailed("Demucs, MLX Whisper, or OpenAI Whisper was not installed correctly in \(venvURL.path).")
        }

        return toolchain
    }

    private static func toolsRootURL() throws -> URL {
        guard let applicationSupportURL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw AppError.commandFailed("Could not locate the user Application Support directory.")
        }
        return applicationSupportURL
            .appendingPathComponent("VideoEditor", isDirectory: true)
            .appendingPathComponent("LyricSyncTools", isDirectory: true)
    }

    private static func compatiblePythonURL() async throws -> URL {
        var candidates: [String] = []
        if let pathPython = ToolLocator.find("python3") {
            candidates.append(pathPython)
        }

        candidates.append(contentsOf: [
            "\(NSHomeDirectory())/.pyenv/versions/3.12.10/bin/python3",
            "\(NSHomeDirectory())/.pyenv/versions/3.12/bin/python3",
            "\(NSHomeDirectory())/.pyenv/versions/3.11/bin/python3",
            "/opt/homebrew/bin/python3.12",
            "/opt/homebrew/bin/python3.11",
            "/opt/homebrew/bin/python3",
            "/usr/bin/python3"
        ])

        var seen = Set<String>()
        for candidate in candidates where !seen.contains(candidate) {
            seen.insert(candidate)
            guard FileManager.default.isExecutableFile(atPath: candidate) else { continue }
            let result = try await CommandRunner.run(
                candidate,
                arguments: [
                    "-c",
                    "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')"
                ],
                timeoutSeconds: 10
            )
            guard result.terminationStatus == 0 else { continue }
            let version = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = version.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 2 else { continue }
            let major = parts[0]
            let minor = parts[1]
            if major == 3, (10...12).contains(minor) {
                return URL(fileURLWithPath: candidate)
            }
        }

        throw AppError.commandFailed(
            """
            Could not find a compatible Python 3.10-3.12 for Demucs and MLX Whisper.
            Install Python 3.12, then try Sync Lyrics again.
            """
        )
    }
}

private enum CodexJobTimeout {
    static let captionGeneration: TimeInterval = 600
    static let lyricSync: TimeInterval = 600

    static func display(_ seconds: TimeInterval) -> String {
        let wholeSeconds = Int(seconds.rounded())
        if wholeSeconds >= 60, wholeSeconds.isMultiple(of: 60) {
            let minutes = wholeSeconds / 60
            return "\(minutes) \(minutes == 1 ? "minute" : "minutes")"
        }
        return "\(wholeSeconds) seconds"
    }
}

private struct TimedTextSegment {
    let text: String
    let start: Double
    let duration: Double

    var end: Double {
        start + max(0.08, duration)
    }
}

private struct WhisperTranscript: Decodable {
    let text: String?
    let words: [Word]

    struct Word: Decodable {
        let text: String
        let start: Double
        let end: Double
    }
}

private struct LyricAlignmentResult {
    let cues: [SubtitleCue]
    let diagnostics: LyricAlignmentDiagnostics
}

private struct LyricAlignmentDiagnostics {
    struct Match {
        let lineIndex: Int
        let line: String
        let start: Double
        let end: Double
        let score: Double
        let windowText: String
    }

    let lyricLineCount: Int
    let transcriptSegmentCount: Int
    let transcriptCharacterCount: Int
    let matchedWindowCharacterCount: Int
    let matches: [Match]

    var matchedLineCount: Int {
        matches.count
    }

    var averageScore: Double {
        guard !matches.isEmpty else { return 0 }
        return matches.map(\.score).reduce(0, +) / Double(matches.count)
    }

    var highestScore: Double {
        matches.map(\.score).max() ?? 0
    }

    var matchedTranscriptCoverage: Double {
        guard transcriptCharacterCount > 0 else { return 0 }
        return min(1, Double(matchedWindowCharacterCount) / Double(transcriptCharacterCount))
    }

    var reliabilityScore: Double {
        let anchorScore = min(1, Double(matchedLineCount) / 3)
        let score = (averageScore * 0.55) + (matchedTranscriptCoverage * 0.20) + (anchorScore * 0.25)
        return min(1, max(0, score))
    }

    var isReliable: Bool {
        if matchedLineCount >= 2, averageScore >= 0.70 {
            return true
        }
        if matchedLineCount >= 4,
           highestScore >= 0.92,
           averageScore >= 0.55,
           matchedTranscriptCoverage >= 0.30 {
            return true
        }
        return matchedLineCount == 1 &&
            highestScore >= 0.92 &&
            matchedTranscriptCoverage >= 0.55
    }

    var summary: String {
        let score = String(format: "%.2f", reliabilityScore)
        let average = String(format: "%.2f", averageScore)
        let coverage = String(format: "%.0f%%", matchedTranscriptCoverage * 100)
        return "\(matchedLineCount)/\(lyricLineCount) lyric anchors, average score \(average), transcript coverage \(coverage), reliability \(score)"
    }
}

private struct LyricTranscriptionOutcome {
    let sourceName: String
    let transcriptURL: URL
    let alignment: LyricAlignmentResult
}

private enum LyricTimingEstimator {
    static func makeCues(lyrics: String, videoDuration: Double) -> [SubtitleCue] {
        makeCues(
            lines: lyricLines(from: lyrics),
            videoDuration: videoDuration,
            startTime: nil,
            endTime: nil
        )
    }

    static func makeCues(
        lines: [String],
        videoDuration: Double,
        startTime requestedStartTime: Double?,
        endTime requestedEndTime: Double?
    ) -> [SubtitleCue] {
        guard !lines.isEmpty, videoDuration > 0 else { return [] }

        let cueCount = lines.count
        let leadIn = min(1.25, max(0.25, videoDuration * 0.015))
        let tailOut = min(1.25, max(0.25, videoDuration * 0.015))
        let startTime = min(max(0, requestedStartTime ?? leadIn), max(0, videoDuration - 0.25))
        let endTime = min(
            videoDuration,
            max(startTime + 0.25, requestedEndTime ?? (videoDuration - tailOut))
        )
        let windowDuration = max(0.25, endTime - startTime)
        let gap = cueCount > 1 ? min(0.08, max(0.02, windowDuration / Double(cueCount) * 0.03)) : 0
        let lyricDuration = max(0.25, windowDuration - (gap * Double(max(0, cueCount - 1))))

        let weights = lines.map(lineWeight)
        let totalWeight = max(0.001, weights.reduce(0, +))
        var cursor = startTime

        return lines.enumerated().map { index, line in
            let proportionalDuration = lyricDuration * (weights[index] / totalWeight)
            let cueStart = min(cursor, videoDuration)
            let cueEnd: Double
            if index == cueCount - 1 {
                cueEnd = min(videoDuration, max(cueStart + 0.25, endTime))
            } else {
                cueEnd = min(videoDuration, max(cueStart + 0.25, cueStart + proportionalDuration))
            }
            cursor = cueEnd + gap
            return SubtitleCue(start: cueStart, end: cueEnd, text: visuallyWrapped(line))
        }
    }

    static func lyricLines(from lyrics: String) -> [String] {
        lyrics
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func lineWeight(_ line: String) -> Double {
        let meaningfulCharacterCount = line.unicodeScalars.filter { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar) &&
            !CharacterSet.punctuationCharacters.contains(scalar)
        }.count
        return pow(Double(max(1, meaningfulCharacterCount)), 0.78)
    }

    private static func visuallyWrapped(_ line: String) -> String {
        let maxLineLength = 24
        guard line.count > maxLineLength else { return line }

        let words = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard words.count > 1 else { return line }

        var bestSplitIndex = 1
        var bestDistance = Int.max
        for splitIndex in 1..<words.count {
            let firstLength = words[..<splitIndex].joined(separator: " ").count
            let secondLength = words[splitIndex...].joined(separator: " ").count
            let distance = abs(firstLength - secondLength)
            if distance < bestDistance {
                bestSplitIndex = splitIndex
                bestDistance = distance
            }
        }

        return [
            words[..<bestSplitIndex].joined(separator: " "),
            words[bestSplitIndex...].joined(separator: " ")
        ].joined(separator: "\n")
    }
}

@MainActor
private enum NativeSpeechTranscriber {
    static func transcribe(audioURL: URL, localeIdentifier: String) async throws -> [TimedTextSegment] {
        let authorizationStatus = await requestAuthorization()
        guard authorizationStatus == .authorized else {
            throw AppError.commandFailed(speechAuthorizationMessage(for: authorizationStatus))
        }

        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))
            ?? SFSpeechRecognizer()
        guard let recognizer else {
            throw AppError.commandFailed("macOS Speech Recognition is not available on this Mac.")
        }
        guard recognizer.isAvailable else {
            throw AppError.commandFailed("macOS Speech Recognition is currently unavailable. Try again after network or dictation services are available.")
        }

        return try await withCheckedThrowingContinuation { continuation in
            let box = SpeechRecognitionContinuationBox(continuation: continuation)
            let request = SFSpeechURLRecognitionRequest(url: audioURL)
            request.shouldReportPartialResults = false
            request.taskHint = .dictation

            let timeout = DispatchWorkItem {
                box.cancel(
                    with: AppError.commandFailed("macOS Speech Recognition timed out before returning a transcript.")
                )
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: timeout)

            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    timeout.cancel()
                    let segments = result.bestTranscription.segments.map {
                        TimedTextSegment(
                            text: $0.substring,
                            start: $0.timestamp,
                            duration: $0.duration
                        )
                    }
                    box.resume(returning: segments)
                    return
                }

                if let error {
                    timeout.cancel()
                    box.resume(throwing: error)
                }
            }
            box.setTask(task)
        }
    }

    private static func requestAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private static func speechAuthorizationMessage(for status: SFSpeechRecognizerAuthorizationStatus) -> String {
        switch status {
        case .notDetermined:
            "Speech recognition permission was not granted."
        case .denied:
            "Speech recognition permission is denied. Enable it in System Settings > Privacy & Security > Speech Recognition for Video Editor."
        case .restricted:
            "Speech recognition is restricted on this Mac."
        case .authorized:
            "Speech recognition is authorized."
        @unknown default:
            "Speech recognition permission is unavailable."
        }
    }
}

private final class SpeechRecognitionContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[TimedTextSegment], Error>?
    private var task: SFSpeechRecognitionTask?

    init(continuation: CheckedContinuation<[TimedTextSegment], Error>) {
        self.continuation = continuation
    }

    func setTask(_ task: SFSpeechRecognitionTask) {
        lock.lock()
        self.task = task
        lock.unlock()
    }

    func resume(returning segments: [TimedTextSegment]) {
        resume(.success(segments))
    }

    func resume(throwing error: Error) {
        resume(.failure(error))
    }

    func cancel(with error: Error) {
        lock.lock()
        let task = task
        lock.unlock()
        task?.cancel()
        resume(.failure(error))
    }

    private func resume(_ result: Result<[TimedTextSegment], Error>) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()

        guard let continuation else { return }
        switch result {
        case .success(let segments):
            continuation.resume(returning: segments)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }
}

private enum LyricTranscriptAligner {
    private struct NormalizedSegment {
        let text: String
        let rawText: String
        let start: Double
        let end: Double
    }

    private struct LineMatch {
        let startSegmentIndex: Int
        let endSegmentIndex: Int
        let start: Double
        let end: Double
        let score: Double
        let windowText: String
        let normalizedWindowLength: Int
    }

    private struct LineCandidate {
        let startSegmentIndex: Int
        let endSegmentIndex: Int
        let score: Double
        let windowText: String
        let normalizedWindowLength: Int
        let quality: MatchQuality

        func lineMatch(in segments: [NormalizedSegment], videoDuration: Double) -> LineMatch {
            LineMatch(
                startSegmentIndex: startSegmentIndex,
                endSegmentIndex: endSegmentIndex,
                start: max(0, segments[startSegmentIndex].start - 0.12),
                end: min(videoDuration, segments[endSegmentIndex].end + 0.18),
                score: score,
                windowText: windowText,
                normalizedWindowLength: normalizedWindowLength
            )
        }
    }

    static func makeCues(
        lyrics: String,
        transcriptSegments: [TimedTextSegment],
        videoDuration: Double
    ) -> [SubtitleCue] {
        makeAlignment(
            lyrics: lyrics,
            transcriptSegments: transcriptSegments,
            videoDuration: videoDuration
        ).cues
    }

    static func makeAlignment(
        lyrics: String,
        transcriptSegments: [TimedTextSegment],
        videoDuration: Double
    ) -> LyricAlignmentResult {
        let lines = LyricTimingEstimator.lyricLines(from: lyrics)
        guard !lines.isEmpty, videoDuration > 0 else {
            return LyricAlignmentResult(
                cues: [],
                diagnostics: LyricAlignmentDiagnostics(
                    lyricLineCount: lines.count,
                    transcriptSegmentCount: 0,
                    transcriptCharacterCount: 0,
                    matchedWindowCharacterCount: 0,
                    matches: []
                )
            )
        }

        let normalizedSegments = transcriptSegments.compactMap { segment -> NormalizedSegment? in
            let text = normalized(segment.text)
            guard !text.isEmpty else { return nil }
            return NormalizedSegment(
                text: text,
                rawText: segment.text,
                start: max(0, segment.start),
                end: min(videoDuration, segment.end)
            )
        }
        let transcriptCharacterCount = normalizedSegments.map(\.text.count).reduce(0, +)
        let emptyDiagnostics = LyricAlignmentDiagnostics(
            lyricLineCount: lines.count,
            transcriptSegmentCount: normalizedSegments.count,
            transcriptCharacterCount: transcriptCharacterCount,
            matchedWindowCharacterCount: 0,
            matches: []
        )
        guard let firstSegment = normalizedSegments.first,
              let lastSegment = normalizedSegments.last else {
            return LyricAlignmentResult(cues: [], diagnostics: emptyDiagnostics)
        }

        let speechStart = max(0, firstSegment.start - 0.35)
        let speechEnd = min(videoDuration, lastSegment.end + 0.55)
        let strictMatches = match(lines: lines, segments: normalizedSegments, videoDuration: videoDuration)
        let anchorMatches = strongAnchorMatches(
            lines: lines,
            segments: normalizedSegments,
            videoDuration: videoDuration
        )
        let recoveredMatches = recoverMatchesAroundAnchors(
            lines: lines,
            segments: normalizedSegments,
            strongMatches: anchorMatches.isEmpty ? strictMatches : anchorMatches,
            videoDuration: videoDuration
        )
        let matches = bestMatchSet(strictMatches, recoveredMatches)
        guard let firstMatchedLineIndex = matches.keys.min(),
              let lastMatchedLineIndex = matches.keys.max() else {
            return LyricAlignmentResult(cues: [], diagnostics: emptyDiagnostics)
        }

        let cues = fillUnmatchedLines(
            lines: lines,
            matches: matches,
            lineRange: firstMatchedLineIndex...lastMatchedLineIndex,
            speechStart: speechStart,
            speechEnd: speechEnd,
            videoDuration: videoDuration
        )
        let matchDiagnostics = matches
            .sorted { $0.key < $1.key }
            .map { lineIndex, match in
                LyricAlignmentDiagnostics.Match(
                    lineIndex: lineIndex,
                    line: lines[lineIndex],
                    start: match.start,
                    end: match.end,
                    score: match.score,
                    windowText: match.windowText
                )
            }
        let matchedWindowCharacterCount = matches.values
            .map(\.normalizedWindowLength)
            .reduce(0, +)
        let diagnostics = LyricAlignmentDiagnostics(
            lyricLineCount: lines.count,
            transcriptSegmentCount: normalizedSegments.count,
            transcriptCharacterCount: transcriptCharacterCount,
            matchedWindowCharacterCount: matchedWindowCharacterCount,
            matches: matchDiagnostics
        )
        return LyricAlignmentResult(cues: cues, diagnostics: diagnostics)
    }

    private static func match(
        lines: [String],
        segments: [NormalizedSegment],
        videoDuration: Double
    ) -> [Int: LineMatch] {
        var matches: [Int: LineMatch] = [:]
        var searchStartIndex = 0

        for (lineIndex, line) in lines.enumerated() {
            let lineText = normalized(line)
            guard !lineText.isEmpty, searchStartIndex < segments.count else { continue }

            let targetLength = lineText.count
            let maxWindowSegments = min(14, max(3, (targetLength / 2) + 4))
            var bestStartIndex = searchStartIndex
            var bestEndIndex = searchStartIndex
            var bestQuality: MatchQuality?
            var bestWindowText = ""

            for startIndex in searchStartIndex..<segments.count {
                var windowText = ""
                let endLimit = min(segments.count, startIndex + maxWindowSegments)
                for endIndex in startIndex..<endLimit {
                    windowText += segments[endIndex].text
                    if windowText.count > (targetLength * 2) + 8 {
                        break
                    }

                    let quality = matchQuality(lineText: lineText, windowText: windowText)
                    if quality.score > (bestQuality?.score ?? 0) {
                        bestQuality = quality
                        bestStartIndex = startIndex
                        bestEndIndex = endIndex
                        bestWindowText = segments[startIndex...endIndex]
                            .map(\.rawText)
                            .joined(separator: " ")
                    }
                }
            }

            guard let bestQuality, bestQuality.isAcceptable else {
                continue
            }

            if bestQuality.score >= 0.70 {
                matches[lineIndex] = LineMatch(
                    startSegmentIndex: bestStartIndex,
                    endSegmentIndex: bestEndIndex,
                    start: max(0, segments[bestStartIndex].start - 0.12),
                    end: min(videoDuration, segments[bestEndIndex].end + 0.18),
                    score: bestQuality.score,
                    windowText: bestWindowText,
                    normalizedWindowLength: segments[bestStartIndex...bestEndIndex]
                        .map(\.text.count)
                        .reduce(0, +)
                )
                searchStartIndex = min(segments.count, bestEndIndex + 1)
            }
        }

        return matches
    }

    private static func strongAnchorMatches(
        lines: [String],
        segments: [NormalizedSegment],
        videoDuration: Double
    ) -> [Int: LineMatch] {
        lines.enumerated().reduce(into: [Int: LineMatch]()) { matches, item in
            let (lineIndex, line) = item
            guard let candidate = bestCandidate(for: line, in: segments),
                  candidate.quality.lcsSimilarity >= 0.92,
                  candidate.quality.ngramRecall >= 0.92,
                  candidate.score >= 0.92 else {
                return
            }
            matches[lineIndex] = candidate.lineMatch(in: segments, videoDuration: videoDuration)
        }
    }

    private static func recoverMatchesAroundAnchors(
        lines: [String],
        segments: [NormalizedSegment],
        strongMatches: [Int: LineMatch],
        videoDuration: Double
    ) -> [Int: LineMatch] {
        guard !strongMatches.isEmpty else { return [:] }

        var bestMatches = strongMatches
        for (anchorLineIndex, anchorMatch) in strongMatches {
            var recovered = [anchorLineIndex: anchorMatch]

            var previousStartSegmentIndex = anchorMatch.startSegmentIndex
            var missedLineCount = 0
            if anchorLineIndex > 0 {
                for lineIndex in stride(from: anchorLineIndex - 1, through: 0, by: -1) {
                    let candidate = bestCandidate(
                        for: lines[lineIndex],
                        in: segments,
                        maxEndSegmentIndex: previousStartSegmentIndex - 1
                    )
                    if let candidate, candidate.score >= weakBlockCandidateThreshold {
                        recovered[lineIndex] = candidate.lineMatch(in: segments, videoDuration: videoDuration)
                        previousStartSegmentIndex = candidate.startSegmentIndex
                        missedLineCount = 0
                    } else {
                        missedLineCount += 1
                        if missedLineCount >= 3 {
                            break
                        }
                    }
                }
            }

            var previousEndSegmentIndex = anchorMatch.endSegmentIndex
            missedLineCount = 0
            if anchorLineIndex + 1 < lines.count {
                for lineIndex in (anchorLineIndex + 1)..<lines.count {
                    let candidate = bestCandidate(
                        for: lines[lineIndex],
                        in: segments,
                        minStartSegmentIndex: previousEndSegmentIndex + 1
                    )
                    if let candidate, candidate.score >= weakBlockCandidateThreshold {
                        recovered[lineIndex] = candidate.lineMatch(in: segments, videoDuration: videoDuration)
                        previousEndSegmentIndex = candidate.endSegmentIndex
                        missedLineCount = 0
                    } else {
                        missedLineCount += 1
                        if missedLineCount >= 3 {
                            break
                        }
                    }
                }
            }

            bestMatches = bestMatchSet(bestMatches, recovered)
        }

        return bestMatches
    }

    private static let weakBlockCandidateThreshold = 0.50

    private static func bestCandidate(
        for line: String,
        in segments: [NormalizedSegment],
        minStartSegmentIndex: Int = 0,
        maxEndSegmentIndex: Int? = nil
    ) -> LineCandidate? {
        let lineText = normalized(line)
        guard !lineText.isEmpty, !segments.isEmpty else { return nil }

        let lowerStartIndex = min(max(0, minStartSegmentIndex), segments.count)
        guard lowerStartIndex < segments.count else { return nil }
        let upperEndIndex = min(maxEndSegmentIndex ?? (segments.count - 1), segments.count - 1)
        guard lowerStartIndex <= upperEndIndex else { return nil }

        let targetLength = lineText.count
        let maxWindowSegments = min(14, max(3, (targetLength / 2) + 4))
        var bestCandidate: LineCandidate?

        for startIndex in lowerStartIndex...upperEndIndex {
            var windowText = ""
            let endLimit = min(upperEndIndex + 1, startIndex + maxWindowSegments)
            guard startIndex < endLimit else { continue }

            for endIndex in startIndex..<endLimit {
                windowText += segments[endIndex].text
                if windowText.count > (targetLength * 2) + 8 {
                    break
                }

                let quality = matchQuality(lineText: lineText, windowText: windowText)
                if quality.score > (bestCandidate?.score ?? 0) {
                    bestCandidate = LineCandidate(
                        startSegmentIndex: startIndex,
                        endSegmentIndex: endIndex,
                        score: quality.score,
                        windowText: segments[startIndex...endIndex]
                            .map(\.rawText)
                            .joined(separator: " "),
                        normalizedWindowLength: segments[startIndex...endIndex]
                            .map(\.text.count)
                            .reduce(0, +),
                        quality: quality
                    )
                }
            }
        }

        return bestCandidate
    }

    private static func bestMatchSet(
        _ lhs: [Int: LineMatch],
        _ rhs: [Int: LineMatch]
    ) -> [Int: LineMatch] {
        if rhs.count != lhs.count {
            return rhs.count > lhs.count ? rhs : lhs
        }
        return averageScore(rhs) > averageScore(lhs) ? rhs : lhs
    }

    private static func averageScore(_ matches: [Int: LineMatch]) -> Double {
        guard !matches.isEmpty else { return 0 }
        return matches.values.map(\.score).reduce(0, +) / Double(matches.count)
    }

    private struct MatchQuality {
        let score: Double
        let lineLength: Int
        let lcsSimilarity: Double
        let ngramRecall: Double
        let ngramPrecision: Double

        var isAcceptable: Bool {
            if lineLength <= 4 {
                return score >= 0.82 && lcsSimilarity >= 0.82
            }
            if lineLength <= 7 {
                return score >= 0.76 && lcsSimilarity >= 0.76 && ngramRecall >= 0.55
            }
            return score >= 0.70 && ngramRecall >= 0.68 && ngramPrecision >= 0.50
        }
    }

    private static func matchQuality(lineText: String, windowText: String) -> MatchQuality {
        let similarity = lcsSimilarity(lineText, windowText)
        let lengthPenalty = Double(abs(windowText.count - lineText.count)) / Double(max(lineText.count, windowText.count, 1))
        let ngrams = ngramOverlap(lineText, windowText)
        let score = (similarity * 0.55) +
            (ngrams.recall * 0.30) +
            (ngrams.precision * 0.15) -
            (lengthPenalty * 0.10)
        return MatchQuality(
            score: min(1, max(0, score)),
            lineLength: lineText.count,
            lcsSimilarity: similarity,
            ngramRecall: ngrams.recall,
            ngramPrecision: ngrams.precision
        )
    }

    private static func ngramOverlap(_ lhs: String, _ rhs: String) -> (recall: Double, precision: Double) {
        let lhsCharacters = Array(lhs)
        let rhsCharacters = Array(rhs)
        guard !lhsCharacters.isEmpty, !rhsCharacters.isEmpty else {
            return (0, 0)
        }
        let size = min(lhsCharacters.count, rhsCharacters.count) < 5 ? 1 : 2
        let lhsGrams = Set(ngrams(lhsCharacters, size: size))
        let rhsGrams = Set(ngrams(rhsCharacters, size: size))
        guard !lhsGrams.isEmpty, !rhsGrams.isEmpty else {
            return (0, 0)
        }
        let overlap = lhsGrams.intersection(rhsGrams).count
        return (
            Double(overlap) / Double(lhsGrams.count),
            Double(overlap) / Double(rhsGrams.count)
        )
    }

    private static func ngrams(_ characters: [Character], size: Int) -> [String] {
        guard characters.count >= size else { return [] }
        return (0...(characters.count - size)).map { index in
            String(characters[index..<(index + size)])
        }
    }

    private static func fillUnmatchedLines(
        lines: [String],
        matches: [Int: LineMatch],
        lineRange: ClosedRange<Int>,
        speechStart: Double,
        speechEnd: Double,
        videoDuration: Double
    ) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var index = max(0, lineRange.lowerBound)
        let lastIndex = min(lines.count - 1, lineRange.upperBound)
        var previousEnd = max(speechStart, matches[index]?.start ?? speechStart)

        while index <= lastIndex {
            if let match = matches[index] {
                let start = min(videoDuration, max(previousEnd, match.start))
                let end = min(videoDuration, max(start + 0.35, match.end))
                cues.append(SubtitleCue(start: start, end: end, text: lines[index]))
                previousEnd = end
                index += 1
                continue
            }

            let runStart = index
            while index <= lastIndex, matches[index] == nil {
                index += 1
            }

            let nextStart = index <= lastIndex ? (matches[index]?.start ?? speechEnd) : speechEnd
            let spanStart = min(videoDuration, previousEnd + (cues.isEmpty ? 0 : 0.04))
            let spanEnd = min(videoDuration, max(spanStart + Double(index - runStart) * 0.35, nextStart - 0.04))
            let estimated = LyricTimingEstimator.makeCues(
                lines: Array(lines[runStart..<index]),
                videoDuration: videoDuration,
                startTime: spanStart,
                endTime: spanEnd
            )
            cues.append(contentsOf: estimated)
            previousEnd = cues.last?.end ?? previousEnd
        }

        return cues
    }

    private static func normalized(_ raw: String) -> String {
        raw
            .lowercased()
            .folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: nil)
            .unicodeScalars
            .filter { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }
            .map(String.init)
            .joined()
    }

    private static func lcsSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let a = Array(lhs)
        let b = Array(rhs)
        guard !a.isEmpty, !b.isEmpty else { return 0 }

        var previous = Array(repeating: 0, count: b.count + 1)
        var current = previous
        for i in 1...a.count {
            current[0] = 0
            for j in 1...b.count {
                if a[i - 1] == b[j - 1] {
                    current[j] = previous[j - 1] + 1
                } else {
                    current[j] = max(previous[j], current[j - 1])
                }
            }
            swap(&previous, &current)
        }

        let lcs = Double(previous[b.count])
        return (2 * lcs) / Double(a.count + b.count)
    }
}

enum FontRegistry {
    static func registerBundledFonts() {
        guard let fontsURL = BundledResources.fontsDirectory else {
            return
        }
        guard let fontURLs = try? FileManager.default.contentsOfDirectory(
            at: fontsURL,
            includingPropertiesForKeys: nil
        ) else {
            return
        }

        for fontURL in fontURLs where ["ttf", "otf"].contains(fontURL.pathExtension.lowercased()) {
            CTFontManagerRegisterFontsForURL(fontURL as CFURL, .process, nil)
        }
    }
}

enum BundledResources {
    static var fontsDirectory: URL? {
        guard let resourceURL = Bundle.module.resourceURL else {
            return nil
        }

        let candidates = [
            resourceURL.appendingPathComponent("Fonts", isDirectory: true),
            resourceURL.appendingPathComponent("Resources/Fonts", isDirectory: true)
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

struct VideoProbeService {
    func probe(_ videoURL: URL) async throws -> VideoInfo {
        guard let ffprobe = ToolLocator.find("ffprobe") else {
            throw AppError.missingTool("ffprobe")
        }

        let result = try await CommandRunner.run(
            ffprobe,
            arguments: [
                "-v", "error",
                "-select_streams", "v:0",
                "-show_entries", "stream=width,height,r_frame_rate,duration",
                "-show_entries", "format=duration",
                "-of", "json",
                videoURL.path
            ]
        )
        guard result.terminationStatus == 0,
              let data = result.stdout.data(using: .utf8) else {
            throw AppError.commandFailed(result.combinedOutput)
        }

        let decoded = try JSONDecoder().decode(FFProbeResponse.self, from: data)
        guard let stream = decoded.streams.first,
              let width = stream.width,
              let height = stream.height else {
            throw AppError.invalidProbeData
        }

        return VideoInfo(
            width: width,
            height: height,
            fps: parseFrameRate(stream.rFrameRate),
            duration: stream.duration.flatMap(Double.init) ?? decoded.format?.duration.flatMap(Double.init)
        )
    }

    private func parseFrameRate(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let parts = raw.split(separator: "/")
        if parts.count == 2,
           let numerator = Double(parts[0]),
           let denominator = Double(parts[1]),
           denominator != 0 {
            return numerator / denominator
        }
        return Double(raw)
    }
}

private struct FFProbeResponse: Decodable {
    let streams: [Stream]
    let format: Format?

    struct Stream: Decodable {
        let width: Int?
        let height: Int?
        let rFrameRate: String?
        let duration: String?

        enum CodingKeys: String, CodingKey {
            case width
            case height
            case rFrameRate = "r_frame_rate"
            case duration
        }
    }

    struct Format: Decodable {
        let duration: String?
    }
}

private enum FFmpegProgress {
    struct Snapshot {
        let fraction: Double?
        let outTime: Double?
        let speed: String?
        let isDone: Bool

        func timeDescription(prefix: String) -> String {
            var parts = [prefix]
            if let outTime {
                parts.append("at \(formatDuration(outTime))")
            }
            if let speed, !speed.isEmpty {
                parts.append("speed \(speed)")
            }
            return parts.joined(separator: " - ")
        }

        private func formatDuration(_ seconds: Double) -> String {
            let totalSeconds = max(0, Int(seconds.rounded()))
            let hours = totalSeconds / 3600
            let minutes = (totalSeconds % 3600) / 60
            let seconds = totalSeconds % 60
            if hours > 0 {
                return String(format: "%d:%02d:%02d", hours, minutes, seconds)
            }
            return String(format: "%d:%02d", minutes, seconds)
        }
    }

    static func snapshot(from progressText: String, duration: Double?) -> Snapshot {
        let values = progressText
            .components(separatedBy: .newlines)
            .reduce(into: [String: String]()) { partial, line in
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { return }
                partial[parts[0]] = parts[1]
            }

        let isDone = values["progress"] == "end"
        let outTime = parseOutTime(values: values)
        let fraction: Double?
        if isDone {
            fraction = 1
        } else if let duration, duration > 0, let outTime {
            fraction = min(1, max(0, outTime / duration))
        } else {
            fraction = nil
        }

        return Snapshot(
            fraction: fraction,
            outTime: outTime,
            speed: values["speed"]?.trimmingCharacters(in: .whitespacesAndNewlines),
            isDone: isDone
        )
    }

    private static func parseOutTime(values: [String: String]) -> Double? {
        if let outTime = values["out_time"] {
            return parseTimestamp(outTime)
        }
        if let raw = values["out_time_us"].flatMap(Double.init) {
            return raw / 1_000_000
        }
        if let raw = values["out_time_ms"].flatMap(Double.init) {
            return raw / 1_000_000
        }
        return nil
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let parts = raw.split(separator: ":").map(String.init)
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]) else {
            return nil
        }
        return (hours * 3600) + (minutes * 60) + seconds
    }
}

struct CodexCaptionService {
    func generateCaptions(
        videoURL: URL,
        videoInfo: VideoInfo?,
        codexPath: String,
        ffmpegPath: String,
        progress: ProgressCallback? = nil
    ) async throws -> (cues: [SubtitleCue], jobURL: URL, log: String) {
        let availableTools = TranscriptionToolAvailability.availableTools
        guard !availableTools.isEmpty else {
            throw AppError.commandFailed(
                """
                No local speech transcription tool was found, so automatic caption generation would just wait while Codex searches for one.
                Install a local ASR CLI such as whisper, whisper.cpp, MLX Whisper, or use Music > Sync Lyrics with pasted lyrics.
                """
            )
        }

        await progress?(
            OperationProgress(
                title: "Preparing caption job",
                detail: "Creating a temporary workspace.",
                fraction: 0.02,
                stepIndex: 1,
                stepCount: 5
            )
        )

        let fileManager = FileManager.default
        let jobsRoot = fileManager.temporaryDirectory
            .appendingPathComponent("VideoEditorCodexJobs", isDirectory: true)
        let jobURL = jobsRoot
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: jobURL, withIntermediateDirectories: true)

        let proxyURL = jobURL.appendingPathComponent("caption-reference.mp4")
        let proxyProgressURL = jobURL.appendingPathComponent("proxy-progress.txt")
        let proxyResult = try await CommandRunner.run(
            ffmpegPath,
            arguments: [
                "-y",
                "-hide_banner",
                "-loglevel", "error",
                "-progress", proxyProgressURL.path,
                "-nostats",
                "-i", videoURL.path,
                "-map", "0:v:0",
                "-map", "0:a:0?",
                "-vf", "scale=854:480:force_original_aspect_ratio=decrease:force_divisible_by=2,setsar=1,fps=10,format=yuv420p",
                "-c:v", "libx264",
                "-preset", "veryfast",
                "-crf", "34",
                "-c:a", "aac",
                "-b:a", "48k",
                "-movflags", "+faststart",
                proxyURL.path
            ],
            currentDirectory: jobURL,
            progressFile: proxyProgressURL,
            progressHandler: { progressText in
                let snapshot = FFmpegProgress.snapshot(from: progressText, duration: videoInfo?.duration)
                let fraction = snapshot.fraction.map { 0.05 + (0.58 * $0) }
                let detail = snapshot.timeDescription(prefix: "Encoding small temporary caption file")
                Task {
                    await progress?(
                        OperationProgress(
                            title: "Encoding temporary file",
                            detail: detail,
                            fraction: fraction,
                            stepIndex: 2,
                            stepCount: 5
                        )
                    )
                }
            }
        )
        guard proxyResult.terminationStatus == 0 else {
            throw AppError.commandFailed(proxyResult.combinedOutput)
        }

        await progress?(
            OperationProgress(
                title: "Preparing Codex request",
                detail: "Writing metadata and caption instructions for the temporary MP4.",
                fraction: 0.64,
                stepIndex: 3,
                stepCount: 5
            )
        )

        let metadata = """
        Source file name: \(videoURL.lastPathComponent)
        Size: \(videoInfo?.displaySize ?? "Unknown")
        FPS: \(videoInfo?.displayFPS ?? "Unknown")
        Duration: \(videoInfo?.displayDuration ?? "Unknown")
        Caption input video: caption-reference.mp4
        """
        try metadata.write(
            to: jobURL.appendingPathComponent("video-info.txt"),
            atomically: true,
            encoding: .utf8
        )

        let prompt = """
        You are running inside a non-interactive macOS video editor caption job.

        Files in the current directory:
        - caption-reference.mp4: temporary low-size MP4 encoded from the source video. Use this as the primary caption input.
        - video-info.txt: source metadata.

        Task:
        1. Produce accurate subtitles for the speech in caption-reference.mp4.
        2. Write a valid UTF-8 SubRip file at captions.srt.
        3. Keep each cue concise and readable.
        4. Preserve the spoken language. If the speech is Korean, write Korean captions.
        5. Do not invent dialogue. If no local transcription tool or configured API is available, write the reason to caption_error.txt and leave captions.srt absent.

        Do not process the original source video. If a transcription tool needs audio-only input, extract it from caption-reference.mp4 inside this job folder.

        The app detected these local transcription tools in PATH: \(availableTools.joined(separator: ", ")).
        Use only the detected tools plus ffmpeg/ffprobe. Do not scan the home directory, search for model files, install dependencies, or download anything. If the detected tools cannot create captions, write the reason to caption_error.txt promptly and leave captions.srt absent.
        """
        try prompt.write(
            to: jobURL.appendingPathComponent("caption-request.md"),
            atomically: true,
            encoding: .utf8
        )

        await progress?(
            OperationProgress(
                title: "Running Codex",
                detail: "Codex is creating captions.srt from the temporary MP4.",
                fraction: nil,
                stepIndex: 4,
                stepCount: 5
            )
        )

        let lastMessageURL = jobURL.appendingPathComponent("codex-last-message.txt")
        let srtURL = jobURL.appendingPathComponent("captions.srt")
        let captionErrorURL = jobURL.appendingPathComponent("caption_error.txt")
        let codexResult = try await CommandRunner.run(
            codexPath,
            arguments: [
                "--ask-for-approval", "never",
                "--sandbox", "workspace-write",
                "exec",
                "--skip-git-repo-check",
                "--color", "never",
                "-C", jobURL.path,
                "-o", lastMessageURL.path,
                prompt
            ],
            currentDirectory: jobURL,
            stopWhenAnyFileExists: [srtURL, captionErrorURL],
            timeoutSeconds: CodexJobTimeout.captionGeneration
        )
        try codexResult.combinedOutput.write(
            to: jobURL.appendingPathComponent("codex-output.log"),
            atomically: true,
            encoding: .utf8
        )
        if codexResult.timedOut {
            throw AppError.commandFailed(
                "Codex CLI timed out after \(CodexJobTimeout.display(CodexJobTimeout.captionGeneration)) while generating captions.\n\(codexResult.combinedOutput)"
            )
        }
        guard codexResult.terminationStatus == 0 ||
              fileManager.fileExists(atPath: srtURL.path) ||
              fileManager.fileExists(atPath: captionErrorURL.path) else {
            throw AppError.commandFailed(
                "Codex CLI failed with exit code \(codexResult.terminationStatus).\n\(codexResult.combinedOutput)"
            )
        }

        await progress?(
            OperationProgress(
                title: "Reading captions",
                detail: "Parsing the SRT file generated by Codex.",
                fraction: 0.92,
                stepIndex: 5,
                stepCount: 5
            )
        )

        guard fileManager.fileExists(atPath: srtURL.path),
              let srt = try? String(contentsOf: srtURL, encoding: .utf8) else {
            throw AppError.noCaptionsGenerated(jobURL, codexFailureDetail(in: jobURL, lastMessageURL: lastMessageURL, codexResult: codexResult))
        }

        let cues = SubtitleCodec.parseSRT(srt)
        guard !cues.isEmpty else {
            throw AppError.noCaptionsGenerated(jobURL, codexFailureDetail(in: jobURL, lastMessageURL: lastMessageURL, codexResult: codexResult))
        }

        await progress?(
            OperationProgress(
                title: "Captions ready",
                detail: "Generated \(cues.count) editable subtitle cues.",
                fraction: 1,
                stepIndex: 5,
                stepCount: 5
            )
        )

        return (
            cues,
            jobURL,
            [codexResult.combinedOutput, try? String(contentsOf: lastMessageURL, encoding: .utf8)]
                .compactMap { $0 }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n")
        )
    }

    func syncLyrics(
        videoURL: URL,
        videoInfo: VideoInfo?,
        codexPath: String,
        ffmpegPath: String,
        songTitle: String,
        songArtist: String,
        lyrics: String,
        progress: ProgressCallback? = nil
    ) async throws -> (cues: [SubtitleCue], jobURL: URL, log: String) {
        do {
            return try await syncLyricsWithLocalToolchain(
                videoURL: videoURL,
                videoInfo: videoInfo,
                ffmpegPath: ffmpegPath,
                songTitle: songTitle,
                songArtist: songArtist,
                lyrics: lyrics,
                progress: progress
            )
        } catch {
            let availableTools = TranscriptionToolAvailability.availableTools
            if availableTools.isEmpty || codexPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw error
            }
        }

        let availableTools = TranscriptionToolAvailability.availableTools
        if availableTools.isEmpty {
            await progress?(
                OperationProgress(
                    title: "Preparing native lyric sync",
                    detail: "No local aligner found; using macOS Speech Recognition.",
                    fraction: 0.02,
                    stepIndex: 1,
                    stepCount: 4
                )
            )

            guard let duration = videoInfo?.duration, duration > 0 else {
                throw AppError.commandFailed(
                    "No local lyric alignment tool was found and the video duration is unknown, so lyrics could not be aligned."
                )
            }

            let fileManager = FileManager.default
            let jobsRoot = fileManager.temporaryDirectory
                .appendingPathComponent("VideoEditorCodexJobs", isDirectory: true)
            let jobURL = jobsRoot
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fileManager.createDirectory(at: jobURL, withIntermediateDirectories: true)

            let trimmedTitle = songTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedArtist = songArtist.trimmingCharacters(in: .whitespacesAndNewlines)
            let metadata = """
            Source file name: \(videoURL.lastPathComponent)
            Size: \(videoInfo?.displaySize ?? "Unknown")
            FPS: \(videoInfo?.displayFPS ?? "Unknown")
            Duration: \(videoInfo?.displayDuration ?? "Unknown")
            Song title: \(trimmedTitle.isEmpty ? "Unknown" : trimmedTitle)
            Artist: \(trimmedArtist.isEmpty ? "Unknown" : trimmedArtist)
            Timing mode: macOS Speech Recognition because no local ASR/alignment CLI was found.
            """
            try metadata.write(
                to: jobURL.appendingPathComponent("video-info.txt"),
                atomically: true,
                encoding: .utf8
            )
            try lyrics.write(
                to: jobURL.appendingPathComponent("lyrics.txt"),
                atomically: true,
                encoding: .utf8
            )

            await progress?(
                OperationProgress(
                    title: "Extracting audio",
                    detail: "Preparing audio for macOS Speech Recognition.",
                    fraction: 0.20,
                    stepIndex: 2,
                    stepCount: 4
                )
            )

            let audioURL = jobURL.appendingPathComponent("speech-audio.wav")
            let audioResult = try await CommandRunner.run(
                ffmpegPath,
                arguments: [
                    "-y",
                    "-hide_banner",
                    "-loglevel", "error",
                    "-i", videoURL.path,
                    "-map", "0:a:0",
                    "-vn",
                    "-ac", "1",
                    "-ar", "16000",
                    "-c:a", "pcm_s16le",
                    audioURL.path
                ],
                currentDirectory: jobURL,
                timeoutSeconds: 120
            )
            guard audioResult.terminationStatus == 0 else {
                throw AppError.commandFailed(audioResult.combinedOutput)
            }

            await progress?(
                OperationProgress(
                    title: "Recognizing vocals",
                    detail: "macOS Speech Recognition is listening to the extracted audio.",
                    fraction: 0.45,
                    stepIndex: 3,
                    stepCount: 4
                )
            )

            let transcriptSegments = try await NativeSpeechTranscriber.transcribe(
                audioURL: audioURL,
                localeIdentifier: "ko-KR"
            )
            let transcript = transcriptSegments.map(\.text).joined(separator: " ")
            try transcript.write(
                to: jobURL.appendingPathComponent("speech-transcript.txt"),
                atomically: true,
                encoding: .utf8
            )

            await progress?(
                OperationProgress(
                    title: "Aligning lyrics",
                    detail: "Matching pasted lyric lines to recognized vocal timestamps.",
                    fraction: 0.82,
                    stepIndex: 4,
                    stepCount: 4
                )
            )

            let alignment = LyricTranscriptAligner.makeAlignment(
                lyrics: lyrics,
                transcriptSegments: transcriptSegments,
                videoDuration: duration
            )
            guard alignment.diagnostics.isReliable else {
                let detail = """
                Lyric alignment was too uncertain to create captions.
                \(alignmentDiagnosticsLog(outcomes: [
                    LyricTranscriptionOutcome(
                        sourceName: "macOS Speech Recognition",
                        transcriptURL: jobURL.appendingPathComponent("speech-transcript.txt"),
                        alignment: alignment
                    )
                ]))
                Job folder: \(jobURL.path)
                """
                try detail.write(
                    to: jobURL.appendingPathComponent("alignment-diagnostics.txt"),
                    atomically: true,
                    encoding: .utf8
                )
                throw AppError.commandFailed(detail)
            }
            let cues = alignment.cues
            guard !cues.isEmpty else {
                throw AppError.commandFailed("No lyric lines were available to align.")
            }
            let srt = SubtitleCodec.makeSRT(from: cues)
            try srt.write(
                to: jobURL.appendingPathComponent("captions.srt"),
                atomically: true,
                encoding: .utf8
            )

            await progress?(
                OperationProgress(
                    title: "Lyrics synced",
                    detail: "Generated \(cues.count) editable lyric cues.",
                    fraction: 1,
                    stepIndex: 4,
                    stepCount: 4
                )
            )

        return (
            cues,
            jobURL,
            "No local ASR/alignment CLI was found. Used macOS Speech Recognition to infer vocal timestamps and align only the audible matched lyric window."
        )
        }

        await progress?(
            OperationProgress(
                title: "Preparing lyric sync",
                detail: "Creating a temporary workspace.",
                fraction: 0.02,
                stepIndex: 1,
                stepCount: 5
            )
        )

        let fileManager = FileManager.default
        let jobsRoot = fileManager.temporaryDirectory
            .appendingPathComponent("VideoEditorCodexJobs", isDirectory: true)
        let jobURL = jobsRoot
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: jobURL, withIntermediateDirectories: true)

        let proxyURL = jobURL.appendingPathComponent("caption-reference.mp4")
        let proxyProgressURL = jobURL.appendingPathComponent("proxy-progress.txt")
        let proxyResult = try await CommandRunner.run(
            ffmpegPath,
            arguments: [
                "-y",
                "-hide_banner",
                "-loglevel", "error",
                "-progress", proxyProgressURL.path,
                "-nostats",
                "-i", videoURL.path,
                "-map", "0:v:0",
                "-map", "0:a:0?",
                "-vf", "scale=854:480:force_original_aspect_ratio=decrease:force_divisible_by=2,setsar=1,fps=10,format=yuv420p",
                "-c:v", "libx264",
                "-preset", "veryfast",
                "-crf", "34",
                "-c:a", "aac",
                "-b:a", "48k",
                "-movflags", "+faststart",
                proxyURL.path
            ],
            currentDirectory: jobURL,
            progressFile: proxyProgressURL,
            progressHandler: { progressText in
                let snapshot = FFmpegProgress.snapshot(from: progressText, duration: videoInfo?.duration)
                let fraction = snapshot.fraction.map { 0.05 + (0.58 * $0) }
                let detail = snapshot.timeDescription(prefix: "Encoding small temporary lyric file")
                Task {
                    await progress?(
                        OperationProgress(
                            title: "Encoding temporary file",
                            detail: detail,
                            fraction: fraction,
                            stepIndex: 2,
                            stepCount: 5
                        )
                    )
                }
            }
        )
        guard proxyResult.terminationStatus == 0 else {
            throw AppError.commandFailed(proxyResult.combinedOutput)
        }

        await progress?(
            OperationProgress(
                title: "Preparing lyric request",
                detail: "Writing song metadata and user-provided lyrics.",
                fraction: 0.64,
                stepIndex: 3,
                stepCount: 5
            )
        )

        let trimmedTitle = songTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = songArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        let metadata = """
        Source file name: \(videoURL.lastPathComponent)
        Size: \(videoInfo?.displaySize ?? "Unknown")
        FPS: \(videoInfo?.displayFPS ?? "Unknown")
        Duration: \(videoInfo?.displayDuration ?? "Unknown")
        Song title: \(trimmedTitle.isEmpty ? "Unknown" : trimmedTitle)
        Artist: \(trimmedArtist.isEmpty ? "Unknown" : trimmedArtist)
        Caption input video: caption-reference.mp4
        """
        try metadata.write(
            to: jobURL.appendingPathComponent("video-info.txt"),
            atomically: true,
            encoding: .utf8
        )
        try lyrics.write(
            to: jobURL.appendingPathComponent("lyrics.txt"),
            atomically: true,
            encoding: .utf8
        )

        let prompt = """
        You are running inside a non-interactive macOS video editor lyric synchronization job.

        Files in the current directory:
        - caption-reference.mp4: temporary low-size MP4 encoded from the source video.
        - lyrics.txt: user-provided lyrics text. This is the only lyric source you may use.
        - video-info.txt: source and song metadata.

        Task:
        1. Align the lyrics from lyrics.txt to the audible music in caption-reference.mp4.
        2. Write a valid UTF-8 SubRip file at captions.srt.
        3. Use only the provided lyrics. Do not search the web, fetch lyrics, complete missing lyrics, or add lines not present in lyrics.txt.
        4. Treat each non-empty line in lyrics.txt as the lyric movement unit. Keep the same order, do not merge across user line breaks, and output one cue per line whenever possible.
        5. If a lyric line needs visual wrapping, keep the wrapped text inside that same SRT cue using an SRT line break instead of creating a separate timing cue.
        6. If alignment is not possible with local tools, create caption_error.txt explaining why and leave captions.srt absent.

        If a transcription or audio analysis tool needs audio-only input, extract it from caption-reference.mp4 inside this job folder.

        The app detected these local transcription/alignment tools in PATH: \(availableTools.joined(separator: ", ")).
        Use only the detected tools plus ffmpeg/ffprobe. Do not scan the home directory, search for model files, install dependencies, download anything, or infer lyrics from outside lyrics.txt. If the detected tools cannot align the provided lyrics, write the reason to caption_error.txt promptly and leave captions.srt absent.
        """
        try prompt.write(
            to: jobURL.appendingPathComponent("caption-request.md"),
            atomically: true,
            encoding: .utf8
        )

        await progress?(
            OperationProgress(
                title: "Running Codex",
                detail: "Codex is syncing the provided lyrics to captions.srt.",
                fraction: nil,
                stepIndex: 4,
                stepCount: 5
            )
        )

        let lastMessageURL = jobURL.appendingPathComponent("codex-last-message.txt")
        let srtURL = jobURL.appendingPathComponent("captions.srt")
        let captionErrorURL = jobURL.appendingPathComponent("caption_error.txt")
        let codexResult = try await CommandRunner.run(
            codexPath,
            arguments: [
                "--ask-for-approval", "never",
                "--sandbox", "workspace-write",
                "exec",
                "--skip-git-repo-check",
                "--color", "never",
                "-C", jobURL.path,
                "-o", lastMessageURL.path,
                prompt
            ],
            currentDirectory: jobURL,
            stopWhenAnyFileExists: [srtURL, captionErrorURL],
            timeoutSeconds: CodexJobTimeout.lyricSync
        )
        try codexResult.combinedOutput.write(
            to: jobURL.appendingPathComponent("codex-output.log"),
            atomically: true,
            encoding: .utf8
        )
        if codexResult.timedOut {
            throw AppError.commandFailed(
                "Codex CLI timed out after \(CodexJobTimeout.display(CodexJobTimeout.lyricSync)) while syncing lyrics.\n\(codexResult.combinedOutput)"
            )
        }
        guard codexResult.terminationStatus == 0 ||
              fileManager.fileExists(atPath: srtURL.path) ||
              fileManager.fileExists(atPath: captionErrorURL.path) else {
            throw AppError.commandFailed(
                "Codex CLI failed with exit code \(codexResult.terminationStatus).\n\(codexResult.combinedOutput)"
            )
        }

        await progress?(
            OperationProgress(
                title: "Reading synced lyrics",
                detail: "Parsing the SRT file generated by Codex.",
                fraction: 0.92,
                stepIndex: 5,
                stepCount: 5
            )
        )

        guard fileManager.fileExists(atPath: srtURL.path),
              let srt = try? String(contentsOf: srtURL, encoding: .utf8) else {
            throw AppError.noCaptionsGenerated(jobURL, codexFailureDetail(in: jobURL, lastMessageURL: lastMessageURL, codexResult: codexResult))
        }

        let cues = SubtitleCodec.parseSRT(srt)
        guard !cues.isEmpty else {
            throw AppError.noCaptionsGenerated(jobURL, codexFailureDetail(in: jobURL, lastMessageURL: lastMessageURL, codexResult: codexResult))
        }

        await progress?(
            OperationProgress(
                title: "Lyrics synced",
                detail: "Generated \(cues.count) editable lyric cues.",
                fraction: 1,
                stepIndex: 5,
                stepCount: 5
            )
        )

        return (
            cues,
            jobURL,
            [codexResult.combinedOutput, try? String(contentsOf: lastMessageURL, encoding: .utf8)]
                .compactMap { $0 }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n")
        )
    }

    private func syncLyricsWithLocalToolchain(
        videoURL: URL,
        videoInfo: VideoInfo?,
        ffmpegPath: String,
        songTitle: String,
        songArtist: String,
        lyrics: String,
        progress: ProgressCallback? = nil
    ) async throws -> (cues: [SubtitleCue], jobURL: URL, log: String) {
        guard let duration = videoInfo?.duration, duration > 0 else {
            throw AppError.commandFailed("Video duration is unknown, so lyrics could not be aligned.")
        }

        let fileManager = FileManager.default
        let toolchain = try await LocalLyricToolchainManager.ensureInstalled(progress: progress)

        await progress?(
            OperationProgress(
                title: "Preparing lyric sync",
                detail: "Creating a local high-accuracy sync workspace.",
                fraction: 0.42,
                stepIndex: 5,
                stepCount: 7
            )
        )

        let jobsRoot = fileManager.temporaryDirectory
            .appendingPathComponent("VideoEditorCodexJobs", isDirectory: true)
        let jobURL = jobsRoot
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: jobURL, withIntermediateDirectories: true)

        let trimmedTitle = songTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = songArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        let metadata = """
        Source file name: \(videoURL.lastPathComponent)
        Size: \(videoInfo?.displaySize ?? "Unknown")
        FPS: \(videoInfo?.displayFPS ?? "Unknown")
        Duration: \(videoInfo?.displayDuration ?? "Unknown")
        Song title: \(trimmedTitle.isEmpty ? "Unknown" : trimmedTitle)
        Artist: \(trimmedArtist.isEmpty ? "Unknown" : trimmedArtist)
        Timing mode: Demucs vocals + MLX Whisper large-v3 word timestamps.
        Whisper model: \(LocalLyricToolchainManager.modelName)
        """
        try metadata.write(
            to: jobURL.appendingPathComponent("video-info.txt"),
            atomically: true,
            encoding: .utf8
        )
        try lyrics.write(
            to: jobURL.appendingPathComponent("lyrics.txt"),
            atomically: true,
            encoding: .utf8
        )

        await progress?(
            OperationProgress(
                title: "Extracting audio",
                detail: "Preparing full-quality audio for vocal separation.",
                fraction: 0.46,
                stepIndex: 5,
                stepCount: 7
            )
        )

        let audioURL = jobURL.appendingPathComponent("source-audio.wav")
        let audioResult = try await CommandRunner.run(
            ffmpegPath,
            arguments: [
                "-y",
                "-hide_banner",
                "-loglevel", "error",
                "-i", videoURL.path,
                "-map", "0:a:0",
                "-vn",
                "-ac", "2",
                "-ar", "44100",
                "-c:a", "pcm_s16le",
                audioURL.path
            ],
            currentDirectory: jobURL,
            timeoutSeconds: 180
        )
        guard audioResult.terminationStatus == 0 else {
            throw AppError.commandFailed("Could not extract audio for lyric sync.\n\(audioResult.combinedOutput)")
        }

        await progress?(
            OperationProgress(
                title: "Separating vocals",
                detail: "Running Demucs to isolate the vocal stem.",
                fraction: 0.54,
                stepIndex: 6,
                stepCount: 7
            )
        )

        let stemsURL = jobURL.appendingPathComponent("stems", isDirectory: true)
        let demucsResult = try await CommandRunner.run(
            toolchain.pythonURL.path,
            arguments: [
                "-m", "demucs",
                "--two-stems", "vocals",
                "-n", "htdemucs",
                "--out", stemsURL.path,
                audioURL.path
            ],
            currentDirectory: jobURL,
            timeoutSeconds: 1_800,
            extraEnvironment: toolchain.environment
        )
        try demucsResult.combinedOutput.write(
            to: jobURL.appendingPathComponent("demucs-output.log"),
            atomically: true,
            encoding: .utf8
        )
        guard demucsResult.terminationStatus == 0 else {
            throw AppError.commandFailed("Demucs failed while separating vocals.\n\(demucsResult.combinedOutput)")
        }

        let vocalsURL = stemsURL
            .appendingPathComponent("htdemucs", isDirectory: true)
            .appendingPathComponent(audioURL.deletingPathExtension().lastPathComponent, isDirectory: true)
            .appendingPathComponent("vocals.wav")
        guard fileManager.fileExists(atPath: vocalsURL.path) else {
            throw AppError.commandFailed("Demucs finished but did not create \(vocalsURL.path).")
        }

        guard let scriptURL = Bundle.module.url(
            forResource: "lyric_transcribe",
            withExtension: "py",
            subdirectory: "Scripts"
        ) ?? Bundle.module.resourceURL?.appendingPathComponent("Scripts/lyric_transcribe.py") else {
            throw AppError.commandFailed("Could not locate lyric_transcribe.py in the app bundle.")
        }

        await progress?(
            OperationProgress(
                title: "Transcribing vocals",
                detail: "Running MLX Whisper large-v3 on the Demucs vocal stem.",
                fraction: 0.72,
                stepIndex: 7,
                stepCount: 7
            )
        )
        let vocalsOutcome = try await transcribeAndAlignLyrics(
            sourceName: "Demucs vocals",
            audioURL: vocalsURL,
            transcriptURL: jobURL.appendingPathComponent("whisper-transcript-vocals.json"),
            whisperLogURL: jobURL.appendingPathComponent("mlx-whisper-vocals-output.log"),
            scriptURL: scriptURL,
            toolchain: toolchain,
            lyrics: lyrics,
            duration: duration,
            currentDirectory: jobURL
        )

        var outcomes = [vocalsOutcome]
        var fallbackError: String?
        if !vocalsOutcome.alignment.diagnostics.isReliable {
            await progress?(
                OperationProgress(
                    title: "Checking original mix",
                    detail: "Vocal-stem alignment was weak, so Whisper is checking the original mix.",
                    fraction: 0.82,
                    stepIndex: 7,
                    stepCount: 7
                )
            )
            do {
                let sourceOutcome = try await transcribeAndAlignLyrics(
                    sourceName: "Original mix",
                    audioURL: audioURL,
                    transcriptURL: jobURL.appendingPathComponent("whisper-transcript-source.json"),
                    whisperLogURL: jobURL.appendingPathComponent("mlx-whisper-source-output.log"),
                    scriptURL: scriptURL,
                    toolchain: toolchain,
                    lyrics: lyrics,
                    duration: duration,
                    currentDirectory: jobURL
                )
                outcomes.append(sourceOutcome)
            } catch {
                fallbackError = "Original mix transcription failed: \(error.localizedDescription)"
            }
        }

        let selectedOutcome = outcomes.max {
            $0.alignment.diagnostics.reliabilityScore < $1.alignment.diagnostics.reliabilityScore
        } ?? vocalsOutcome
        let diagnosticsLog = alignmentDiagnosticsLog(outcomes: outcomes, fallbackError: fallbackError)
        try diagnosticsLog.write(
            to: jobURL.appendingPathComponent("alignment-diagnostics.txt"),
            atomically: true,
            encoding: .utf8
        )
        guard selectedOutcome.alignment.diagnostics.isReliable,
              !selectedOutcome.alignment.cues.isEmpty else {
            throw AppError.commandFailed(
                """
                Lyric alignment was too uncertain to create captions.
                \(diagnosticsLog)
                Job folder: \(jobURL.path)
                """
            )
        }

        let canonicalTranscriptURL = jobURL.appendingPathComponent("whisper-transcript.json")
        try Data(contentsOf: selectedOutcome.transcriptURL).write(to: canonicalTranscriptURL)
        let cues = selectedOutcome.alignment.cues
        let srtURL = jobURL.appendingPathComponent("captions.srt")
        try SubtitleCodec.makeSRT(from: cues).write(
            to: srtURL,
            atomically: true,
            encoding: .utf8
        )

        await progress?(
            OperationProgress(
                title: "Lyrics synced",
                detail: "Generated \(cues.count) editable lyric cues.",
                fraction: 1,
                stepIndex: 7,
                stepCount: 7
            )
        )

        return (
            cues,
            jobURL,
            "Used \(selectedOutcome.sourceName) with MLX Whisper large-v3 word timestamps. \(selectedOutcome.alignment.diagnostics.summary)"
        )
    }

    private func transcribeAndAlignLyrics(
        sourceName: String,
        audioURL: URL,
        transcriptURL: URL,
        whisperLogURL: URL,
        scriptURL: URL,
        toolchain: LocalLyricToolchain,
        lyrics: String,
        duration: Double,
        currentDirectory: URL
    ) async throws -> LyricTranscriptionOutcome {
        let whisperResult = try await CommandRunner.run(
            toolchain.pythonURL.path,
            arguments: [
                scriptURL.path,
                "--audio", audioURL.path,
                "--output", transcriptURL.path,
                "--model", LocalLyricToolchainManager.modelName,
                "--fallback-model", "large-v3",
                "--cache-dir", toolchain.cacheURL.appendingPathComponent("openai-whisper", isDirectory: true).path,
                "--language", "ko"
            ],
            currentDirectory: currentDirectory,
            timeoutSeconds: 2_400,
            extraEnvironment: toolchain.environment
        )
        try whisperResult.combinedOutput.write(
            to: whisperLogURL,
            atomically: true,
            encoding: .utf8
        )
        guard whisperResult.terminationStatus == 0 else {
            throw AppError.commandFailed("MLX Whisper failed while transcribing \(sourceName).\n\(whisperResult.combinedOutput)")
        }

        let transcriptData = try Data(contentsOf: transcriptURL)
        let transcript = try JSONDecoder().decode(WhisperTranscript.self, from: transcriptData)
        let transcriptSegments = transcript.words.map { word in
            TimedTextSegment(
                text: word.text,
                start: word.start,
                duration: max(0.08, word.end - word.start)
            )
        }
        guard !transcriptSegments.isEmpty else {
            throw AppError.commandFailed("MLX Whisper did not return any word timestamps for \(sourceName).")
        }

        let alignment = LyricTranscriptAligner.makeAlignment(
            lyrics: lyrics,
            transcriptSegments: transcriptSegments,
            videoDuration: duration
        )
        return LyricTranscriptionOutcome(
            sourceName: sourceName,
            transcriptURL: transcriptURL,
            alignment: alignment
        )
    }

    private func alignmentDiagnosticsLog(
        outcomes: [LyricTranscriptionOutcome],
        fallbackError: String? = nil
    ) -> String {
        var sections = outcomes.map { outcome in
            let diagnostics = outcome.alignment.diagnostics
            let status = diagnostics.isReliable ? "accepted" : "rejected"
            let matches = diagnostics.matches.prefix(8).map { match in
                let start = String(format: "%.2f", match.start)
                let end = String(format: "%.2f", match.end)
                let score = String(format: "%.2f", match.score)
                return "- \(start)-\(end), score \(score), line \(match.lineIndex + 1): \(match.line) [heard: \(match.windowText)]"
            }
            .joined(separator: "\n")
            let matchBlock = matches.isEmpty ? "- No reliable lyric anchors found." : matches
            return """
            \(outcome.sourceName): \(status)
            \(diagnostics.summary)
            \(matchBlock)
            """
        }
        if let fallbackError, !fallbackError.isEmpty {
            sections.append(fallbackError)
        }
        return sections.joined(separator: "\n\n")
    }

    private func codexFailureDetail(
        in jobURL: URL,
        lastMessageURL: URL,
        codexResult: CommandResult
    ) -> String {
        let captionErrorURL = jobURL.appendingPathComponent("caption_error.txt")
        let captionError = try? String(contentsOf: captionErrorURL, encoding: .utf8)
        let lastMessage = try? String(contentsOf: lastMessageURL, encoding: .utf8)
        return [
            captionError.map { "caption_error.txt:\n\($0)" },
            lastMessage.map { "Codex last message:\n\($0)" },
            codexResult.combinedOutput.isEmpty ? nil : "Codex output:\n\(codexResult.combinedOutput)"
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }
}

struct RendererService {
    func render(
        inputURL: URL,
        outputURL: URL,
        videoInfo: VideoInfo,
        cues: [SubtitleCue],
        settings: RenderSettings,
        captionStyle: CaptionStyle,
        progress: ProgressCallback? = nil
    ) async throws -> String {
        guard let ffmpeg = ToolLocator.find("ffmpeg") else {
            throw AppError.missingTool("ffmpeg")
        }

        await progress?(
            OperationProgress(
                title: "Preparing render",
                detail: "Building subtitle and video filter settings.",
                fraction: 0.02,
                stepIndex: 1,
                stepCount: 3
            )
        )

        let fileManager = FileManager.default
        let jobURL = fileManager.temporaryDirectory
            .appendingPathComponent("VideoEditorRender-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: jobURL, withIntermediateDirectories: true)

        let outputSize = settings.outputSize(for: videoInfo)
        let playRes = outputSize ?? (videoInfo.width, videoInfo.height)
        var filters: [String] = []

        if let outputSize {
            filters.append(
                "scale=\(outputSize.width):\(outputSize.height):force_original_aspect_ratio=decrease,pad=\(outputSize.width):\(outputSize.height):(ow-iw)/2:(oh-ih)/2,setsar=1"
            )
        }
        if let fps = settings.outputFPS(for: videoInfo) {
            filters.append("fps=\(formatFPS(fps))")
        }
        if !cues.isEmpty {
            let assURL = jobURL.appendingPathComponent("captions.ass")
            let ass = SubtitleCodec.makeASS(from: cues, style: captionStyle, playRes: playRes)
            try ass.write(to: assURL, atomically: true, encoding: .utf8)

            var subtitlesFilter = "subtitles=\(filterQuote(assURL.path))"
            if let fontsURL = BundledResources.fontsDirectory {
                subtitlesFilter += ":fontsdir=\(filterQuote(fontsURL.path))"
            }
            filters.append(subtitlesFilter)
        }

        var baseArguments = [
            "-y",
            "-hide_banner",
            "-loglevel", "warning",
            "-nostats",
            "-i", inputURL.path
        ]
        if !filters.isEmpty {
            baseArguments.append(contentsOf: ["-vf", filters.joined(separator: ",")])
        }
        baseArguments.append(contentsOf: [
            "-map", "0:v:0",
            "-map", "0:a:0?",
            "-c:a", "aac",
            "-b:a", "192k",
            "-movflags", "+faststart"
        ])

        let bitrate = bitrateFor(size: playRes, fps: settings.outputFPS(for: videoInfo) ?? videoInfo.fps)
        let hardwareProgressURL = jobURL.appendingPathComponent("hardware-progress.txt")
        let hardwareArguments = baseArguments + [
            "-progress", hardwareProgressURL.path,
            "-c:v", "h264_videotoolbox",
            "-b:v", bitrate,
            outputURL.path
        ]

        await progress?(
            OperationProgress(
                title: "Rendering video",
                detail: "Encoding with VideoToolbox.",
                fraction: 0.05,
                stepIndex: 2,
                stepCount: 3
            )
        )

        let hardwareResult = try await CommandRunner.run(
            ffmpeg,
            arguments: hardwareArguments,
            currentDirectory: jobURL,
            progressFile: hardwareProgressURL,
            progressHandler: { progressText in
                let snapshot = FFmpegProgress.snapshot(from: progressText, duration: videoInfo.duration)
                let fraction = snapshot.fraction.map { 0.05 + (0.90 * $0) }
                let detail = snapshot.timeDescription(prefix: "Encoding with VideoToolbox")
                Task {
                    await progress?(
                        OperationProgress(
                            title: "Rendering video",
                            detail: detail,
                            fraction: fraction,
                            stepIndex: 2,
                            stepCount: 3
                        )
                    )
                }
            }
        )
        if hardwareResult.terminationStatus == 0 {
            await progress?(
                OperationProgress(
                    title: "Render complete",
                    detail: "Saved \(outputURL.lastPathComponent).",
                    fraction: 1,
                    stepIndex: 3,
                    stepCount: 3
                )
            )
            return cleanFFmpegOutput(hardwareResult)
        }

        await progress?(
            OperationProgress(
                title: "Retrying render",
                detail: "VideoToolbox failed, retrying with x264.",
                fraction: nil,
                stepIndex: 2,
                stepCount: 3
            )
        )

        let softwareProgressURL = jobURL.appendingPathComponent("software-progress.txt")
        let softwareArguments = baseArguments + [
            "-progress", softwareProgressURL.path,
            "-c:v", "libx264",
            "-preset", "medium",
            "-crf", "18",
            outputURL.path
        ]
        let softwareResult = try await CommandRunner.run(
            ffmpeg,
            arguments: softwareArguments,
            currentDirectory: jobURL,
            progressFile: softwareProgressURL,
            progressHandler: { progressText in
                let snapshot = FFmpegProgress.snapshot(from: progressText, duration: videoInfo.duration)
                let fraction = snapshot.fraction.map { 0.05 + (0.90 * $0) }
                let detail = snapshot.timeDescription(prefix: "Encoding with x264")
                Task {
                    await progress?(
                        OperationProgress(
                            title: "Rendering video",
                            detail: detail,
                            fraction: fraction,
                            stepIndex: 2,
                            stepCount: 3
                        )
                    )
                }
            }
        )
        guard softwareResult.terminationStatus == 0 else {
            throw AppError.commandFailed(
                [hardwareResult.combinedOutput, softwareResult.combinedOutput]
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
            )
        }

        await progress?(
            OperationProgress(
                title: "Render complete",
                detail: "Saved \(outputURL.lastPathComponent).",
                fraction: 1,
                stepIndex: 3,
                stepCount: 3
            )
        )

        return [cleanFFmpegOutput(hardwareResult), cleanFFmpegOutput(softwareResult)]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private func filterQuote(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        return "'\(escaped)'"
    }

    private func formatFPS(_ fps: Double) -> String {
        if fps.rounded() == fps {
            return String(format: "%.0f", fps)
        }
        return String(format: "%.3f", fps)
    }

    private func bitrateFor(size: (width: Int, height: Int), fps: Double?) -> String {
        let pixels = size.width * size.height
        let frameRate = fps ?? 30
        if pixels >= 3840 * 2160 {
            return frameRate > 30 ? "60000k" : "45000k"
        }
        if pixels >= 1920 * 1080 {
            return frameRate > 30 ? "24000k" : "16000k"
        }
        return "8000k"
    }

    private func cleanFFmpegOutput(_ result: CommandResult) -> String {
        let progressKeys = [
            "frame=",
            "fps=",
            "stream_",
            "bitrate=",
            "total_size=",
            "out_time",
            "dup_frames=",
            "drop_frames=",
            "speed=",
            "progress="
        ]
        return result.combinedOutput
            .components(separatedBy: .newlines)
            .filter { line in
                !progressKeys.contains { line.hasPrefix($0) }
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
