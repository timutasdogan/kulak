#!/usr/bin/env python3
"""
Build the Kulak test corpus.

Three kinds of fixture, because they answer different questions:

  1. FLEURS clips (real human speech, ground-truth transcripts, CC-BY-4.0)
     -> honest word error rate for Turkish, German and English.
  2. A synthetic multilingual "meeting" built by concatenating those clips with
     silence between them -> tests VAD segmentation, timestamps and code switching.
  3. Pure silence and pure noise -> tests that the hallucination filter holds.

FLEURS is read speech, not conversational, so the WER it produces is a floor,
not a promise about a noisy call. That caveat is reported alongside the numbers.
"""
import json
import os
import subprocess
import sys
import urllib.parse
import urllib.request
import wave
import struct
import random

ROOT = os.path.expanduser("~/Developer/Kulak")
FIX = os.path.join(ROOT, "Tests/KulakCoreTests/Fixtures")
AUDIO = os.path.join(FIX, "audio")
os.makedirs(AUDIO, exist_ok=True)

LANGS = {"tr": "tr_tr", "de": "de_de", "en": "en_us"}
CLIPS_PER_LANG = int(os.environ.get("KULAK_CLIPS", "12"))
SERVER = "https://datasets-server.huggingface.co/rows"


def fetch_rows(config, offset, length):
    q = urllib.parse.urlencode({
        "dataset": "google/fleurs",
        "config": config,
        "split": "validation",
        "offset": offset,
        "length": length,
    })
    with urllib.request.urlopen(f"{SERVER}?{q}", timeout=90) as r:
        return json.load(r)


def download(url, dest):
    req = urllib.request.Request(url, headers={"User-Agent": "kulak-fixtures/1.0"})
    with urllib.request.urlopen(req, timeout=120) as r, open(dest, "wb") as f:
        f.write(r.read())


def to_wav16k(src, dst):
    subprocess.run(
        ["ffmpeg", "-y", "-loglevel", "error", "-i", src,
         "-ac", "1", "-ar", "16000", "-acodec", "pcm_s16le", dst],
        check=True)


def read_wav(path):
    with wave.open(path, "rb") as w:
        assert w.getnchannels() == 1 and w.getsampwidth() == 2, path
        return w.readframes(w.getnframes()), w.getframerate()


def write_wav(path, frames, rate=16000):
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(frames)


def silence(seconds, rate=16000):
    return b"\x00\x00" * int(seconds * rate)


def main():
    manifest = {"clips": [], "meeting": None, "notes": {}}

    # ---- 1. FLEURS clips -------------------------------------------------
    for code, config in LANGS.items():
        print(f"== {code} ({config})")
        rows = fetch_rows(config, 0, CLIPS_PER_LANG)["rows"]
        for i, r in enumerate(rows):
            row = r["row"]
            src = row["audio"][0]["src"]
            raw = row["raw_transcription"].strip()
            name = f"fleurs_{code}_{i:02d}"
            tmp = os.path.join(AUDIO, name + ".src.wav")
            dst = os.path.join(AUDIO, name + ".wav")
            try:
                download(src, tmp)
                to_wav16k(tmp, dst)
                os.remove(tmp)
            except Exception as e:
                print(f"   !! {name}: {e}")
                continue
            dur = os.path.getsize(dst) / 32000.0
            manifest["clips"].append({
                "name": name, "lang": code, "file": f"audio/{name}.wav",
                "reference": raw, "duration": round(dur, 2),
                "source": "google/fleurs validation (CC-BY-4.0)",
            })
            print(f"   {name}  {dur:5.1f}s  {raw[:60]}")

    # ---- 2. Synthetic multilingual meeting -------------------------------
    # Interleave languages so the model has to re-detect mid-recording, and put
    # real gaps between turns so VAD has something to segment on.
    random.seed(7)
    chosen = []
    for code in LANGS:
        pool = [c for c in manifest["clips"] if c["lang"] == code][:4]
        chosen.extend(pool)
    # tr, de, en, tr, de, en ... rather than three blocks
    by_lang = {c: [x for x in chosen if x["lang"] == c] for c in LANGS}
    order = []
    for i in range(4):
        for c in ("tr", "de", "en"):
            if i < len(by_lang[c]):
                order.append(by_lang[c][i])

    frames = silence(0.8)
    timeline = []
    cursor = 0.8
    for clip in order:
        data, rate = read_wav(os.path.join(FIX, clip["file"]))
        dur = len(data) / 2 / rate
        timeline.append({
            "start": round(cursor, 2), "end": round(cursor + dur, 2),
            "lang": clip["lang"], "reference": clip["reference"], "clip": clip["name"],
        })
        frames += data + silence(1.1)
        cursor += dur + 1.1
    write_wav(os.path.join(AUDIO, "meeting_multilingual.wav"), frames)
    manifest["meeting"] = {
        "file": "audio/meeting_multilingual.wav",
        "duration": round(cursor, 2),
        "turns": timeline,
    }
    print(f"\n== meeting_multilingual.wav  {cursor:.1f}s  {len(timeline)} turns")

    # ---- 3. Negative fixtures -------------------------------------------
    write_wav(os.path.join(AUDIO, "silence_20s.wav"), silence(20))
    random.seed(11)
    noise = b"".join(struct.pack("<h", random.randint(-350, 350)) for _ in range(16000 * 15))
    write_wav(os.path.join(AUDIO, "roomtone_15s.wav"), noise)
    print("== silence_20s.wav, roomtone_15s.wav")

    manifest["notes"] = {
        "fleurs": "Read speech from google/fleurs validation split, CC-BY-4.0. "
                  "Cleaner than a real video call, so WER here is a floor, not a promise.",
        "meeting": "Concatenation of FLEURS clips with 1.1s gaps. Tests segmentation, "
                   "timestamp drift and language switching, not acoustic realism.",
        "negatives": "silence_20s and roomtone_15s must produce ZERO segments. "
                     "Whisper is known to emit subtitle boilerplate on silence.",
    }

    with open(os.path.join(FIX, "manifest.json"), "w") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)
    print(f"\nwrote {len(manifest['clips'])} clips -> {FIX}/manifest.json")


if __name__ == "__main__":
    sys.exit(main())
