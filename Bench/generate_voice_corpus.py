#!/usr/bin/env python3
"""
Generate a 16 kHz mono WAV voice benchmark corpus via fal.ai (ElevenLabs multilingual-v2).
Reads FAL_KEY from the environment (never logs or prints it).

Usage:
  FAL_KEY=... python3 Bench/generate_voice_corpus.py --out Bench/voice_corpus --limit 24
"""

import argparse
import concurrent.futures
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ENDPOINT = "https://fal.run/fal-ai/elevenlabs/tts/multilingual-v2"

# Diverse built-in voice IDs (EN, FR-accented/multilingual, natural conversational)
VOICES = ["Charlie", "Rachel", "Aria", "George"]

UTTERANCES = [
    ("next_tab", "Next tab."),
    ("prev_tab", "Previous tab."),
    ("reload_polite", "Hey Glide, could you please reload?"),
    ("show_numbers", "Hey Glide, show numbers."),
    ("hide_numbers", "Okay Glide, hide numbers."),
    ("scroll_down", "Scroll down."),
    ("scroll_up", "Scroll up."),
    ("scroll_fr", "Fais défiler vers le bas."),
    ("start", "Start."),
    ("lap", "Lap."),
    ("stop", "Stop."),
    ("bold", "Make it bold."),
    ("undo", "Undo."),
    ("allow_once", "Allow once."),
    ("deny", "Deny."),
    ("click_send", "Please click the Send button."),
    ("where_send", "Where is the Send button?"),
    ("confetti", "Hey Glide, confetti."),
    ("tile_left", "Put Safari on the left half."),
    ("chain_bold", "Select all, then bold."),
    ("filler_scroll", "Um, scroll down a bit."),
    ("fast_back", "Please go back."),
    ("escalate_fal", "Hey Glide, check the latest fal render and push the 4K preview to launches."),
    ("escalate_mail", "Summarize the unread emails from today."),
]


def synthesize_one(api_key: str, slug: str, text: str, voice: str, out_dir: Path) -> dict:
    wav_path = out_dir / f"{slug}_{voice.lower()}.wav"
    if wav_path.exists() and wav_path.stat().st_size > 1000:
        return {"id": slug, "voice": voice, "text": text, "wav": wav_path.name, "cached": True}

    payload = json.dumps({
        "text": text,
        "voice": voice,
        "stability": 0.45,
        "similarity_boost": 0.75,
        "speed": 1.0,
    }).encode("utf-8")

    last_err = None
    for attempt in range(4):
        req = urllib.request.Request(
            ENDPOINT,
            data=payload,
            headers={
                "Authorization": f"Key {api_key}",
                "Content-Type": "application/json",
            },
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                body = json.loads(resp.read().decode("utf-8"))
            audio_url = body["audio"]["url"]
            tmp_mp3 = out_dir / f".{slug}_{voice.lower()}.mp3"
            urllib.request.urlretrieve(audio_url, tmp_mp3)
            subprocess.run(
                ["ffmpeg", "-y", "-loglevel", "error", "-i", str(tmp_mp3), "-ac", "1", "-ar", "16000", "-sample_fmt", "s16", str(wav_path)],
                check=True,
            )
            tmp_mp3.unlink(missing_ok=True)
            return {"id": slug, "voice": voice, "text": text, "wav": wav_path.name, "cached": False}
        except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError, OSError, KeyError, subprocess.CalledProcessError) as e:
            last_err = str(e)
            time.sleep(1.5 * (attempt + 1))

    raise RuntimeError(f"Failed {slug}/{voice}: {last_err}")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="Bench/voice_corpus")
    ap.add_argument("--voices", nargs="+", default=["Charlie", "Aria"])
    ap.add_argument("--limit", type=int, default=0, help="0 = all pairs")
    ap.add_argument("--workers", type=int, default=2, help="Keep <= 4 to stay under fal concurrency limits")
    args = ap.parse_args()

    api_key = os.environ.get("FAL_KEY", "").strip()
    if not api_key:
        print("Error: set FAL_KEY in the environment.", file=sys.stderr)
        return 1

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)

    jobs = [(slug, text, v) for slug, text in UTTERANCES for v in args.voices]
    if args.limit > 0:
        jobs = jobs[: args.limit]

    manifest = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, min(4, args.workers))) as pool:
        futs = [pool.submit(synthesize_one, api_key, s, t, v, out_dir) for s, t, v in jobs]
        for f in concurrent.futures.as_completed(futs):
            rec = f.result()
            manifest.append(rec)
            tag = "cached" if rec["cached"] else "gen"
            print(f"[{tag}] {rec['wav']}")

    manifest.sort(key=lambda r: r["wav"])
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {len(manifest)} entries to {out_dir / 'manifest.json'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
