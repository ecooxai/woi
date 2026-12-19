#!/usr/bin/env bash
# Wake-audio check for GPT-Live: the session sleeps after a short idle time,
# speech wakes it, and the words said while it was connecting must reach the
# model. Runs on a nested X display (Xvfb) with a private PipeWire, so neither
# the desktop nor the real microphone and speakers are touched.
#
# usage: QA_BIN=<bundle/woi> qa/live_wake_replay.sh [runs]
# Each run prints what GPT-Live heard, against the sentence that was played, and
# how long the reply took after the end of that sentence and of a second one
# said in the same session.
# WAKE_NOISE=0.015 adds steady room noise of that level (rms, 1 = full scale).
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
RUNS=${1:-2}
: "${QA_BIN:?set QA_BIN to the woi binary of a release bundle}"
export QA_BIN QA_DISPLAY=${QA_DISPLAY:-:96}
export QA_OUT=${QA_OUT:-${TMPDIR:-/tmp}/woi-wake-replay}
export QA_SANDBOX=$QA_OUT/home
export QA_PW_BASE=$QA_OUT-pw
WAV=${WAKE_WAV:-$REPO/research/fixtures/01_hello.wav}
WORDS=${WAKE_WORDS:-hello how are you}
NEXT=${WAKE_NEXT:-$REPO/qa/fixtures/12_mars_facts.wav}
rm -rf "$QA_OUT"; mkdir -p "$QA_OUT"
Xvfb "$QA_DISPLAY" -screen 0 1280x800x24 >"$QA_OUT/xvfb.log" 2>&1 &
XVFB=$!
cleanup() {
  qa_stop_app 2>/dev/null
  qa_kill_all 2>/dev/null
  "$REPO/qa/private_pw.sh" stop >/dev/null 2>&1
  kill "$XVFB" 2>/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
sleep 1
"$REPO/qa/private_pw.sh" start >"$QA_OUT/pw.log" 2>&1 || { cat "$QA_OUT/pw.log"; exit 1; }
eval "$("$REPO/qa/private_pw.sh" env)"
. "$REPO/qa/lib/common.sh"
pactl load-module module-null-sink sink_name=qa_wake_speaker channels=1 rate=48000 >/dev/null || exit 1
pactl load-module module-null-sink sink_name=qa_wake_room channels=1 rate=48000 >/dev/null || exit 1
pactl load-module module-remap-source master=qa_wake_room.monitor source_name=qa_wake_mic >/dev/null || exit 1
pactl set-default-sink qa_wake_speaker
pactl set-default-source qa_wake_mic

if [ -n "${WAKE_NOISE:-}" ]; then
  # Pink noise of amplitude 1 has an rms of about 0.2 here; scaled by measurement.
  ffmpeg -loglevel error -y -f lavfi -i "anoisesrc=color=pink:amplitude=1:duration=300:sample_rate=48000:seed=7" "$QA_OUT/n1.wav"
  db=$(ffmpeg -hide_banner -i "$QA_OUT/n1.wav" -af volumedetect -f null - 2>&1 | awk '/mean_volume/ {print $(NF-1)}')
  gain=$(python3 -I -c "import math,sys; print(20*math.log10($WAKE_NOISE)-($db))")
  ffmpeg -loglevel error -y -i "$QA_OUT/n1.wav" -af "volume=${gain}dB" "$QA_OUT/noise.wav"
  pw-play --target qa_wake_room "$QA_OUT/noise.wav" &
  qa_track_pid $!
fi

qa_make_sandbox || exit 1
qa_launch_app wake "{\"backendMode\":\"gptLive\",\"voiceModel\":\"gpt-live-1.2\",\"idleStandbySeconds\":${STANDBY:-15}}" \
  WOI_AUDIO_SINK=qa_wake_speaker WOI_AUDIO_SOURCE=qa_wake_mic WOI_MIC_MODE=handsFree || exit 1
( while kill -0 "$APP_PID" 2>/dev/null; do
    echo "$(date +%s.%N) $(awk '{print $14 + $15}' "/proc/$APP_PID/stat") $(awk '/VmRSS/ {print $2}' "/proc/$APP_PID/status")"
    sleep 1
  done >>"$QA_OUT/cpu.txt" 2>/dev/null ) &
qa_track_pid $!

# Waits for an assistant turn logged after line $1; prints its delay after $2.
reply() {
  local t=0 at
  until at=$(tail -n +"$1" "$APP_LOG" | sed -n 's/^gpt-live turn open.* t=//p' | awk -v e="$2" '$1 > e {print; exit}') && [ -n "$at" ]; do
    sleep 0.2; t=$((t + 1)); [ $t -gt 100 ] && { echo "  $3: none within 20 s"; return; }
  done
  echo "  $3: $((at - $2)) ms after the end of the speech"
}
count() { grep -c "$1" "$APP_LOG"; }
fail=0
for run in $(seq "$RUNS"); do
  t=0
  until [ "$(count 'voice: standby after')" -ge "$run" ]; do
    sleep 0.5; t=$((t + 1))
    [ $t -gt 180 ] && { echo "run $run: never went to standby"; exit 1; }
  done
  sleep 3
  from=$(($(wc -l <"$APP_LOG") + 1))
  echo "run $run: playing $(basename "$WAV") at $(date +%s%3N)"
  pw-play --target qa_wake_room "$WAV"
  ended=$(date +%s%3N)
  t=0
  until tail -n +"$from" "$APP_LOG" | grep -q 'gpt-live user:'; do
    sleep 0.5; t=$((t + 1)); [ $t -gt 50 ] && break
  done
  reply "$from" "$ended" "first reply"
  sleep 2
  tail -n +"$from" "$APP_LOG" | grep -E 'waking|gpt-live connected|live replay|gpt-live (user|assistant):' | sed -E 's/call=[^ ]+ /  /; s/^/  /'
  heard=$(tail -n +"$from" "$APP_LOG" | sed -n 's/^.*gpt-live user: //p' | tr '\n' ' ')
  python3 -I - "$heard" "$WORDS" <<'EOF' || fail=1
import difflib, re, sys
n = lambda t: re.sub(r"[^a-z0-9]+", " ", t.lower().replace("'", "").replace("3", "three")).split()
h, w = n(sys.argv[1]), n(sys.argv[2])
hit = sum(b.size for b in difflib.SequenceMatcher(None, h, w).get_matching_blocks())
start = w[:3] == h[:3]
print(f"  heard {hit}/{len(w)} words, start of the sentence {'kept' if start else 'LOST'}")
sys.exit(0 if start and hit >= len(w) - 1 else 1)
EOF
  sleep 4
  from=$(($(wc -l <"$APP_LOG") + 1))
  pw-play --target qa_wake_room "$NEXT"
  reply "$from" "$(date +%s%3N)" "second reply"
  sleep 1
  tail -n +"$from" "$APP_LOG" | sed -n 's/^gpt-live user:/  second: &/p'
done
awk 'NR>1 && $1>p {c=($2-u)/($1-p); s+=c; n++; if(c>m)m=c; if($3>r)r=$3} {p=$1;u=$2} END {if(n)printf "CPU average %.0f %%, peak %.0f %%; RAM peak %.0f MB\n", s/n, m, r/1024}' "$QA_OUT/cpu.txt"
exit $fail
