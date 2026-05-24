import AVKit
import SwiftUI

private struct PlaybackSeekRequest: Equatable {
    let id: Int
    let time: Double
}

struct ContentView: View {
    @EnvironmentObject private var model: EditorViewModel
    @State private var selectedCaptionID: SubtitleCue.ID?
    @State private var isCaptionListDropTargeted = false
    @State private var playbackSeekRequest: PlaybackSeekRequest?

    var body: some View {
        HStack(spacing: 0) {
            mainPane
            Divider()
            inspectorPane
                .frame(width: 390)
        }
        .toolbar {
            ToolbarItemGroup {
                Button(action: model.chooseVideo) {
                    Label("Choose Video", systemImage: "film")
                }
                Button(action: model.renderVideo) {
                    Label("Render", systemImage: "square.and.arrow.down")
                }
                .disabled(model.videoURL == nil || model.isBusy)
            }
        }
    }

    private var mainPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            Group {
                if let url = model.videoURL {
                    ZStack {
                        VideoPlayerView(
                            url: url,
                            playbackTime: $model.playbackTime,
                            seekRequest: playbackSeekRequest
                        )
                        if let captionPreviewText = model.captionPreviewText {
                            CaptionPositionOverlay(
                                style: $model.captionStyle,
                                videoInfo: model.videoInfo,
                                renderSettings: model.renderSettings,
                                text: captionPreviewText
                            )
                        }
                    }
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "film.stack")
                            .font(.system(size: 48, weight: .regular))
                            .foregroundStyle(.secondary)
                        Button(action: model.chooseVideo) {
                            Label("Choose Video", systemImage: "plus")
                        }
                        .controlSize(.large)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .underPageBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if model.videoURL != nil {
                CaptionTimingTimeline(
                    captions: $model.captions,
                    duration: model.videoInfo?.duration,
                    playbackTime: $model.playbackTime,
                    selectedCueID: $selectedCaptionID,
                    onSeek: requestPlaybackSeek,
                    onLyricDrop: insertLyricCue
                )
            }

            HStack {
                Text(model.status)
                    .font(.headline)
                Spacer()
                if model.isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            ProgressStatusView(progress: model.progress, isBusy: model.isBusy)

            TextEditor(text: $model.log)
                .font(.system(.caption, design: .monospaced))
                .frame(height: 130)
                .scrollContentBackground(.hidden)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .padding(18)
    }

    private var inspectorPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                sourceSection
                Divider()
                musicSection
                Divider()
                captionSection
                Divider()
                styleSection
                Divider()
                outputSection
                Divider()
                codexSection
            }
            .padding(18)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var sourceSection: some View {
        InspectorSection(title: "Source") {
            if let videoInfo = model.videoInfo {
                LabeledContent("Resolution", value: videoInfo.displaySize)
                LabeledContent("Frame Rate", value: videoInfo.displayFPS)
                LabeledContent("Duration", value: videoInfo.displayDuration)
            } else {
                Text("No video loaded")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var musicSection: some View {
        InspectorSection(title: "Music") {
            TextField("Song Title", text: $model.songTitle)
                .textFieldStyle(.roundedBorder)

            TextField("Artist", text: $model.songArtist)
                .textFieldStyle(.roundedBorder)

            VStack(alignment: .leading, spacing: 6) {
                Text("Lyrics")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $model.lyricsText)
                    .font(.system(.caption))
                    .frame(height: 110)
                    .scrollContentBackground(.hidden)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            lyricBlocksView

            HStack {
                Button(action: model.syncLyrics) {
                    Label("Sync Lyrics", systemImage: "music.note.list")
                }
                .disabled(
                    model.videoURL == nil ||
                    model.isBusy ||
                    model.lyricsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )

                Button(action: model.addMusicCreditCue) {
                    Label("Add Credit", systemImage: "text.badge.plus")
                }
                .disabled(
                    model.songTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                    model.songArtist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
    }

    private var lyricBlocksView: some View {
        let blocks = model.lyricBlocks
        let usedIDs = model.usedLyricBlockIDs
        let usedCount = blocks.filter { usedIDs.contains($0.id) }.count

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Lyric Blocks")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                if !blocks.isEmpty {
                    Text("\(usedCount)/\(blocks.count) Used")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if blocks.isEmpty {
                Text("Paste lyrics to create blocks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(blocks) { block in
                            LyricBlockRow(block: block, isUsed: usedIDs.contains(block.id))
                        }
                    }
                    .padding(2)
                }
                .frame(maxHeight: 170)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var captionSection: some View {
        InspectorSection(title: "Captions") {
            HStack {
                Button(action: model.generateCaptionsWithCodex) {
                    Label("Auto Speech", systemImage: "waveform")
                }
                .disabled(model.videoURL == nil || model.isBusy)

                Button(action: model.importSRT) {
                    Label("Import", systemImage: "doc.badge.plus")
                }

                Button(action: model.exportSRT) {
                    Label("Export", systemImage: "doc")
                }
                .disabled(model.captions.isEmpty)

                Spacer()

                Button(action: model.addCue) {
                    Image(systemName: "plus")
                }
            }

            VStack(spacing: 8) {
                if model.captions.isEmpty {
                    Text("No captions yet")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Color(nsColor: .controlBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                ForEach($model.captions) { $cue in
                    CaptionRow(
                        cue: $cue,
                        isSelected: selectedCaptionID == cue.id,
                        onSelect: {
                            selectedCaptionID = cue.id
                            requestPlaybackSeek(to: cue.start)
                        }
                    ) {
                        if selectedCaptionID == cue.id {
                            selectedCaptionID = nil
                        }
                        model.removeCue(id: cue.id)
                    }
                }
            }
            .padding(4)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isCaptionListDropTargeted ? Color.accentColor.opacity(0.10) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isCaptionListDropTargeted ? Color.accentColor.opacity(0.75) : Color.clear, lineWidth: 1.5)
            )
            .dropDestination(for: String.self) { items, _ in
                guard let text = droppedLyricText(from: items) else { return false }
                return insertLyricCue(text, at: nil)
            } isTargeted: { isTargeted in
                isCaptionListDropTargeted = isTargeted
            }
        }
    }

    private var styleSection: some View {
        InspectorSection(title: "Style") {
            Picker("Font", selection: $model.captionStyle.font) {
                ForEach(CaptionFont.allCases) { font in
                    Text(font.displayName).tag(font)
                }
            }
            .pickerStyle(.menu)

            VStack(alignment: .leading) {
                HStack {
                    Text("Size")
                    Spacer()
                    Text("\(Int(model.captionStyle.fontSize))")
                        .foregroundStyle(.secondary)
                }
                Slider(value: $model.captionStyle.fontSize, in: 32...110, step: 1)
            }

            VStack(alignment: .leading) {
                HStack {
                    Text("Position X")
                    Spacer()
                    Text("\(Int((model.captionStyle.positionX * 100).rounded()))%")
                        .foregroundStyle(.secondary)
                }
                Slider(value: $model.captionStyle.positionX, in: 0.05...0.95, step: 0.01)
            }

            VStack(alignment: .leading) {
                HStack {
                    Text("Position Y")
                    Spacer()
                    Text("\(Int((model.captionStyle.positionY * 100).rounded()))%")
                        .foregroundStyle(.secondary)
                }
                Slider(value: $model.captionStyle.positionY, in: 0.08...0.95, step: 0.01)
            }

            VStack(alignment: .leading) {
                HStack {
                    Text("Outline")
                    Spacer()
                    Text(String(format: "%.1f", model.captionStyle.outlineWidth))
                        .foregroundStyle(.secondary)
                }
                Slider(value: $model.captionStyle.outlineWidth, in: 0...8, step: 0.5)
            }

            Button {
                model.captionStyle.positionX = 0.5
                model.captionStyle.positionY = 0.84
            } label: {
                Label("Reset Position", systemImage: "arrow.counterclockwise")
            }
        }
    }

    private var outputSection: some View {
        InspectorSection(title: "Output") {
            Picker("Resolution", selection: $model.renderSettings.resolutionPreset) {
                ForEach(ResolutionPreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            .pickerStyle(.menu)

            if model.renderSettings.resolutionPreset == .custom {
                HStack {
                    TextField("Width", value: $model.renderSettings.customWidth, format: .number)
                    TextField("Height", value: $model.renderSettings.customHeight, format: .number)
                }
                .textFieldStyle(.roundedBorder)
            }

            Picker("Frame Rate", selection: $model.renderSettings.frameRatePreset) {
                ForEach(FrameRatePreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            .pickerStyle(.menu)

            if model.renderSettings.frameRatePreset == .custom {
                TextField("FPS", value: $model.renderSettings.customFPS, format: .number)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Text(model.outputURL?.lastPathComponent ?? "No output path")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: model.chooseOutput) {
                    Label("Save As", systemImage: "folder")
                }
            }
        }
    }

    private var codexSection: some View {
        InspectorSection(title: "Codex CLI") {
            TextField("Path", text: $model.codexPath)
                .textFieldStyle(.roundedBorder)
            Text(model.codexPath.isEmpty ? "Not found" : model.codexPath)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
        }
    }

    private func insertLyricCue(_ text: String, at start: Double?) -> Bool {
        guard let id = model.addLyricCue(text, at: start) else { return false }
        selectedCaptionID = id
        if let cue = model.captions.first(where: { $0.id == id }) {
            requestPlaybackSeek(to: cue.start)
        }
        return true
    }

    private func requestPlaybackSeek(to seconds: Double) {
        let time = max(0, seconds)
        model.playbackTime = time
        let nextID = (playbackSeekRequest?.id ?? 0) &+ 1
        playbackSeekRequest = PlaybackSeekRequest(id: nextID, time: time)
    }
}

private func droppedLyricText(from items: [String]) -> String? {
    items
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty }
}

private struct CaptionTimingTimeline: View {
    @Binding var captions: [SubtitleCue]
    let duration: Double?
    @Binding var playbackTime: Double
    @Binding var selectedCueID: SubtitleCue.ID?
    let onSeek: (Double) -> Void
    let onLyricDrop: (String, Double?) -> Bool

    private let minimumCueDuration = 0.15
    private let pixelsPerSecond: CGFloat = 12
    private let timelineHeight: CGFloat = 86

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Label("Timing", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))

                if let selectedCue {
                    Text(captionTimeRange(selectedCue))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Text("\(formatTimelineTime(playbackTime)) / \(formatTimelineTime(displayDuration))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Button {
                    nudgeSelectedCue(by: -0.1)
                } label: {
                    Image(systemName: "gobackward")
                }
                .disabled(selectedCueID == nil)
                .help("Move selected caption earlier")

                Button {
                    nudgeSelectedCue(by: 0.1)
                } label: {
                    Image(systemName: "goforward")
                }
                .disabled(selectedCueID == nil)
                .help("Move selected caption later")
            }

            GeometryReader { geometry in
                let width = max(geometry.size.width, CGFloat(displayDuration) * pixelsPerSecond)

                ScrollView(.horizontal) {
                    CaptionTimelineCanvas(
                        captions: $captions,
                        duration: displayDuration,
                        width: width,
                        playbackTime: $playbackTime,
                        selectedCueID: $selectedCueID,
                        onSeek: onSeek,
                        onLyricDrop: onLyricDrop
                    )
                    .frame(width: width, height: timelineHeight)
                }
                .scrollIndicators(.visible)
            }
            .frame(height: timelineHeight)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var selectedCue: SubtitleCue? {
        guard let selectedCueID else { return nil }
        return captions.first { $0.id == selectedCueID }
    }

    private var displayDuration: Double {
        let cueEnd = captions.map(\.end).max() ?? 0
        return max(1, duration ?? 0, cueEnd, playbackTime)
    }

    private func nudgeSelectedCue(by offset: Double) {
        guard let selectedCueID,
              let index = captions.firstIndex(where: { $0.id == selectedCueID }) else {
            return
        }

        let length = max(minimumCueDuration, captions[index].end - captions[index].start)
        let maxStart = max(0, displayDuration - length)
        let start = min(max(captions[index].start + offset, 0), maxStart)
        captions[index].start = start
        captions[index].end = start + length
        onSeek(start)
    }
}

private struct CaptionTimelineCanvas: View {
    @Binding var captions: [SubtitleCue]
    let duration: Double
    let width: CGFloat
    @Binding var playbackTime: Double
    @Binding var selectedCueID: SubtitleCue.ID?
    let onSeek: (Double) -> Void
    let onLyricDrop: (String, Double?) -> Bool

    @State private var activeSnapGuide: Double?
    @State private var activeScrubTime: Double?
    @State private var isLyricDropTargeted = false

    private let height: CGFloat = 86

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .textBackgroundColor))
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let time = time(at: value.location.x)
                            activeScrubTime = time
                            onSeek(time)
                        }
                        .onEnded { value in
                            let time = time(at: value.location.x)
                            onSeek(time)
                            activeScrubTime = nil
                        }
                )

            timelineGrid

            snapGuide

            ForEach(orderedCueIndices, id: \.self) { index in
                CaptionTimelineCueView(
                    cue: $captions[index],
                    duration: duration,
                    timelineWidth: width,
                    snapAnchors: snapAnchors(for: index),
                    isSelected: selectedCueID == captions[index].id,
                    selectedCueID: $selectedCueID,
                    onSeek: onSeek,
                    activeSnapGuide: $activeSnapGuide
                )
            }

            playhead

            if isLyricDropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.accentColor.opacity(0.85), lineWidth: 2)
                    .frame(width: width, height: height)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: String.self) { items, location in
            guard let text = droppedLyricText(from: items) else { return false }
            return onLyricDrop(text, time(at: location.x))
        } isTargeted: { isTargeted in
            isLyricDropTargeted = isTargeted
        }
    }

    private var orderedCueIndices: [Int] {
        captions.indices.sorted { captions[$0].start < captions[$1].start }
    }

    private var snapGuide: some View {
        Group {
            if let activeSnapGuide {
                Rectangle()
                    .fill(Color.accentColor.opacity(0.72))
                    .frame(width: 2, height: height)
                    .position(x: xPosition(for: activeSnapGuide), y: height / 2)
                    .allowsHitTesting(false)
            }
        }
    }

    private var timelineGrid: some View {
        let interval = tickInterval
        let tickCount = Int(duration / interval)

        return ZStack(alignment: .topLeading) {
            ForEach(0...tickCount, id: \.self) { tick in
                let seconds = Double(tick) * interval
                let x = xPosition(for: seconds)

                Path { path in
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: height))
                }
                .stroke(Color.secondary.opacity(0.18), lineWidth: 1)

                Text(formatTimelineTime(seconds))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .position(x: min(max(x + 24, 24), max(width - 24, 24)), y: 13)
            }
        }
    }

    private var playhead: some View {
        let displayTime = activeScrubTime ?? playbackTime
        let x = xPosition(for: displayTime)

        return ZStack {
            Rectangle()
                .fill(Color.red.opacity(0.85))
                .frame(width: 2, height: height)
                .position(x: x, y: height / 2)

            Circle()
                .fill(Color.red)
                .frame(width: 8, height: 8)
                .position(x: x, y: 7)

            if activeScrubTime != nil {
                Text(formatTimelineTime(displayTime))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.red.opacity(0.9))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .position(x: min(max(x, 35), max(width - 35, 35)), y: height - 12)
            }
        }
        .allowsHitTesting(false)
    }

    private var tickInterval: Double {
        switch duration {
        case ..<30:
            return 5
        case ..<120:
            return 10
        case ..<600:
            return 30
        default:
            return 60
        }
    }

    private func xPosition(for seconds: Double) -> CGFloat {
        CGFloat(min(max(seconds / max(duration, 0.01), 0), 1)) * width
    }

    private func time(at x: CGFloat) -> Double {
        Double(min(max(x / max(width, 1), 0), 1)) * duration
    }

    private func snapAnchors(for index: Int) -> [Double] {
        guard captions.indices.contains(index) else { return [] }

        let currentCue = captions[index]
        var anchors = [0, duration]

        if playbackTime.isFinite {
            anchors.append(playbackTime)
        }

        for cue in captions where cue.id != currentCue.id {
            anchors.append(cue.start)
            anchors.append(cue.end)
        }

        return anchors
            .filter { $0.isFinite }
            .map { min(max($0, 0), duration) }
    }
}

private struct CaptionTimelineCueView: View {
    @Binding var cue: SubtitleCue
    let duration: Double
    let timelineWidth: CGFloat
    let snapAnchors: [Double]
    let isSelected: Bool
    @Binding var selectedCueID: SubtitleCue.ID?
    let onSeek: (Double) -> Void
    @Binding var activeSnapGuide: Double?

    @State private var moveSnapshot: CaptionDragSnapshot?
    @State private var startSnapshot: CaptionDragSnapshot?
    @State private var endSnapshot: CaptionDragSnapshot?

    private let minimumCueDuration = 0.15
    private let top: CGFloat = 29
    private let height: CGFloat = 42
    private let handleWidth: CGFloat = 12

    var body: some View {
        let startX = xPosition(for: cue.start)
        let endX = xPosition(for: cue.end)
        let cueWidth = max(28, endX - startX)

        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 7)
                .fill(isSelected ? Color.accentColor : Color.accentColor.opacity(0.58))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(isSelected ? Color.white.opacity(0.9) : Color.white.opacity(0.45), lineWidth: 1)
                )

            Text(cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled" : cue.text)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, 16)

            HStack(spacing: 0) {
                Rectangle()
                    .fill(Color.white.opacity(isSelected ? 0.25 : 0.14))
                    .frame(width: handleWidth)
                    .overlay(
                        Capsule()
                            .fill(Color.white.opacity(0.75))
                            .frame(width: 3, height: 22)
                    )
                    .contentShape(Rectangle())
                    .highPriorityGesture(startHandleDrag)

                Spacer(minLength: 0)

                Rectangle()
                    .fill(Color.white.opacity(isSelected ? 0.25 : 0.14))
                    .frame(width: handleWidth)
                    .overlay(
                        Capsule()
                            .fill(Color.white.opacity(0.75))
                            .frame(width: 3, height: 22)
                    )
                    .contentShape(Rectangle())
                    .highPriorityGesture(endHandleDrag)
            }
        }
        .frame(width: cueWidth, height: height)
        .contentShape(Rectangle())
        .position(x: startX + (cueWidth / 2), y: top + (height / 2))
        .onTapGesture {
            selectedCueID = cue.id
            onSeek(cue.start)
        }
        .gesture(moveDrag)
    }

    private var moveDrag: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                if moveSnapshot == nil {
                    moveSnapshot = CaptionDragSnapshot(start: cue.start, end: cue.end, snapAnchors: snapAnchors)
                    selectedCueID = cue.id
                }
                guard let moveSnapshot else { return }

                let length = max(minimumCueDuration, moveSnapshot.end - moveSnapshot.start)
                let maxStart = max(0, duration - length)
                let rawStart = min(max(moveSnapshot.start + seconds(for: value.translation.width), 0), maxStart)
                let snappedStart = snappedCueStart(rawStart, length: length, anchors: moveSnapshot.snapAnchors)
                cue.start = snappedStart.time
                cue.end = snappedStart.time + length
                activeSnapGuide = snappedStart.guide
            }
            .onEnded { value in
                normalizeCue()
                if abs(value.translation.width) < 2, abs(value.translation.height) < 2 {
                    onSeek(cue.start)
                }
                activeSnapGuide = nil
                moveSnapshot = nil
            }
    }

    private var startHandleDrag: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if startSnapshot == nil {
                    startSnapshot = CaptionDragSnapshot(start: cue.start, end: cue.end, snapAnchors: snapAnchors)
                    selectedCueID = cue.id
                }
                guard let startSnapshot else { return }

                let upperBound = max(0, startSnapshot.end - minimumCueDuration)
                let rawStart = min(max(startSnapshot.start + seconds(for: value.translation.width), 0), upperBound)
                let snappedStart = snappedTime(rawStart, lowerBound: 0, upperBound: upperBound, anchors: startSnapshot.snapAnchors)
                cue.start = snappedStart.time
                activeSnapGuide = snappedStart.guide
            }
            .onEnded { _ in
                normalizeCue()
                activeSnapGuide = nil
                startSnapshot = nil
            }
    }

    private var endHandleDrag: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if endSnapshot == nil {
                    endSnapshot = CaptionDragSnapshot(start: cue.start, end: cue.end, snapAnchors: snapAnchors)
                    selectedCueID = cue.id
                }
                guard let endSnapshot else { return }

                let lowerBound = endSnapshot.start + minimumCueDuration
                let rawEnd = max(min(endSnapshot.end + seconds(for: value.translation.width), duration), lowerBound)
                let snappedEnd = snappedTime(rawEnd, lowerBound: lowerBound, upperBound: duration, anchors: endSnapshot.snapAnchors)
                cue.end = snappedEnd.time
                activeSnapGuide = snappedEnd.guide
            }
            .onEnded { _ in
                normalizeCue()
                activeSnapGuide = nil
                endSnapshot = nil
            }
    }

    private func normalizeCue() {
        let maxStart = max(0, duration - minimumCueDuration)
        cue.start = min(max(cue.start, 0), maxStart)
        cue.end = min(max(cue.end, cue.start + minimumCueDuration), duration)
    }

    private func seconds(for translation: CGFloat) -> Double {
        Double(translation / max(timelineWidth, 1)) * duration
    }

    private func xPosition(for seconds: Double) -> CGFloat {
        CGFloat(min(max(seconds / max(duration, 0.01), 0), 1)) * timelineWidth
    }

    private var snapTolerance: Double {
        let snapWindowPixels: CGFloat = 14
        let visibleTolerance = Double(snapWindowPixels / max(timelineWidth, 1)) * duration
        return max(0.08, min(0.75, visibleTolerance))
    }

    private func snappedCueStart(_ rawStart: Double, length: Double, anchors: [Double]) -> CaptionSnapResult {
        let maxStart = max(0, duration - length)
        let start = min(max(rawStart, 0), maxStart)
        let end = start + length

        let startSnap = nearestSnap(to: start, anchors: anchors)
        let endSnap = nearestSnap(to: end, anchors: anchors)

        if let startSnap, let endSnap {
            if startSnap.distance <= endSnap.distance {
                return CaptionSnapResult(time: min(max(startSnap.time, 0), maxStart), guide: startSnap.time)
            }
            return CaptionSnapResult(time: min(max(endSnap.time - length, 0), maxStart), guide: endSnap.time)
        }

        if let startSnap {
            return CaptionSnapResult(time: min(max(startSnap.time, 0), maxStart), guide: startSnap.time)
        }

        if let endSnap {
            return CaptionSnapResult(time: min(max(endSnap.time - length, 0), maxStart), guide: endSnap.time)
        }

        return CaptionSnapResult(time: start, guide: nil)
    }

    private func snappedTime(_ rawTime: Double, lowerBound: Double, upperBound: Double, anchors: [Double]) -> CaptionSnapResult {
        let time = min(max(rawTime, lowerBound), upperBound)

        guard let snap = nearestSnap(to: time, anchors: anchors) else {
            return CaptionSnapResult(time: time, guide: nil)
        }

        return CaptionSnapResult(
            time: min(max(snap.time, lowerBound), upperBound),
            guide: snap.time
        )
    }

    private func nearestSnap(to time: Double, anchors: [Double]) -> CaptionSnapTarget? {
        anchors
            .map { CaptionSnapTarget(time: $0, distance: abs($0 - time)) }
            .filter { $0.distance <= snapTolerance }
            .min { $0.distance < $1.distance }
    }
}

private struct CaptionDragSnapshot {
    let start: Double
    let end: Double
    let snapAnchors: [Double]
}

private struct CaptionSnapTarget {
    let time: Double
    let distance: Double
}

private struct CaptionSnapResult {
    let time: Double
    let guide: Double?
}

private func captionTimeRange(_ cue: SubtitleCue) -> String {
    "\(formatTimelineTime(cue.start)) - \(formatTimelineTime(cue.end))"
}

private func formatTimelineTime(_ seconds: Double) -> String {
    let totalCentiseconds = max(0, Int((seconds * 100).rounded()))
    let centiseconds = totalCentiseconds % 100
    let totalSeconds = totalCentiseconds / 100
    let wholeSeconds = totalSeconds % 60
    let totalMinutes = totalSeconds / 60
    let minutes = totalMinutes % 60
    let hours = totalMinutes / 60

    if hours > 0 {
        return String(format: "%d:%02d:%02d.%02d", hours, minutes, wholeSeconds, centiseconds)
    }
    return String(format: "%d:%02d.%02d", minutes, wholeSeconds, centiseconds)
}

private struct CaptionPositionOverlay: View {
    @Binding var style: CaptionStyle
    let videoInfo: VideoInfo?
    let renderSettings: RenderSettings
    let text: String

    var body: some View {
        GeometryReader { geometry in
            let rect = videoRect(in: geometry.size)
            let position = CGPoint(
                x: rect.minX + (rect.width * style.positionX),
                y: rect.minY + (rect.height * style.positionY)
            )

            ZStack {
                Text(text)
                    .font(.custom(style.font.familyName, size: previewFontSize(in: rect)))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.42))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(.white.opacity(0.7), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.95), radius: 2, x: 0, y: 1)
                    .position(position)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                moveCaption(to: value.location, in: rect)
                            }
                    )
            }
        }
        .allowsHitTesting(true)
    }

    private func moveCaption(to location: CGPoint, in rect: CGRect) {
        guard rect.width > 0, rect.height > 0 else { return }
        style.positionX = min(0.95, max(0.05, (location.x - rect.minX) / rect.width))
        style.positionY = min(0.95, max(0.08, (location.y - rect.minY) / rect.height))
    }

    private func videoRect(in container: CGSize) -> CGRect {
        guard container.width > 0, container.height > 0 else { return .zero }
        let videoWidth = CGFloat(videoInfo?.width ?? 16)
        let videoHeight = CGFloat(videoInfo?.height ?? 9)
        let videoAspect = videoWidth / max(videoHeight, 1)
        let containerAspect = container.width / max(container.height, 1)

        if containerAspect > videoAspect {
            let height = container.height
            let width = height * videoAspect
            return CGRect(
                x: (container.width - width) / 2,
                y: 0,
                width: width,
                height: height
            )
        }

        let width = container.width
        let height = width / max(videoAspect, 0.01)
        return CGRect(
            x: 0,
            y: (container.height - height) / 2,
            width: width,
            height: height
        )
    }

    private func previewFontSize(in rect: CGRect) -> CGFloat {
        let outputSize = renderSettings.outputSize(for: videoInfo)
        let renderWidth = CGFloat(outputSize?.width ?? videoInfo?.width ?? 1920)
        let renderHeight = CGFloat(outputSize?.height ?? videoInfo?.height ?? 1080)
        let scale = min(rect.width / max(renderWidth, 1), rect.height / max(renderHeight, 1))
        return max(1, CGFloat(style.fontSize) * scale)
    }
}

private struct ProgressStatusView: View {
    let progress: OperationProgress
    let isBusy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(progress.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)

                if let stepText = progress.stepText {
                    Text(stepText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let percentText = progress.percentText {
                    Text(percentText)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }

            if let fraction = progress.clampedFraction {
                ProgressView(value: fraction, total: 1)
                    .progressViewStyle(.linear)
            } else if isBusy {
                ProgressView()
                    .progressViewStyle(.linear)
            } else {
                ProgressView(value: 0, total: 1)
                    .progressViewStyle(.linear)
                    .opacity(0.35)
            }

            Text(progress.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct CaptionRow: View {
    @Binding var cue: SubtitleCue
    let isSelected: Bool
    let onSelect: () -> Void
    let onDelete: () -> Void

    @State private var isLyricDropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Start", value: $cue.start, format: .number.precision(.fractionLength(2)))
                    .frame(width: 70)
                TextField("End", value: $cue.end, format: .number.precision(.fractionLength(2)))
                    .frame(width: 70)
                Spacer()
                Button(action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
            }
            TextField("Caption", text: $cue.text, axis: .vertical)
                .lineLimit(1...3)
                .textFieldStyle(.roundedBorder)
        }
        .padding(10)
        .background(isSelected ? Color.accentColor.opacity(0.18) : Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(rowStrokeColor, lineWidth: isLyricDropTargeted ? 1.5 : 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .dropDestination(for: String.self) { items, _ in
            guard let text = droppedLyricText(from: items) else { return false }
            cue.text = text
            onSelect()
            return true
        } isTargeted: { isTargeted in
            isLyricDropTargeted = isTargeted
        }
    }

    private var rowStrokeColor: Color {
        if isLyricDropTargeted {
            return Color.accentColor.opacity(0.9)
        }
        return isSelected ? Color.accentColor.opacity(0.8) : Color.clear
    }
}

private struct LyricBlockRow: View {
    let block: LyricBlock
    let isUsed: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(block.lineNumber)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .trailing)

            Image(systemName: isUsed ? "checkmark.circle.fill" : "line.3.horizontal")
                .font(.caption)
                .foregroundStyle(isUsed ? Color.green : Color.secondary)

            Text(block.text)
                .font(.caption)
                .foregroundStyle(isUsed ? .secondary : .primary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            if isUsed {
                Text("Used")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.12))
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(isUsed ? Color(nsColor: .controlBackgroundColor).opacity(0.55) : Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isUsed ? Color.secondary.opacity(0.12) : Color.secondary.opacity(0.18), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .opacity(isUsed ? 0.72 : 1)
        .draggable(block.text)
        .help(isUsed ? "Already present in captions" : "Add this lyric as a caption")
    }
}

private struct InspectorSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
            content
        }
    }
}

private struct VideoPlayerView: NSViewRepresentable {
    let url: URL
    @Binding var playbackTime: Double
    let seekRequest: PlaybackSeekRequest?

    func makeCoordinator() -> Coordinator {
        Coordinator(playbackTime: $playbackTime)
    }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        let player = AVPlayer(url: url)
        view.player = player
        context.coordinator.attach(to: player, ignoring: seekRequest)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        context.coordinator.playbackTime = $playbackTime
        let currentURL = (view.player?.currentItem?.asset as? AVURLAsset)?.url
        if currentURL != url {
            let player = AVPlayer(url: url)
            view.player = player
            playbackTime = 0
            context.coordinator.attach(to: player, ignoring: seekRequest)
        } else if let player = view.player {
            context.coordinator.attach(to: player)
            context.coordinator.seekIfNeeded(on: player, request: seekRequest)
        }
    }

    final class Coordinator: @unchecked Sendable {
        var playbackTime: Binding<Double>
        private weak var player: AVPlayer?
        private var timeObserver: Any?
        private var handledSeekRequestID: Int?
        private var isPerformingSeek = false

        init(playbackTime: Binding<Double>) {
            self.playbackTime = playbackTime
        }

        func attach(to player: AVPlayer, ignoring request: PlaybackSeekRequest? = nil) {
            guard self.player !== player else { return }
            detach()
            self.player = player
            handledSeekRequestID = request?.id
            isPerformingSeek = false
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
                queue: .main
            ) { [weak self] time in
                guard self?.isPerformingSeek == false else { return }
                let seconds = time.seconds
                self?.playbackTime.wrappedValue = seconds.isFinite ? seconds : 0
            }
        }

        func seekIfNeeded(on player: AVPlayer, request: PlaybackSeekRequest?) {
            guard let request,
                  request.id != handledSeekRequestID,
                  request.time.isFinite else {
                return
            }

            handledSeekRequestID = request.id
            let seconds = max(0, request.time)
            let current = player.currentTime().seconds
            if current.isFinite, abs(current - seconds) <= 0.03 {
                playbackTime.wrappedValue = seconds
                return
            }

            isPerformingSeek = true
            let requestID = request.id
            player.seek(
                to: CMTime(seconds: seconds, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            ) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.handledSeekRequestID == requestID else { return }
                    self.playbackTime.wrappedValue = seconds
                    self.isPerformingSeek = false
                }
            }
        }

        private func detach() {
            if let timeObserver, let player {
                player.removeTimeObserver(timeObserver)
            }
            timeObserver = nil
            player = nil
            isPerformingSeek = false
        }

        deinit {
            detach()
        }
    }
}
