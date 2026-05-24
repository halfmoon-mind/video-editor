import Foundation

enum SubtitleCodec {
    static func parseSRT(_ source: String) -> [SubtitleCue] {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return blocks.compactMap { block in
            let lines = block.components(separatedBy: "\n")
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }) else {
                return nil
            }
            let timingParts = lines[timingIndex].components(separatedBy: "-->")
            guard timingParts.count == 2,
                  let start = parseSRTTime(timingParts[0]),
                  let end = parseSRTTime(timingParts[1]),
                  end > start else {
                return nil
            }
            let text = lines
                .dropFirst(timingIndex + 1)
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return SubtitleCue(start: start, end: end, text: text)
        }
    }

    static func makeSRT(from cues: [SubtitleCue]) -> String {
        cues
            .sorted { $0.start < $1.start }
            .enumerated()
            .map { index, cue in
                """
                \(index + 1)
                \(formatSRTTime(cue.start)) --> \(formatSRTTime(cue.end))
                \(cue.text)
                """
            }
            .joined(separator: "\n\n") + "\n"
    }

    static func makeASS(
        from cues: [SubtitleCue],
        style: CaptionStyle,
        playRes: (width: Int, height: Int)
    ) -> String {
        let positionX = Int((clamp(style.positionX) * Double(playRes.width)).rounded())
        let positionY = Int((clamp(style.positionY) * Double(playRes.height)).rounded())
        let fontSize = Int(style.fontSize)
        let outline = String(format: "%.1f", style.outlineWidth)
        let events = cues
            .sorted { $0.start < $1.start }
            .map { cue in
                "Dialogue: 0,\(formatASSTime(cue.start)),\(formatASSTime(cue.end)),Default,,0,0,0,,{\\an5\\pos(\(positionX),\(positionY))}\(escapeASSText(cue.text))"
            }
            .joined(separator: "\n")

        return """
        [Script Info]
        ScriptType: v4.00+
        WrapStyle: 0
        ScaledBorderAndShadow: yes
        YCbCr Matrix: TV.709
        PlayResX: \(playRes.width)
        PlayResY: \(playRes.height)

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,\(style.font.assFontName),\(fontSize),&H00FFFFFF,&H000000FF,&H00000000,&HAA000000,0,0,0,0,100,100,0,0,1,\(outline),1,5,0,0,0,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        \(events)
        """
    }

    private static func parseSRTTime(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let commaParts = trimmed.components(separatedBy: ",")
        guard commaParts.count == 2 else { return nil }
        let hms = commaParts[0].components(separatedBy: ":")
        guard hms.count == 3,
              let hours = Double(hms[0]),
              let minutes = Double(hms[1]),
              let seconds = Double(hms[2]),
              let milliseconds = Double(commaParts[1]) else {
            return nil
        }
        return (hours * 3600) + (minutes * 60) + seconds + (milliseconds / 1000)
    }

    private static func formatSRTTime(_ seconds: Double) -> String {
        let totalMilliseconds = max(0, Int((seconds * 1000).rounded()))
        let milliseconds = totalMilliseconds % 1000
        let totalSeconds = totalMilliseconds / 1000
        let wholeSeconds = totalSeconds % 60
        let totalMinutes = totalSeconds / 60
        let minutes = totalMinutes % 60
        let hours = totalMinutes / 60
        return String(format: "%02d:%02d:%02d,%03d", hours, minutes, wholeSeconds, milliseconds)
    }

    private static func formatASSTime(_ seconds: Double) -> String {
        let centiseconds = max(0, Int((seconds * 100).rounded()))
        let cs = centiseconds % 100
        let totalSeconds = centiseconds / 100
        let wholeSeconds = totalSeconds % 60
        let totalMinutes = totalSeconds / 60
        let minutes = totalMinutes % 60
        let hours = totalMinutes / 60
        return String(format: "%d:%02d:%02d.%02d", hours, minutes, wholeSeconds, cs)
    }

    private static func escapeASSText(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\n", with: "\\N")
            .replacingOccurrences(of: "{", with: "\\{")
            .replacingOccurrences(of: "}", with: "\\}")
    }

    private static func clamp(_ value: Double) -> Double {
        min(1, max(0, value))
    }
}
