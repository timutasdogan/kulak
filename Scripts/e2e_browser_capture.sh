#!/bin/bash
# End-to-end proof that the production path works:
#   Chrome plays a known audio file -> Core Audio process tap captures it ->
#   whisper transcribes it -> we compare against ground truth.
#
# This is the only test that exercises the real chain. Everything else stubs
# something. It restores the system volume and closes the tab it opened.
set -uo pipefail

ROOT="$HOME/Developer/Kulak"
CLI="$ROOT/.build/debug/kulak"
FIX="$ROOT/Tests/KulakCoreTests/Fixtures"
CLIP="${1:-fleurs_tr_00}"
OUT="$ROOT/build/e2e"
mkdir -p "$OUT"

AUDIO="$FIX/audio/$CLIP.wav"
[ -f "$AUDIO" ] || { echo "no such fixture: $AUDIO"; exit 1; }

DURATION=$(python3 -c "import wave;w=wave.open('$AUDIO');print(round(w.getnframes()/w.getframerate(),1))")
REFERENCE=$(python3 -c "
import json
d=json.load(open('$FIX/manifest.json'))
print([c['reference'] for c in d['clips'] if c['name']=='$CLIP'][0])")

echo "clip      $CLIP  (${DURATION}s)"
echo "reference $REFERENCE"
echo

# Remember the volume so we can put it back exactly as we found it.
ORIGINAL_VOLUME=$(osascript -e 'output volume of (get volume settings)')
ORIGINAL_MUTED=$(osascript -e 'output muted of (get volume settings)')
restore() {
  osascript -e "set volume output volume $ORIGINAL_VOLUME" 2>/dev/null
  [ "$ORIGINAL_MUTED" = "true" ] && osascript -e "set volume with output muted" 2>/dev/null
  osascript -e 'tell application "Google Chrome"
      repeat with w in windows
        repeat with t in tabs of w
          if URL of t contains "kulak_e2e" then close t
        end repeat
      end repeat
    end tell' 2>/dev/null
}
trap restore EXIT

# The tap sits before the hardware, so muting the speakers does not mute the tap.
# That keeps this test silent instead of blasting Turkish news audio at the user.
osascript -e "set volume with output muted" 2>/dev/null
echo "system output muted (the tap reads the process stream, not the speakers)"

# A tiny page that autoplays the clip. Chrome allows autoplay for file:// with muted
# attribute off only after interaction, so we drive play() and loop it.
PAGE="$OUT/kulak_e2e.html"
cat > "$PAGE" <<HTML
<!doctype html><meta charset="utf-8"><title>kulak_e2e</title>
<body style="background:#111;color:#eee;font:14px -apple-system">
<h3>Kulak capture test</h3>
<audio id="a" src="file://$AUDIO" loop></audio>
<script>
  const a = document.getElementById('a');
  a.volume = 1.0;
  const go = () => a.play().catch(e => document.title = 'kulak_e2e blocked: ' + e.name);
  go(); setInterval(go, 500);
</script>
</body>
HTML

open -a "Google Chrome" "file://$PAGE"
echo "opened Chrome, waiting for playback to start..."
sleep 4

CAPTURE_SECONDS=$(python3 -c "print(max(12, ${DURATION}+4))")
echo "capturing ${CAPTURE_SECONDS}s from Chrome..."
"$CLI" captest --seconds "$CAPTURE_SECONDS" --write "$OUT/captured.wav" 2>&1 \
  | grep -v "^ggml_\|^whisper_" | grep -E "tapping|actually|calibration|ratio|rms|peak|dropped|MEASURED|wrote"

restore
trap - EXIT

echo
if [ ! -f "$OUT/captured.wav" ]; then echo "FAIL: nothing captured"; exit 1; fi

RMS=$(python3 - <<PY
import wave, struct, math
w = wave.open("$OUT/captured.wav")
d = w.readframes(w.getnframes())
n = len(d)//2
if n == 0: print(0.0); raise SystemExit
vals = struct.unpack("<%dh" % n, d)
print(math.sqrt(sum(v*v for v in vals)/n)/32768)
PY
)
echo "captured rms: $RMS"

echo
echo "transcribing what we captured off the wire..."
HYP=$("$CLI" transcribe "$OUT/captured.wav" --format txt 2>/dev/null | tail -n +3 | sed 's/^\[[^]]*\] [^:]*: //' | tr '\n' ' ')
echo "hypothesis: $HYP"
echo

python3 - <<PY
import re, sys
def norm(s):
    s = s.lower()
    s = re.sub(r"[^\w\s']", " ", s, flags=re.UNICODE)
    return s.split()
ref = norm("""$REFERENCE""")
hyp = norm("""$HYP""")
if not hyp:
    print("FAIL: empty transcription"); sys.exit(1)
# Levenshtein over words
d = [[0]*(len(hyp)+1) for _ in range(len(ref)+1)]
for i in range(len(ref)+1): d[i][0] = i
for j in range(len(hyp)+1): d[0][j] = j
for i in range(1, len(ref)+1):
    for j in range(1, len(hyp)+1):
        d[i][j] = min(d[i-1][j]+1, d[i][j-1]+1, d[i-1][j-1] + (ref[i-1] != hyp[j-1]))
# The capture loops the clip, so the hypothesis may contain several repeats.
# Score the best matching window of the hypothesis instead of the whole thing.
best = 1.0
for start in range(0, max(1, len(hyp) - len(ref) + 1)):
    window = hyp[start:start+len(ref)]
    dd = [[0]*(len(window)+1) for _ in range(len(ref)+1)]
    for i in range(len(ref)+1): dd[i][0] = i
    for j in range(len(window)+1): dd[0][j] = j
    for i in range(1, len(ref)+1):
        for j in range(1, len(window)+1):
            dd[i][j] = min(dd[i-1][j]+1, dd[i][j-1]+1, dd[i-1][j-1] + (ref[i-1] != window[j-1]))
    best = min(best, dd[len(ref)][len(window)]/max(1,len(ref)))
print(f"best-window WER: {best*100:.1f}%  ({len(ref)} reference words, {len(hyp)} hypothesis words)")
print("PASS" if best < 0.30 else "FAIL: WER above 30%, capture chain is degrading the audio")
sys.exit(0 if best < 0.30 else 1)
PY
