#!/usr/bin/env bash
# Reply and action speed of a GPT-Live session that is already connected.
# Plays a spoken click request and a spoken question in turn into a private
# microphone (Xvfb and private PipeWire: the desktop is not touched) and prints
# the time from the end of the speech to each step.
#
# usage: QA_BIN=<bundle/woi> qa/live_command_latency.sh [rounds] [ENV=value ...]
# USE_KEY=1   copy the saved API key into the sandbox settings (deleted at the
#             end), so that the session uses it and gets the screen as video
# BACKEND=apiKeyLive  use the key as the only login (with USE_KEY=1)
# DELEGATE=, EFFORT=  text model and its reasoning level (gpt-6-luna, medium)
# BACKEND=direct|apiKey  a gpt-realtime session: waits WAIT s (20) per request and
#             only prints the clicks and the requests saved in the messages
# CONTROL=textModel|both|liveOnly  who clicks and types with live video (both)
# TEXT_MODEL=false  run with the text model turned off: clicks are then declined
# THRESHOLD=  context size in tokens at which a compaction starts (10000)
# KBPS=1000   the most the screen video may use
# CARD=1      show a card with a changing number; prints what was shown/clicked
# CARD_TEXT=20  height of the card's labels in pixels
# QA_SEED=file.json  start in this made-up conversation (qa/seed_conversation.py)
# CLICK_WAV="a.wav b.wav"  the spoken commands, ASK_WAV= the question
# Variants can run side by side with their own QA_DISPLAY and QA_OUT.
set -u
umask 077
REPO=$(cd "$(dirname "$0")/.." && pwd)
ROUNDS=${1:-3}; shift || true
: "${QA_BIN:?set QA_BIN to the woi binary of a release bundle}"
export QA_BIN QA_DISPLAY=${QA_DISPLAY:-:97}
export QA_OUT=${QA_OUT:-${TMPDIR:-/tmp}/woi-latency}
export QA_SANDBOX=$QA_OUT/home QA_PW_BASE=$QA_OUT-pw
CLICK=${CLICK_WAV:-$REPO/research/fixtures/02_click_center.wav}
ASK=${ASK_WAV:-$REPO/research/fixtures/01_hello.wav}
rm -rf "$QA_OUT"; mkdir -p "$QA_OUT"
Xvfb "$QA_DISPLAY" -screen 0 1280x800x24 >"$QA_OUT/xvfb.log" 2>&1 &
XVFB=$!
cleanup() {
  qa_stop_app 2>/dev/null
  rm -f "$QA_OUT/data-latency/woi/settings.json" # may hold the key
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
pactl load-module module-null-sink sink_name=qa_speaker channels=1 rate=48000 >/dev/null || exit 1
pactl load-module module-null-sink sink_name=qa_room channels=1 rate=48000 >/dev/null || exit 1
pactl load-module module-remap-source master=qa_room.monitor source_name=qa_mic >/dev/null || exit 1
pactl set-default-sink qa_speaker
pactl set-default-source qa_mic
qa_make_sandbox || exit 1
KEY=
[ -n "${USE_KEY:-}" ] && KEY=$(python3 -I -c 'import json, os; print(json.load(open(os.path.expanduser("~/.local/share/woi/settings.json")))["apiKey"].strip())')
qa_launch_app latency "{\"apiKey\":\"$KEY\",\"delegateModel\":\"${DELEGATE:-gpt-6-luna}\",\"textReasoningEffort\":\"${EFFORT:-medium}\",\"textModelEnabled\":${TEXT_MODEL:-true},\"livePointerControl\":\"${CONTROL:-both}\",\"backendMode\":\"${BACKEND:-gptLive}\",\"voiceModel\":\"gpt-live-1.2\",\"idleStandbySeconds\":0,\"compressionThreshold\":${THRESHOLD:-10000},\"replyDelayDefault\":0,\"replyDelayMs\":${REPLY_DELAY:-0},\"screenVideoKbps\":${KBPS:-1000}}" \
  WOI_AUDIO_SINK=qa_speaker WOI_AUDIO_SOURCE=qa_mic WOI_MIC_MODE=handsFree "$@" || exit 1
( while kill -0 "$APP_PID" 2>/dev/null; do
    echo "$(date +%s.%N) $(awk '{print $14 + $15}' "/proc/$APP_PID/stat") $(awk '/VmRSS/ {print $2}' "/proc/$APP_PID/status")"
    sleep 1
  done >>"$QA_OUT/cpu.txt" 2>/dev/null ) &
qa_track_pid $!
KEY=
if [ -n "${CARD:-}" ]; then
  DISPLAY=$QA_DISPLAY python3 "$REPO/qa/screen_card.py" "$QA_OUT/card.txt" "${CARD_SECONDS:-9}" &
  qa_track_pid $!
fi
t=0
case ${BACKEND:-} in direct | apiKey) READY='^pre-connect: connect end' REALTIME=1 ;; *) READY='^gpt-live connected' REALTIME= ;; esac
until grep -q "$READY" "$APP_LOG"; do
  sleep 0.5; t=$((t + 1)); [ $t -gt 60 ] && { echo "never connected"; tail -5 "$APP_LOG"; exit 1; }
done
grep -E '^gpt-live (connected|: server refused)|server refused' "$APP_LOG" | sed -E 's/call=[^ ]+ //'
sleep 3

# Silence at the end of a recording, in ms.
tail_ms() {
  ffmpeg -loglevel error -i "$1" -ac 1 -ar 16000 -f s16le - | python3 -I -c '
import array, sys
a = array.array("h", sys.stdin.buffer.read())
i = len(a)
while i and abs(a[i - 1]) < 300: i -= 1
print((len(a) - i) // 16)'
}
say() { # kind wav
  local from end at t=0 want
  from=$(($(wc -l <"$APP_LOG") + 1))
  pw-play --target qa_room "$2"
  end=$(($(date +%s%3N) - $(tail_ms "$2")))
  if [ -n "$REALTIME" ]; then
    sleep "${WAIT:-20}"
    awk -v a="$((end / 1000 - 4))" '/click|typed/ ? $1 > a : 0' "$QA_OUT/card.txt"
    return
  fi
  if [ "$1" = click ]; then want='^live session delegation|^gpt-live action [a-z_]+ t='; else want='^gpt-live turn open'; fi
  until tail -n +"$from" "$APP_LOG" | grep -qE "$want"; do
    sleep 0.2; t=$((t + 1)); [ $t -gt 75 ] && { echo "$1: nothing within 15 s"; return; }
  done
  if [ "$1" = click ]; then
    tail -n +"$from" "$APP_LOG" | awk -v e="$end" '
      /^gpt-live delegation started/ && !s {sub(/.*t=/, ""); s = $0 - e}
      /^gpt-live action/ {sub(/^gpt-live action /, ""); a = $1; sub(/.*t=/, ""); printf "click: GPT-Live wrote %s, complete %d ms after speech\n", a, $0 - e; exit}
      /^live session delegation/ {
        match($0, /first_tool=[0-9]+/); f = substr($0, RSTART + 11, RLENGTH - 11)
        match($0, /tools_done=[0-9]+/); d = substr($0, RSTART + 11, RLENGTH - 11)
        match($0, /tools=\[[^]]*\]/); n = substr($0, RSTART, RLENGTH)
        printf "click: delegated %d, tool call %d, done %d ms after speech  %s\n", s, s + f, s + d, n; exit }'
    sleep 4
    tail -n +"$from" "$APP_LOG" | grep -E '^gpt-live action|^gpt-live delegation started|^gpt-live speaker|left out' | sed -E 's/t=([0-9]+)$/\1/' |
      awk -v e="$end" '{$NF = ($NF - e) " ms"; print "    " $0}'
    tail -n +"$from" "$APP_LOG" | sed -n 's/^gpt-live assistant: /  spoken: /p'
  else
    at=$(tail -n +"$from" "$APP_LOG" | sed -n 's/^gpt-live turn open.* t=//p' | head -1)
    echo "answer: voice $((at - end)) ms after speech"
    sleep 5
    tail -n +"$from" "$APP_LOG" | sed -n 's/^gpt-live assistant: /  spoken: /p'
  fi
  [ -n "${CARD:-}" ] && awk -v a="$((end / 1000 - 4))" '/click|typed/ ? $1 > a : 0' "$QA_OUT/card.txt"
  [ -n "${CARD:-}" ] && awk -v a="$((end / 1000))" '/card/ && $1 < a + 2 {p = q; q = $3 " " $4} END {print "  shown: " p ", then " q}' "$QA_OUT/card.txt"
}
for _ in $(seq "$ROUNDS"); do
  for wav in $CLICK; do echo "- $(basename "$wav" .wav)"; say click "$wav"; done
  say answer "$ASK"
done
grep -h '^webrtc screen' "$APP_LOG"
# Model, level and times of every request, as saved in the messages.
python3 -I - "$QA_OUT/data-latency/woi" <<'PY'
import json, pathlib, sys

def walk(node, name=""):
    if isinstance(node, dict):
        name = node.get("name") or node.get("role") or name
        if node.get("requests"):
            print("saved:", name, node.get("model", ""), node.get("reasoning", ""), node.get("status", ""))
            for r in node["requests"]:
                print("   ", {k: v for k, v in r.items() if k != "bytes"}, f"{r.get('bytes', 0) // 1024} KB")
        for value in node.values():
            walk(value, name)
    elif isinstance(node, list):
        for value in node:
            walk(value, name)

for path in pathlib.Path(sys.argv[1]).rglob("*.json*"):
    if path.name == "settings.json":
        continue
    text = path.read_text(errors="replace")
    try:
        walk(json.loads(text))
    except ValueError:
        for line in text.splitlines():
            try:
                walk(json.loads(line))
            except ValueError:
                pass
PY
awk 'NR>1 && $1>p {c=($2-u)/($1-p); s+=c; n++; if(c>m)m=c; if($3>r)r=$3} {p=$1;u=$2} END {if(n)printf "CPU average %.0f %%, peak %.0f %%; RAM peak %.0f MB\n", s/n, m, r/1024}' "$QA_OUT/cpu.txt"
