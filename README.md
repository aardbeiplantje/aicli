# AI-CLI: a coding agent for the command line, in Perl

AI-CLI is an interactive chat with an LLM that can act. The model can run tools
(bash, perl, read/write files, grep), gets the results back and continues, in a
loop, until it has an answer. Think of pi, hermes or opencode, but as a small
Perl program: plain `fork()`, `exec()`, `eval`, `select()` and libcurl, no
framework.

## Features

- **Agent loop**: the answer of the model is scanned for tool calls, they are
  executed, the results go back to the model, until it is done
- **Thinking is shown**: while the model reasons (`reasoning_content`/`reasoning`
  deltas and `<think>` blocks) a spinner runs in the status line, and a line says
  how long it took. `AI_THINKING_VIEW=text` streams it in its own color instead.
  Thinking is not kept in the history
- **Tools the Perl way**: file tools (read, write, numbered lines, exact
  replace, ed-style edit, delete, move, mkdir, list, find) are plain Perl in the
  process; bash and grep are `exec()`ed in a forked child, perl code is
  `eval`ed in a forked child (optionally in a `Safe` compartment)
- **Pictures for vision models** (the server lists the model with the capability `vision`, or `AI_VISION=1`): the `image` tool sends a PNG,
  JPEG, GIF or WebP file from the workspace with the next message, so the model
  can read the text in it or describe it
- **Sub-agents**: the model can hand tasks to sub-agents that work side by
  side. No threads, no process per agent: every request is a curl handle and
  every tool a child in one `select()` loop
- **Status footer**: a two-line footer at the bottom of the terminal, the
  conversation scrolls above it. Line one is what the model, a tool or each
  sub-agent is doing and for how long; line two is the model, the tokens,
  the context used, the speed (pp and tg tokens/s) and the cache. Drawn from
  that same loop, with VT100 escapes and no extra module. On a terminal too
  small for it, or with `AI_STATUS=line`, it is one line at the cursor
- **Markdown**: the answer is drawn with headings, bold, code, lists and tables
  on a terminal (`AI_MARKDOWN`) and on the web page. The page asks
  the model for formulas in plain text with Unicode symbols (A = πr², x ≤ 2, ∑, ∫), and
  draws the common LaTeX of a model that writes it all the same
- **Readable tool runs**: one line per tool call and the first lines of its
  result instead of the raw call; file changes are shown as a diff, and
  `/undo` takes them back
- **Project instructions**: `AGENTS.md` of the working directory becomes part
  of the system prompt
- **Cache friendly**: the start of a conversation is never rewritten, so the
  prefix cache of the API or a local server keeps hitting
- **Resilient**: retry with exponential backoff, rate limits wait what the API
  says, ctrl-C stops the running turn and nothing else
- **Token usage**: counted per session, shown after each answer, with an
  optional budget
- **Context management**: old tool output is cut and older messages are
  summarized, in pieces that fit a request, when the conversation is over the
  threshold of the context window (right after an answer, or before a request).
  The first request is kept word for word in the summary, every compaction is
  recorded, `/context` shows the state
- **Reasoning control**: `AI_THINKING`, `/thinking`, the web menu's thinking
  select or the model itself (its `thinking` tool) sets the reasoning of the model
  per session: on, off, a level (low, medium, high) or a token budget. The web
  settings set it for the sessions of an account that are on default
- **Voice**: `/voice` records from the microphone: Enter starts; while you talk
  the footer shows the words recognized so far (local recognizer, FastFlowLM on
  the NPU, `AI_ASR_URL`); Enter sends now, a pause after speech sends it
  (`AI_VOICE_PAUSE`, 1.2 s), Esc cancels the sentence. A recording with no sound
  is not sent. While it is made, the footer shows a level meter and the words
  recognized so far (a pass every three seconds of new audio; words that two
  passes agree on are final). The text sent at the stop is the whole recording.
  The recording is a child process (`pw-record`) and goes to a private directory
  in the temp dir (`/tmp/aicli-<uid>`), deleted after recognition; the upload is built in Perl
- **Native tool calls**: the tools go in the request and the server returns the
  calls (`tool_calls`); a text protocol is the fallback (`AI_TOOL_CALLS=text`)
  for models and servers without it
- **Providers**: Cerebras, OpenRouter, NVIDIA, OpenAI, Anthropic, Lemonade,
  FastFlowLM, and any OpenAI compatible local server (llama.cpp, ...). Other
  APIs through an OpenAI compatible gateway such as LiteLLM or OpenRouter
- **Sessions**: every conversation is a directory with its history, system
  prompt, model and usage; `-c` continues the last one of the current
  directory
- **Scriptable**: `-p "..."` runs one request and exits with a status code
- **Slash commands** with TAB completion, multi-line input, readline history
- **Confined**: file tools only work in the workspace; `bash`, `perl` and
  `grep` are held there by the kernel (Landlock), no root needed
- **Docker wrapper** to keep what the model does inside a container

## Quick start

### Docker (recommended)

The tools run whatever the model asks for, without confirmation. The container
is the sandbox.

```bash
docker build -t local/ai/aicli:latest .
# or, with docker buildx bake (docker-bake.hcl, same image name)
docker buildx bake
cd ~/my-project
/path/to/aicli.sh
```

`aicli.sh --base` runs the small image (`local/ai/aicli-base`: ai.pl and the basic
unix tools) instead of the dev image (`local/ai/aicli`, the default: python3, the C/C++
toolchain, ImageMagick, ffmpeg, PDL, lame). `DOCKER_IMAGE` overrides both.

`aicli.sh` shares no hardware. The boards, GPUs, radios and power meters are not in these
images: each kind of device is its own image, in its own repository, that runs `ai.pl` as a
remote agent (see PLAN.md, "a thin ai.pl image"). The model server runs on the host, and the
container reaches it over `--network=host`.

`aicli.sh` mounts the current directory, and is set up for a local llama.cpp
server on an AMD ROCm machine: adjust it (`AI_LOCAL_SERVER`, `AI_MODEL`) to your
setup. Every `AI_*` variable of your shell is
passed into the container. The local defaults (`AI_LOCAL_SERVER`,
`AI_PROVIDER=lemonade`, the local `AI_MODEL`) apply only when your shell sets
no `AI_API_KEY`, `AI_LOCAL_SERVER` or other `AI_PROVIDER`; for a cloud provider
set `AI_API_KEY` and `AI_PROVIDER`, and `AI_MODEL` for its model. In there `ai.pl` starts as root and at once becomes
you (`UID`/`GID` of the host, `AI_GROUPS` for device groups), so files in the
mounted project keep their owner; it never runs as root.

### Direct

```bash
# Debian/Ubuntu
apt-get install perl libjson-xs-perl libwww-curl-perl libterm-readline-gnu-perl
# for the web interface over https (--tls-cert): libnet-ssleay-perl

export AI_API_KEY="csk-..."            # provider detected from the key
export AI_PROMPT_TEMPLATE=coder        # the prompt with the tools
perl ai.pl
```

or with a local server:

```bash
AI_LOCAL_SERVER=http://localhost:8080 AI_PROMPT_TEMPLATE=coder perl ai.pl
```

Pick up where you left off in this directory:

```bash
perl ai.pl -c
```

Not interactive, one request and an exit code (0 answered, 1 error, 130
interrupted); `-p -` reads the request from stdin, `-c` continues the session
of the directory one request at a time:

```bash
perl ai.pl -p "which files here are bigger than 1MB?"
git diff | perl ai.pl -p - > review.txt
perl ai.pl -c -p "now fix the first one" && make test
```

A job the request starts (a picture, a sound, a 3D model) is waited for, and the
model answers with its result before `-p` exits; ctrl-C cancels it.

Without `-p`, piped stdin is read as one request per line.

### Perl modules

| Module | Needed for | Debian/Ubuntu |
|--------|------------|---------------|
| `JSON::XS` | everything | `libjson-xs-perl` |
| `Net::Curl` or `WWW::Curl` | HTTP, streaming | `libwww-curl-perl` or `libnet-curl-perl` |
| `Term::ReadLine::Gnu` | interactive input | `libterm-readline-gnu-perl` |
| `Data::UUID` | optional: session ids | `libdata-uuid-perl` |

The Docker image also has `PDL` (arrays, FFT: `pdl`) and `Audio::Wav` (WAV
files: `libaudio-wav-perl`) for the `perl` tool, so the model can use them, and
the `lame` MP3 encoder (`lame`). aicli itself does not load them.

Everything else is core Perl (`Safe`, `POSIX`, `File::Temp`, `Time::HiRes`,
`Getopt::Long`, `Pod::Usage`; `Test::More` for the tests). To build the XS
modules from CPAN you need a compiler plus the libcurl and readline headers
(`curl-dev readline-dev` / `libcurl4-openssl-dev libreadline-dev`).

## Usage

Answers, tool output and command output are on stdout; errors, retries' error
lines and the debug log (`--debug`) are on stderr.

Type to chat. A line that starts with `/` is a command and is never sent to
the model:

| Command | |
|---------|---|
| `/help` | list the commands |
| `/exit`, `/quit` | leave (also ctrl-D) |
| `/clear` | forget the conversation, keep the system prompt |
| `/session [list]` | list the sessions: when each was last used and what it started with |
| `/session prune [days] [yes]` | remove the sessions not used for that long (default 30 days), after showing them and asking |
| `/session create\|delete\|switch <name>` | manage sessions, `/session <name>` switches too; deleting the current one continues in a new, empty session |
| `/session rename [<old>] <new>` | rename a session, with one name the current one |
| `/session reset` | start the current session over: conversation, archive, token counters, undo journal and agent transcripts go, its name, prompt, model and input history stay |
| `/model [provider/id]` | list the models of every provider of this chat as `provider/id`, or switch the session to one (a bare id works when only one provider has it) |
| `/prompt [name]` | list the prompt templates, or switch the system prompt |
| `/undo [list]` | take back the last file change a tool made, `list` shows them |
| `/usage [reset]` | token usage and context size of this session, and its tool calls with the time they took |
| `/retry` | ask the last request again, its answer and tool runs are dropped |
| `/restart` | make the request that failed (a server error) again, on the chat as it is: the tool runs before it stay |
| `/rewind [n]` | take the last exchange (or n) out of the conversation |
| `/compact` | summarize the older messages now, to free context |
| `/voice [seconds]` | record from the microphone, recognize it (`AI_ASR_FILE_URL`, else `AI_ASR_URL`) and send it; push to talk: Enter starts, Enter or a pause sends, Esc cancels |
| `/live FILE.wav` | transcribe a WAV file live: the words as the speech server commits them (the stream routes of `AI_ASR_URL`, rocm-inference `--nemotron`); the tentative ones grey |
| `/context [summary]` | how full the context is, its compactions and the thinking setting; `summary` shows the last summary of the older messages |
| `/thinking [on\|off\|low\|medium\|high\|<tokens>\|default]` | the reasoning of the model for this session (a level is sent as `reasoning_effort`) |
| `/thinking-view [spin\|text\|off]` | how the thinking is shown, for this run: a spinner, streamed, or hidden |
| `/system <text>` | add a system message |
| `/files [regex]` | add matching files of the current directory to the conversation (`.aiignore` is respected) |
| `/tools` | list the tools |
| `/workspace [dir\|none]` | show or set the directory the file tools are confined to |
| `/chdir <dir>`, `/cd`, `/pwd`, `/ls` | working directory |
| `/history` | input history |
| `/debug`, `/nodebug` | debug logging |

Keys: TAB completes commands, shift-enter starts multi-line input (an empty
line sends it). **Ctrl-C while the model answers or a tool runs stops that
turn** and returns to the prompt; ctrl-C at the prompt leaves. With input from
a pipe it is the same: ctrl-C (SIGINT) stops the turn and the next line is
read, a second one, or one while nothing runs, ends the program (exit 130).

### The web interface

`ai.pl --ui [port]` runs the chat headless and serves it to a browser: the
output streams over server-sent events, the input comes in by POST. The default
port is 8080, on `127.0.0.1`. The address is printed with a token; open that
address once and the browser keeps the token in a cookie (`aicli_token`,
HttpOnly, SameSite=Lax: Strict is not sent after a link from another app, such as the QR code scan on a phone). The API of the page is `GET /events` (the stream),
`POST /message`, `POST /thinking` (`{"level": ...}`: the menu's thinking select), `POST /voice` (a WAV recording), `GET /voice/live` (the web mic's live stream: a WebSocket, its audio in binary messages and the words back), `POST /abort`, `GET /state`,
`POST /session` (`{"name": ...}` to switch, `{"new": true}` for a new session;
the session select in the menu lists the sessions of every directory, newest
first). It continues the last session used in this directory, as `-c` does,
unless `--new` or `AI_SESSION` says otherwise. The page shows the conversation
of the session when it connects and after a switch: what was said, the answers,
and the tool calls with their results, as the live page draws them (the newest
200 items that fit in 400 KB). Every session runs in a process of its own
(a worker of the interface): sessions run at the same time, a busy one shows
as busy in the list, and an idle one is stopped after `AI_WORKER_IDLE` seconds
(900 by default). A session's project is the directory it was made in: the
directories of the accounts under the root (where the interface was started) are the
projects. The page's project select switches to the newest session of a project,
or makes one; a new session's prompt carries that project's `AGENTS.md`, and its
worker may only write in the project (and the temp directory and its own
session).
A bearer token (`Authorization: Bearer`) works too; `AI_UI_TOKEN` sets the
token.

| option | |
|--------|---|
| `--ui [port]` | serve the interface (default 8080); continues the last session of this directory |
| `--new` | with `--ui`: a new session instead of the last one of this directory |
| `--root DIR` (`aicli.sh`) | mount `DIR` as a whole: the projects are the directories of its accounts (`DIR/<account>/<project>`), and the container starts in the current directory (which must be inside `DIR`). One container, one web interface for all projects |
| `--ui-bind <address>` | the address to listen on: `127.0.0.1` (default), `::1`, `0.0.0.0` (any IPv4), `::` (any IPv6). The printed phone address is the one of this machine that a phone can reach, with a QR code on the terminal (`qrencode`) |
| `--tls-cert <file> --tls-key <file>` | serve https, with a PEM certificate and key (needs `Net::SSLeay`, Debian `libnet-ssleay-perl`). A self-signed one: `openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj /CN=localhost -keyout key.pem -out cert.pem` |

The page shows the conversation with the tool calls and their results, errors
and retries, the thinking of the model (a spinner with the count of characters
while it thinks; a click shows the text), and the stats line. Enter sends,
Shift+Enter starts a new line, Stop ends the turn. Two looks (`simple`, like
the terminal, and `cards`) and a theme (system, light, dark, amber, matrix, solarized, paper, neon, msx) are chosen in the
header and remembered in the browser. The mic records in the browser (a bright red disc while it does). With a speech
server that has live streams (rocm-inference `--nemotron`), the words come into
the message box while you speak: the box is read-only while the mic is on, a
click on the mic stops it, the last words come, and the message is sent with no Enter. Without live
streams the recording goes to `AI_ASR_FILE_URL` (else `AI_ASR_URL`) when the mic stops. Enter on the box stops the mic too, and the
message is sent once its last words are in. Without a recognizer (neither `AI_ASR_URL` nor `AI_ASR_FILE_URL` set), or when neither
of them answers, the mic is off and the page says why; one that answers is enough, so the mic works through the whole-recording route
when the live server is down. While the mic is on, a pause after speech sends the words so far, and the mic goes on
listening for the next message; less than a second of speech before a pause is taken for noise and dropped. A line under
the chat says what the mic does (listening, starting the recognizer, how many seconds the recognizer is behind, the last
words) and has a cancel: the words of that utterance leave the box and nothing is sent. A recording with no sound is not
sent ("nothing heard"). The model, the look, the text size (small, normal, large, or auto: smaller on a phone; kept in this browser), the font (default, or pixel: VT323, a terminal's pixel font, SIL Open Font License; kept in this browser), the theme and the settings (the units and the place, see the system prompt; the speech language of the mic, and its speech model when the recognizer lists transcription models; the thinking of the sessions on default; each is saved when it changes, there is no save button) are in the ☰ menu (phones and desktops alike); the ⟳ button next to it loads the page again (the chat comes back as it was); the mic, stop and send are small icons under the text. The model is chosen in the menu: one
dropdown with the models of every provider (`provider/id`). Ctrl-C on the terminal ends
the chat as it does without the interface.

A file a tool writes (`write`, `convert`, `generate_image`, `speech`, `generate_audio`), a picture or a sound that a `bash` call made or changed, and every file a tool's result names on a line `[aicli file] NAME` (any tool, a job too: a call or a job can offer several files; the model sees the lines, the page does not show them), is listed under its call in the chat: a picture (PNG, JPEG, GIF, WebP) is shown inline, a sound (WAV, MP3, OGG) plays, a model (`.glb`, `.stl`) has a button, `view in 3D`, that opens its 3D view on the click (three.js, MIT, vendored in `ai/ui/vendor/three`, see its `NOTICE`; the view's code is `ai/ui/viewer.js`, loaded on that click; a glTF's links to other files are not followed), and each has a download. Only files of the session's project are sent (`GET /file`); a link or `..` out of the project is refused. A tool line can be opened (a click) to show the whole call, its arguments in full.

The "+" by the message box uploads a file of any kind into the session's project, in its `uploads/` folder. A picture among them is looked at by a model that sees pictures: the vision model of the page's settings, else the current model when its entry in the server's model list has the capability `vision` (or `AI_VISION=1`), else a vision model the server lists, for that answer only (Qwen3.5-4B when the list has it, else the first listed; a medical chat model that sees pictures, such as MedGemma, reads them itself, whatever the setting says); the chat keeps its model, and the page says which model looked at it. With no vision model, the model gets the file's name only, and the page says so. The picture itself is shown in the chat either way, live and after a reload: a picture is for the user to see, whatever the model can look at. The camera button next to the "+" takes a photo on a phone (the camera opens) and uploads it: the browser draws the photo again, upright, at most 3072 pixels on its longer side, as a JPEG without its location. Several files at once come from the "+" (its picker takes several); each is uploaded on its own. (`POST /upload`, 64 MB at most, a name taken gets the next free one, the name is only its last part). The file shows as a chip with a link to it; the next message starts with `Uploaded: uploads/<name>` and the model reads the file from the project (the `read` tool for text, `image` for a picture with `AI_VISION`). A file the model cannot read as text, such as a PDF, needs a tool for it.

Not yet: slash commands in the page.


### The health panel

The menu's **health** entry opens a panel over the chat: the figures now (CPU and GPU temperature, power, GPU load and clock,
CPU load, memory used of total), line graphs of temperature, power, load and memory for the last 10 minutes, a day or a week
(the light band of a day or a week is the min and max of each bucket), a strip of the models that ran, and the list of crashes
(the machine or the server stopped: a click shows the 10 seconds before it). The temperature graph marks heat throttling in red; the power graph marks the power limit, which is normal under load, quietly. A touch or the pointer shows the values at its time
in every graph. The figures come from the inference server's health routes (`GET /v1/health/now`, `/v1/health/history`,
`/v1/health/crashes`) at the chat endpoint (`AI_LOCAL_SERVER`); the interface caches them for all pages (now at most once a
second, the 10 minutes' history every 10 seconds, the day every minute, the week every 5 minutes, the crashes every minute) and asks only while a panel is open and its tab is visible. A
server that does not answer in 5 seconds gives the last figures with their age. With no local server, or one with no health
route, the entry is not shown (`health.pm`).

The **live line** under the message box, at the left of the buttons, is the GPU load of the last 10 seconds as a braille graph
with its GPU load, temperature and power beside it; a click opens the panel. The pages get its half-second samples over the event
stream while their tab is visible and the switch in the menu's look settings is on (`GET /health/live` leases them for 45 seconds, asked every 30; the server is asked once a second while one holds).

The models that ran and the activity text go to the operator only: the local operator (no login), or a login with the role
`aicli-operator`. Everybody else gets the figures with the activity left out. The **GPU share** slider is the
operator's too: the percentage of the GPU's compute units the inference server may use (its `/v1/gpu/share`, 5 to 100%), set when the slider
is let go, for everybody's requests, until it is changed or the server starts again. A server without it shows no slider. The role is set in the container:

```
docker compose exec -it auth perl /usr/local/lib/aicli/auth.pl user role add NAME aicli-operator
```

nginx sends the login's roles to the agent as `X-Aicli-Roles` (from the auth service's `X-Roles`), and only the gate's
secret makes the agent trust that header, so a client cannot give itself the role.

## How it works

```
 you ──► chat file ──► POST /v1/chat/completions (stream)
              ▲                 │
              │        thinking │ answer      spinner, or streamed; the answer streams in
              │                 ▼
              │        tool calls in the answer?
              │            │ yes                    │ no
              │            ▼                        ▼
              └── results ◄── tools, sub-agents     done, back to the prompt
```

Every step is appended to the `chat` file of the session, and every request is
built from that file, so a session can be continued at any time.

### Tools

The model calls a tool through the API: the request carries the tools and the
server returns the calls (`AI_TOOL_CALLS=native`, the default). The result goes
back as a tool message with the id of the call. With `AI_TOOL_CALLS=text` the
syntax is explained to the model in the system prompt of the `coder` template
(the `default` template is a plain chat without tools), and the model writes a
block like this in its answer:

```
///WRITE_edf5+EO_d068+EO_ecde
hello.pl
EO_d068
print "Hello, World!\n";
EO_ecde
WRITE_edf5
```

In text mode the result goes back as the next message, `[WRITE_edf5 RESULT_d170 ... RESULT_d170]`
or `[WRITE_edf5 ERROR_9a78 ... ERROR_9a78]`. In native mode it is a tool message.

The slow tools (`convert`, `slice_inspect`, `slice_plan`, `slice_export`, `slice_calibrate`, `generate_image`, `speech`, `generate_audio`, `generate_3d`) are jobs: the call answers the job's id at once, and the result comes into the chat when the job is done. Several run at once (`AI_MAX_JOBS`, 8 by default). `job` lists them and cancels one (an HTTP job's transfer is stopped, a running 3D model is cancelled in its service). The page's jobs panel has the running jobs, and the archived ones (ok, exited badly, or stopped); a click opens a job's detail: its input, its output, its stats and its files. On a phone (below 900 px) the panel is shut until the `jobs` button in the header opens it (it shows the running count, `jobs ⏳ 1`; the button is there only when the chat has a job). A session keeps its jobs in its directory, so they are there after aicli restarts; a revert takes the jobs of the reverted exchange out. A job still running when aicli ends is stopped; a running 3D model is cancelled in its service then, since nothing would collect its model.

| Tool | What it does | How it runs |
|------|--------------|-------------|
| `read`, `lines` | a file, plain or with line numbers (a range) | Perl, in the chat process |
| `write` | write or overwrite a file | Perl |
| `replace` | swap one exact, unique piece of text | Perl |
| `edit` | apply an ed script: `a`, `i`, `c`, `d`, `s///` with line, `$` and `/regex/` addresses | Perl |
| `delete`, `move`, `mkdir`, `list` | file management | Perl |
| `find` | entries under a directory whose name matches a regex (opendir/readdir, links not followed) | Perl |
| `grep` | search files | `exec grep -rn` in a forked child, no shell |
| `bash` | a shell script | temp file, `exec bash` in a forked child |
| `python` | a Python 3 script for numeric work and statistics, with numpy, scipy, matplotlib and trimesh (the dev image has them): fits, tests, distributions, ODEs, linear algebra, data files in the workspace; 3D meshes (load and save STL, OBJ, PLY, GLB, repair, check, scale, booleans with manifold3d); a plot saved as a PNG in the workspace is shown on the page. Offered where `python3` is on the PATH | temp file, `exec python3 -I` in a forked child (the sandbox, `AI_TOOL_TIMEOUT`, no `AI_` variables) |
| `perl` | Perl code, with the modules of the image (PDL, Audio::Wav) | `eval` in a forked child, or `Safe->reval` with `AI_PERL_SAFE` (no modules there) |
| `fetch` | a web page as text, links as `[text](url)`; with `output`, a PDF or a text saved in the workspace instead (such as a resin's data sheet; a name taken gets the next free one, the file is offered on the page) | async HTTP in the event loop |
| `search` | web search through your SearXNG instance | async HTTP, only offered with `AI_SEARXNG_URL` |
| `thinking` | set how long the model thinks, from its next request on (the next steps of this answer too): `off`, `low`, `medium`, `high` or `default`; kept for the session, the page's menu shows it | the session's `thinking` file, main chat only (terminal and web) |
| `theme` | switch the colours of the web interface to one of its names (a look only, for this page); only in the web interface | an event to the page, main chat only |
| `list_sessions` | the sessions of this session's project, newest first, with their age and first message; this one is marked; an optional name filter; only in the web interface | reads the session directories, main chat only |
| `create_session` | make an empty session in this session's project (the given name, or a generated one); one with a given name is listed at once, a generated one when something is said in it; `rename_session` names it, `switch_session` goes to it; only in the web interface. No delete: the model cannot remove a session | an event to the master, which makes it; main chat only |
| `switch_session` | switch the page to another session of this project (one `list_sessions` shows); done when this answer is over, and only if the page is still on this session; only in the web interface | an event to the master, which switches when the turn is over; main chat only |
| `rename_session` | rename this session in the web interface's list; it is done when the answer is over (the page shows it until then, a refresh too); refused for a name in use or a bad one | an event to the master, which renames it when the turn is over; main chat only |
| `models` | the models of every provider of the chat, as `provider/id` (every page of each list), with what each one is when the list says it (its `kind` or `capabilities`: a chat model and what it can do, or the image, sound, speech, transcription, embedding or 3D model and the tool that uses it), the context size when known and the current one marked; an optional filter on the ids or the kinds | HTTP in the chat's flow, main chat only |
| `model` | switch the chat to one of them, `provider/id`, for the next message (only a chat model, or one the list says nothing about: a 3D or image model is refused, with its tool named; this answer finishes with the current model; a bare or partial id works when it is unique, e.g. `qwen3.6`); the provider and the model are kept in the session | the session's files, main chat only |
| `datetime` | the current date and time in the user's time zone (this machine's when none is set), and in UTC; optional `zone` (the clock there too), and `time` (`YYYY-MM-DD HH:MM`) read in `from` (a zone) to convert it | reads only, in-process |
| `location` | the place, the time zone and the units the user set in the page's settings, as they are now (read on each call, so an older session has them too); nothing is looked up; no argument | reads only, in-process |
| `random_number` | whole numbers from a true random source (`/dev/urandom`, without bias): `min` (0) to `max` (2147483647), both included, and `count` (1 to 100) of them; for a dice roll or a random choice. The generators take `seed` `random` themselves | in-process |
| `calc` | a scientific calculator, so the model works arithmetic out instead of in its head: `+ - * / % ^`, brackets, `n!`, the usual functions (roots, logarithms, trigonometry in radians or `angles` `deg`, rounding, min, max, sum, mean, median, stdev, var, hypot, ncr, npr, gcd, lcm) and `pi`, `e`, `tau`, `phi`; several statements with `;` and `name = expr`; 15 significant digits; no units | in-process (its own parser, no eval) |
| `devel` | what a language has installed, with versions: `perl` (modules under @INC), `python` (packages), `lua` (rocks), `c` (pkg-config), `bash` (tools on the PATH); an optional name filter | reads only, in a forked child |
| `image` | a picture (PNG, JPEG, GIF or WebP) in the workspace, sent with the next message; a bigger one is made smaller with ImageMagick; only offered with `AI_VISION=1` | Perl, and ImageMagick in a forked child |
| `look` | one question about a workspace picture to a vision model: the picture goes to that model with the question, and its text comes back as the result. The model is the one the call names, else the vision model of the page's settings, else the chat's own when it sees pictures, else Qwen3.5-4B, else the first vision model the server lists; an explicit `model` (a label or an id) must be a vision model the server lists. The look request carries no tools; not offered to sub-agents | the vision model's answer, in-process |
| `ask_medical` | a medical question to a model the server lists with the capability `medical` (MedGemma): the question alone, no history and no tools, and a workspace picture with it when that model sees pictures (`vision`); the first medical model listed, or one named (a loose name such as `medgemma` is enough). It asks with thinking off (`AI_MEDICAL_THINKING`: off, on, low, medium, high), whatever the session's thinking is. Offered only when the list has a medical model and the chat's model is not one itself; not to sub-agents | the medical model's answer, in-process |
| `translate` | a text, a picture's text or a document translated by a model the server lists with the capability `translation` (TranslateGemma): one of `text`, `image` (a PNG or JPEG of the workspace, as TranslateGemma's picture item; the model must list `vision`) or `file` (a document `read_document` reads, translated in parts of `AI_TRANSLATE_PART` characters, 3000 by default, each its own request); each part alone, no history, no tools and thinking off, in TranslateGemma's own form (the text with its source and target language codes). The languages are codes (`nl`, `de-DE`, `pt_BR`) or English names (`Dutch`, `German (Germany)`); with no source (empty, `auto`) it goes as an instruction in a plain turn. `output` writes the translation to a workspace file. The smallest translation model listed by default (by the size in its id, such as `4b` before `27b`: the fastest), or one named (a loose name such as `27b`). Offered only when the list has a translation model and the chat's model is not one itself; not to sub-agents. With a translation model picked as the chat's model, its requests have no tools and no system prompt, and an uploaded document goes in as its text after the user's words (cut past `AI_DOCUMENT_INLINE` characters, 12000) | the translation, in-process |
| `read_document` | a document's text: Word (`.doc` by catdoc, `.docx`), OpenDocument (`.odt`, `.ods`, `.odp`), PowerPoint (`.pptx`; `.ppt` by catppt), Excel (`.xlsx`; `.xls` by xls2csv), RTF (catdoc) or PDF with a text layer (pdftotext), by the file's first bytes; the zipped formats are read in Perl. The answer is cut past `AI_DOCUMENT_MAX` characters (60000) with the length said; `output` writes the whole text to a workspace file. Files up to `AI_DOCUMENT_FILE_MAX` (50 MB). `read` gives a document's text the same way. Not to sub-agents (their `read` does it) | the text, in-process |
| `convert` | a picture converted with ImageMagick: a smaller size, a crop, a turn, another format by the output name (png, jpg, gif, webp, bmp, tif), the quality, and the colours: `gray` (black and white) or `sepia` (nothing else changes the colours). Metadata is removed. A file of the output name already there is kept: the picture goes to the first free name (`name-2.jpg`, ...). Only offered where ImageMagick is installed | ImageMagick in a forked child, no shell, with `ai/imagemagick/policy.xml` |
| `openscad` | an OpenSCAD file (`.scad`) of the workspace rendered to an STL for a 3D printer (default: the same name with `.stl`), and checked: OpenSCAD's errors and warnings with their lines, the size in mm, whether it is a closed solid, the volume, the separate bodies and the closed cavities, and a picture (the STL's name with `.png`) of four views. `defines` sets variables of the file for this render (`part="lid"`), so one file can hold several parts. The output is replaced at each render (`undo` has the old one). The dev image has the BOSL2 library too (threads, screws, joints, hinges, gears: `include <BOSL2/std.scad>`), and the tool's description tells the model to use it; with your own OpenSCAD, put BOSL2 in its library folder. The STL can go on to the slice tools. Only offered where OpenSCAD is installed (the dev image has it): `AI_OPENSCAD`, else `openscad` on the PATH | OpenSCAD and ImageMagick in a forked child, no shell; the files replaced when the render worked |
| `openscad_fit` | whether two parts that go together fit, from their STLs (the `openscad` tool's): `part2` put on `part1` at `place` (OpenSCAD's `translate`, `rotate`, `mirror` with numbers). The result is their overlap (mm3 and where), or how far part 2 can move each way before they touch (the clearance, to about 0.1 mm, up to 2 mm) how far it can turn about its z axis (a part that turns freely has no nub or key in a groove), and whether it is held along z, as a screw cap is. A part 2 centred on its z axis is tried at every turn about it, 5 degrees apart, so a thread needs no turn worked out. When they overlap, the nearest move along z that ends it is named, and what each part takes up. It looks at the parts at rest, not at whether one can be brought there. Up to 200,000 triangles for the two; offered where `openscad` is | OpenSCAD in a forked child, no shell; writes nothing |
| `slice_inspect`, `slice_plan`, `slice_export` | a resin print (`.goo` for an Elegoo Saturn 4) from `.stl` files of the workspace, in three steps, each a job: `slice_inspect` makes the job folder `slices/NAME` with each part's orientations, scored and measured, a picture of each, and what was repaired in its mesh (`mesh`; `mesh.units` when its size looks like the wrong unit: the model asks, or inspects again with a `scale`, 25.4 for inches); `slice_plan` takes the model's choices (an orientation per part, the sides to keep smooth, supports, hollowing, its notes), checks them and writes `slices/NAME/report.html` and, for a clean plan, a `plan_hash`; `slice_export` writes `slices/NAME/NAME.goo` for that hash only. While a step runs, its job shows stl2goo's stage (`part 1/2: orientation`, `layer 300/1963`) in the jobs panel and the `job` tool. The pictures, the report and the `.goo` are offered in the chat. A refusal names the reason and the valid options. Only offered where stl2goo (github.com/aardbeiplantje/stl-slicer) is installed: `AI_STL2GOO`, else on the PATH. The dev image has it, built from stl-slicer at the commit `STL_SLICER_COMMIT` of the Dockerfile | stl2goo in a forked child, no shell; the paths checked in the workspace first |
| `slice_calibrate` | a resin's exposure matrix (`matrix`: eight tiles, the pixels dimmed from 100% to 58%; after the photo the best tile, or `all_same`), then its calibration plate, a job: the first call makes `slices/calib-RESIN-LAYER` (the `.goo` and a report with a labelled drawing); after the user's photo, the model gives what survived (the longest whole arm, the thinnest standing pin, the smallest open hole; on a v2 plate also the shallowest whole ramp and the largest island still on its tip, on a v3 plate also the thinnest whole wall; how the plate printed) and stl2goo writes the constants into the resin profile, or changes the exposure for a new plate. A hole of row C that the user measured (a caliper or a pin gauge, never read from the photo) sets the resin's hole compensation: every enclosed hole up to 10 mm then grows by half the difference | stl2goo in a forked child, no shell |
| `slice_profile` | the printer and resin profiles of the slice tools: list, show one, or a new resin profile from the values of a resin's datasheet on top of a base resin, checked against the printer's limits; a datasheet exposure is marked not printed yet. New ones are kept in `slices/profiles` (or `AI_STL2GOO_PROFILES`). `datasheet` reads a data sheet in the workspace (a PDF, or its text) into the values for a new profile, each with the line of the sheet it came from; the flow for a resin with no profile is `search`, `fetch` with `output`, `datasheet`, then `new` | stl2goo in a forked child, no shell |
| `strength_check` | how strong a printed part is in use (a hook with a bag on it): the linear static stress and the safety factor of the `.stl` for the loads it will carry, from where it is held (`fix`) and each load (`load`: newtons, per place). The material is the resin's profile or the `strength_mpa` of its datasheet; with no strength there is no safety factor, and none is invented. It is a job of about minutes; the report (`report.html`, the setup picture first: orange held, purple loaded) is for the user to check. Static loads only, about 30 % at best: not a check for people or for lifting. Offered with `stl-strength` (`AI_STL_STRENGTH`, else the PATH) |
| `qr_encode` | a text written as a QR code: a PNG in the workspace (the page shows it). The pixels per square (1 to 32, 8 by default) and the error correction (`L`, `M` (default), `Q`, `H`). Arguments after `--`, so a text starting with `-` is a text. A file of the name already there is kept (`qr-2.png`, ...). Only offered where `qrencode` is installed (the dev image has it) | qrencode in a forked child, no shell; written to a temp file, renamed when whole |
| `qr_decode` | the text of the QR codes in a picture of the workspace (PNG, JPEG, GIF, BMP, TIFF), one per line. No code is an error, said as such. Only offered where `zbarimg` is installed (the `zbar-tools` package in the dev image) | zbarimg in a forked child, no shell; exit 4 (none found) is the answer "no code" |
| `ocr` | the text in a picture of the workspace (PNG, JPEG, GIF, WebP, BMP, TIFF; the first frame of a GIF, WebP, BMP or TIFF) read by the server's OCR model (`AI_OCR_URL`, or `AI_IMAGE_URL`; Nanonets-OCR2-3B): it reads scans, photos, handwriting and tables (answered in Markdown or HTML tables). The `prompt` says what to extract (for example, only the table; over 1000 characters is refused). The model's read is a job of the service: the text comes when it is done. Tesseract (`engine` `tesseract`) is quick and for plain printed text: its language (`eng` the default, `nld`, `deu`, `fra`, or several joined with `+`) and page mode (0 to 13, 3 by default) apply to it only. The `engine` is `model`, `tesseract`, or empty: the model when the server has one, else Tesseract; asked for one that is not there, the error names the other. The text is saved beside the picture as `NAME.txt` (a name taken goes to the next free one, `NAME-2.txt`); the page shows the whole text in a block of its own, with a copy button, and the file's download; a write that fails keeps the text and says why. A picture of the model that is turned by 90, 180 or 270 degrees (tesseract's orientation, when tesseract and ImageMagick are installed, with a confidence of 2 or more) is read from a turned copy, and the note for the model says so; the workspace's file is not changed. Offered where the model or tesseract is available (tesseract: the dev image has it, with the English, Dutch, German and French data) | the model: a job of the OCR service (`POST /v1/ocr/jobs`), a PNG or JPEG (other formats converted with ImageMagick); Tesseract in a forked child, no shell; it writes its text to a temp file, which is read and removed |
| `generate_image` | a picture from a text prompt with the image service (`AI_IMAGE_URL`): the PNG is written to the output name in the workspace (default `image_<seed>.png`; a file of that name already there is kept, and the picture goes to the first free name, `name-2.png`, ...); the size, the steps (1 to 100; the model's own by default), the seed and the model (`flux2-klein-4b`, the default, or `z-image-turbo`, or `qwen-image-2.1`: finer, RGBA, up to 2048x2048, or `qwen-image-1`: Qwen-Image 1, 1024 x 1024 and 20 steps by default, with true classifier-free guidance, `flux2-klein-9b-nvfp4` (NVFP4) or `flux2-klein-9b` (BF16): FLUX.2 klein 9B, four steps; `flux2-dev`: FLUX.2 dev, 28 steps by default (1 to 50), 1024 x 1024). The same model, prompt, size, steps and seed give the same picture. For `minimax-h3-image` (MiniMax-H3-Image, about two and a half minutes for 1024 x 1024) the server expands a short prompt first when its expander is on (the default): `expand` `true` writes a detailed caption and the aspect ratio that sizes the picture when no size is given, `false` sends the prompt as written, empty leaves it to the server. `fast` `true` runs its linears through hipBLASLt, about twice as fast in the sampler; empty or `false` is the exact path, the default, whose picture the reference gives. A `qwen-image-1` picture is a job of the service (its state is polled every `AI_IMAGE_POLL` seconds until its PNG is written), so the chat goes on meanwhile and a picture of minutes is not held in one request. The result names the caption used. With `image` (a picture of the workspace) it edits that picture by the prompt instead (`flux2-klein-4b`, the default, `flux2-klein-9b-nvfp4`, `flux2-klein-9b`, `flux2-dev`, or `qwen-image-2.1`, the models that edit; no LoRA; the output keeps the picture's shape, the size is its pixel budget; `flux2-dev` keeps the picture's own size when none is given). Only offered where `AI_IMAGE_URL` is set | the image service over HTTP, no process |
| `image_loras` | the LoRAs of the image service's models (its `/v1/models?kind=image`), each with its recipe: `turbo` (its own 8 steps and guidance) or `plain`; an optional model narrows it (`flux2-dev` has them). A name from it goes to `generate_image`'s `lora`. Only with `AI_IMAGE_URL` (and `AI_IMAGE`, as `generate_image`) | an HTTP request (`AI_IMAGE_PROXY`) |
| `generate_audio` | a sound from a text prompt with the audio service (`AI_AUDIO_URL`, AudioLDM 2): the WAV is written to the output name (default `audio_<seed>.wav`; a file of that name already there is kept, and the sound goes to the first free name, `name-2.wav`, ...), a clip of 1 to 10 seconds, the steps (1 to 200) and the seed. The clip is a job of the service (`POST /v1/audio/jobs`), followed until its WAV is there. Only offered where `AI_AUDIO_URL` is set | the audio service over HTTP, no process |
| `speech` | speech from a text with the speech service (`AI_SPEECH_URL`) in a voice the server has: the WAV is written to the output name (default `speech_<voice>.wav`; a file of that name already there is kept, and the sound goes to the first free name, `name-2.wav`, ...), with the language and the seed. Only offered where `AI_SPEECH_URL` is set | the speech service over HTTP, no process |
| `voices` | the voices of the speech service, the names `speech` takes, each with the words of its recording; an optional name filter. Only offered where `AI_SPEECH_URL` is set | the speech service over HTTP, no process |
| `create_voice` | a new voice for `speech` from a recording in the workspace (WAV, 0.5 to 60 seconds) and the words said in it, under a new name. Only offered where `AI_SPEECH_URL` is set | the speech service over HTTP, no process |
| `transcribe` | the text of the speech in a sound file of the workspace (WAV), with the language (a code, `en` by default) and `translate` for English; the file route's recognizer (`AI_ASR_FILE_URL`, else `AI_ASR_URL`: the one `/voice` uses). Only offered where one of them is set | the recognizer over HTTP, no process |
| `remote_list` | the remote agents of the project's account (the devices that call in to the broker): connected or not, and the tools each one offers, with their arguments. Only in the web interface, for a project of an account, with a broker. A chat that has helpers gets this from `helpers` instead | the broker over its socket, no process |
| `remote_call` | one tool of a remote agent, with the agent, the tool and its arguments (a JSON object); the tool runs on that machine (see "Typed tools" under Remote agents). Only in the web interface, for a project of an account, with a broker | the broker over its socket, the agent's own process |
| `generate_3d` | a 3D model from a picture of one object in the workspace with the 3D service (`AI_3D_URL`, TRELLIS.2): a textured binary glTF (`glb`, the default), the mesh alone as a `.glb` (`mesh`, faster) or an STL of the mesh for a 3D printer (`stl`: z up, its largest side `size_mm` millimetres, 100 by default; a closed solid, or hollow with `hollow_mm` walls and a drain hole `drain_mm` wide, 3 by default, 0 for none); the object cut out by the picture's transparency or its background removed (`background`: `auto`, `remove`, `keep`); the resolution (512 or 1024), the seed, the faces and the texture size. The model goes to the output name (default the picture's name with `.glb` or `.stl`; a name already taken gets the next free one). It takes minutes: the call answers at once with the job's id, and the chat goes on; the model is written to the output name when the job is done (its state is asked every `AI_3D_POLL` seconds on the event loop, and `job` shows its stage and step). A state that gets no answer (a timeout, or a 502 to 504) is asked again: only `AI_3D_TIMEOUT` ends a watch like that. A stop during the start cancels the job; a stop of the turn after it does not stop the job, and the end of the chat cancels a running one in the service. A start that gets no answer (a timeout, or a 502 to 504 of the web server in front of the service) is an error that says the job may be running there, with no job id here to watch or cancel it by: it is not called a refusal. A job over `AI_3D_TIMEOUT` says whether the service cancelled it. Only offered where `AI_3D_URL` is set | the 3D service over HTTP, timers of the event loop, no process |
| `job` | the jobs of this chat: the list, one job's state and result, or its cancel; a slow tool's call answers its job's id at once and the result comes into the chat when it is done | in-process, no process |
| `agent` | give a task to a sub-agent | a second conversation in the event loop |

File tools never start a process. `replace` and `edit` write through a temp
file and rename, and write nothing when they fail; `edit` works like `ed`, so
line numbers are those after the previous command (edit bottom-up).

A forked tool process has its own session/process group, stdin from
`/dev/null`, stdout+stderr captured through a pipe, and a minimal environment:
no `AI_*` variable, so no API key. It is stopped at `AI_TOOL_TIMEOUT` or on
ctrl-C, with its whole process group. The program of a job tool (one that runs
in the background, such as `convert`) has the tool's own limit instead:
`AI_<TOOL>_TIMEOUT`, else the tool's default (600 s for `convert`).

The parser is forgiving, because models are sloppy: sentinels may be the ones
of the header or the ones of the tool definition, the `[length]` suffix and the
closing tag are optional. Tool calls inside thinking are ignored. A call that
cannot be parsed is answered with an error, so the model can correct itself.

There is no confirmation before a tool runs. Run it in the container.

### Workspace

The file tools (`read`, `lines`, `write`, `replace`, `edit`, `delete`, `move`,
`mkdir`, `list`, `find`, and the path of `grep`) only work inside the workspace: the
directory `ai.pl` was started in, or `AI_WORKSPACE`. A path is judged by where
it really ends up: symbolic links and `..` are resolved first, so
`../other/file`, `/etc/passwd` and a link in the workspace that points out of
it are all refused, and the model is told so. `delete` and `move` act on a
link itself, never on what it points to.

`AI_WORKSPACE_ALLOW` names more directories, `/workspace <dir>` moves the
workspace while you chat, `AI_WORKSPACE=none` switches the limit off.

### Sandbox for bash, perl and grep

What the model runs through `bash`, `perl` and `grep` is a forked process, and
that process is confined by the kernel with
[Landlock](https://docs.kernel.org/userspace-api/landlock.html) before the
tool starts. It, and everything it starts, can

- **write** only in the workspace (and `AI_WORKSPACE_ALLOW`), in the temp
  directory (`TMPDIR`, else `/tmp`), to `/dev/null` and a few such devices,
  and where `AI_SANDBOX_WRITE` says,
- **read and execute** everything. With `AI_SANDBOX_READ=system` only the
  system directories (`/usr`, `/bin`, `/lib*`, `/etc`, `/opt`, `/proc`, `/sys`,
  `/dev`, `/run`), the workspace and the temp directory; more paths can be
  listed in that variable.

```bash
# flashing a board, poking at the kernel, a package cache
AI_SANDBOX_WRITE="/dev/ttyACM0 /sys /proc $HOME/.cache" perl ai.pl
```

Landlock is not a container: nothing is mounted, no root is needed, the
process sees the same filesystem and gets "Permission denied" where it may not
go. It needs Linux 5.13 or newer and works inside docker too. `/workspace`
shows whether it is active and what is allowed. Where the kernel does not have
it the tools run unconfined; `AI_SANDBOX=on` refuses to run them instead,
`AI_SANDBOX=off` switches it off. The chat process itself is never confined.

Good to know: a confined process cannot gain privileges, so `sudo` and other
setuid programs do not work in tools. Programs that write outside of the
workspace (caches and config in `$HOME`: pip, npm, cpan) need their directory
in `AI_SANDBOX_WRITE`. In an agent's container (`agent.sh`, its home is a docker volume) `~/.ssh`, `~/.cache`, `~/.npm`,
`~/.local/share` and `~/.local/state` are in it already. Network access is not restricted. On kernels before
5.19 a file cannot be renamed into another directory.

### What you see, and taking it back

The tool call blocks the model writes are not shown. Each call is one line,
followed by the first lines of its result (`AI_TOOL_LINES`), errors in red:

```
● bash prove -I. t (+1 lines)
  t/10_sessions.t ................ ok
  ... +12 more lines
● edit ai.pm
  ai.pm: +2 -1
  @@ line 118 @@
      $SESSIONS_DIR = "$BASE_DIR/sessions";
  -   -d $SESSIONS_DIR or mkdir $SESSIONS_DIR;
  +   -d $SESSIONS_DIR
  +       or mkdir $SESSIONS_DIR
```

`write`, `replace` and `edit` show what they changed as a diff
(`AI_SHOW_DIFF`, `AI_DIFF_LINES`). The model always gets the complete result.
`AI_TOOL_DISPLAY=full` shows the calls and results as they are.

A result that is not text (a binary file: NUL bytes, or bytes that are not UTF-8)
is not shown as its bytes; the line says its size instead (`not text, 17 bytes:
not shown here`). The model still gets all of it. A change to a binary file
shows as `a binary file`, not as a diff.

Every change the file tools make (also `delete`, `move`, `mkdir`, also by
sub-agents) is noted in the session, with a copy of the old content. `/undo`
takes back the last one, again and again; `/undo list` shows them. What `bash`
or `perl` do to files is not covered.

### System prompt and caching

The system prompt of a session is: the prompt template, the tools (`coder`),
the project instructions and the user's locale, in that order, the most stable parts
first. Project instructions are the `AGENTS.md` of the working directory
(`AI_PROJECT_FILE` for other names, empty for none). The locale is one line when the
user set one: a unit that is not the default (Celsius, metric), or a place (a city, a
latitude and a longitude) and a time zone (an IANA name, such as `Europe/Amsterdam`), as the
page's settings keep them for the account. There is no date in the prompt: the `datetime`
tool gives the date and the time, in the user's zone, and converts a clock time between zones.

It is built once, when the session starts, and stored. Later requests are that
same text plus what was said since, byte for byte (JSON is written with sorted
keys): nothing at the start of the conversation changes, so prompt/prefix
caches keep working. A changed `AGENTS.md` or a new month only show up in a
new session, or after `/clear` or `/prompt`. The one thing that rewrites
history is context compaction, and only when the window is nearly full.

### Web and proxies

`fetch` gets a URL (http/https only) and turns HTML into text. `search` asks a
SearXNG instance and returns titles, URLs and snippets; set
`AI_SEARXNG_URL=http://your-searxng:8888` and allow the JSON format in its
settings (`search: formats: [html, json]`). Without that variable the model is
not told about `search`. Both are plain requests in the event loop: several
can be in flight at once (sub-agents), they have a timeout and a size limit,
and ctrl-C ends them.

There are separate proxies, each takes anything curl understands
(`http://host:3128`, `socks5h://host:1080`, `http://user:pass@host:3128`):

| For | Variable | Falls back to |
|-----|----------|---------------|
| the LLM API | `AI_PROXY` | `HTTPS_PROXY`, `HTTP_PROXY` |
| `fetch` | `AI_WEB_PROXY` | `HTTPS_PROXY`, `HTTP_PROXY` |
| `search` (SearXNG) | `AI_SEARXNG_PROXY` | none: it is asked directly |

`none` as a value means no proxy even when the environment has one, e.g.
`AI_PROXY=none` for a local model server next to `AI_WEB_PROXY=http://...`.
`NO_PROXY` is honoured. The API key is never sent with web requests.

### Sessions that are not kept

A start without `AI_SESSION` or `-c` makes up a session (`session-<id>`). When
nothing was said in it, it is removed again at the end, so trying a command or
`-p` with a typo leaves nothing behind. A session you named is always kept.
What a crash leaves (empty made-up sessions older than a day) is removed at
the next start. Sessions with a conversation are only removed when you say so:
`/session delete`, `/session prune`, or `AI_SESSION_KEEP_DAYS=90` to drop
everything unused for 90 days at each start, without asking.

### Sub-agents

With the `agent` tool the model delegates a self-contained task. A sub-agent
has the system prompt of the session and all tools except `agent`, but nothing
of the conversation; its final answer is the tool result. Several `agent`
calls in one answer run at the same time (`AI_MAX_AGENTS`, default 4):

```
///AGENT_f2a8+EO_9d31
List the public subs of utils.pm with one line on what each does.
EO_9d31
AGENT_f2a8
```

With `AI_PROVIDER=flm` there is no `agent` tool: the NPU is kept for voice.

A sub-agent is not a process and not a thread. It is a small state machine:
its request is a curl handle, its bash/perl/grep tools are forked children,
and all of them sit in the same `select()` loop as everything else. Its
thinking is not printed. The status line shows what each agent is doing and how
many tokens it used, and a line per start and tool call is printed
(`AI_AGENT_VIEW`). Transcripts are kept in
`sessions/<name>/agents/`, rewritten after every message, so a stuck agent can be read. A sub-agent stops after `AI_AGENT_MAX_TURNS` tool turns. Sub-agents retry API errors like the main loop,
count for the token usage of the session, and stop on ctrl-C. They watch
their own context window: the output of their older tool calls is cut, then
their oldest steps are dropped; the task always stays.

### Errors, retries, rate limits

A request that fails with a rate limit (429), an overload or server error
(408, 425, 500, 502, 503, 504, 529) or without any HTTP status (network) is
tried again, `AI_RETRIES` times, waiting 2s, 4s, 8s, ... with jitter
(`AI_RETRY_DELAY`). For a rate limit the wait is what the API asks for
(`Retry-After`, `x-ratelimit-reset-*`), up to `AI_RETRY_MAX_WAIT`. Other
errors, and errors after part of an answer arrived, are shown and the chat goes
on. Ctrl-C ends a wait.

In the web interface the retries and the request lines are not on the page:
they are in the server's log (`docker compose logs agent`). Every request to the
model has a `REQUEST` line with its stamp: the UTC time, the user (the account
of the session's project, `local` in the terminal chat) and a checksum (the first
16 hex digits of the SHA-256 of the request body). The same body has the same
checksum, so the time tells the tries apart. When a request fails for good, the
page's error ends with the stamp of its last try, to quote when asking about it.

### Token usage and context

After each answer a line shows the tokens of the request, the total of the
session, how full the context window is and the speed:

```
[tokens: 5210 in + 187 out, session 48213 | context 16% of 32768 | 4.1s, 52.3 tok/s]
```

The numbers come from the API (`stream_options.include_usage`); when it does
not report them they are estimated and marked with `~`. `AI_TOKEN_BUDGET`
stops a session that used that many tokens (`/usage reset` to go on).

When the conversation is over 80% of the context window (`AI_CONTEXT_THRESHOLD`)
after an answer, it is compacted right then, between the turns (`AI_AUTO_COMPACT=0`
to wait until the next request needs it). The same happens before a request that
would be over it. The compaction:

1. the output of old tool calls is cut to its first and last lines,
2. if that is not enough, the older messages are replaced by a summary the
   model writes (or just dropped with `AI_CONTEXT_SUMMARY=0`).

The recent messages stay as they are, everything removed is appended to
`chat.archive` in the session directory, each line with why it left (`compact`, `prune`, `revert`, `redo`, `restart`). The page reads the
whole conversation from the archive and the chat: an earlier-messages button at the top pages back to the start. The window size is `AI_CONTEXT_TOKENS`,
else what the API reports (`context_length` in the model list, `/props` of a
llama.cpp server). When it is unknown, compaction starts when the API refuses a
request as too long. `/compact` does it on demand.

### Adding a tool

Add an entry to `$tools::TOOLS` in `ai.pm` (its `syntax` defines the tag and
the sentinels) and a sub named after the lowercased tag
(`sub mytool_1a2b {my ($t_args) = @_; ...}`) that returns the result or dies.
A tool that needs a child process returns `_run(sub {exec ...})`: that waits
for the main agent and becomes a job in the event loop for a sub-agent. A tool that takes long sets `job => 1` in its entry:
its call answers the job's id (see Jobs in AGENTS.md).

## The broker

`docker compose up -d --build` runs the broker (`docker-compose.yaml`). The broker is the
control plane of the remote agents: it keeps the agents of the users (their enrollment, tags
and token hashes), gives a job to an agent of the job's account that has the job's tags, and
sends the answer back. It runs no program and holds no project.

Every `ai.pl` runs its tools in its own container, the local one of the web interface and a
remote agent alike. A remote agent's project is on its machine, under its `--work` directory,
and the job runs there. The files never pass through the broker.

The broker's Unix socket (`/run/aicli-broker/broker.sock`, in the volume `aicli-broker`) takes
one JSON line per request:

- `exec`: a job for an agent: `project` (`account/project`), `tags` (the agent must have all
  of them), `argv` (a program and its arguments, no shell) and `timeout` (seconds, at most 120).
  The answer comes when the agent has run it: `exit` and `output` (base64).
- `call`: a typed tool of one named agent of the project's account (`agent`, `tool`, `arguments`:
  a JSON object, `session` for the log). The broker checks the arguments against the agent's tools
  and sends the job to that agent; the answer is the tool's `exit` and `output` (base64). See
  "Typed tools" below.
- `remote_tools`: the account's agents, connected or not, with their tools (what the chat's
  `remote_list` shows).
- `enroll_token`, `agents` and `agent_revoke`: a user's enrollment token, the user's agents, a
  revocation. The web interface's agents page uses them through `aicli.sh --broker`.

Anything else is refused. The broker checks the shape of a request; the agent's container is what
limits the programs it runs.

Host setup: set `AI_PROJECTS` (the root of the local ai.pl's projects), `BROKER_UID` and
`BROKER_GID` (the owner of the broker's socket).

## Remote agents

A remote agent is a machine with devices (a Raspberry Pi with a Zigbee stick, an
Arduino bench, a GPU box) that runs `ai.pl --agent` and calls the broker for jobs. The
broker never starts an agent: it has no devices, so the agent is started on its machine,
with the devices it needs, and it connects back.

```
ai.pl --agent --broker https://PUBLIC_DOMAIN/ --name strix \
      --work ~/aicli-work --token TOKEN        # or AI_AGENT_TOKEN in the environment
```

- `--name`: the name the broker knows the agent by (`agents` in `broker.json`).
- The agent runs what the broker sends, in its own container: the container (what is mounted,
  what is installed) is the limit, not a list in the agent's options. A job goes to the agent by
  its tags.
- `--work`: the directory of the projects on the agent (`--work/<project>`). The agent runs
  the job's program there, with no shell. Nothing is checked out for it yet: the directory
  must hold the project.
- `--token`: the agent's own credential (`AI_AGENT_TOKEN`), sent with each request as
  `Authorization: Bearer`. The broker keeps only its SHA-256 (`token_sha256`).
- `--pin sha256//BASE64` (optional): the broker's public key must be this one, on top of the
  normal check of the certificate. A renewal with a new key then needs a new pin.
- `--tools FILE` (optional): the typed tools this agent offers to the chat (see "Typed tools").

The broker side is in `broker.json` (`token_sha256` is `sha256sum` of the token):

```json
"agents": {"strix": {"tags": ["arduino", "gfx1151"], "token_sha256": "..."}}
```

A job names the tags it needs: an agent of the job's account with all of them runs it. The
The broker listens for agents on `AI_BROKER_AGENT_LISTEN`
(host:port) when there are agents. Its requests come through nginx over HTTPS, with the public
certificate; the token is the agent's whole credential.

**Enrollment.** On the web page, "new enrollment token" shows a token once. Enroll the machine once, then
start an agent in any directory. On the machine, in the directory for the agent (a symlink to `agent.sh` in
`~/bin` works too):

```
agent.sh --enroll TOKEN --broker https://PUBLIC_DOMAIN/     # once: the machine, and the agent here
agent.sh                                                    # in any directory, each time
```

Of the host, an agent's container gets its directory only: nothing of your home directory is mounted, also not
read-only (your git name and address go along as environment). The machine's credential is kept in a docker volume
of its own, `aicli-agent-machine` (`AGENT_MACHINE_VOLUME` changes it); a `machine.json` of an older version in
`${XDG_CONFIG_HOME:-~/.config}/aicli` is moved into it at the next start. It is used only by the enrollment step of `agent.sh`: each
start first runs a short container that makes the directory's agent (once), then the agent itself runs
without the machine file and without the token. The name of a directory's agent is `<short hostname>-<directory>`
(with the first 6 hex of the path's hash when another directory has that name); `--name` and `--tags` set it
and the tags (`regular` for bash). The directory is the checkout of the project with its name
(`aicli.git`: `aicli`), or of `agent.sh --project NAME` (kept; `--no-project` forgets it); the account's other projects are
in the home volume, never inside the directory. `agent.sh -d` runs the agent detached (it restarts by itself) and
`agent.sh --stop` stops and removes its container. `agent.sh -h` has the rest.

Restarts and updates (the chat's `restart_agent` tool): the agent exits with 75 to be
restarted, or with 76 to be updated. In the foreground `agent.sh` starts it again with the same arguments: an update
first fetches the newest commit of the project into its own clone (`src/` in `agent.sh`'s config directory, the address from `AICLI_REPO` or
the bake file's default), builds the agent's image from that commit, and runs that clone's `agent.sh` with the original
arguments (without `--build`, `--update` and the enrollment token). A failed update is one line, and the agent starts
again as it was. `agent.sh` uses a private copy of `pods/` and itself for each start (in `XDG_RUNTIME_DIR`, else `TMPDIR` or `/tmp`), so a file the agent changes is
never run. The old image is removed after an update when no other tag has it. A detached agent (`-d`) restarts with
docker's restart policy and does not update.

The server updates an older agent by itself, on by default (`ui.pm` checks each minute, `helpers.pm`
`auto_update_tick`): an agent that is connected, can update (restart 2), is not switched off, and runs another commit
than the server's, with no session or helper task busy there, is asked to update, one agent of an account at a time.
Each agent is asked once per server version (the record is `auto-update.json` in the master's state directory, written
before the request); an update that does not bring it back, or brings back the same commit, stops the automatic updates of
that account for this server version (the `helpers` list says "automatic update failed"). A session open on the agent ends
with a note that it goes on after the update. `agent.sh --no-auto-update` keeps an agent out of that (`--auto-update` puts it
back); the choice is kept for the directory.

The agents keep their state in one docker volume per image, `aicli-agent-<flavor>` (the device images install
programs in the home, so the flavors do not share one), each directory in its own folder of it. Each directory's
container gets `/work` (the directory) and `AI_AGENT_WORK=/work`.

Without docker, `ai.pl` runs the agent itself, with the machine file:

```
ai.pl --enroll TOKEN --machine-file ~/.config/aicli/machine.json --broker https://PUBLIC_DOMAIN/ --tags arduino,gfx1151 --name strix --work /home/agent/work   # once
ai.pl --machine-file ~/.config/aicli/machine.json --tags arduino,gfx1151 --name strix --work /home/agent/work   # each directory's agent
```

`--machine NAME` names the machine (default: the short host name). Without `--machine-file`, `--enroll` makes one
agent with an enrollment token (the older way, one token per agent). `--tags` is required when an agent is made.
The work directory is `--work`, else `AI_AGENT_WORK`, else `$AI_DIR/work`. `AI_DIR` may be several levels
deep. Before it enrolls, `ai.pl` checks that it can keep its credentials (a file written and removed beside
the file) and that it can write in the work directory; when it cannot, it says which directory, the reason and
the owners, and the enrollment token is not used. A machine file that is there is reused: `--enroll` with it
does not use the token. A machine whose enrollment was revoked says so, and its file is removed by hand.

With `--agent` the agent runs at once after the enrollment (one command). Without it, the run ends
after the enrollment. The broker keeps the agent's name, its tags and the hash of its own token (not the token); the
agent keeps its token in `$AI_DIR/agent.json` (mode 0600). After that, `ai.pl --agent ...`
needs no token on its command line. An enrollment token is used once: it enrolls one agent, and a new token (the page) is needed for the
next. Revoking an agent does not make its token usable again. Enrolling again on the same machine (the same volume or the same `$AI_DIR`) reuses the
agent in `agent.json` and makes no second one; a different name or broker is refused. The page lists the agents of the user, with a revoke
for each: a revoked agent's token stops working.

The broker's state file (`AI_BROKER_STATE`, in its own volume) keeps the enrollments over a restart.
nginx sends `/agents/` to the broker without a login: the agent's token is its login, and the
connection is TLS with the public certificate (`--pin` is optional, on top of that).

Not built yet: the checks of a job against its project's owner, the checkout of the project on
the agent, mutating typed tools (with a confirmation on the page), and the device's own workspace for a
project (PLAN.md, "remote agents").

### The tunnel (a chat on an agent)

A chat that runs on a device needs no key there. Its model requests go through the broker to a
host of the same account: an enrolled agent with the tag `tunnel`, started with `ai.pl --tunnel-host`
on the machine that has the provider's key (`AI_LOCAL_SERVER` or a cloud key). The host makes each
request to the provider and sends the answer back in pieces, as it comes, so a streamed answer
reaches the chat as it is written. Nothing is kept of a request once its answer has been read.

```
ai.pl --enroll TOKEN --broker https://PUBLIC_DOMAIN/ --name host1 --tags tunnel   # once
ai.pl --tunnel-host                                                                # the host
```

The agent's own token is its credential, and the broker keeps only its hash.

### A chat on an agent (a project bound to a device)

A project can run its chats on an agent: a device of the same account (a machine with `ai.pl --agent`). Its
chats then run on the device: the session's directory, its files and its bash calls are the device's, under
`--work`. The model requests still go through the tunnel to this server's provider, so the device needs no key
and no provider of its own. Two commands, once and then each time the device starts:

```
agent.sh --enroll TOKEN --broker https://PUBLIC_DOMAIN/     # once: the machine, and the agent in this directory
agent.sh --project NAME                                     # the directory is the checkout of project NAME
agent.sh                                                    # each start, in any directory
```

The work directory of the projects is laid out as `DIRECTORY/<account>/<project>`, one directory per project of
the account; `--work` is the DIRECTORY, else `AI_AGENT_WORK`, else `$AI_DIR/work`. In the pod image,
`AI_AGENT_WORK` is `/work` (the directory `agent.sh` runs in).

A bound project (`--project NAME`, or `AI_AGENT_PROJECT`) is the checkout: its jobs and chats run in the
work directory itself, and every other project of the account runs under the agent's own `$AI_DIR/work`, never
inside the checkout. The bound project is announced to the broker: with no machine named, a chat of that project
uses the one connected agent that has its checkout (the others are named by the machine option). The page shows
the checkout beside the agent. The model's `delete` and `move` tools refuse the workspace's own directory.

The chats of an agent are on by default; `--no-chat` turns them off (the agent then only runs typed tools
and jobs). Then, on the web page, the project's "runs on" choice names the agent (or "this server" to go back).
The page's side is this server (`remote_chat.pm`, `remote_bind.pm`): it opens a session on the agent through the
broker's mailboxes, and keeps a copy of each session's chat and meta in its own session directory. The
conversation is one on both sides: the device takes the server's copy at each open unless its own chat is
ahead of it. A model the page chooses for a session is kept on this server and the device takes it at once.

If the agent is not connected, a message gets a clear failure and nothing runs; a project bound to this
server runs here. When the agent starts again, its sessions end on the page at once: send the message again.

The agent's git and ssh are the device's: an ssh key for git remotes, and `git config user.name` and
`user.email` for commits, are set on the device (the pod image has git and openssh-client, not the keys).
The chat's bash runs under the device's sandbox (`AI_SANDBOX_READ`, `AI_SANDBOX_WRITE`, as on any machine).

Still open: the files of a session exchanged between the two workspaces (the device's work directory and this
server's project), a checkout job, and the jobs and files of a device shown on the page.

### Typed tools

An agent can offer tools to the chat of its account: a tool is a program of the agent with
fixed arguments and typed parameters, never a shell. The file (a JSON list, `--tools FILE`):

```json
[
  {"name": "runner_verify", "description": "check the runners of this machine",
   "program": "gitlab-runner", "args": ["verify"], "timeout": 60,
   "params": [
     {"name": "runner", "type": "string", "flag": "--name", "pattern": "[a-z0-9-]{1,40}",
      "description": "one runner's name; empty for all"},
     {"name": "limit", "type": "integer", "flag": "--limit", "min": 1, "max": 50},
     {"name": "quiet", "type": "boolean", "flag": "--quiet"}
   ]}
]
```

- `program` is a name or a path, run with no shell; the agent's container is what limits it.
- A parameter with a `flag` is passed as `flag value` (a boolean as its flag when true); one
  without is positional, in the order of the list. A string is checked by its `pattern` (the
  default is a plain word) or its `enum`; an integer by `min` and `max`.
- A value never starts with `-`. The argv is built on the agent from the file, never from the chat.
- Mutating tools are not built yet: a `"mutates": true` makes the agent refuse to start.

The agent sends the tools' public form to the broker when it starts (name, description, parameters;
no program, no flags). The broker keeps them in the state file, and checks each call against them;
the agent checks it again. A call runs as one job for the agent it names.

In the web interface the chat has two tools, for a project of an account with a broker:
`remote_list` (the account's agents, connected or not, and their tools) and `remote_call` (the agent,
the tool, the arguments as a JSON object). The session picks the agent on each call. The output of a
call is the result (cut at 64 KB); an exit code other than 0 is an error with the output.

### Restarts and updates of an agent

The chat's `restart_agent` tool restarts an agent of the user (not the machine, and not this server): `machine` names it
(else the agent the chat runs on, else the one connected agent), `force yes` restarts it while a session or a helper runs
there, and `update yes` makes the machine fetch and build the newest version first (minutes). The answer comes when the
agent is back: its version, or why it is not. A restart waits for the agent's running job (60 seconds at most, 10 minutes before an update). A session
on the agent ends with its usual message. An agent started without the new `agent.sh` cannot be restarted: stop it and
start it once. The `helpers` list says each agent's version, and when it is another version than the server's.

### Helpers

A chat of a project on an account can give a task to a helper. A helper is another session of the same project, with its own
history, files and checkout. It runs on this server, or on an agent of the account (`ai.pl --agent`). The chat goes on
meanwhile, and the helper's report comes back into the chat as the result of the task.

You do nothing but enrol the agent. The chat decides when to use a helper. Say what you want in the chat, for example:

- "check that the firmware still builds" (the chat gives it to a helper `builds` at the machine that has the checkout)
- "build it again on the ROCm box" (a machine named by its name or a part of it, or by a tag)
- "why did the build fail yesterday?" (the chat reads the helper's history)

It also works the other way round. When "runs on" is an agent, the chat gives what only this server can do (pictures, sounds,
speech, 3D models, web search: what is set up here) to a helper on "this server".

The machines are chosen like this: a machine named is used, and a helper keeps its own machine. With none named, the one
connected agent is used. When several agents are connected and none is named, the chat is told the list and names one.
A machine can also be named by what it has: a GPU word (`gfx1151`) or a program (`hipcc`) names it when exactly one connected
agent has it. Each agent tells what its machine has when it starts (`about`: the OS, the processor, the cores, the memory in
GB, the GPUs as `gfx` words or NVIDIA names, the programs found on its PATH, the serial devices, the version of ai.pl; no host
name, user name, path or address). The helper tool's text names the connected machines and what they have, once at the start
of a chat's worker, so the model can tell "the agent" from this server. The `helpers` list and the page show the same short form.
A helper's task is queued when the helper is busy, one at a time, at most ten waiting. A stopped agent fails its running task
with the reason; the helper's history is kept, and the next task goes on in it. A task that runs longer than
`AI_HELPER_TIMEOUT` seconds (7200 by default) is stopped.

A new session of the same project finds the helpers, and their last tasks and reports, with the tool `helpers`.

On the page, the helpers of the project stand in a row above the conversation: the chat first, then one tab per helper, with what
it does now (its seconds, what it runs, and a `!` when its last task failed). A click opens the helper's own conversation, live;
write in it there and the box says whom it goes to. `chat` goes back. A helper's task can be stopped from its tab (stop, then yes
or no). A helper is deleted from its tab (delete, then yes or no): its task ends with an error for the chat, and the page goes to the
helper's chat. A helper whose agent is not connected is marked "offline" in the row, and "remove offline (N)" lists all of them (with
the last use) to remove them together. What the user wrote to a helper goes into its report, and a chat is told what was said with a helper at its next message
(a line "told: helper NAME (PLACE)" under that message in the page).

Files go both ways (`helper_files.pm`). The helper tool's `files` names files of the project (comma separated) that the helper
needs: they are copied into its `uploads/` before its turn, and a file that cannot be sent fails the call with its path and the
reason. The helper's report ends with a line `Files: path, path` (or a list under `Files:`), and the files its tools made during
the task count too: they are copied into the chat's `uploads/` and the report ends with `Files here: uploads/name (size)`. A
copy goes piece by piece (256 KB, one at a time) with a checksum; a file is 64 MB at most, a task has 10 files and 200 MB each way,
and a copy with no piece for 60 seconds ends. The destination keeps a file under the next free name and never overwrites one;
names are cleaned to their last part, and links and `.git` are not sent. Chat and helper on the same place share the project's
directory, so nothing is copied.

## The public address (nginx, TLS)

`docker-compose.yaml` runs `broker`, `agent`, `searxng`, `proxy`, and `nginx`. nginx has the
public IPv6 address of `PUBLIC_DOMAIN` on the network `dmz-aicli`, and serves TLS on port
443 with the certificate of certbot. Steps, once:

1. A routed IPv6 prefix for the containers, and its gateway (see `deploy.sh`). The router or
   the host must route that prefix to this host.
2. An `AAAA` record for `PUBLIC_DOMAIN` with the IPv6 address this host uses in that prefix,
   set by hand at the DNS provider.
3. Port 80 and 443 on that address must reach the host (ufw rules for the prefix).
4. `PUBLIC_DOMAIN=… CERTBOT_EMAIL=… AI_PROJECTS=… ./deploy.sh`. It writes `.env` and
   `.agent.env`, looks up the `AAAA` record, creates `dmz-aicli`, gets the
   certificate (certbot runs on the domain's address and answers the HTTP challenge on port
   80, with nginx stopped meanwhile), and starts the stack.
5. The page is at `https://PUBLIC_DOMAIN/?token=...`; the token is in
   `docker compose logs agent` (or `AI_UI_TOKEN` in `.agent.env`).

A redeploy can be started by a file: on the host, `./watch-file.sh .setup-trigger <the host's wrapper> up -d --build
--force-recreate` in the checkout runs that command each time `.setup-trigger` appears (`touch .setup-trigger`), and
logs each run to `watch-file.log` (its start, the command's output, `done, exit N`). `watch-file.sh [-i SECONDS] [-l LOG]
FILE COMMAND [ARGS...]` works for any command: the file is taken before the command starts, so a touch during a run starts
the next one, and a failed run is logged and the watch goes on. A running watcher keeps the copy of the script it started
with.

The certificate lasts about 90 days. `DO_CERTBOT=1 ./deploy.sh` renews it when it is due
(run it from cron every few weeks, or by hand).

Only nginx is on the public network `dmz-aicli`. The agent, the broker, searxng, and the proxy
are on `aicli-net` and have no public address. The agent listens in its container only (nothing is
published); nginx sends the event stream without buffering, and takes a request body of up to 64 MB (an upload: the
agent's own limit, `MAX_UPLOAD`; the agent keeps smaller limits for its other routes).

The agent's settings for this are set by `docker-compose.yaml` from `.env`: `AI_GATE_SECRET` (made by `deploy.sh`, shared
with nginx: a request with it in `X-Aicli-Gate` was checked by the login, `/_gate`), `AI_PUBLIC_DOMAIN` (the public
address the agent prints and shows as a QR code at its start, `https://PUBLIC_DOMAIN/?token=...`) and `AI_BROKER_SOCKET`
(the broker's Unix socket; without it, `/run/aicli-broker/broker.sock` when that is a socket).
Searxng for other tools is at `https://PUBLIC_DOMAIN/searxng/` with `SEARXNG_API_TOKEN` as
`Authorization: Bearer`.

The FastFlowLM API (the NPU: the model list, chat and speech recognition, `flm` in docker-compose.yaml)
is at `https://PUBLIC_DOMAIN/api/flm/`, e.g. `/api/flm/v1/models`, `/api/flm/v1/chat/completions`,
`/api/flm/v1/audio/transcriptions`. It takes a token of the user's, made on the page ("new API token",
a week) or with `POST /auth/api/token?aud=flm` after a login, sent as `Authorization: Bearer`.
The token is not the login cookie and no login cookie works there.

A model server on the host (for example `AI_LOCAL_SERVER`) is reached by its address on
the host, and the host's firewall must allow the agent's network to reach its port (ufw).

## Logins

Behind nginx, every page but the login page goes through the auth service (`auth.pl`, the container `auth`). It checks
a local account of its container with PAM and sets a cookie, `__Host-aicli_jwt` (an RS256 JWT with the user, the account ID,
the roles: the groups `aicli-*` of the account). A login lasts a week idle and a month at most (a token is renewed in
its second half); logout ends it, and so do `user del` and `user passwd` for every session of the user.

The web interface needs the role `aicli-user` (or `aicli-operator`). An account without one can log in but gets a page
that says so; `user role add NAME aicli-user` lets it in, without a new login.

The accounts are made and changed in the container:

```
docker compose exec -it auth perl /usr/local/lib/aicli/auth.pl user add NAME aicli-user
auth.pl user add NAME [ROLE...] | passwd NAME | del NAME | list
auth.pl user role add|remove NAME ROLE
auth.pl user totp NAME          the two-step login: shows a QR code and the secret, kept once the app's code is right
auth.pl user totp off NAME      the two-step login off (a lost phone: off, then totp again)
auth.pl user unlock NAME        forget the failed tries of an account
auth.pl user email NAME ADDRESS the account signs in with Google or GitHub as this address
auth.pl user email off NAME
```

A password is set by `auth.pl` itself (asked twice): at least `AI_AUTH_MINLEN` characters, printable, not the name.

- **Two-step login**: a 6-digit code of an authenticator app (TOTP), asked after the password. It is set up on the
  terminal (`user totp`) or on the page: the menu's "set up two-step login", within five minutes of a sign-in
  (`AI_AUTH_FRESH`). The secrets are kept encrypted (`AI_AUTH_TOTP_KEY`, made by `deploy.sh`); without the key no login
  is accepted while the file is there. The server's clock must be right.
- **Another device**: the menu's "log in on another device" shows a QR code (a link valid for two minutes, used once);
  the phone opens it and logs in with the account's code. It needs the two-step login: a stolen session alone must not
  be enough.
- **Google and GitHub**: a button on the login page signs in an account whose stored address (`user email`) is one the
  provider has verified; the provider's own two-step is the second step (GitHub's is only as strong as the account's
  GitHub setting). Off unless the client is set: `AI_AUTH_GOOGLE_CLIENT_ID` and `AI_AUTH_GOOGLE_SECRET`, or
  `AI_AUTH_GITHUB_CLIENT_ID` and `AI_AUTH_GITHUB_SECRET`, in `.env` (compose sets the callback addresses from
  `PUBLIC_DOMAIN`).
- **Brute force**: an account waits after 5 failed tries (`AI_AUTH_FAIL_LIMIT`), from a minute (`AI_AUTH_LOCK_BASE`)
  doubling to half an hour (`AI_AUTH_LOCK_MAX`); a quiet day (`AI_AUTH_FAIL_RESET`) or a success starts again. A source
  address waits after 20 failures in 15 minutes (`AI_AUTH_SOURCE_LIMIT`, `AI_AUTH_SOURCE_WINDOW`). A try that waits is
  answered 429 with `Retry-After`, and the page shows the wait. The waits survive a restart. nginx keeps its own limit of
  5 logins a minute per address in front.
- **API tokens**: the page's "new API token" (or `POST /auth/api/token?aud=flm`) makes a token for `/api/flm/` (a week,
  `AI_AUTH_API_LIFETIME`), ended by the logout of its login.

| Variable | Description | Default |
|----------|-------------|---------|
| `AI_AUTH_LIFETIME` | seconds a login lasts idle | 604800 |
| `AI_AUTH_SESSION_MAX` | seconds a login lasts at most | 2592000 |
| `AI_AUTH_MINLEN`, `AI_AUTH_ROUNDS` | a password's length; the rounds of its SHA-512 crypt hash | 10, 100000 |
| `AI_AUTH_FRESH` | seconds after a sign-in in which the two-step login can be set up on the page | 300 |
| `AI_AUTH_TOTP_KEY` | the key of the two-step secrets (64 hex digits) | made by `deploy.sh` |

## Configuration

Environment variables, or `AI_...=value` lines in `~/.aicli/config`:

| Variable | Description | Default |
|----------|-------------|---------|
| `AI_API_KEY` | API key | required, except for local servers |
| `AI_API_KEY_<NAME>` | a key of another provider, e.g. `AI_API_KEY_OPENAI`, `AI_API_KEY_OPENROUTER`: its models join the one list (`provider/id`) and the chat can switch to them | none |
| `AI_PROVIDER` | `cerebras`, `openrouter`, `nvidia`, `openai`, `anthropic`, `lemonade` | detected from the key prefix |
| `AI_LOCAL_SERVER` | URL of an OpenAI compatible server, instead of a provider | |
| `AI_MODEL` | model for sessions without their own; when none is set, the first model of the provider's list is used (not saved) | the first of the list |
| `AI_SESSION` | session name | new `session-<uuid>` |
| `AI_SESSION_KEEP_DAYS` | at start, remove sessions not used for that many days, without asking; also the default of `/session prune` | never |
| `AI_PROMPT_TEMPLATE` | `default` (chat), `coder` (with tools) or `perl` (a Perl developer with the tools), a file in `ai/` | `default` |
| `AI_PROMPT_TEMPLATE_FILE` | a system prompt file of your own | |
| `AI_CONFIG` | the file of `AI_...=value` lines read at start | `~/.aicli/config` |
| `AI_CLEAR` | start with an empty conversation and a fresh system prompt | 0 |
| `AI_TOKENS` | max tokens per answer | 100000 (8192 with `AI_PROVIDER=flm`) |
| `AI_TEMPERATURE`, `AI_TOP_P`, `AI_TOP_K`, `AI_MIN_P` | sampling | 0.6, 0.95, 20, 0.0 |
| `AI_MAX_TURNS` | max requests per input (tool loop), 0 = no limit | 200 |
| `AI_LOOP_LIMIT` | stop an input after this many turns in a row whose results are the same errors (a stuck model), 0 = never | 4 |
| `AI_AGENT_MAX_TURNS` | max tool turns of one sub-agent, 0 = no limit | 20 |
| `AI_MAX_AGENTS` | sub-agents working at the same time (no sub-agents with `AI_PROVIDER=flm`) | 4 |
| `AI_AGENT_VIEW` | 0: no line per sub-agent start and tool call | 1 |
| `AI_RETRIES` | retries of a failed request | 4 |
| `AI_RETRY_DELAY` | first backoff delay in seconds, doubles every retry | 2 |
| `AI_RETRY_MAX_WAIT` | longest wait a rate limit may ask for, in seconds | 120 |
| `AI_CONTEXT_TOKENS` | context window of the model, 0 = no context management | from the API |
| `AI_CONTEXT_THRESHOLD` | compact when the conversation is over this part of the window | 0.8 |
| `AI_CONTEXT_SUMMARY` | 0: drop old messages instead of summarizing them | 1 |
| `AI_SUMMARY_CHUNKS` | most pieces the older part is summarized in, one request each | 8 |
| `AI_RECORDER` | recorder program for `/voice` (pw-record, PipeWire) | pw-record |
| `AI_ASR_URL` | OpenAI compatible transcription endpoint of the web page's live mic (its stream routes sit beside it: rocm-inference `--nemotron`) and, unless `AI_ASR_FILE_URL` is set, of `/voice` (FastFlowLM: `http://localhost:52625/v1/audio/transcriptions`) | none: no voice |
| `AI_ASR_FILE_URL` | the recognizer of a recording as a whole file: `/voice`, the `transcribe` tool, the mic's speech models (FastFlowLM's whisper-v3:turbo: `http://localhost:52625/v1/audio/transcriptions`) | `AI_ASR_URL` |
| `AI_ASR_MODEL` | model name sent to the transcription endpoint (on the page, the speech model chosen in the settings wins over it) | whisper-v3:turbo |
| `AI_ASR_LANGUAGE` | language of the speech sent to the transcription endpoint, a code such as `en` or `nl`; `auto` (or empty) sends none and the recognizer detects it (on the page, the language chosen in the settings wins over it; the live mic sends the same language with its stream) | en |
| `AI_ASR_PROMPT` | words for the recognizer to spell as given, e.g. `Code me, Perl` (sent with every recognition) | none |
| `AI_VOICE_SECONDS` | length of a timed `/voice` recording, in seconds (no terminal, or `/voice <seconds>`) | 5 |
| `AI_VOICE_PAUSE` | silence after speech that ends a push-to-talk recording, in seconds | 1.2 |
| `AI_JOB_TURNS` | results that wake an idle web chat in a row without a message of the user (a job's result starts a turn); the rest wait for the user's next message; 0: never wake it | 3 |
| `AI_MODELS_MAX_AGE` | seconds after which the server's model list is asked for again (on the completion of `/model`, when a tool looks for a model by its capability, and for the web page's model list when a page loads), so a model copied to the server is offered without a restart; `0` every time, `off` never (the list of the start) | `60` |
| `AI_JOB_HISTORY` | archived jobs kept per session (the newest; the file `jobs` of the session) | 200 |
| `AI_VOICE_MAX` | longest push-to-talk recording, in seconds | 60 |
| `AI_AUTO_COMPACT` | compact right after an answer when the conversation is over the threshold; 0: only before a request | 1 |
| `AI_THINKING` | the reasoning of the model: `on`, `off`, a level (`low`, `medium`, `high`: the request's `reasoning_effort`, OpenRouter's `reasoning.effort`) or a token budget; `/thinking`, the web menu and the model's `thinking` tool set it per session, the web settings per account (the session's wins over the account's, and both over this) | a local server: a budget of 2048 tokens; others: their default |
| `AI_TOKEN_BUDGET` | max tokens a session may use | no limit |
| `AI_USAGE` | 0: don't ask the API for token usage | 1 |
| `AI_SHOW_USAGE` | 1 shows the usage line after each answer, 0 hides it | shown, except while the footer is on |
| `AI_STATUS` | `bar`: footer at the bottom; `line`: one line at the cursor; 0 switches the status off | `bar` |
| `AI_GLYPHS` | `unicode` (spinner, `│`, `…`, `↑↓`, `Σ`) or `ascii` (`\|`, `...`, `in:`, `out:`, `sum:`); default from the locale: UTF-8 gets unicode | from the locale |
| `AI_TOOL_DISPLAY` | `brief`: a line per tool call and the start of its result; `full`: everything | `brief` |
| `AI_TOOL_LINES` | lines of a tool result shown with `brief` | 8 |
| `AI_SHOW_DIFF` | 0: no diff after a file change | 1 |
| `AI_DIFF_LINES` | max lines of a diff | 40 |
| `AI_UNDO_MAX_SIZE` | files bigger than this (bytes) are changed without an undo copy | 8000000 |
| `AI_WORKSPACE` | directory the file tools are confined to, `none` for no limit | start directory |
| `AI_WORKSPACE_ALLOW` | more directories the file tools may use | |
| `AI_SANDBOX` | kernel sandbox (Landlock) for bash/perl/grep: `auto` (when the kernel has it), `on` (or no tool runs), `off` | `auto` |
| `AI_SANDBOX_WRITE` | more paths those tools may write to, e.g. `/dev/ttyACM0 /sys /proc` | |
| `AI_SANDBOX_READ` | limit what they read: `system`, or more paths besides the system | read everything |
| `AI_PROJECT_FILE` | project instruction files to add to the system prompt, empty for none | `AGENTS.md` |
| `AI_PROJECT_FILE_MAX` | max bytes taken from such a file | 32768 |
| `AI_THINKING_VIEW` | how the thinking is shown: `spin` (a spinner in the status line, and how long it took), `text` (streamed in its color), `off`; `/thinking-view` changes it for the run | spin |
| `AI_SHOW_THINKING` | 0 hides the thinking (the same as `AI_THINKING_VIEW=off`) | 1 |
| `AI_TOOL_TIMEOUT` | seconds for a bash/perl/grep tool (and a job tool without a limit of its own), 0 = no limit | 120 |
| `AI_<TOOL>_TIMEOUT` | seconds for the program of a job tool, by its name in capitals (`AI_CONVERT_TIMEOUT`), 0 = no limit; only tools that run as jobs | the tool's own (`convert`: 600), else `AI_TOOL_TIMEOUT` |
| `AI_TOOL_MAX_OUTPUT` | max bytes of a tool result, the middle is cut out | 65536 |
| `AI_TOOL_INLINE` | the web page: a tool's whole output up to this many bytes goes with its event; a bigger one is kept in the session's `outputs/` and fetched when it is opened | 65536 |
| `AI_TOOL_OUTPUT_MAX` | the largest output kept in `outputs/` for the web page, the middle of a bigger one is cut out | 16777216 |
| `AI_DEVEL_CACHE` | the folder of the `devel` lists made when the image was built (one file per language; bash's is never taken from it) | `/usr/share/aicli/devel` |
| `AI_TOOL_ENV` | extra environment variables to pass to tools | |
| `AI_PERL_SAFE` | perl tool in a `Safe` compartment: `1`, or extra opcodes like `:filesys_read` | off |
| `AI_MARKDOWN` | draw the markdown of the answer (on a terminal only); 0 keeps it as written | on a terminal |
| `AI_TOOL_CALLS` | `native`: tools sent with the request, calls as the server parses them; `text`: the tool syntax in the prompt | native |
| `AI_VISION` | offer the `image` tool, so the model gets pictures: `1` always, `0` never; unset, when the server's model list has a model with the capability `vision`. Only with a model that takes pictures | unset |
| `AI_IMAGE` | offer `generate_image` (with `AI_IMAGE_URL`): `1` always, `0` never; unset, when the server's model list has a model with the capability `image` | unset |
| `AI_AUDIO` | offer `generate_audio` (with `AI_AUDIO_URL`): `1` always, `0` never; unset, when the server's model list has a model with the capability `audio` | unset |
| `AI_IMAGE_MAX` | largest picture the `image` tool sends, in bytes; a bigger one is made smaller (0 for no limit) | 5242880 |
| `AI_CONVERT_MAX` | largest input of the `convert` tool, in bytes (0 for no limit) | 52428800 |
| `AI_OPENSCAD` | the OpenSCAD program of the `openscad` and `openscad_fit` tools (a version of 2024 or later, for pictures without a display) | `openscad` on the PATH |
| `AI_STL2GOO` | the stl2goo program of the slice tools (stl-slicer's `bin/stl2goo`) | `stl2goo` on the PATH |
| `AI_STL_STRENGTH` | the stl-strength program of `strength_check` (stl-slicer's `bin/stl-strength`) | `stl-strength` on the PATH |
| `AI_STL2GOO_PROFILES` | stl2goo's profile folder (`STL2GOO_PROFILES` in its child only) | stl2goo's own `profiles` |
| `AI_IMAGE_URL` | base address of the image service for `generate_image`, as the agent reaches it (e.g. `http://host:8000`); empty: no tool | none |
| `AI_IMAGE_TIMEOUT` | seconds to wait for a picture (the service makes one at a time; a qwen-image-1 job is given up on after this, and the service is asked to stop it; a service that is away, restarting for example, is asked again until then) | 3600 |
| `AI_IMAGE_POLL` | seconds between the state polls of a qwen-image-1 job, which is followed until its PNG is written | 5 |
| `AI_IMAGE_PROXY` | proxy for the image service; `none` or empty: none | none |
| `AI_SPEECH_URL` | base address of the speech service for `speech`, as the agent reaches it (e.g. `http://host:8000`); empty: no tool | none |
| `AI_SPEECH_TIMEOUT` | seconds to wait for speech | 3600 |
| `AI_SPEECH_PROXY` | proxy for the speech service; `none` or empty: none | none |
| `AI_AUDIO_URL` | base address of the audio service for `generate_audio`, as the agent reaches it (e.g. `http://host:8000`); empty: no tool | none |
| `AI_AUDIO_TIMEOUT` | seconds to wait for a clip (about 50 seconds for 5 seconds of sound; the clip is a job of the service, and the service is asked to stop it after this; a service that is away is asked again until then) | 3600 |
| `AI_AUDIO_POLL` | seconds between the state polls of a clip's job, which is followed until its WAV is written | 5 |
| `AI_AUDIO_PROXY` | proxy for the audio service; `none` or empty: none | none |
| `AI_OCR` | offer `ocr` with the OCR model: `1` always, `0` never; unset, when the server's model list has a model with the capability `ocr` | unset |
| `AI_OCR_URL` | base address of the OCR service for `ocr`'s model, as the agent reaches it (e.g. `http://host:8000`); empty: `AI_IMAGE_URL` (the same service), empty too: no model | empty |
| `AI_OCR_MODEL` | the OCR model of `ocr` when the server has more than one (on the page, the OCR model chosen in the settings wins over it; the setting is shown when there is a choice); one the server does not list: its first | the first listed |
| `AI_OCR_TIMEOUT` | seconds to wait for a picture's text (the service is asked to stop the job after this; a service that is away is asked again until then) | 3600 |
| `AI_OCR_POLL` | seconds between the state polls of an OCR job, which is followed until its text is there | 5 |
| `AI_OCR_PROXY` | proxy for the OCR service; `none` or empty: none | none |
| `AI_3D` | offer `generate_3d` (with `AI_3D_URL`): `1` always, `0` never; unset, when the server's model list has a model with the capability `3d` | unset |
| `AI_3D_URL` | base address of the 3D service for `generate_3d`, as the agent reaches it (e.g. `http://host:8000`); empty: no tool | none |
| `AI_3D_TIMEOUT` | seconds a model may take before the job is given up (it is cancelled in the service) | 3600 |
| `AI_3D_POLL` | seconds between two questions for the state of the job | 5 |
| `AI_3D_MAX` | largest picture `generate_3d` sends, in bytes (0 for no limit); the web server in front of the service may take less (nginx's `client_max_body_size`, the picture in base64 is a third bigger): its 413 is an error with the picture's size and the advice to shrink it with `convert` | 20000000 |
| `AI_IMAGE_MAX` | largest picture `generate_image` sends for an edit (`image`), in bytes (0 for no limit); the web server in front of the service may take less: its 413 is an error with the picture's size and the advice to shrink it with `convert` | 20000000 |
| `AI_3D_PROXY` | proxy for the 3D service; `none` or empty: none | none |
| `AI_ASR_TIMEOUT` | seconds `transcribe` waits for the text | 600 |
| `AI_ASR_MAX` | largest sound file `transcribe` sends, in bytes (0 for no limit) | 100000000 |
| `AI_RAW` | use `/v1/completions` with a prompt built here (qwen only) | off |
| `AI_DIR` | base directory | `~/.aicli` |
| `AI_PS1`, `AI_PS2` | input prompts | |
| `AI_PROXY` | proxy for the LLM API, `none` for no proxy | `HTTPS_PROXY`, `HTTP_PROXY` |
| `AI_WEB_PROXY` | proxy for `fetch` and the page's place look-up, `none` for no proxy | `HTTPS_PROXY`, `HTTP_PROXY` |
| `AI_GEO_URL` | the geocoder of the page's "look up" (a Nominatim search, OpenStreetMap) | `https://nominatim.openstreetmap.org/search` |
| `AI_GEO_USER_AGENT` | the User-Agent the geocoder gets (it asks for one that names the application) | `aicli/1.0` |
| `AI_POSITION_MAX_AGE` | seconds a device position (the page's "use my position") counts for the location tool | `3600` |
| `NO_PROXY` | hosts that are reached without proxy | |
| `AI_SEARXNG_URL` | SearXNG instance for the `search` tool | no search |
| `AI_SEARXNG_PROXY` | proxy to reach the SearXNG instance | direct |
| `AI_SEARCH_RESULTS` | results per search | 8 |
| `AI_WEB_TIMEOUT` | seconds for a web request | 30 |
| `AI_WEB_MAX_SIZE` | max bytes of a fetched page, the rest is cut | 2000000 |
| `AI_WEB_SAVE_MAX` | max bytes of a file `fetch` saves (`output`); a larger one is refused, never saved in part | 20000000 |
| `AI_WEB_MAX_TEXT` | max bytes of a fetched page's text given to the model (its head is kept, at a space, and the cut is said); a page stays in the chat, and a large one makes the prefill long. 0: no cut | 20000 |
| `AI_WEB_USER_AGENT`, `AI_WEB_LANGUAGE` | User-Agent and Accept-Language of `fetch` | |
| `DEBUG`, `AI_LOG` | debug logging, and a file for it | 0, stderr |
| `AI_UID`, `AI_GID`, `AI_GROUPS` | started as root (docker): the user, group and supplementary groups to become | `UID`/`GID`, else 1000; the groups of the process |

With `AI_PROVIDER=local` (or `AI_LOCAL_SERVER` with no provider name) the sampling values you do not set are only fallbacks: the
model's own value in its file wins, and a value you set is always sent. The local server also stops a reply that repeats itself
without end (finish reason `length` with `finish_detail` of type `repetition`): that is not an error and is not asked again, unless the
model got stuck in its thinking first: then it is asked once more with thinking off, and a note says so. The
conversation keeps one copy of the repeats, a half-written tool call is not run, and a note says so.

`perl ai.pl --help` and `ai.pl -man` have the full reference.

## Project structure

- `ai.pl` - entry point: options, drop privileges, POD
- `ai.pm` - chat loop, streaming, retry, usage, context, commands, sessions, sub-agents, providers, prompt, tools, speech
- `utils.pm` - the event loop (curl multi, child pipes, keyboard watch, timers in one `select()`), `fork_run()`, logging
- `tui.pm` - the screen: the status footer (scroll region) or the status line
- `md.pm` - markdown of the answer, drawn line by line
- `highlight.pm` - syntax colours for code: the answer's code blocks in the terminal and the diffs (the page has its own copy of the rules, `ai/ui/highlight.js`)
- `live_speech.pm` - `/live`: a WAV file's audio to the speech server's live stream (the pending audio in each push), and its events back (the words, their replacements and removals, the done text)
- `ai/` - system prompt templates (`default`, `coder`)
- `aicli.sh`, `Dockerfile`, `docker-bake.hcl` - docker wrapper, image, and the bake file for it
- `t/` - tests
- `PLAN.md` - open work and ideas
- `AGENTS.md` - notes and rules for (AI) contributors

## Tests

```bash
prove -I. t
```

Run them with `prove -I. t`. The LLM is scripted in the tests. `t/45_http_e2e.t` runs the real HTTP code
against a small fake server (and `ai.pl` itself as a process), it is skipped
without a curl module.

`t/97_live.t` talks to a real model, when one is given. It is skipped otherwise:

```bash
AI_LIVE_SERVER=http://localhost:8001/v1 AI_LIVE_MODEL=qwen3:4b prove -I. t/97_live.t
AI_API_KEY=... AI_LIVE_MODEL=... prove -I. t/97_live.t      # a cloud provider, by its key
```

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.
