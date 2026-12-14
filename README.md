# Kulak

A macOS menu bar app that listens to your Google Meets and writes the transcript.
Turkish, English and German. Everything runs on your Mac; no audio and no text ever
leaves it.

Only open-source models: OpenAI Whisper via [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (MIT)
and Silero VAD (MIT).

---

## What it does

Kulak captures **two separate audio streams**:

- your **microphone**, which is you, with certainty
- the **audio your browser is playing**, which is everyone else

They are recorded independently, so "who said what" is already answered for half the
transcript without any guesswork. Speaker separation only ever has to guess about the
far end.

Capture uses Core Audio **process taps**. No virtual audio device is installed, nothing
is rerouted, and you keep hearing the call normally.

While the meeting runs you get a live draft. When you stop, the whole recording is
transcribed again properly, with voice activity detection and beam search, and that
second pass is what gets saved. It is meaningfully more accurate than anything produced
under a live clock.

Output: Markdown, SubRip `.srt`, and JSON, in `~/Documents/Kulak`.

---

## Measured quality

On the [FLEURS](https://huggingface.co/datasets/google/fleurs) test corpus (36 clips of
real human speech, CC-BY-4.0), model `large-v3-q5_0`, language auto-detected:

| Language | Word error rate | Character error rate |
|---|---|---|
| Turkish | 12.0% | 2.8% |
| German | 1.7% | 1.0% |
| English | 4.6% | 1.6% |
| **All** | **5.9%** | **1.8%** |

Language auto-detection: **36/36**. Speed: roughly **2.6x realtime** on an M4 Pro.

Full-precision `large-v3` scores **identically** (5.9% / 1.8%) for three times the disk
and slightly less speed, so it is not shipped by default. `large-v3-turbo` is 1.7x faster
and a third the size but measurably worse away from English (German 2.9% against 1.7%),
which is consistent with it having been distilled down to four decoder layers.

**Read Turkish as the character error rate, not the word error rate.** Turkish is
agglutinative: one wrong suffix ruins a whole word, so WER punishes it far harder than
it punishes English for the same amount of real error. Much of the remaining Turkish WER
is number formatting (`7000` vs `7.000`) rather than misheard speech.

**These numbers are a floor, not a promise.** FLEURS is read speech recorded in clean
conditions. A real video call brings compression, crosstalk, room noise and people
talking over each other, and will score worse.

End-to-end through the real capture path (Chrome playing audio → process tap → Whisper):
**0.0% WER** on a Turkish clip. That is one clip in ideal conditions, not a general claim.

---

## Setup

```bash
git clone https://github.com/timutasdogan/kulak.git && cd kulak
./Scripts/bootstrap_whisper.sh     # build whisper.cpp with Metal
./Scripts/fetch_models.sh          # download models (~1.65 GB shipped set)
./Scripts/make_app.sh release      # build and sign Kulak.app
open build/Kulak.app
```

### Permissions

Each one degrades gracefully; none of them is all-or-nothing.

| Permission | Needed for | Without it |
|---|---|---|
| Screen & System Audio Recording | the other participants | no remote audio, your mic still records |
| Microphone | your own voice | no local audio, remote still records |
| Automation → Chrome | naming the file after the meeting | transcripts are called "Meeting" |

macOS attaches these to the app's signing identity. `make_app.sh` uses your Apple
Development certificate if you have one, so grants survive rebuilds. With ad-hoc signing
macOS re-asks after every build.

---

## Command line

The CLI is a real tool, not a test harness, though it is also how the test suite drives
the pipeline.

```bash
kulak doctor                          # permissions, models, live capture check
kulak record --seconds 3600           # record and transcribe a meeting
kulak transcribe meeting.wav --lang tr --diarize
kulak bench --models large-v3-q5_0    # word error rate on the test corpus
kulak captest --seconds 5             # what is the tap actually receiving
kulak vadtest audio.wav               # where the speech regions are
kulak diartest a.wav b.wav            # voice-fingerprint distance between speakers
```

---

## Design decisions worth knowing

**The sample rate is measured, not asked for.** `kAudioTapPropertyFormat` and the
aggregate device's stream format both report 48 kHz on this machine while the IO proc
actually delivers 96 kHz. Believing them halves every timestamp and feeds Whisper
double-speed audio, which degrades accuracy silently rather than loudly. So the recorder
runs its IO proc for ~450 ms first, divides the bytes that arrived by the elapsed time,
and snaps to the nearest standard rate.

**Cross-call context is off.** whisper.cpp defaults to seeding the decoder with the
previous call's transcript. Across independent audio that is catastrophic: in testing,
four unrelated English clips came back as a verbatim copy of an earlier clip and one was
transcribed into German. Total error rate went from 47.3% to 5.9% when this was turned off.

**Language is decided per speech region, not per file.** `whisper_full` commits to one
language for a whole call. On a trilingual recording that dropped 60% of the content and
reported only Turkish. Kulak now segments on silence, detects the language of each
region, merges neighbouring regions that agree, and decodes each group with its language
pinned. Same fixture: 59.6s and one language → 104.6s and all three.

**Quiet speakers are rescued.** Silero VAD thresholds on absolute level, so a
participant much quieter than the rest is inaudible to it at any threshold. Long gaps
are re-examined with block-wise automatic gain, and quiet audio is normalised before
decoding. The gained copy is only used to decide *where* to look; Whisper always sees the
original audio.

**It refuses to record rather than record everything.** An empty process list means a
global tap that captures every app on the machine. Verified in testing: a global tap
picked up speech from unrelated applications. If no browser is running, Kulak stops with
an error instead of falling back to that.

**Whisper invents text during silence.** Trained on scraped subtitles, it reliably emits
"Altyazı M.K." for Turkish silence and ZDF or Amara subtitle credits for German. VAD is
the main defence; on top of that there is a blocklist (matched with punctuation and
Turkish dotless-ı folding), repetition-loop detection, and a speaking-rate sanity check.
Keeping VAD on costs 0.9 points of word error rate and is worth it: with it off, silence
produced "Thank you." and room tone produced a Swedish subtitle credit.

---

## Verify before relying on it

- **An early version kept recording after Stop (2026-09-03).** Bluetooth headphones
  changed profile, the microphone died and the tap ran at twice real time. A rate
  watchdog, a microphone restart policy and session guards now cover this, with tests.
- **Speaker labels on the far end are best-effort and the weakest part of this.** They
  come from MFCC voice fingerprints clustered by an elbow cut, not a neural speaker
  model. Measured on the fixtures, the same speaker's utterances sit 0.007-0.036 apart
  and different speakers sit 0.040-0.097 apart: real separation, thin margin. Reliable
  for two clearly different voices, unreliable for five similar ones on a noisy line.
  Treat the labels as a convenience, never as evidence of who said something.
- **Machine transcription of names, numbers, dates and any quote should be checked
  against the audio** before you act on it or forward it. The audio is kept by default
  for exactly this reason.
- **Recording other people has legal and ethical weight** that varies by country and by
  context. Germany in particular treats the confidentiality of the spoken word seriously.
  Kulak does not notify the other participants; that is on you.
- The quality table above is one corpus, one machine, one run. Re-run `kulak bench`
  yourself rather than trusting the numbers in this file.

---

## Layout

```
Sources/
  CWhisper/        module map over vendored whisper.h
  KulakCore/
    Audio/         process tap, microphone, ring buffer, WAV, streaming writer
    ASR/           whisper engine, VAD segmenter, chunker, model catalog,
                   hallucination filter
    Diarization/   MFCC + agglomerative clustering
    Transcript/    model + markdown/srt/vtt/txt/json exporters
    Meeting/       Meet detection, recording session
    Evaluation/    word and character error rate
  kulak/           CLI + benchmark
  KulakApp/        menu bar app
Tests/             59 tests + FLEURS fixture corpus
Scripts/           bootstrap, model fetch, fixture build, app bundle, browser e2e
```

Licences: Whisper models MIT (OpenAI, converted by ggml-org), Silero VAD MIT,
whisper.cpp MIT, FLEURS test audio CC-BY-4.0 (Google).

Kulak itself: MIT, see `LICENSE`.
