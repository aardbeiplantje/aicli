#!/bin/sh
# A local web interface for the browser checks: `ai.pl --ui` with one session that has a
# conversation of two exchanges (no model is needed: the revert takes them out), and a project
# root with an account for the project checks. Prints the address, the token and the state dir.
#   AICLI_CHECK_PORT   the port (default 8770)
#   AICLI_CHECK_STATE  the state dir (default: a new temporary directory, kept)
#   AICLI_CHECK_TOKEN  the page's token (default abc123)
#   AICLI_CHECK_LLM    the chat's model server (default: none, 127.0.0.1:9); fake-services.py serves one
#   AICLI_CHECK_IMAGE  the image service (AI_IMAGE_URL, the generate_image tool); unset: no tool
#   AICLI_CHECK_AUDIO  the audio service (AI_AUDIO_URL, the generate_audio tool); unset: no tool
#   AICLI_CHECK_ASR    the speech recognizer (AI_ASR_URL, the mic and the speech model); unset: no mic. fake-services.py
#                      serves one at http://127.0.0.1:8783/v1/audio/transcriptions (speech.js)
#   AICLI_CHECK_FILE   the whole-recording route's recognizer (AI_ASR_FILE_URL); unset: AI_ASR_URL serves it. With
#                      AICLI_CHECK_ASR unset too, the mic has only this one (live-mic.js, mode fileonly)
set -e
here=$(cd "$(dirname "$0")/../.." && pwd)
port=${AICLI_CHECK_PORT:-8770}
token=${AICLI_CHECK_TOKEN:-abc123}
state=${AICLI_CHECK_STATE:-$(mktemp -d /tmp/aicli-ui-check.XXXXXX)}
mkdir -p "$state/ai/sessions/s1" "$state/root/acme"
printf '%s\n' '{"role":"system","content":"sys"}' '{"role":"user","content":"hello"}' \
  '{"role":"assistant","content":"hi there"}' '{"role":"user","content":"second"}' \
  '{"role":"assistant","content":"second answer"}' > "$state/ai/sessions/s1/chat"
echo sys > "$state/ai/sessions/s1/prompt"
cd "$state/root"
unset AI_IMAGE_URL AI_AUDIO_URL AI_ASR_URL AI_ASR_FILE_URL AI_ASR_MODEL AI_ASR_LANGUAGE
if [ -n "$AICLI_CHECK_IMAGE" ]; then export AI_IMAGE_URL="$AICLI_CHECK_IMAGE"; fi
if [ -n "$AICLI_CHECK_AUDIO" ]; then export AI_AUDIO_URL="$AICLI_CHECK_AUDIO"; fi
if [ -n "$AICLI_CHECK_ASR" ]; then export AI_ASR_URL="$AICLI_CHECK_ASR"; fi
if [ -n "$AICLI_CHECK_FILE" ]; then export AI_ASR_FILE_URL="$AICLI_CHECK_FILE"; fi
AI_SESSION=s1 AI_DIR="$state/ai" AI_UI_TOKEN="$token" AI_LOCAL_SERVER="${AICLI_CHECK_LLM:-http://127.0.0.1:9}" \
  AI_WORKSPACE="$state/root" nohup perl "$here/ai.pl" --ui "$port" > "$state/server.log" 2>&1 &
echo $! > "$state/server.pid"
sleep 2
echo "page:  http://127.0.0.1:$port/?token=$token"
echo "state: $state"
echo "log:   $state/server.log"
echo "stop:  kill -INT \$(cat $state/server.pid)"
