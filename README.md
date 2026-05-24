# Video Editor Mac

Native macOS MVP for loading a source video, generating or importing subtitles, styling captions with Ownglyph GeungJeong, and rendering with FFmpeg.

## Requirements

- macOS 14+
- Swift 6+
- `ffmpeg` and `ffprobe`
- `codex` CLI for the caption job workflow

## Run

```sh
swift run VideoEditorMac
```

Or launch the packaged app:

```sh
open dist/VideoEditor.app
```

## Caption workflow

The app creates a temporary low-size `caption-reference.mp4` at up to 854 x 480 / 10 fps with compressed AAC audio. Codex receives this lightweight MP4 instead of the original 4K/1080p file.

It then creates a temporary Codex job folder and runs:

```sh
codex exec --skip-git-repo-check --ask-for-approval never ...
```

Codex is asked to create `captions.srt` in the job folder from `caption-reference.mp4`. If a local transcription tool such as Whisper is available to the CLI session, Codex can use it. The app then parses that SRT into editable subtitle cues.

Manual SRT import and export are also supported.

## Caption placement

Drag the caption preview directly on top of the video preview to set subtitle position. The same normalized x/y position is used for the final ASS subtitle render.

## Lyrics

Use the Music section to enter a song title, artist, and the full lyrics text. The app does not fetch lyrics automatically.

`Sync Lyrics` uses a local high-accuracy pipeline by default:

1. `ffmpeg` extracts full-quality audio from the selected video.
2. Demucs separates the vocal stem from the music.
3. MLX Whisper large-v3 generates word-level timestamps from the vocal stem.
4. The app aligns the pasted lyrics to those timestamps, keeps only the audible matched lyric window, and creates editable SRT cues.

The app installs these Python tools into `~/Library/Application Support/VideoEditor/LyricSyncTools`, so the packaged app can be moved to another folder without losing the local lyric sync environment. If MLX/Metal is unavailable, the transcriber falls back to local OpenAI Whisper large-v3 in the same environment. A Codex CLI lyric job remains available as a fallback when compatible transcription tools are already present in `PATH`.

## Rendering

Rendering uses FFmpeg with ASS subtitles. The default output preserves source resolution and frame rate. Pick a preset or custom width, height, and FPS to transcode. The bundled font is:

- Ownglyph GeungJeong
- Source: <https://noonnu.cc/font_page/1815>
- Official TTF URL is embedded from the Ownglyph font page metadata.
