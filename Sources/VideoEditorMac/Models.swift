import Foundation

struct VideoInfo: Equatable {
    let width: Int
    let height: Int
    let fps: Double?
    let duration: Double?

    var displaySize: String {
        "\(width) x \(height)"
    }

    var displayFPS: String {
        guard let fps else { return "Unknown" }
        return String(format: "%.2f fps", fps)
    }

    var displayDuration: String {
        guard let duration else { return "Unknown" }
        let hours = Int(duration) / 3600
        let minutes = (Int(duration) % 3600) / 60
        let seconds = Int(duration) % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

enum ResolutionPreset: String, CaseIterable, Identifiable {
    case source
    case hd1080
    case uhd4k
    case vertical1080
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .source: "Source"
        case .hd1080: "1920 x 1080"
        case .uhd4k: "3840 x 2160"
        case .vertical1080: "1080 x 1920"
        case .custom: "Custom"
        }
    }

    var size: (width: Int, height: Int)? {
        switch self {
        case .source: nil
        case .hd1080: (1920, 1080)
        case .uhd4k: (3840, 2160)
        case .vertical1080: (1080, 1920)
        case .custom: nil
        }
    }
}

enum FrameRatePreset: String, CaseIterable, Identifiable {
    case source
    case fps24
    case fps30
    case fps60
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .source: "Source"
        case .fps24: "24 fps"
        case .fps30: "30 fps"
        case .fps60: "60 fps"
        case .custom: "Custom"
        }
    }

    var value: Double? {
        switch self {
        case .source: nil
        case .fps24: 24
        case .fps30: 30
        case .fps60: 60
        case .custom: nil
        }
    }
}

enum CaptionFont: String, CaseIterable, Identifiable {
    case ownglyphGeungJeong
    case helveticaNeue

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ownglyphGeungJeong: "Ownglyph GeungJeong"
        case .helveticaNeue: "Helvetica Neue"
        }
    }

    var familyName: String {
        switch self {
        case .ownglyphGeungJeong: "Ownglyph GeungJeong"
        case .helveticaNeue: "Helvetica Neue"
        }
    }

    var assFontName: String {
        switch self {
        case .ownglyphGeungJeong: "Ownglyph GeungJeong Regular"
        case .helveticaNeue: "Helvetica Neue"
        }
    }
}

struct RenderSettings: Equatable {
    var resolutionPreset: ResolutionPreset = .source
    var customWidth: Int = 1920
    var customHeight: Int = 1080
    var frameRatePreset: FrameRatePreset = .source
    var customFPS: Double = 30

    func outputSize(for source: VideoInfo?) -> (width: Int, height: Int)? {
        if resolutionPreset == .custom {
            return (max(2, customWidth), max(2, customHeight))
        }
        return resolutionPreset.size
    }

    func outputFPS(for source: VideoInfo?) -> Double? {
        if frameRatePreset == .custom {
            return max(1, customFPS)
        }
        return frameRatePreset.value
    }
}

struct CaptionStyle: Equatable {
    var font: CaptionFont = .ownglyphGeungJeong
    var fontSize: Double = 62
    var positionX: Double = 0.5
    var positionY: Double = 0.84
    var outlineWidth: Double = 4
}

struct SubtitleCue: Identifiable, Equatable {
    var id = UUID()
    var start: Double
    var end: Double
    var text: String
}

struct LyricBlock: Identifiable, Equatable {
    let id: Int
    let lineNumber: Int
    let text: String
    let normalizedText: String
    let occurrence: Int

    static func make(from lyrics: String) -> [LyricBlock] {
        var occurrenceCounts = [String: Int]()

        return lyrics
            .components(separatedBy: .newlines)
            .enumerated()
            .compactMap { item -> LyricBlock? in
                let text = item.element.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }

                let normalizedText = normalized(text)
                occurrenceCounts[normalizedText, default: 0] += 1

                return LyricBlock(
                    id: item.offset,
                    lineNumber: item.offset + 1,
                    text: text,
                    normalizedText: normalizedText,
                    occurrence: occurrenceCounts[normalizedText, default: 0]
                )
            }
    }

    static func normalized(_ text: String) -> String {
        text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

struct OperationProgress: Equatable, Sendable {
    var title: String
    var detail: String
    var fraction: Double?
    var stepIndex: Int?
    var stepCount: Int?

    static let ready = OperationProgress(title: "Ready", detail: "No active job.", fraction: nil)

    var clampedFraction: Double? {
        guard let fraction else { return nil }
        return min(1, max(0, fraction))
    }

    var percentText: String? {
        guard let clampedFraction else { return nil }
        return "\(Int((clampedFraction * 100).rounded()))%"
    }

    var stepText: String? {
        guard let stepIndex, let stepCount else { return nil }
        return "Step \(stepIndex) of \(stepCount)"
    }
}

typealias ProgressCallback = @MainActor @Sendable (OperationProgress) -> Void
