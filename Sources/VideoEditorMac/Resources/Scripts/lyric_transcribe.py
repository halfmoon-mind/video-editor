#!/usr/bin/env python3
import argparse
import json
import sys


def as_float(value, default=0.0):
    try:
        return float(value)
    except (TypeError, ValueError):
        return default


def transcribe_with_mlx(args):
    import mlx_whisper

    return mlx_whisper.transcribe(
        args.audio,
        path_or_hf_repo=args.model,
        language=args.language,
        task="transcribe",
        word_timestamps=True,
        verbose=False,
    )


def transcribe_with_openai_whisper(args, mlx_error):
    print(f"MLX Whisper unavailable, falling back to OpenAI Whisper: {mlx_error}", file=sys.stderr)
    import whisper

    model = whisper.load_model(args.fallback_model, download_root=args.cache_dir)
    return model.transcribe(
        args.audio,
        language=args.language,
        task="transcribe",
        word_timestamps=True,
        verbose=False,
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--audio", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--model", default="mlx-community/whisper-large-v3-mlx")
    parser.add_argument("--fallback-model", default="large-v3")
    parser.add_argument("--cache-dir", default=None)
    parser.add_argument("--language", default="ko")
    args = parser.parse_args()

    try:
        result = transcribe_with_mlx(args)
    except Exception as mlx_error:
        result = transcribe_with_openai_whisper(args, mlx_error)

    words = []
    segments = []
    for segment in result.get("segments", []):
        segment_start = as_float(segment.get("start"))
        segment_end = as_float(segment.get("end"), segment_start)
        segment_text = (segment.get("text") or "").strip()
        segments.append(
            {
                "text": segment_text,
                "start": segment_start,
                "end": segment_end,
            }
        )

        segment_words = segment.get("words") or []
        for word in segment_words:
            text = (word.get("word") or word.get("text") or "").strip()
            start = as_float(word.get("start"), segment_start)
            end = as_float(word.get("end"), start)
            if text:
                words.append(
                    {
                        "text": text,
                        "start": start,
                        "end": max(start + 0.08, end),
                    }
                )

        if not segment_words and segment_text:
            words.append(
                {
                    "text": segment_text,
                    "start": segment_start,
                    "end": max(segment_start + 0.08, segment_end),
                }
            )

    payload = {
        "text": result.get("text") or "",
        "segments": segments,
        "words": words,
    }
    with open(args.output, "w", encoding="utf-8") as output_file:
        json.dump(payload, output_file, ensure_ascii=False, indent=2)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(f"lyric_transcribe.py failed: {error}", file=sys.stderr)
        raise
