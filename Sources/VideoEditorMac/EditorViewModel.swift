import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
final class EditorViewModel: ObservableObject {
    @Published var videoURL: URL?
    @Published var outputURL: URL?
    @Published var videoInfo: VideoInfo?
    @Published var captions: [SubtitleCue] = []
    @Published var renderSettings = RenderSettings()
    @Published var captionStyle = CaptionStyle()
    @Published var codexPath: String {
        didSet {
            UserDefaults.standard.set(codexPath, forKey: Self.codexPathDefaultsKey)
        }
    }
    @Published var isBusy = false
    @Published var status = "Ready"
    @Published var log = ""
    @Published var progress = OperationProgress.ready
    @Published var songTitle = ""
    @Published var songArtist = ""
    @Published var lyricsText = ""
    @Published var playbackTime: Double = 0

    private let probeService = VideoProbeService()
    private let codexService = CodexCaptionService()
    private let rendererService = RendererService()
    private var videoAccess: SecurityScopedResourceAccess?
    private var outputDirectoryAccess: SecurityScopedResourceAccess?
    private static let codexPathDefaultsKey = "codex.path"

    init() {
        self.codexPath = UserDefaults.standard.string(forKey: Self.codexPathDefaultsKey) ?? ToolLocator.find("codex") ?? ""
        if !codexPath.isEmpty {
            UserDefaults.standard.set(codexPath, forKey: Self.codexPathDefaultsKey)
        }
        Task {
            await self.restoreLastSession()
        }
    }

    var captionPreviewText: String? {
        let sortedCues = captions.sorted { $0.start < $1.start }
        guard !sortedCues.isEmpty else {
            return "Caption position"
        }

        let cue = sortedCues.first { cue in
            playbackTime >= cue.start && playbackTime < cue.end
        }
        let trimmed = cue?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    var lyricBlocks: [LyricBlock] {
        LyricBlock.make(from: lyricsText)
    }

    var usedLyricBlockIDs: Set<LyricBlock.ID> {
        var cueCounts = [String: Int]()
        for cue in captions {
            let normalizedText = LyricBlock.normalized(cue.text)
            guard !normalizedText.isEmpty else { continue }
            cueCounts[normalizedText, default: 0] += 1
        }

        return Set(lyricBlocks.compactMap { block in
            let usedCount = cueCounts[block.normalizedText, default: 0]
            return block.occurrence <= usedCount ? block.id : nil
        })
    }

    func chooseVideo() {
        let panel = NSOpenPanel()
        panel.title = "Choose Video"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [
            .movie,
            .mpeg4Movie,
            .quickTimeMovie,
            UTType(filenameExtension: "mkv"),
            UTType(filenameExtension: "webm")
        ].compactMap { $0 }
        panel.allowsOtherFileTypes = true

        guard panel.runModal() == .OK,
              let url = panel.url else {
            return
        }

        Task {
            await loadVideo(url, persistSelection: true)
        }
    }

    func chooseOutput() {
        let panel = NSSavePanel()
        panel.title = "Save Render"
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = defaultOutputURL()?.lastPathComponent ?? "captioned-video.mp4"
        if panel.runModal() == .OK {
            if let url = panel.url {
                outputDirectoryAccess = SecurityScopedResourceAccess(url: url.deletingLastPathComponent())
                outputURL = url
                RecentFileBookmarks.saveOutputURL(url)
            }
        }
    }

    func importSRT() {
        let panel = NSOpenPanel()
        panel.title = "Import SRT"
        panel.allowedContentTypes = [UTType(filenameExtension: "srt")].compactMap { $0 }
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK,
              let url = panel.url,
              let source = try? String(contentsOf: url, encoding: .utf8) else {
            return
        }
        let parsed = SubtitleCodec.parseSRT(source)
        captions = parsed
        appendLog("Imported \(parsed.count) subtitle cues from \(url.lastPathComponent).")
    }

    func exportSRT() {
        let panel = NSSavePanel()
        panel.title = "Export SRT"
        panel.allowedContentTypes = [UTType(filenameExtension: "srt")].compactMap { $0 }
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "captions.srt"
        guard panel.runModal() == .OK,
              let url = panel.url else {
            return
        }

        do {
            try SubtitleCodec.makeSRT(from: captions).write(to: url, atomically: true, encoding: .utf8)
            appendLog("Exported SRT to \(url.path).")
        } catch {
            appendLog("SRT export failed: \(error.localizedDescription)")
        }
    }

    func addCue() {
        let lastEnd = captions.last?.end ?? 0
        captions.append(SubtitleCue(start: lastEnd, end: lastEnd + 2.5, text: "New caption"))
    }

    @discardableResult
    func addLyricCue(_ text: String, at requestedStart: Double? = nil) -> SubtitleCue.ID? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            status = "Drop a lyric line first."
            return nil
        }

        let duration = defaultLyricCueDuration(for: trimmed)
        let fallbackStart = playbackTime > 0 ? playbackTime : (captions.map(\.end).max() ?? 0)
        let rawStart = requestedStart ?? fallbackStart
        let videoDuration = videoInfo?.duration
        let maxStart = videoDuration.map { max(0, $0 - 0.35) }
        let start = min(max(rawStart, 0), maxStart ?? max(rawStart, 0))
        let rawEnd = start + duration
        let end = videoDuration.map { min($0, rawEnd) } ?? rawEnd
        let cue = SubtitleCue(start: start, end: max(start + 0.35, end), text: trimmed)

        captions.append(cue)
        captions.sort { $0.start < $1.start }
        playbackTime = cue.start
        status = "Added lyric cue."
        appendLog("Added lyric cue: \(trimmed)")
        return cue.id
    }

    func removeCue(id: SubtitleCue.ID) {
        captions.removeAll { $0.id == id }
    }

    func generateCaptionsWithCodex() {
        guard let videoURL else {
            status = "Choose a video first."
            return
        }
        guard !codexPath.isEmpty else {
            status = "Set Codex CLI path."
            return
        }
        guard let ffmpegPath = ToolLocator.find("ffmpeg") else {
            status = "ffmpeg not found."
            return
        }

        Task {
            await self.runBusy("Generating captions") {
                let result = try await self.codexService.generateCaptions(
                    videoURL: videoURL,
                    videoInfo: self.videoInfo,
                    codexPath: self.codexPath,
                    ffmpegPath: ffmpegPath,
                    progress: { [weak self] update in
                        self?.applyProgress(update)
                    }
                )
                self.captions = result.cues
                self.appendLog("Codex job: \(result.jobURL.path)")
                if !result.log.isEmpty {
                    self.appendLog(result.log)
                }
                self.status = "Generated \(result.cues.count) cues."
            }
        }
    }

    func syncLyrics() {
        guard let videoURL else {
            status = "Choose a video first."
            return
        }
        let codexPath = self.codexPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ffmpegPath = ToolLocator.find("ffmpeg") else {
            status = "ffmpeg not found."
            return
        }
        let lyrics = lyricsText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lyrics.isEmpty else {
            status = "Paste lyrics first."
            return
        }

        Task {
            await self.runBusy("Syncing lyrics") {
                let result = try await self.codexService.syncLyrics(
                    videoURL: videoURL,
                    videoInfo: self.videoInfo,
                    codexPath: codexPath,
                    ffmpegPath: ffmpegPath,
                    songTitle: self.songTitle,
                    songArtist: self.songArtist,
                    lyrics: lyrics,
                    progress: { [weak self] update in
                        self?.applyProgress(update)
                    }
                )
                self.captions = result.cues
                self.playbackTime = 0
                self.appendLog("Lyric sync job: \(result.jobURL.path)")
                if !result.log.isEmpty {
                    self.appendLog(result.log)
                }
                self.status = "Synced \(result.cues.count) lyric cues."
            }
        }
    }

    func addMusicCreditCue() {
        let title = songTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = songArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty || !artist.isEmpty else {
            status = "Enter song info first."
            return
        }

        let credit: String
        if !title.isEmpty && !artist.isEmpty {
            credit = "♪ \(title) - \(artist)"
        } else if !title.isEmpty {
            credit = "♪ \(title)"
        } else {
            credit = "♪ \(artist)"
        }

        let start = max(0, (videoInfo?.duration ?? 4) - 4)
        let end = min(videoInfo?.duration ?? start + 4, start + 4)
        captions.append(SubtitleCue(start: start, end: max(end, start + 1), text: credit))
        appendLog("Added music credit cue.")
    }

    func renderVideo() {
        guard let inputURL = videoURL else {
            status = "Choose a video first."
            return
        }
        guard let videoInfo else {
            status = "Video metadata is not ready."
            return
        }
        let destination = outputURL ?? defaultOutputURL()
        guard let destination else {
            status = "Choose an output path."
            return
        }
        outputURL = destination

        Task {
            await self.runBusy("Rendering") {
                let renderLog = try await self.rendererService.render(
                    inputURL: inputURL,
                    outputURL: destination,
                    videoInfo: videoInfo,
                    cues: self.captions,
                    settings: self.renderSettings,
                    captionStyle: self.captionStyle,
                    progress: { [weak self] update in
                        self?.applyProgress(update)
                    }
                )
                if !renderLog.isEmpty {
                    self.appendLog(renderLog)
                }
                self.status = "Rendered \(destination.lastPathComponent)."
            }
        }
    }

    private func restoreLastSession() async {
        guard videoURL == nil,
              let restoredVideoURL = RecentFileBookmarks.restoreVideoURL() else {
            return
        }

        await loadVideo(restoredVideoURL, persistSelection: false)
        if let restoredOutput = RecentFileBookmarks.restoreOutputURL() {
            outputDirectoryAccess = SecurityScopedResourceAccess(url: restoredOutput.directoryURL)
            outputURL = restoredOutput.url
        }
    }

    private func loadVideo(_ url: URL, persistSelection: Bool) async {
        await self.runBusy("Reading video") {
            self.applyProgress(
                OperationProgress(
                    title: "Reading video",
                    detail: "Inspecting source metadata with ffprobe.",
                    fraction: nil,
                    stepIndex: 1,
                    stepCount: 1
                )
            )
            self.videoAccess = SecurityScopedResourceAccess(url: url)
            self.videoURL = url
            self.outputURL = self.defaultOutputURL(for: url)
            self.captions.removeAll()
            self.videoInfo = try await self.probeService.probe(url)
            if persistSelection {
                RecentFileBookmarks.saveVideoURL(url)
            }
            if let videoInfo = self.videoInfo {
                self.appendLog("Loaded \(url.lastPathComponent): \(videoInfo.displaySize), \(videoInfo.displayFPS), \(videoInfo.displayDuration).")
            }
        }
    }

    private func defaultOutputURL(for url: URL? = nil) -> URL? {
        let sourceURL = url ?? videoURL
        guard let sourceURL else { return nil }
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        return sourceURL
            .deletingLastPathComponent()
            .appendingPathComponent("\(baseName)-captioned.mp4")
    }

    private func defaultLyricCueDuration(for text: String) -> Double {
        let characterCount = text.unicodeScalars.filter { !$0.properties.isWhitespace }.count
        return min(5.5, max(1.4, Double(characterCount) * 0.09))
    }

    private func runBusy(_ label: String, operation: @escaping () async throws -> Void) async {
        isBusy = true
        status = label
        progress = OperationProgress(title: label, detail: "Starting.", fraction: nil)
        defer { isBusy = false }

        do {
            try await operation()
            let currentFraction = progress.clampedFraction
            if currentFraction == nil || currentFraction.map({ $0 < 1 }) == true {
                progress = OperationProgress(title: status, detail: "Finished.", fraction: 1)
            }
        } catch {
            status = "Failed"
            progress = OperationProgress(title: "Failed", detail: error.localizedDescription, fraction: nil)
            appendLog(error.localizedDescription)
        }
    }

    private func applyProgress(_ update: OperationProgress) {
        progress = update
        status = update.title
    }

    private func appendLog(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let timestamp = DateFormatter.logFormatter.string(from: Date())
        log += "[\(timestamp)] \(trimmed)\n"
    }
}


private extension DateFormatter {
    static let logFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
