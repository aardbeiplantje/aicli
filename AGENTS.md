# AI-CLI: notes for agents and contributors

## What this is

AI-CLI is a coding agent for the command line, in Perl: an interactive chat
with an LLM that runs tools (file tools, bash, perl, grep, sub-agents) and
feeds the results back to the model in a loop. Same idea as pi, hermes or opencode, but
small and Perl-ish: `fork()`, `exec()`, `eval`/`Safe`, `select()`, libcurl.

## Rules

These are requirements, not suggestions.

- **No branches unless explicitly asked.** Work on `main`: commit there and
  push there. Don't create a feature branch, a pull request or a worktree on
  your own, also not "to be safe". When a branch was asked for and is merged,
  delete it, locally and on the remote.
- **No Perl threads.** Never `use threads`, `threads::shared`, `Thread::Queue`
  or anything built on ithreads.
- **Fork only when needed**: to run something that must be isolated from the
  chat process (model-written code, external programs). Don't fork for
  concurrency: a sub-agent is not a process, a file tool is not a process.
- **One event loop, async by design**: everything that waits is registered in
  `package loop` (`loop::http`, `loop::spawn`, `loop::timer`) with a callback,
  and one `select()` drives it all: curl multi (`Net::Curl::Multi` or
  `WWW::Curl::Multi`) for HTTP, pipes for children. Never a blocking read, a
  blocking `perform()` or a `sleep`: a wait is `loop::run(sub {...})`, so other
  transfers, the status line, timeouts and ctrl-C keep working.
- **Callbacks don't block**: code called from the loop (`on_done`, `on_data`,
  timers) must not call `loop::run`, `utils::http` or `utils::fork_run`. It
  registers the next thing and returns (see `package agent`).
- **Children only through the loop**: `loop::spawn()` / `utils::fork_run()`
  give the child its own session, a clean environment, captured output, a
  timeout and abort handling. No backticks, `system()` or piped `open()`.
- **File tools stay in the workspace**: every path a file tool takes from the
  model goes through `tools::_path()` first (`nofollow => 1` when the tool
  acts on the entry itself: delete, move). A new file tool that skips it is a
  hole. Forked tools are confined by the kernel instead (`package sandbox`).
- **File tools are Perl**: reading, writing, editing, deleting, moving,
  listing files is done in-process with Perl, never by shelling out. Only
  what the model explicitly asks a shell for (`bash`, `grep`) is a process.
- **Never rewrite the start of a conversation**: the system prompt is built
  once per session and stored (`system_prompt()` at `init_session`, `/clear`,
  `/prompt`); every request must be the previous one plus new messages, byte
  for byte, or the prefix cache of the API is lost. No timestamps, counters or
  re-read files in the system prompt or in old messages, JSON stays canonical
  (`$::JSON`). The prompt has no date: the `datetime` tool gives it, so the start of a request does not change with
  the month. The user's locale (units and place) is one line of the prompt, kept per account.
  Context compaction is the only exception, and only when it is needed.
  `t/90_prompt_display_undo.t` checks this on the raw request bytes.
- **What the model gets and what the user sees are separate**: display code
  (brief tool lines, diffs, status) never changes the stored messages.
- **Terminal output goes through the status line**: call `$ai::TUI->clear()`
  before printing while the loop may be running, or the line is garbled.
- **A forked child ends with `POSIX::_exit()`**, never `exit`: END blocks and
  destructors of the chat (terminal cleanup) must not run in a child.
- **No secrets to children**: `AI_*` variables and the API key stay in the chat
  process (`utils::tool_env()`, `@utils::CHILD_INIT`). The exception is a session
  worker (`worker.pm`, forked by the master of the web interface): it is a chat
  and holds the key to make requests, so it is marked as one. Tool children
  (`bash`, `perl`, `grep`, sub-agents' tools) never get the key, and no process
  of the chat is readable through `/proc` by them: the chat and its workers are
  `sandbox::not_dumpable()` (`/proc/<pid>/environ` is root's), since `%ENV` is
  cleared but the process's own environment still holds the key.
- **Children get a curated environment, every time**: `utils::fork_child()` is
  the only `fork()`, and it sets `%ENV` to `utils::tool_env()`, an allow-list
  (PATH, HOME, TMPDIR, LANG, the runtime variables of the recorder, `GIT_*`,
  `AI_TOOL_ENV`), before the worker runs. A new child goes through it and never
  inherits the parent's `%ENV`. What one program needs beyond the list is set in
  its own worker, after the fork (ImageMagick: `MAGICK_CONFIGURE_PATH`,
  `MAGICK_TEMPORARY_PATH`), and never in the parent. The list is a guess of
  what the programs need, see PLAN.md.
- **The chat must survive**: a failing request, tool or command prints an
  error and returns to the prompt. No `die` may escape to the top.
- **Few dependencies**: core Perl plus `JSON::XS`, `Net::Curl` (or
  `WWW::Curl`), `Term::ReadLine::Gnu`. `Data::UUID` is optional. Ask before
  adding a CPAN module. `Net::SSLeay` (Debian `libnet-ssleay-perl`) is loaded
  only for the web interface over https (`--tls-cert`). The image also has `PDL` and `Audio::Wav` (Debian
  packages) for the `perl` tool, and the `lame` MP3 encoder; aicli itself does
  not load them.
- **Keep the docs in sync**: they describe what the code does, not what is
  planned (that is PLAN.md). What is supported goes in the doc of its reader:
  README.md for using and setting it up (features, tools, settings), the POD in
  `ai.pl` for `--help` (options, commands, the chat's settings) and
  ARCHITECTURE.md for the design. This file has the rules, the map of the code,
  and the notes for whoever works on this next ("Status": what is checked and
  what is not), not in a file of their own (there was a MEMORY.md, it is part
  of this file now). A change with a feature updates the doc it belongs in.
- **stdout is the conversation**: messages, errors and the debug log go to
  stderr through `log::error` / `log::info` (`AI_LOG` for a file), never
  `print`. `log::notice` is for facts about the running process that help when
  it hangs or misbehaves (the provider and endpoint, the model request before it
  is sent, the model count, the listener's address): written by the web
  interface (`--ui`) and with `DEBUG`, not by the terminal chat at its start
  (`t/15_logging_privileges.t` keeps that stderr quiet). `log::info` is only
  with `DEBUG` or `--debug`. Every model request is stamped (`ai::request_stamp()`:
  UTC time, the user, a checksum of the body) in its `REQUEST` lines, and the
  retries of a web turn are in that log, not on the page (`ai::chat_completion`);
  the page's error for a failed request ends with the stamp of its last try.
  `ai.pl -p` in a pipe must give the answer
  and nothing else.
- **Tests**: `prove -I. t` must pass. Add tests with every change, the LLM is
  scripted (`t/lib/TestAI.pm`) or faked (`t/lib/FakeLLM.pm`).

## Status

What is built is described in README.md (use and settings), ARCHITECTURE.md (design) and the POD of `ai.pl`; what is
open is in PLAN.md. This section is what has been checked, what has not, and the lessons that cost time. (It replaces
MEMORY.md, the notes of a single-file `ai.pl` of September 2025.)

Checked, and how:

- Everything has tests (`prove -I. t`) against a scripted or fake LLM. Real models: llama.cpp, FastFlowLM on the NPU,
  NVIDIA's cloud API in real use, rocm-inference on the host. Cerebras, OpenRouter and Anthropic: scripted tests only.
- nginx (2027-01-01): the template in a real nginx 1.30 with `auth.pl`, the page and headless Firefox: the security policy blocks nothing of the
  page and stops an inline script, the no-role page, the limits, the log. Live after the deploy: the login page, its script, the policy and the
  redirect to the login. Not checked live: a password, Google or GitHub login under the new cookie name, and the live mic.
- The web page: socket pairs, `ai.pl --ui` as a child, curl, `openssl s_client`, and headless Firefox (Playwright,
  `tools/ui-check/`, see "Testing the page in a browser"): the revert, restart and redo buttons, the menus, the settings,
  uploads and the camera, the files of a call, the jobs panel, the live mic in four modes (with the fake microphone and
  the stand-in audio graph, 2026-12-14). On a phone: the QR code opens the page and the token cookie holds (`Strict` was
  not sent after a link from another app: the page answered 401, hence `SameSite=Lax`).
- A 3D job works end to end (the user's check, 2026-12-05).
- The login: the RFC vectors of HOTP and TOTP, the live `auth.pl` with the login page in headless Firefox through a node
  proxy (its PAM refusing: the waits, their text, the code field), a restart keeping a wait, the QR login with its code
  (`t/194`, and the phone's page in Firefox). Google and GitHub with stubbed endpoints and a stand-in curl.
- The slice tools with the real `stl2goo` (a 10 mm cube through inspect, plan and export, `t/206`), also built as the Dockerfile builds it (its step run in a shell here, 2026-12-26); the image's build itself not yet.

Not checked yet:

- The tests with `Net::Curl` (the preferred module; the image has `WWW::Curl`), a real proxy and SearXNG, the privilege
  drop as root with a user other than 1000.
- Voice in a real terminal (Esc cancel and the level meter not seen); `/live` and the page's live mic against the served
  recognizer's live streams, and with a real microphone; the speech language with real speech since it is sent.
- In a real desktop browser: both looks and themes, the microphone, the thinking block, the TLS trust prompt; the 3D view
  draws nothing in the sandbox (no WebGL), its parsers are tested with node (`t/158`).
- A real login with a password and a code on the host, the page's text for a wait of minutes, nginx's
  `limit_req_status 429`, a real Google client or GitHub app, the QR flow on a real phone with the host's accounts.
- The remote agents' typed tools against a real device.

Lessons:

- A worker under `AI_SANDBOX_READ` cannot read the state directory: reading the account's files at each use gave the
  defaults with no error (the thinking "off" ignored, the clock in the machine's zone, no place). Read what a worker
  needs before its sandbox closes (`worker::read_account`).
- flm ignores the speech model it is sent and lists only chat models (checked 2026-12-07); its model is
  `whisper-v3:turbo`, not `whisper-large-v3-turbo`. A request with no `language` was heard as Icelandic: the page's mic
  sends the account's language (`en` by default).
- The live mic: a push per 80 ms piece fell seconds behind (each a connection), so a push takes all the audio that came
  meanwhile (at most `$PUSH_MAX`); a revise window of 32 s fell behind on long speech (now 8 s). The recognizer falls
  behind while the GPU runs a chat's prefill (12 s of audio took 30 s during a 13,892-token prefill), hence the fetch's
  `AI_WEB_MAX_TEXT`.
- An old session's stored prompt ended with `Current date: <month>`, and the model took it for today:
  `ai::drop_prompt_date` takes that line off as the chat is read. The prompt has no date now (the `datetime` tool).
- `pam_faillock` and `pam_google_authenticator` do not fit `auth.pl`'s throttle (see ARCHITECTURE.md, Deployment).
- A running `watch-file.sh` keeps the copy of the script it started with: a change needs a restart of the watcher.

## Layout

- **ai.pl** – entry point. Moves `%ENV` to `%::ORIG_ENV` (so nothing leaks to
  children), parses options (`-c` sets `AI_CONTINUE`, `-p` is one request via
  `ai::one_shot()`), drops root privileges (to `utils::privilege_plan()`:
  `AI_UID`/`UID`, `AI_GID`/`GID`, `AI_GROUPS` or the groups it has; the base
  directory is chowned, with its content when the owner changes), then
  `ai::chat_setup(); ai::setup_commands(); ai::chat_loop();`. Holds the POD.
- **ai.pm** – several packages in one file. Projects (`$ROOT`, the workspace at
  start): `project_dirs()` (the projects: account/project, the directories of the accounts under the root, not hidden, not links),
  `session_project($name)` (the `cwd` file of a session, relative to the root),
  `project_path($rel)`, `in_project($dir, $code)` (the process and the workspace
  are the project for the time of the call: a new session's prompt names it).
  `use_session()` records the process directory in `cwd` only for the terminal
  chat (`!$::UI`); the web master records the project of a new session itself.
  - `ai` – setup/providers, chat state, agent loop, streaming, retry, token
    usage, context management, sessions, commands, readline input
  - `agent` – sub-agents: a state machine per agent on the event loop
  - `model`, `provider`, `provider::<name>` – request building per provider
  - `prompt::<template>` – generated part of the system prompt (tools section)
  - `tools` – tool table, parser regex, tool implementations
  - `colors`
- **utils.pm** – `package loop` (the event loop: `http`, `spawn`, `timer`,
  `step`, `run`), the waits on top of it (`utils::http()`,
  `utils::fork_run()`, `utils::wait_abortable()`), `utils::fork_child()`,
  `utils::tool_env()`, packages `curl` (Net::Curl/WWW::Curl shim) and `log`.
- **md.pm** – `md`: markdown of the answer, line by line as it streams (`new_printer()` uses it on a terminal)
- **highlight.pm** – `highlight`: syntax colours for code (the terminal's code blocks and diffs): `tokens($lang, $text)` gives [class, text] pairs (com, str, num, kw, var), `language()` a name, a tag or a file, `lines()`, `ansi()`. The page's copy of the same rules is `ai/ui/highlight.js` (inlined into the page by ui.pm, like theme.css); t/160 checks that both agree.
- **live_speech.pm** – `live_speech`: the client of `/live`. `read_wav($file)` gives the PCM (16-bit mono at 16 kHz, else the reason). `transcribe($pcm, update => ..., done => ...)` opens a stream (`POST /v1/audio/streams` beside `AI_ASR_URL`, `base_url()`, with the speech `language` when one is given: the page's mic sends the account's, `ui::_live_open`), pushes the PCM one request at a time, each with the audio pending when the one before is answered (whole `$PIECE` pieces, 2560 bytes or 80 ms, at most `$PUSH_MAX`, the last piece held back until the end; the last push `?final=1`), and reads the events (`_listen`, `_sse`: `transcript.word` with `replaces` or `after`, `transcript.word_removed`, `transcript.done`) into the words (`_apply`). `_finish` ends it once: the done callback runs at once, and the transfers are taken out and the stream deleted on the next turn of the loop (a transfer cannot be removed inside its own write callback). `display()` is the footer's line (every word not final is grey). `cancel()` ends it with the reason `cancelled`; a stream cancelled while it is still opening keeps its open request, and `_open` deletes the stream that answer names (else the speech server holds its slot until its idle time). `t/187` runs against a forked fake server (`t/lib/FakeStreams.pm`).
- **/voice** (in `ai.pm`, section "Speech"): `voice_record()` runs the recorder as a child (`loop::spawn`), stopped with SIGINT by a timer; `transcribe()` sends the recording as multipart/form-data (`multipart_body()`) to AI_ASR_URL; `voice_quiet()` skips a recording with no sound (the recognizer answers silence with "you"); the page's recording is checked the same way by `wav_quiet()` in `ui::_recognize` (it says "nothing heard"). The recording goes to `voice_dir()` (`/tmp/aicli-<uid>`, the sandbox lets the recorder write there, not in the session directory). While it is made: `voice_meter_start()` samples the level for the footer, `voice_preview_start()` sends the audio since the last final words every three seconds (verbose JSON segments), `heard_agree()` (LocalAgreement) makes the segments that two passes agree on final and drops their audio.
- **FastFlowLM** is used for voice (`flm serve -a whisper-v3:turbo`, port 52625, the `flm` service in docker-compose.yaml, flm/), not for chat work. Its chat defaults (8192 tokens) stay as they are; there is no `agent` tool with it.
- **worker.pm** – `worker`: one session as a chat in a process of its own,
  served over a socket (`worker::serve($fh, session => ...)`): input lines
  (`{"text"}`, `{"model"}`, `{"models"}`, `{"abort"}`) into the web interface's
  queue (`{"thinking"}` is set at once, `ai::set_thinking()`, also during a turn), the events of `ui::publish` back out (`ui::$RELAY`), as JSON lines. Ends
  when the socket closes. Used by the master (phase 2 of the session workers);
  landlock and projects come with it.
- **ui.pm** – `ui`: the web interface (`ai.pl --ui`), headless: an HTTP/1.1 server
  that is the master of the sessions: it runs no chat itself. `_worker_for($name)`
  forks a worker per session (`worker::serve`, the child first calls
  `loop::forget()` so it holds none of the master's sockets, timers or
  transfers); `_worker_read` reads its events (JSON lines, `_worker_event`:
  what the page shows of the active session, every failure, and `busy`, `state`,
  `models` kept by the master); `_project($rel)` (the page's project: its newest
  session, or a new one in it), `_project_dir($name)` (the directory a worker starts
  in); `_to_active($msg)` sends a message to the active
  session's worker; `_activate` switches the page (state, conversation and list
  are sent); `_idle_check` stops idle workers (`AI_WORKER_IDLE`); `_stop_all` ends
  them with the interface. The worker side keeps the queue, `input()` and the
  model switch (see worker.pm). `$OUTBOX` is for the tests: the messages go into
  an array instead of the workers. Routes, the SSE stream (`publish()`, the
  `$ai::EVENT_SINK` hook of the chat), the token (`_authed()`). The files of a
  session: `GET /file` (`_file`, `_query`: only what lies in the session's project,
  `tools::_resolve` for where a path leads; a picture or a sound inline, the rest an
  attachment, sandboxed); a tool's files go to the page as `file` events
  (`handle_llm_response` through `tools::offered_files`: the file the tool names, `tools::offered_file`, and each
  `[aicli file] NAME` line of its result, for any tool; each in the project, a file that is there, once), the master adds the session
  in `_worker_event`), and the history lists it in the call's `files` (`_tool_item`). A tool line carries the whole call as `full` (`ai::call_full`: the name, then each argument in full), and the page opens it on a click (`toolLine()`). The worker side
  has the input queue that `chat_loop` reads (`input()`; a recording is recognized
  there, in the main flow, never in a request). `check_voice()` asks each recognizer endpoint (`_voice_urls()`: AI_ASR_URL and
  the whole-recording route's, once each) for a GET at start and after a failed recognition: the state's `voice` (`ok` when one
  answers, `none` when neither is set, `unreachable` when none does) disables the mic on the page, and stderr says why.
  The page's settings: `GET`/`POST /settings` (`_locale_of`: the active session's account; `ai::locale_set` over the kept settings, so a POST names only what changed), and the state event's `locale`. The listener is `IO::Socket::IP` with `ReuseAddr`, so a stop and a start on
  the same port work. TLS (`--tls-cert`, `--tls-key`): `_tls_context()` loads
  the certificate once; each client gets a `Net::SSLeay` object on its
  non-blocking socket. `_handshake()` runs on the loop (a 10 s limit),
  `_read_socket()`, `_flush()` and `_close()` branch on `$cn->{ssl}`, and
  `_close()` sends close_notify before the socket closes (without it a client
  drops the answer). The cookie is `HttpOnly; SameSite=Lax` and gets `Secure`
  over https. Page:
  `ai/ui/index.html`: answers and thinking are drawn as markdown (its own
  renderer, DOM nodes only, never innerHTML); the system prompt says so in web
  mode only (`prompt_context()`, when `$::UI` is set; a session keeps the prompt it
  was made with), and asks for formulas in plain text with Unicode symbols. A model that writes LaTeX all the same:
  the page draws the common part of it as MathML (`texMath` in `index.html`; no KaTeX, by choice: its size), and
  `isFormula` keeps prices and shell variables between two `$` as text. The look (`simple`/`cards`), the theme (system, light,
  dark; `data-theme` on `<html>`), the thinking block (a spinner and the
  character count while it comes, a click shows the text; `think` events), the
  waiting line above the message box (a spinner and the seconds while a request
  has no answer yet; `wait` event before each request, hidden at the first
  text, thinking or tool line, or at the turn's end), the
  mic (its words in the message box while it records, through the `/voice/live` WebSocket, else the whole recording as 16 kHz WAV via `/voice`), the session select (`sessions` event,
  `ai::session_choices()`; the project select and the session select show a project by its name, not
  `account/project`: `projLabel()`, the account only where two accounts have a project of that name) and the conversation of the session (`history`
  event, `_history_data()`, on connect and after a switch; the master does the
  switch in `_activate()`, the model switch goes to the worker's queue like
  `_switch_model()`, which runs there). The chat's end: each thing that comes in calls `scrollEnd()`, a usage line
  too (it is put on the answer after its last text), and the waiting line (`waitShow()`, it sits between the chat and the
  box). The scroll events of such a change come a frame late, so `stick`, which they keep, is not used for it. `stick` is used for the window's resize only: a reader at the end stays there.
- **tui.pm** – `tui`: the screen. Two modes: `bar` (default when the terminal
  is big enough, at least 7 rows and 20 columns): a footer of two lines at
  the bottom, activity (`set`/`unset` items with spinner and elapsed time)
  and info (`info` pieces: model, context, tokens, speed, cache), fenced off
  with a scroll region (`ESC[1;Nr`), drawn with the cursor saved and put
  back; `line` (`AI_STATUS=line`, or no size known): one line at the cursor,
  wiped by `clear()`. Both are animated by `tick()` from `$loop::on_tick`.
  `open()`/`close()`/`resize()` handle the footer; `set_screen_size` of
  readline is set to the rows above it (`ai::fit_readline()`). Only VT100
  escapes, no curses. `ai::status_info()` fills the info pieces. Glyphs come
  from `tui::glyph()` (unicode or ASCII set, by `AI_GLYPHS` or the locale),
  never a literal `chr(0x...)` in the status: `_cols()` measures columns
  (wide characters two, combining none), `_fit()` cuts by columns, emoji are
  `?`. Tests run with the unicode set (`TestAI::setup`).
- **ai/** – prompt templates: `default` (chat), `coder` (adds the tools),
  `perl` (a Perl developer with the tools; it names no project module, those
  go in the project's own AGENTS.md).
  `ai/imagemagick/policy.xml` is the ImageMagick policy of the `convert` tool
  (`MAGICK_CONFIGURE_PATH` points at its directory in the child).
- **ai/ui/** – the page: `index.html` (with its import map of three.js), its script `app.js` and style `app.css`, `highlight.js`, `theme.css`, the login page (`login.*`), `no-role.*`, the icon, `viewer.js`
  (the 3D view of a model, loaded on its click) and `vendor/three/` (three.js, MIT: `LICENSE`, and `NOTICE`
  with the version and the SHA-256 of each file that is there; `t/158` checks them, and that no other `.js` is there).
  `vendor/fonts/` is VT323 (SIL Open Font License: `VT323-OFL.txt`, and `NOTICE` with the checksum; `t/181` checks it).
  The font choice of the menu (`data-font`, default or pixel) is in `index.html`; the agent serves the file at
  `/vendor/fonts/NAME.woff2` behind the login (`ui.pm`, next to the viewer's route).
- **agent.sh** – this machine's agent for a directory: `pods/run.sh` in two steps (enrollment once with the machine file in the docker volume `aicli-agent-machine`, then the agent with the directory as its work directory), one home volume per flavor (`aicli-agent-<flavor>`), nothing of the user's home directory mounted, ever (also not read-only; the same for `pods/run.sh` and `aicli.sh`), `AI_DIR` per directory, always a bound checkout (the directory's name, or `--project`); `ai.pl --agent`; restarts (exit 75) and updates (exit 76: the newest commit is fetched and built into its own clone, `src/` in the config directory, then started), each start from a private copy of `pods/` and `agent.sh`, the server's automatic update of an older agent (one agent per account at a time, once per server version, the record in `auto-update.json`; `agent.sh --no-auto-update`)
  (enroll once, then run; `-d`, `--stop`).
- **aicli.sh**, **Dockerfile** – docker wrapper and the Ubuntu image.
  Builds: `./build-watch.sh` runs `docker buildx bake --pull` each time
  `.build-trigger` appears (`touch .build-trigger` starts one). The output goes
  to the terminal and to `build-watch.log`; `tail build-watch.log` shows the
  result (`== ... done, exit N`). Both files are git-ignored.
  **docker-bake.hcl** builds that image (`docker buildx bake`).
  The Dockerfile has three stages: `system` (the apt installs both images
  share), `base` (ai.pl and the basic unix tools) and `dev` (the default
  target: stl2goo of the slice tools and stl-strength of strength_check (stl-slicer built in `/opt/stl-slicer` at `STL_SLICER_COMMIT`, a whole commit id, its profiles beside it, both linked into `/usr/local/bin`; checked with a cube through inspect and plan), python3 with numpy, scipy, matplotlib and trimesh (the python tool; trimesh and manifold3d by pip, pinned with their hashes), the C/C++ toolchain, ImageMagick, ffmpeg, PDL, lame, the devel lists;
  no hardware tools, those are device images in their own repository). The
  package installs come before the `COPY` of the code in each stage, so a code
  change keeps the build cache; keep it that way when adding a package.
- **watch-file.sh** – a shell loop for a setup that must run again: `./watch-file.sh [-i SECONDS]
  [-l LOG] FILE COMMAND [ARGS...]` checks FILE every 2 s (or SECONDS); when it appears, FILE is renamed
  to `FILE.run.<pid>` (so a touch during a run is kept for the next run), COMMAND runs with its
  arguments (no shell), and the claimed file is removed. The watch's lines and the command's output
  (stderr too) go to the terminal and to the log: `watch-file.log` in the directory it runs in, or the
  one `-l` names. A failure is logged with its exit code and the watch goes on; Ctrl-C stops a run and
  leaves no file. `t/174_watch_file.t` checks it.
- **Auto deploy:** on the host, a watcher runs `./watch-file.sh .setup-trigger <host aicli.sh> up -d --build
  --force-recreate` from this checkout. `<host aicli.sh>` is the host's own wrapper (not in this repo): it
  adds the environment variables and runs the compose stack. Each time `.setup-trigger` appears, the command
  runs, so `touch .setup-trigger` redeploys. The trigger is removed when a run starts. Each run is logged to
  `watch-file.log`: the start with its time, the command's output, then `done, exit N`; `tail -f
  watch-file.log` follows it. Both files are git-ignored. A running watcher keeps the copy of `watch-file.sh`
  it started with, so a change to the script needs a restart of the watcher.
- **broker.pl** – the control plane of the remote agents (no pods, no engine, no project
  files): a Unix socket of JSON lines (`call`: one typed tool of a named agent, checked against its tools
  (remote_tools.pm); `remote_tools`: the account's agents and their tools; `exec`: a job for an agent of the project's account
  with the job's tags, answered when the agent is done; `enroll_token`, `agents`,
  `agent_revoke` for the page; anything else refused), and the agents' listener
  (`AI_BROKER_AGENT_LISTEN`, through `remote_hub.pm`). `_exec` checks the shape of a request:
  the project as `account/project` by name, the tags as short lower-case words, argv as a list
  of strings (no shell), the timeout at most 120 s. The program is checked by the agent. Runs
  in `Dockerfile.broker`: no engine socket, no projects mounted; `broker.json` has the socket
  and the agents (`AI_BROKER_STATE` for the enrolled ones).
- **The tunnel** (`remote_tunnel.pm`, with `remote_hub.pm`'s "The tunnel" section and `utils.pm`'s `loop::http`):
  a chat on an agent has no key: its model requests go to `tunnel:/v1/...`, which `loop::http` hands to the
  agent's client (`$loop::TUNNEL`); the broker queues each request for a host of the same account (an enrolled
  agent with the tag `tunnel`, `ai.pl --tunnel-host`), the host makes it to the provider with the key and posts the
  answer in pieces, and the client reads them back by byte offset (held reads). A cancel (DELETE) reaches the host on its
  poll. The host never starts a transfer inside a curl write callback: its posts go through a `loop::timer(0)`
  (a transfer started there never runs, checked with Net::Curl).
- **Chats on an agent** (`remote_chat.pm`, the agent's side `_open` and the page's side `open_session`; `remote_bind.pm`,
  the binding file `remote_projects.json`, the session mirror and its copy rule; `ui.pm` "remote projects": `_host_for`
  (one host_token request per account), `_remote_connect`, `_remote_tick` every 15 s, `_set_project_agent`, the
  "runs on" choice; `worker.pm` `_mirror_in`, `_use_model`): a project bound to an agent runs its chats on it, the
  master keeps a copy of each session's chat and meta, and the model of a session is kept on the master.
  `remote_hub.pm` "The internal host": `_master-<account>`, the master's own host, in memory only.
- **Helpers** (`helpers.pm`, the master's side; `helper_files.pm`, the files between a helper and its chat (the master copies
  piece by piece with `copy_files`; the worker answers `file_read` and `file_write` in its loop, `worker_message`; events
  `file_data` and `file_ack` go to `helper_files::on_event`); `ai.pm` `package tools`: `helper_3e8a` and `helpers_c41d`, the worker's side;
  `worker.pm` `_message` for `is_helper`, `helpers`, `helper_result`, `helper_progress`; `ui.pm` `_worker_for` (the place
  of a helper's file, `_worker_hello`), `_worker_event` (the events `helper`, `tool`, `jobs`, `turn`, `failed`),
  `_worker_gone`, `_idle_check`, `_remote_connect` (the account and the thinking to the agent), POST `/thinking`): a
  helper is a session of the project, `helper-NAME-HEX`, with its file `helper` (its name, place, tasks and reports, kept by
  the master only). A chat's `helper` tool is a job: the worker asks the master (the event `helper`, with the id of the
  call), the master picks the place (`choose_place`), queues the task (at most 10 waiting, one running per helper), starts
  the helper's turn and, when the helper's turn ends with nothing left (`check`), sends the report back as the job's result
  (`helper_result`). A helper's worker going away fails its tasks (`worker_gone`). `ai::session_choices` marks the helpers
  (`helper`) and the page's "newest session" choices leave them out. Stage 1 of PLAN.md "Plan: helpers".
  The first message to a worker (`helpers::hello`) carries the chat's place and this server's services; for a chat on an agent
  `tools::helper_place` adds them to the text of the `helper` tool, so that a picture is asked from "this server". The tools'
  texts were tuned with the served model (which tool it calls first for a request): change them with such a check.
  The page (stage 4, PLAN.md "Plan: helpers"): the event `helpers` (`ui.pm` `publish_helpers`, coalesced to one timer of 0.2 s,
  `_helpers_data`: the page's session, the chat its `chat` tab leads to (`helpers::chat_of`), and `helpers::overview` of the project,
  50 at most, `$OVERVIEW_MAX`) goes to each account whose page shows the project, and at the stream's start; it is sent when a helper's task changes
  state, its progress line comes, its turn starts or ends (`helpers::turn_event`), its worker goes, and when the session list changes
  (make, activate, rename, delete). POST `/helper/delete` (`ui::_delete_helper`, `helpers::deleted`): the helper's tasks end as
  failed (the chat gets the error once), its worker ends (a remote one at once; a busy local one is aborted and killed after
  `$HELPER_KILL` s), the page goes to the helper's chat, and its directory goes only when its worker is gone (a 0.2 s timer). The
  account's last answer of the broker (`ui::_agents_of`, `%AGENTS_SEEN`) marks a place that is not online as `offline` (and one the
  answer does not know as `unknown_agent`) in the row; the event `helpers` has `offline` (all of them, not only the row's);
  `{sessions, offline: true}` deletes only those whose agent the fresh answer shows as not connected (`kept` gives the reasons).
  POST `/helper/stop` (`helpers::stop_from_page`): the running task and its waiting ones end with the
  error "stopped by the user on the page" (the chat gets it; a chat's own cancel is still silent), a turn without a task is aborted;
  400 not a name, 404 no helper of the account (the same answer for both), 409 nothing runs. The words the user writes to a helper
  (POST `/message` to a helper's session, `helpers::user_wrote`) are kept in its file as `said` (the last 5, 600 characters each, a
  checksum): its report gives the answer before the first of them and, when the task ends with "done", a block "The user also wrote to
  this helper:" (the last three with their answers). Without a task the chat is not woken: the next POST `/message` to the chat that
  `chat_of` names gets a block at its end, `note_for_chat` ("[talked with helper NAME (PLACE) meanwhile]" ... "[end of the talk]",
  4 KB for all, the markers in the words defused), and the words are cleared only when the worker takes the message (`note_taken`).
  `helpers::renamed` follows a chat's new name in the helpers' files; a helper with a task cannot be deleted or renamed (409). The
  history takes the blocks out of a user message's text and gives `notes` ("helper NAME (PLACE)"), which the page shows as "told: ...".
  The page (`ai/ui/index.html`, `#helpers`): the row above the log (the chat tab first, then a tab per helper with its mark, name, place,
  seconds, the "!" of a failed last task and the `doing` line), the stop with yes/no, the box's placeholder ("Message to helper
  NAME (PLACE)") and its draft per session, the menu without helpers except the open one. Checked by `t/227` (the master's side) and
  `/data/node/helpers_page.js` (jsdom, not in the repository: the page's row, the stop, the drafts, the notes, the hostile names).
- **Remote agents** (`remote_hub.pm`, the broker's side; `remote_agent.pm` and `ai.pl --agent`,
  the agent's side; `remote_tools.pm`, the typed tools both check, see below; PLAN.md "remote agents"): a machine with devices runs `ai.pl --agent`,
  which polls the broker (`GET /agents/poll`, held up to 30 s) and posts each job's answer
  (`POST /agents/result/<id>`). The broker never starts an agent. `remote_hub` keeps the
  agents of `broker.json` (`agents`: name and fixed tags), the queue, one job per agent, and
  the times (a poll ends, a job waits 120 s for an agent, an agent has its timeout + 10 s).
  The agent's credential is its token, sent as a Bearer token in the request's authorization header, and the broker keeps
  only the SHA-256 of each agent's token (`agents` in `broker.json`: `tags`, `token_sha256`).
  The transport is HTTPS through nginx with the public certificate (no client certificate);
  `ai.pl --agent --pin sha256//BASE64` adds a pin of the server's key (optional). The broker's
  listener is `AI_BROKER_AGENT_LISTEN` (host:port), behind nginx's `/agents/` route (no login
  there: the agent's token is its login). Enrollment: the web page asks for a user's enrollment
  token (`POST /agent/token`, through the login: nginx's `X-Aicli-User`), shown once; the broker
  keeps its hash (`enroll`, in the state file `AI_BROKER_STATE`). `ai.pl --enroll TOKEN --broker URL
  [--name NAME] --tags T` (name: a UUID by default; tags are required); an enrollment on a machine that has its agent
  already (agent.json) reuses it, a different name or broker is refused posts it to `/agents/enroll`, gets the agent's own token and
  keeps it in `$AI_DIR/agent.json` (0600); with `--agent` it runs at once, else `--agent` reads that file when no token is given.
  The page's accounts (ui.pm, `_account`, `_visible`, `_owns`, `publish_each`): a request's account
  is the account ID nginx sends (X-Aicli-Account, 32 hex digits: the login's UUID without its dashes),
  behind the gate; undef for the local operator; the lists are made per account,
  an event goes to the clients that may see its project (publish's `session`/`project` options, the
  active session by default), and each route that uses a session or project checks `_owns`.
  Projects on the page: `POST /project/new` (made in the login's account, then switched to; the
  local operator names account/project), `/project/rename` (the project's sessions come along:
  their workers are ended first, a busy one refuses; the directory moves and each session's `cwd`
  follows; a session's stored prompt keeps the old path, a conversation's start is not rewritten),
  `/project/delete` (its sessions and files only with `force`, which the page asks for; a busy
  session refuses; when the page is on one of its sessions, the page moves to another project of
  the login first, or to none). `_delete_session` keeps the replacement session in the same project.
  The icon: `ai/ui/favicon.svg` is the drawing (plain shapes, made for aicli: no emoji artwork, which
  belongs to its makers), `ai/ui/favicon.ico` is the same at 16, 32, 48, 64 and 256 pixels (rendered with
  rsvg-convert, packed with PIL). nginx serves both publicly; the local interface serves them too.
  `/agent/list`, `/agent/revoke` and `/agent/job` (a job: exec for a project of the login, its output as text) are the page's (through the broker's `agents`, `agent_revoke`
  socket operations). A name or a token of the config and the state can not be the same. A job names
  tags, and an agent of its account with all of them runs it: `exec` waits for the answer (through the
  same Unix socket). The agent runs what the broker sends, in its container, in `--work/<project>`, with no shell
  (no program list: the container is the limit, a job goes to an agent by its tags). Not built yet: the owner check of a job
  (the agents are the user's, the jobs are not yet checked against the project's owner), the
  checkout of the project on the agent (it runs in a directory it has, empty by default), and
  the agents' page asks again every 10 s while its menu is open, and shows online or offline (a poll held or lately).
- **The tools run in the `ai.pl` container.** There are no pods. `bash`, `perl`, `grep`
  and the file tools run in the container of the `ai.pl` that holds the session (the local
  one of the web interface, or a remote agent's), as fork/exec, confined by landlock. The
  broker is not on the path of a local session. The projects are the directories
  `root/account/project` (the local root, or the agent's `--work`).
- **docker-compose.yaml** – (nginx and proxy/squid are built from `nginx/Dockerfile` and `proxy/Dockerfile`: the upstream image with `iproute2` added, so `ip` works inside them; searxng is the upstream image as it is) the services: `broker` (broker.pl), `agent` (the web
  interface, `ai.pl --ui`, on `aicli-net`, listens in its container on `AGENT_PORT`,
  nothing published), `searxng`, `proxy` (squid), `nginx` (`nginx/nginx.conf.template`:
  TLS on
  443 on the public IPv6 network `dmz-aicli` (the address of the `AAAA` record of
  `PUBLIC_DOMAIN`), proxy to `agent` on `aicli-net`, SSE unbuffered). `deploy.sh` looks up
  the `AAAA` record, creates `dmz-aicli` (routed, IPv6 only, like the qr deployment), and
  runs compose. The origin check of the agent accepts the https origin of the same host
  (behind nginx).
- **auth.pl** – the auth service (`Dockerfile.auth`, container `auth`, not published, on
  `aicli-net`): `POST /auth/login` checks the local account with PAM (`/etc/pam.d/aicli-auth`,
  `auth/aicli-auth.pam`) and sets the cookie `__Host-aicli_jwt` (the name before, `aicli_jwt`, is still read, and a check gives the browser the new one; `$OLD_COOKIE` goes in February 2027), an RS256 JWT (`Crypt::OpenSSL::RSA`,
  key in the volume `aicli-auth`, made at the first start) with `sub`, `roles` (the groups
  `aicli-*` of the account), `iat`, `exp`. `GET /auth/verify[?role=R,S]` is nginx's `auth_request`:
  200 with `X-User` and `X-Roles`, 401 without a valid token, 403 with none of the roles (a role given since the login counts: a new token).
  The web interface's gate asks for `aicli-user` or `aicli-operator`; the 403 shows `ai/ui/no-role.html`.
  Sessions: a token lasts seven days idle (AI_AUTH_LIFETIME, 604800, so a week idle logs out); a request in its second half gets a new
  token (`Set-Cookie`, the roles read again); a session (`sid`, every token of one login) ends a
  month after its login (AI_AUTH_SESSION_MAX). Logout revokes the session; `user del` and
  `user passwd` revoke the user's sessions. The revocation list is `revoked.json` in the volume.
  Another device: `POST /auth/qr/new` (a live session) makes a ticket, 256 bits, 120 s, once, at most
  3 open per user (kept as hashes, in memory); the menu shows it as a QR code (qrencode, SVG) of
  `.../login.html#qr=TICKET` (a fragment: not sent to a server, not in a log); the answer is `svg`, `url` (the
  link itself) and `ttl`, and the menu's `copy link` copies the link (it is not shown). Without a code (no qrencode)
  it is a 500 and no ticket is kept. Errors show in the menu's QR box, not in the chat. Next to the code a count
  (`valid for N s`, from `ttl`, counted in the page) runs down; at zero, or on close, the box is reverted (no code,
  no link: the person asks for a new one; `qrTick`, `qrClose`, `tools/ui-check/qr-countdown.js`). The menu is as high as the
  screen and scrolls itself (a phone's page does not scroll as far as the menu's end: the box was cut off there);
  `tools/ui-check/qr-phone.js` checks the box on a phone-sized view. The phone
  `POST /auth/qr/peek` (the user, nothing used), then `POST /auth/qr/redeem` after the user's
  confirmation and the code from the user's app (see the two-step login below): a new session of its own.
  nginx serves the login page (`ai/ui/login.html`, public, with `login.js`, `login.css` and `theme.css`, mounted read-only
  at `/etc/nginx/ui`) and sends every other page through `auth_request` (`/_gate`): the agent gets
  `X-Aicli-Gate` (AI_GATE_SECRET, made by deploy.sh, shared with nginx) and `X-Aicli-User`. The
  agent accepts the gate secret, or its own page token without nginx; the login's cookie and `Authorization` are not passed on to it.
  **No inline code in a page**: the security policy (`nginx/security-headers.conf`) has no `unsafe-inline`, so a script or style is a
  file of `ai/ui` (a new one needs its route in `ui.pm`, or in nginx's public list for the login page), and no `style=` or `onclick=`
  attribute is used. The import map of `index.html` is allowed by its hash: change both together (`t/238` says the new hash).
  nginx's log leaves out the query of `/auth/...` and of any address with `token=`.
  Passwords are set by auth.pl itself (`set_password`, asked twice on the terminal): its rules
  (AI_AUTH_MINLEN, default 10; printable; not the account name), a SHA-512 crypt hash with
  AI_AUTH_ROUNDS rounds (default 100000), stored with `chpasswd -e` (the hash on its standard input). The system passwd command is
  not used, so its rules do not apply.   The accounts: `auth.pl user add|passwd|del|list`, `role add|remove`. Each has an account ID: a UUID
  in the passwd comment's fifth subfield (`aicli=<uuid>`, made by `user add` or at the first login by
  `ensure_account_id`, kept with `usermod -c`), in the token as `acct` and sent to nginx as X-Account. PAM reads `/etc`, so the
  four account files are copied to the volume after a change and back at a start (a bind mount
  over them fails: useradd renames over them).
  API tokens (for the services behind nginx): `POST /auth/api/token?aud=flm`, from a live login
  (never from an API token), gives a JWT with `aud: flm`, the login's `sub`, `acct`, `sid` and `ses`
  (so logout and a revoked session end it), a week by default (AI_AUTH_API_LIFETIME). nginx's
  `/api/flm/` checks it with `/auth/verify?aud=flm` (`/_gate_flm`), sends the user and account as
  X-Aicli-User and X-Aicli-Account to flm, and strips the token and the cookie. `/auth/verify`
  refuses an API token for the page (no aud) and a login for an API (aud mismatch); no renewal for
  an API token. The page's agents panel has the "new API token" button.
  Brute force (`t/191`): a failed login is counted for its account and for its source address (nginx's
  X-Forwarded-For, its $remote_addr). An account waits after AI_AUTH_FAIL_LIMIT (5) failures, the wait doubling
  from AI_AUTH_LOCK_BASE (60 s) to AI_AUTH_LOCK_MAX (1800 s); AI_AUTH_FAIL_RESET (a day) without a failure starts it
  again, and a success clears it. A source waits after AI_AUTH_SOURCE_LIMIT (20) failures in AI_AUTH_SOURCE_WINDOW
  (900 s). A try that waits is 429 with Retry-After, before PAM or the second step is asked, and is no failure. The
  state is AI_AUTH_THROTTLE (a JSON file in the volume, 0600): a restart keeps the waits. `auth.pl user unlock NAME`
  forgets an account's failures. nginx keeps its own per-address limit (5 a minute) in front, and answers 429
  (`limit_req_status`). The page shows the wait. A state file (throttle or secrets) that is there and cannot be read
  or parsed is an error, and the login is refused: an empty state would drop the waits, or the second step.
  Two-step login (`t/192`, TOTP, RFC 6238 on `Digest::SHA`: no module added): `auth.pl user totp NAME` shows a QR
  code and the secret, and keeps the secret (AI_AUTH_TOTP, a file in the volume, 0600, encrypted) only after the app's
  right code (so a secret that was never typed in is never kept); `user totp off NAME` takes it away, `user del`
  too. The login takes the password first, then `code` (the page's field, optional): a code is 6 digits of the
  30 s step, the step before and after are accepted, and a step is used once. A code counts as a failure for the
  throttle. The QR login from another device needs the second step too (`t/194`): `qr/new` is 403 for an account
  with no TOTP (no ticket is made), and `qr/redeem` takes the code with the ticket (the phone's box asks it). A wrong
  code uses the ticket up; a throttle wait is 429 and keeps the ticket; the wrong codes count in the throttle.
  The server's clock must be right (NTP on the host). Lost device: `user totp off NAME`, then `user totp NAME`.
  The secrets file is encrypted (`totp_seal`, `t/201`): AES-256 in CTR mode (`Crypt::Rijndael`, the Debian package
  `libcrypt-rijndael-perl`, in `Dockerfile.auth`) with a random IV and an HMAC-SHA256 over the whole (encrypt then MAC).
  The key is `AI_AUTH_TOTP_KEY` (64 hex digits, made once by `deploy.sh`, kept in `.env`). Without it, or a wrong one, the
  file cannot be opened: the set-up is refused (503) and every login is refused while the file is there. A file in clear
  (the old format) is encrypted at the start (`totp_migrate`), or left and refused without the key.
  Set up on the page (`t/198`, no terminal and no e-mail): `GET /auth/me` says the session's account, whether it has a
  second step (`totp`) and whether its sign-in is recent (`fresh`: `ses` within AI_AUTH_FRESH, 300 s). The menu greys
  out "log in on another device" without one and shows "set up two-step login" beside it; `POST /auth/totp/setup`
  (a recent sign-in only, 403 otherwise: a stolen session is an old sign-in) makes a secret, kept in memory for ten
  minutes with its QR code (`qr_svg`), and `POST /auth/totp/confirm {"code"}` keeps it once the app's code is right
  (`totp_store`). Any sign-in does it: a GitHub or Google login is not a second step for the phone, the phone's
  code is. `tools/ui-check/totp-setup.js` checks the menu (the answers of /auth/me, setup and confirm are stubs).
  Sign-in with Google (`t/195`, a second way in next to the password): `auth.pl user email NAME ADDRESS` stores the
  address an account signs in with (AI_AUTH_EMAILS, a 0600 JSON file in the volume; `user email off NAME`; `user del`
  takes it away). `/auth/google/start` redirects to Google with a state and a nonce, kept ten minutes and used once;
  `/auth/google/callback` exchanges the code at Google over https (`https_request`: curl as a child, its configuration
  with the client secret on its standard input, `curl_config`) and checks the ID token: Google's signature (its keys,
  fetched for each sign-in), the issuer, the client ID, the nonce, the expiry and `email_verified`. The verified address
  must be the account's stored one (not case; not the name, since a Unix name may not hold an @). Google's own two-step
  is the second step here: no TOTP code is asked for it, a password login still asks one. It is off unless
  AI_AUTH_GOOGLE_CLIENT_ID, AI_AUTH_GOOGLE_SECRET and AI_AUTH_GOOGLE_REDIRECT are set (compose sets the redirect from
  PUBLIC_DOMAIN; the two others come from `.env`). Its callback has the login zone's nginx limit: it is a call out.
  Not checked: a real Google client (the tests stub the token and key endpoints, and run curl as a stand-in), the
  sign-in on the host.
  Sign-in with GitHub (`t/196`, the same rule): `/auth/github/start` redirects to GitHub (scope `user:email`, no
  sign-up from the sign-in) with a state kept ten minutes and used once, per provider (`oauth_state_new`,
  `oauth_state_take`: a state of the other provider is refused and left where it is). `/auth/github/callback` takes
  the code at GitHub's token endpoint (`Accept: application/json`; a 200 with an `error` is a 401, a failure a 502),
  reads the user's addresses with that token (`GET /user/emails`, the token only in the curl configuration, not
  kept), and the first verified address an account has is the login (`account_of_address`); none is 403. The
  shared part is `oauth_login` (the cookie and the page). It is off unless AI_AUTH_GITHUB_CLIENT_ID,
  AI_AUTH_GITHUB_SECRET and AI_AUTH_GITHUB_REDIRECT are set (compose sets the redirect from PUBLIC_DOMAIN). Every
  https request sends the User-Agent `aicli-auth` (GitHub needs one).
- **t/** – tests, **PLAN.md** – open work and ideas.

## How a turn works

`ai::chat_completion($input)`:

1. append the user message to the session `chat` file (one JSON message per
   line), unless `AI_TOKEN_BUDGET` is used up,
2. `manage_context()`: compact the conversation if it is over the threshold,
3. `load_messages()` and `request_completion()`: POST to
   `/v1/chat/completions` with `stream => true`,
4. `new_stream()` parses the SSE chunks, `new_printer()` shows thinking
   (`reasoning_content`/`reasoning` deltas, `<think>` blocks) and answer in
   their colors,
5. on an error: `classify_error()` says whether to retry (`retry_delay()`,
   backoff or what the rate limit headers ask), to compact (context too long)
   or to give up,
6. the answer without thinking is appended as assistant message,
   `record_usage()` counts the tokens. A reply with no text outside its thinking and no call is asked
   once more, plainly, for that request only (not kept in the chat); a second such reply is an error for
   the page, and the turn fails (`_failed`, the restart asks again),
7. `handle_llm_response()`: the calls the server made (`tool_calls`, see
`native_call()`), or else `parse_tool_calls()`, then `execute_tool()` for
   each, `agent` calls are started together and waited for at the end; the
   results are appended as user messages,
8. back to 2 while there were tool calls (max `AI_MAX_TURNS`). `stuck_check()`
   stops the input when `AI_LOOP_LIMIT` turns in a row had the same errors only.

The request is always rebuilt from the chat file: nothing about the
conversation lives only in memory.

`$::ABORT` is set by ctrl-C while a turn runs (`$ai::BUSY`). `loop::step()`
sees it and stops everything that is registered: transfers end with error
"interrupted", children are killed (process group), timers fire with a true
argument. `$::LOOP = 0` ends the chat. Without a terminal (`chat_loop` with
piped input) the same is done by a plain signal handler: INT stops the turn,
a second INT or one while idle exits 130, TERM stops the turn and exits.

Strings: messages are text (decoded) in memory and in JSON. The terminal,
files and tools work with bytes: `ai::to_text()` / `ai::to_bytes()` at the
border.

## The event loop

`loop::step()` does one round: draw the status line (`$on_tick`), `select()`
on the curl sockets and the pipes of the children until the next timer or
deadline (at most 0.2s), then `multi->perform()`, finished transfers
(`on_done`), child output and exits (`on_done`), due timers.
`loop::run($until)` repeats that until `$until->()` is true.

- `loop::http(method, url, data, api_key, on_data, on_done)` returns the
  request hash: `{code}`, `{headers}`, `{error}`, `{body}` when done.
- `loop::spawn($worker, timeout, on_done)`: `on_done->($out, $exit, $sig, $why)`; `on_output->($out_so_far)`, optional,
  after each read (a job's progress: it must not block).
- `loop::timer($seconds, $cb)`: `$cb->($aborted)`.

The main agent waits (`utils::http`, `utils::fork_run`: register + `run`), so
its code reads top to bottom. Sub-agents never wait: `agent::request` →
`on_done` → `agent::response` → `agent::next_tool` → `execute_tool_async` →
callback → ... Forking tools support both through `tools::_run()`: it runs and
waits, or with `$tools::ASYNC` returns a `tools::job` for `loop::spawn`.

A callback can start a child whose pipe gets the fd number of a socket closed
in the same round: `step()` only reads what it selected on, and pipes are
non-blocking. Keep it that way.

## Web tools and proxies

`tools::_http($finish, %request)` is to HTTP what `_run` is to children: it
waits for the main agent, and with `$tools::ASYNC` returns a `tools::job`
whose `start` registers the request in the loop. `execute_tool_async()` runs
either kind of job. `fetch` turns HTML into text with `ai::html_to_text()`;
`search` asks SearXNG (`AI_SEARXNG_URL`, `format=json`) and is only
`tools::available()` (and in the prompt) when that is set.

Proxies: `utils::proxy_for('ai')` (`AI_PROXY`) is what `loop::http` uses
unless a request names its own `proxy`; web tools pass
`utils::proxy_for('web')` (`AI_WEB_PROXY`), search passes `AI_SEARXNG_PROXY` or
none. `loop::http` always sets the proxy option, also to empty, so libcurl
never reads the environment on its own. Web requests carry no API key.

## Jobs

`package jobs` (ai.pm). A tool with `job => 1` in `$tools::TOOLS` (`convert`, `generate_image`, `speech`,
`generate_audio`, `generate_3d`) runs as a job. `execute_tool()` calls its handler with `$tools::ASYNC` set, so the
handler returns a `tools::job` (`start`, `finish`, and `cancel` or `remote`) instead of waiting, and `jobs::start()`
registers it on the event loop. The call answers `job J<n> started (<tool>)` at once, and the chat goes on.

When the job ends (`jobs::_finish`), its result is kept, the files it wrote are offered on the page (a `file` event each, as
for a call: `tools::offered_files`; the record keeps them in `files`, and `file` is the first, as older records have it;
`jobs::files_of` reads either; the list's row and the detail have them, the detail with each file's size), and its id waits in `@DELIVER`. `jobs::deliver()` puts the waiting results into the chat as user messages:
`[job J1 (generate_image): done]` and the tool's text. `chat_completion` and each request of `run_turn` take them, so a
result that comes while the model answers is in the chat at its next request. An idle web chat is woken for a result
(`$jobs::WAKE`, set by worker.pm: a `{job_turn => 1}` input). The terminal chat takes results at its next input,
because readline blocks while it waits.

A job's forked child (`tools::_run`, such as `convert`'s ImageMagick) is not held to `AI_TOOL_TIMEOUT`: it has the tool's
own limit, `tools::tool_timeout($name)`: `AI_<TOOL>_TIMEOUT` (`AI_CONVERT_TIMEOUT`), else the row's `timeout` in
`$tools::TOOLS` (`convert`: 600), else `AI_TOOL_TIMEOUT`; 0 is no limit. `_run` knows the tool by `$tools::RUNNING`, which
`execute_tool` (a job) and `execute_tool_async` (a sub-agent's call) set around the handler, and its own `timeout` option wins
over both. A tool that is no job (bash, perl, grep) has `AI_TOOL_TIMEOUT` (`t/203`).

Jobs run in parallel, at most `AI_MAX_JOBS` (8 by default). The `job` tool lists them, shows one, or cancels one. A
cancelled HTTP job's transfer is stopped now: its tools::job has a `cancel` (`tools::_http`) that calls `loop::http_abort()`,
which takes the request out of the loop, so libcurl closes the connection and the service sees the end (whether the service
stops its own work then is the service's business). A 3D job is cancelled in the service (DELETE). A cancel while its start
waits for the service's id (the POST is not stopped: its answer is the id) is kept, and the DELETE is sent when the id comes.
The start is given a second callback (`jobs::start`): the record's `service` is the 3D model's id, for watching (below).
The records are kept per session (the history, above). `jobs::end_local()` ends the chat's running jobs when the process ends (`cleanup_chat`, and the
web worker's end): a local one is killed or its transfer stopped, and a remote one (a 3D model) is cancelled in its service too
(DELETE), since nothing would collect its model; it waits for the cancels at most 10 seconds (`loop::transfers`). A stop of the
chat's turn (ctrl-C, the page's stop) ends the local jobs as before (`loop::step` ends the transfers and children that are not
`keep_on_abort`), but not a 3D job: its watch's requests are `keep_on_abort`, and its timer asks on after a stop as well. A
sub-agent's call runs its tool itself and waits for it: it is not one of the chat's jobs.

The model is told that a result comes by itself: the start's answer, a running job's state and the job tool's description
say so, since a poll resends the whole conversation and a model that polls spends its turn on it. A result the model
reads through `job` is not delivered again (`jobs::status` takes it off `@DELIVER`).
A turn whose calls are all checks of running jobs (`jobs::watching`: the `job` tool, one id, no cancel; the calls are
`@ai::CALLS_RUN`, native or in the text, so Anthropic and `AI_TOOL_CALLS=text` are covered too) gets one more
answer, in text: that request has `tool_choice: none` (`$ai::ANSWER_ONLY`, read by `provider::req`), its calls are not run
and not kept, and the turn ends there. Without the answer the model asked again and again, each request a request to the
local model on the GPU that makes the picture. The result comes in with the job's end (`_finish`), or with the user's next
message. A status of a job that is done goes on with the model as before, and so does a turn with any other call in it.

The web page shows the chat's jobs beside the chat (at 900 px and up, a column at the right; below 900 px an overlay under the header, opened by the `#jobs-btn` button with the running count and shut by it again, Escape or `#jobsclose`: the chat does not move), in two lists: the running ones (`#joblist`, with a
cancel: `POST /job/cancel`, the worker stops it at once, also during a turn), and the archived ones (`#jobarchive`: done shows
as ok, failed as exited badly, cancelled as stopped; `jobs::view()`: the newest 100 of the archived ones, `$SHOWN`).
Each row has its state's icon (`index.html`, `JOB_ICON`), its tool, its id and its seconds; a running one has its progress (a 3D
model's stage and step; an image job's step, and a bar of its percent: the record's `percent`, from `tools::_image_progress`, which
the image jobs of generate_image (qwen-image-1, the FLUX.2 models and minimax-h3-image) note). A click on a row opens the job: the page asks for its detail (`POST /job/detail` → the worker's input
`job_detail` → the event `jobdetail`, `jobs::detail()`): its input by the tool's argument names (`jobs::_input`,
`tools::arg_names`), its status, its times and seconds, its file (a link to `/file`) and the file's size, and its whole text
(64 KB at most). An open running job is asked again on each `jobs` event. The list has no texts. A revert (`rewind_chat`) takes
the jobs of the exchange out too (`jobs::drop`: a running one is cancelled, its record goes), and a job's result is not an
exchange's question (`is_user_input`).

The history (`package jobs`, `load`/`save`): each session keeps its jobs in its directory, the file `jobs` (one JSON record per
line, written with `spew` at each change: `_changed()` saves and emits). `use_session` loads it (`jobs::load`), so a new aicli
process (or a worker of the web interface, one per session) has the session's list; a job that was running when its process
ended is cancelled by load (its text says so, and a 3D model may still be in its service). A result that ended and was not in
the chat yet is queued for the next message (`delivered` marks the ones that were). The ids go on from the history's last
number. A job's start call in the page's history has the job's file (`ui::_tool_item`, `jobs::files_in`): after a reload the
picture is still in the chat. `AI_JOB_HISTORY` archived jobs are kept at most (200 by default): the oldest go first, running ones never. A switch of
the session in a process (the terminal) ends its running jobs first (`end_local`). `jobs::announce()` sends the list when a
worker starts (after its state event).

A result wakes an idle web chat at most `AI_JOB_TURNS` (3) times in a row without a message of the user (`jobs::wake_limit`,
`jobs::user_wrote` in `chat_completion`): a model that answers each result with another job would otherwise go on without end.

The OCR text (`ocr`, ai.pm `tools::ocr_result`): the result is the text, its `[aicli file] NAME.txt` line, and the note for the model
last; the note is not shown (`ocr_split` takes the text out). A text the service cut off (`finish_reason` `length` or `repeat`) ends with a
line that says so (`_ocr_cut`), in the block and in the file. A model read's text comes at the job's end as the job's message
(`[job J1 (ocr): done]`), a tesseract text in its call's result. The page's block: `jobs::_finish` and the answer path emit the
event `ocr` (`tools::ocr_block`, ui.pm), drawn by `ocrBlock` (index.html); from history, `ui::_describe_entry`/`_job_ocr` and
`_tool_item` (`item.ocr`). The block has no class `file`, so a revert (`takeAnswerOff`) takes it off with its answer.
A picture message keeps the `ocr` tool when the OCR model reads (`tools::picture_ocr`), and its note says when to use it. A turn that only
started OCR reads ends there (`jobs::reading`), and a text whose call had no `question` is the answer: the model is not asked again
(`jobs::only_texts`, `ai::job_turn`). Told in words to wait or not to copy the text, gemma 4 did both anyway (9 of 9).
A model read's picture is turned first when tesseract's orientation (`--psm 0`, stdout and stderr) says so (`_ocr_turn`, a copy in the temp directory).
Job texts: the record keeps bytes (`ai::to_bytes`); anything the page gets goes through `ai::to_text` first (`jobs::detail`, `_summary`), since the page's JSON encodes once.

## Sub-agents

`package agent`. `agent::launch($task)` creates one (queued when
`AI_MAX_AGENTS` are running; the `agent` tool is not available with FastFlowLM), `agent::wait(@agents)` runs the loop until they
are done, then `{result}` / `{error}` are set. A sub-agent has its own message
list (system prompt from `ai::subagent_prompt()`: session prompt + tools
without `agent`), retries like the main loop, counts into the usage of the
session, writes its transcript to `agents/` in the session directory after every
message, and
shows up in the status line with its tokens (`agent::status`), and each start and
tool call is printed as one line (`ai::agent_view`, `AI_AGENT_VIEW`). It keeps its
own messages within the context window (`agent::compact`, before every
request and once after a "context too long" error): old tool output is
pruned, then the oldest steps are dropped with a note; system prompt, task
and the last two messages stay. No summary request, so it never has to wait.
It cannot start agents. It stops after `AI_AGENT_MAX_TURNS` tool turns (default 20).
The `agent` call takes `tools`, a comma separated list of tool names: the sub-agent gets only those (`launch($task, $tools)`,
`agent->{allowed}`, a hash; undef: all but agent and image). A name that is no tool, or agent or image, is an error and the agent is not
started. The sub-agent's request offers only its tools (`build_request` with `$ai::AGENT_TOOLS`, `native_list(only => ...)`), and a
call to another tool is refused in `agent::next_tool`. The `agent` call also takes `model` (a model the server lists for the
chat's provider, checked with `model_pick` against `%MODEL_CAPS`, no network): the sub-agent's requests use it (`agent->{model}`, set in
`step`); none given: the page's setting (sub-agent model), else the chat's model of that moment; no environment variable. `t/182_agent_tools.t`.

## System prompt

`system_prompt()` = prompt file of the session + `prompt::<template>::prompt()`
(tools, not with native calls: the API has them) + `prompt_context()`: `project_instructions()` (`AGENTS.md` of the
working directory, `AI_PROJECT_FILE`), `locale_line()` (the locale, below: nothing for the defaults) and nothing for the date: the `datetime` tool
gives it. Most stable first.
Sub-agents: `subagent_prompt()`, same parts without the `agent` tool.

`locale_line()`: the units (Celsius or Fahrenheit, metric or imperial), the time zone and the place (a city, a latitude and a longitude)
of the account (a line only when a unit is not the default or a place is set) whose directory the workspace is in (`locale_account()`). The page keeps them in `$BASE_DIR/locale/<account>.json`
(`locale_clean()` checks them (`zone_clean()` the time zone, `city_clean()` the city), `locale_set()` keeps them, `locale_settings()` reads them: the defaults for what is missing or
not valid). The prompt is made when a session is, so a session made after a change has it, and one made before keeps its prompt.

## Display, diffs, undo

`tool_display()` is `brief` or `full`. Brief: `new_printer(hide_tools => 1)`
drops the tool call blocks from the streamed answer (a line is held back until
it is clear that it is no tool header), `handle_llm_response()` prints one
line per call (`tool_summary()`) and the first lines of the result
(`clip_lines()`). A printer passed to `handle_llm_response()` always gets the
full texts.

The file tools push what they change to `@tools::CHANGES` (shown by
`show_changes()` with `format_diff()`/`diff_lines()`, an LCS line diff) and
write an entry to the undo journal of the session (`tools::_journal()`:
`undo/journal`, JSON lines, plus a copy of the old content). `ai::undo_last()`
pops and reverts one entry. A new tool that changes files must call
`_changing()` or `_journal()` before it does.

## Usage and context

`usage` file per session (`load_usage`/`save_usage`): requests, prompt and
completion tokens, `chars_per_token` (learned from what the API reports, used
by `estimate_tokens()`). Also `tools`: per tool its calls, errors and seconds
(`tool_stat()`, for the chat's calls and the sub-agents' ones; an agent's time runs
from its start to its end). Each call shows its time after its result (`took`), the
header of the page has the session's totals (the `stats` event and the state's
`tools`, `_tool_totals()`), and `/usage` lists them. `context_limit()`: `AI_CONTEXT_TOKENS`, else
`%MODEL_CONTEXT` (model list) or `$SERVER_CONTEXT` (llama.cpp `/props`), else
0 = unknown. `compact_context()` summarizes the older part in pieces that fit a request (`summarize_messages()`, each piece updates the summary so far; a piece that fails keeps what there is). It keeps the first request of the conversation (the file
`first_request`) word for word in its summary, and records every compaction in
`compactions` (`/context` shows them). `compact_context()`: prune old tool results, then summarize the
older messages with a quiet request (or drop them); removed messages are
appended to `chat.archive`.

## Tools

A tool is an entry in `$tools::TOOLS` plus a sub in package `tools` named
after the lowercased tag of its `syntax` (`bash_7c48`, `write_edf5`, ...). The
sub gets an arrayref of arguments (bytes), returns the result or dies with the
error. Tag and argument sentinels are derived from `syntax` in the `BEGIN`
block. A tool that takes long (a service, a process) sets `job => 1` in its entry: its call is a job (see Jobs below),
and its handler returns a `tools::job` when `$tools::ASYNC` is set.

```
///BASH_7c48+EO_dfd7        header: tag + one sentinel per argument
ls -la                      argument
EO_dfd7[6]                  sentinel, the [length] is optional
BASH_7c48                   closing tag, optional
```

Result for the model: `[BASH_7c48 RESULT_d170\n...\nRESULT_d170]` or
`[BASH_7c48 ERROR_9a78\n...\nERROR_9a78]`. The hex suffixes make accidental
matches in normal text unlikely, keep them when adding tools.

Every argument of `properties` must be in `syntax` too (a sentinel each, `t/60_tools.t`): the names a
native call takes are read from the syntax (`arg_names`, `native_args`), so an argument that is only in
`properties` is dropped. A new argument goes at the end: a header with the tool's first sentinels only,
whose body has only those, leaves the later arguments empty (`parse_tool_args`), so a call written without
it still parses; a short header whose body has all of them is read whole.

How they run:

| tool | execution |
|------|-----------|
| read, lines, write | in-process Perl |
| replace | in-process: one exact, unique match; temp file + rename |
| edit | in-process: `tools::ed_apply()`, an ed subset (a, i, c, d, s; line, `$`, `/regex/` addresses); all or nothing |
| delete, move, mkdir, list | in-process Perl (`unlink`/`rmdir`, `rename`, `File::Path`, `readdir`) |
| find | in-process Perl: `walk_tree()`, opendir/readdir/closedir, a filter and a prune sub; `-l` before descending, so links are not followed |
| image | in-process Perl: `_image_type()` checks the format; a picture bigger than `AI_IMAGE_MAX` is made smaller by `_shrink()` (ImageMagick, forked); the picture waits in `@tools::IMAGES`, and `handle_llm_response()` sends it in a user message after the results, as `wire_message()` makes it (OpenAI form) or `provider::anthropic::message_content()` (Anthropic). Only for a model whose entry in the server's list has the capability `vision` (`AI_VISION` overrides it: `ai::vision_allowed()`), never for a sub-agent. Its message (`Image: NAME`, with the picture) is no input of the user (see Commands) |
| look | `look_6d2e`: one question about a workspace picture to a vision model (`ask_vision`: a request of its own, no history, no tools), its text the result; the model is the call's (a listed vision model) or the picture turns' default (`ai::vision_label`, else `ai::vision_default`). Not for sub-agents |
| ask_medical | `ask_medical_7c15`: a question (and a workspace picture when the model has `vision`) to a model the server lists with the capability `medical` (`ai::medical_models()`, the first or the one named, a loose name too): a request of its own under `local $SESSION_MODEL`, no tools (`$PLAIN_ANSWER`), its thinking `AI_MEDICAL_THINKING` (off) through `$THINKING_OVERRIDE`. Not offered when the chat's model is itself medical, nor to sub-agents |
| translate | `translate_4e2b`: a text, a picture's text or a document to a model with the capability `translation`, as a request of its own in TranslateGemma's form (the text with its source and target codes, `%LANG_NAME` for names); with no source, the instruction its template writes. Not for sub-agents |
| read_document | `read_document_7a3e`: a document's text by its first bytes (`_document_text`): a zip (docx, OpenDocument, pptx, xlsx) read in Perl with `IO::Uncompress::Unzip`, an OLE file and RTF by catdoc's programs, a PDF by pdftotext, through `_run`; the answer is cut at `AI_DOCUMENT_MAX` characters, or the whole text is written to `output` (`_changing` first). Not for sub-agents (it waits for the program) |
| ocr | the OCR model (`AI_OCR_URL`, else `AI_IMAGE_URL`): a job of the service, `_image_job` with `jobs` `/v1/ocr/jobs`, `env` `AI_OCR` (`AI_OCR_POLL`, `AI_OCR_TIMEOUT`), `accept` `application/json`, the note `reading` while in progress; the picture as PNG or JPEG (others converted by `_ocr_picture`, `_magick_run`); `_ocr_engine` picks the engine (`model`, `tesseract`, empty: the model when listed). The job flag is a sub (`_ocr_is_job`): a call with tesseract runs at once. Tesseract (`_ocr_tesseract`) through `_run` (no shell): its text goes to a temp file, read and removed; stderr shown only on a failure. Offered when the model or tesseract on the PATH is available |
| qr_encode, qr_decode | qrencode (the text after `--`, a temp file renamed when whole, `free_name()`, `wrote NAME:` for the page) and zbarimg (exit 4 is the answer "no code") through `_run`, no shell. Offered when the program is on the PATH |
| thinking | `thinking_4b1e` takes off, low, medium, high or default (no token budget: that is the user's, `/thinking`) and calls `ai::set_thinking()`; the next request of the tool loop takes it. Terminal and web, not for sub-agents (the setting is the session's) |
| theme | `theme_5c2e` sends `theme` with a name of `@ai::THEMES` (the page's `THEMES` list must match: `t/100_ui.t` checks it); no code and no CSS come from the model. Only where `$EVENT_SINK` is set (web), not for sub-agents |
| list_sessions | `list_sessions_3b7d` lists `ai::session_choices()` of the session's project (an empty one left out, except this one), with a name filter. Only where `$EVENT_SINK` is set, not for sub-agents |
| create_session | `create_session_9d4e` takes an optional name (checked: a valid name, not taken, also not one made in this answer), else makes one (`session-` and an id), and emits `create`; the master's `_create_session` makes the session in the project of the session that asked (`init_session`, its `cwd`), checks the name, and lists it. `%tools::CREATED` lets `switch_session` name a session made in the same answer. No delete tool, on purpose. Only where `$EVENT_SINK` is set, not for sub-agents |
| switch_session | `switch_session_5a1f` checks the name (exists, not this one, same project) and emits `switch`; the master keeps it in `%pending_switch` and `_apply_pending` switches the page when the turn is over, if the page is still on that session (then the pending rename, if any). The state carries `switch` for a refresh. Only where `$EVENT_SINK` is set, not for sub-agents |
| rename_session | `rename_session_8f2c` checks the name and emits `rename`; the master (`ui::_worker_event`) keeps it in `%pending_rename` and calls `_apply_rename` when the session's turn is over with nothing queued (`_rename_session` ends the worker, moves the directory, the page follows); the state carries `rename` until then, so a refresh shows it. Only where `$EVENT_SINK` is set, not for sub-agents |
| datetime | `datetime_4b8e`: the clock in the user's zone (this machine's when none is set) and in UTC; optional `zone` (the clock there too), `time` + `from` (a clock time converted from a zone). The zone is set for the call with TZ (`datetime_zoned`) and put back. In-process (`time()`, `POSIX::strftime`, `Time::Local`), offered to sub-agents too |
| location | `location_c7e1`: the place, the time zone and the units of the account's settings, as they are now (`ai::locale_settings`, read on each call: a session made before a change has them too); no argument, nothing looked up; offered to sub-agents too |
| calc | `calc_3e9a`: in-process, its own tokenizer (`_calc_tokens`) and recursive descent parser that works the value out as it reads (`_calc_eval`; no `eval` of the model's text, a character it does not know is an error). Statements split at `;` and new lines, `name = expr` kept in a hash for the next ones; the functions are `_calc_funcs` (`[min, max args, code]`, the angles in degrees with `angles` `deg`, a multiple of 90 exact), the constants `%CALC_CONST`; a result that is not finite is an error, `calc_format` is `%.15g`. Each statement has its line; one that fails makes the call an error, with the others' results in it. Offered to sub-agents too |
| random_number | `random_number_8f3e`: whole numbers from `min` to `max` (both included), `count` of them (1 to 100), from `/dev/urandom` (`_random_u32`) without bias (rejection sampling); in-process, offered to sub-agents too. The generators' `seed` `random` is `tool_seed()`, not this tool |
| models, model | `models`: `all_models()` and `model_about()` (what each model is: the `kind` of the list, kept in `%MODEL_KIND` by `fetch_models()`, else its capabilities; the tool that uses a generator's model) (`fetch_models()` of every provider: Anthropic pages its list, `after_id`), the filter as a regex on the ids, the context from `MODEL_CONTEXT`; `model`: a choice must be in the list (`resolve_model()`, which also takes a unique part of the id), then it waits in `$PENDING_MODEL` and `apply_pending_model()` (at the start of `chat_completion()`) calls `set_model()`, which writes the session's model and provider files and emits a `model` event. Both are main chat only (`available` is false for sub-agents): a sub-agent cannot wait for the list, and does not switch the model. A model that is not a chat model (`chat_model_error()`) is refused by `model` and `set_model()` (the page, `/model`), and the page's choices (`ui::_models_data`) leave it out |
| devel | a probe per language in `%DEVEL_PROFILE`: `perl` reads the `$VERSION` of each `.pm` under `@INC` (nothing is loaded), `bash` looks at the PATH, the others run their list tool (`python3`, `luarocks`, `pkg-config`) through `_run`; the list is cached per process in `%DEVEL_CACHE`, and a missing program is an answer, not an error. The count is of entries: the first line of a list with `header` (python's and perl's version) is not one, a line matching the profile's `absent` (bash's "not on the PATH") is shown but not counted, and the count names the unit (`unit`: packages, modules, rocks, programs). The system prompt does not carry it, the model asks |
| convert | ImageMagick (`magick` or `convert`, `_magick()`) in a forked child through `_run` (`_magick_run`, `_magick_args`): the colour (`gray`, `sepia`) is `-colorspace Gray` or `-sepia-tone 80%`, given only when asked for; the output goes to `free_name()`'s next name when that one is taken, and the result is `wrote NAME: converted ...`; a list, no shell, the input checked by its first bytes (`_picture_ok()`), the output written to a temp name and renamed when it worked, `_changing(..., binary => 1)` for the journal. Works for sub-agents too (a job). Its child's limit is its own (`timeout => 600` in its row, `AI_CONVERT_TIMEOUT`), not `AI_TOOL_TIMEOUT` |
| openscad | OpenSCAD (`_openscad()`: `AI_OPENSCAD`, else `_program('openscad')`) in one forked child through `_run`, not a job (the model needs the errors at once; `AI_TOOL_TIMEOUT`). The child runs the programs one after the other (`_child_run`): the binary STL with OpenSCAD's `--summary-file`, `_stl_check` (volume, bodies and closed cavities by the shells of the mesh, up to `$STL_CHECK_MAX` triangles), four pictures of the finished STL, put together by ImageMagick (its policy). All in a temp folder `.aicli-openscad-*` next to the output, removed at the end; the STL and PNG are renamed over the old ones (`_changing` first) only when the render worked. The defines go as `-D` arguments. A picture that fails is said in the result, not an error. OpenSCAD takes the first hardware EGL device it sees: with a `/dev/dri` it may not open there is no picture, without one Mesa draws on the CPU. BOSL2 is in OpenSCAD's own library folder in the image (`BOSL2_VERSION` in the Dockerfile): no `OPENSCADPATH`, the child's environment is cleaned |
| openscad_fit | The same plumbing (`_openscad_run`: the temp folder, the child, the result). `_fit_pass` writes one `.scad` that cuts part 1 with part 2 at many places, each cut in a slot of its own next to the others (and one small cube, as an empty result is an error), and reads the overlaps back from the one STL by their slot: at rest; when they overlap, moves along z (a wrong place is the commonest mistake), and when part 2 is centred on its z axis, 71 turns about it (a part off its axis would be swung away, which is no fit); then `@FIT_STEPS` along the six directions, and (a centred part 2) turns both ways, every 5 degrees all round. Below `$FIT_NONE` mm3 is faces that touch. The place is checked to be only `translate` / `rotate` / `mirror` with numbers before it goes into the `.scad` |
| slice_inspect, slice_plan, slice_export | stl2goo (`_stl2goo()`: `AI_STL2GOO`, else `_program('stl2goo')`) in a forked child through `_run` (`_stl2goo_run`), in the workspace, with `STL2GOO_PROFILES` set in the child only (`AI_STL2GOO_PROFILES`, else the workspace's `slices/profiles`); jobs (`timeout` 900, 900 and 3600). Every path goes through `_path()` and is made absolute (`_slice_path`); a job is a name in `slices/` or a folder with a `job.json` (`_slice_job`). The arguments are checked before anything runs (ids, sides, `supports`, `hollow`, the 16 hex digits of a plan_hash, slice_inspect's `scale` from 0.001 to 1000 and only with `stl`, as `--scale`); slice_plan's fields become stl2goo's choices JSON (or the model's `choices` object as it is). inspect, plan and export get `--progress`: the newest `progress: ` line of stl2goo's stderr is the running job's `progress` (the job's tools::job has `progress`, a sub over the output so far, `_progress_line`; `jobs::start` gives it to `loop::spawn` as `on_output`), and the lines are left out of the result (`_run`'s `filter`, `_stl2goo_filter`; its warnings stay). stl2goo prints one JSON object: the result is it, compact, without its `files`, plus an `[aicli file]` line per file (renders, report, .goo; offered by `offered_files`). Its exit 2 is a refusal: the error is the reason and the options. The engine never calls a model: the judgement is the model's, between the steps |
| slice_calibrate | `_stl2goo_run('calibrate', ...)`, a job (`timeout` 900): without `job` it makes the plate in `slices/` (`--printer/--resin/--layer` checked first), or with `matrix` yes the exposure matrix (`--matrix`); a job takes `tile` (T1-T8, only with plate ok) and plate `all_same` too, for a matrix; with `job` (a folder with `calib.json`) the thresholds and the plate result become `--survived` JSON (`cantilever_mm`, `pin_d_mm`, `hole_d_mm`, on a v2 plate `slope_deg` and `island_mm2`, on a v3 plate `wall_mm`: numbers or `none`, an empty one left out (an older plate refuses the keys it has no row for); plate is ok/under/over/adhesion; stl2goo checks each is on the plate); `hole_measured_d_mm` and `hole_measured_mm` (both or neither, plate ok, a row C size and a measure above 0 and below twice it) become `hole_measured` {`d_mm`, `measured_mm`} |
| slice_profile | `_stl2goo_run('profiles', ...)`, not a job (its child has `AI_TOOL_TIMEOUT`): list, show a printer or resin, `datasheet (--pdf|--text) FILE [--url URL]` (`path` through `_slice_path`, a `.pdf` is `--pdf`, else `--text`; `url` http(s) only; `path` and `url` only with this action), or `--new ID --from BASE --data JSON [--replace]` for a resin from a datasheet; the action, ids and the data's JSON are checked first, stl2goo checks every value against the profiles' limits and writes the new resin in the first profile folder |
| strength_check | `strength_check_af7e`, a job (`timeout` 3600, as slice_export): stl-strength (stl-slicer, the same repository as stl2goo) for the linear static stress and the safety factor of a part in use (a hook with a bag), not during the print. Its own gate: `AI_STL_STRENGTH`, else `stl-strength` on the PATH (not AI_STL2GOO). The arguments: the .stl (through `_slice_path`), `fix` and `load` one per line (`WHERE` a side or `box:x0,y0,z0,x1,y1,z1`, a load `WHERE=FX,FY,FZ`), `name` (else the file's name, cleaned), `notes` (2000 characters at most), the material (`resin`, or `strength_mpa`, `elongation_pct`, `modulus_mpa`), `nu`, `safety`, `layer_dir`, `interlayer`, `cell` and `scale`, each checked before anything runs; the folder is `strength/` of the workspace. `_slice_run` runs it like stl2goo (its JSON, the `[aicli file]` lines, report.html first, the progress lines of `--progress`). Its exit 2 is a refusal, the error with its options |
| grep | `_run` → `exec grep -rn -e <pattern> -- <path>` |
| bash | temp file, `_run` → `exec bash <file>`; on the web page the workspace's pictures and sounds (`workspace_pictures()`) are looked at before and after the call, and the new or changed ones (`picture_changes()`) are added to the result as `[aicli file] NAME` lines (the model sees them; `result_files()`, `without_result_files()`), offered like the other files with their `file_version()`. Any tool's result may name files so (a `perl` call that prints the lines, a job's text): `tools::offered_files()` offers each one that is a file of the workspace (`_offer_rel`: where it leads, `_resolve`; not out of it, once, in order), and every display drops the lines |
| python | `python_6c3f`: the script in a temp folder (`aicli_python_*`, removed after), `_run` → `exec python3 -I <file>` (no PYTHON* settings, no user site, not the script's folder on the path), `MPLBACKEND=Agg` and `MPLCONFIGDIR` (that folder) set in the child; the sandbox and `AI_TOOL_TIMEOUT` as bash. On the web page the pictures it made are offered as bash's are (`handle_llm_response`). `available` with `python3` on the PATH; numpy, scipy and matplotlib are the dev image's (`python3-numpy`, `python3-scipy`, `python3-matplotlib`), trimesh and manifold3d (its booleans) are pip's (not in Ubuntu 24.04: pinned with the SHA-256 of each wheel, `--no-deps`, in the Dockerfile), not checked by the offer |
| perl | `_run` → `eval` in package `aicli::tool`, or `Safe->reval` (`AI_PERL_SAFE`) |
| fetch, search | `tools::_http` → `loop::http` (web proxy, timeout, size limit, redirects). fetch with `output` (`_fetch_save`): the name through `_path` before the request; only `application/pdf` (its body must start with `%PDF-`), `text/*`, and `application/octet-stream` for a URL path in `.pdf`; `AI_WEB_SAVE_MAX` (20 MB) is the request's `max_size`, and a body cut there is an error; `free_name`, the folders made, `_write_whole`; `wrote NAME: ...` names it for `offered_file` (`%NAMED_BY_RESULT`) |
| generate_image | `tools::_http` → `loop::http` to `AI_IMAGE_URL` (the model argument as the request's `model`, `flux2-klein-4b` when empty; the service checks each model's sizes and steps); the PNG is written by `_write_whole` (the old file goes to the undo journal through `_changing`, the bytes to a temp name, renamed when whole). `image_output()` names the file (the default too); `free_name()` gives the first free name when that one is taken (a picture is never replaced), and `offered_file()` reads the name from the result line (`wrote NAME: ...`). A qwen-image-1, FLUX.2 or minimax-h3-image picture, and an edit with flux2-dev or flux2-klein-9b (the other edits are one request), is a job of the service (`_image_job`: POST `/v1/images/jobs` with the PNG asked for, the state polled on a `loop::timer` every `AI_IMAGE_POLL` seconds, the content fetched when it is completed, `_finish_qi1` writes it, with the size the job's state names when the request gave none); a request that waits for minutes would be cut off by nginx's read timeout. Only with `AI_IMAGE_URL` |
| image_loras | `image_loras_5e2a`: the LoRAs of the image service's models (`_image_lora_list`: `GET /v1/models?kind=image` at `AI_IMAGE_URL`, through `AI_IMAGE_PROXY`, waited for even in a job), one line a model with each LoRA's recipe; `generate_image` checks its `lora` against the same list. Offered with `AI_IMAGE_URL` and `AI_IMAGE` |
| speech | the same for the speech service (`AI_SPEECH_URL`): the WAV, named by `speech_output()` (a taken name gets `free_name()`'s next one), written by `_write_whole`; the answer must start with RIFF; `offered_file()` reads the name from the result. Only with `AI_SPEECH_URL` |
| generate_audio | the same for the audio service (`AI_AUDIO_URL`, AudioLDM 2): a job of the service, `_image_job` with `jobs` `/v1/audio/jobs`, `env` `AI_AUDIO` (`AI_AUDIO_POLL`, `AI_AUDIO_TIMEOUT`) and `accept` `audio/wav`: its POST, its state polled by `_watch_qi1`, its WAV at `.../content`; the WAV, named by `audio_output()`, is written by `_write_whole` in `_finish_wav`; the answer must start with RIFF; `offered_file()` reads the name from the result. Only with `AI_AUDIO_URL` |
| generate_3d | a job of several requests (`AI_3D_URL`, TRELLIS.2): no model is named (the service picks its default), POST `/v1/3d/generations` (the picture in base64, checked by `_image_type`) answers a job id (a 413 of the web server in front: `_model3d_too_large`, the sizes and the advice to shrink it), `GET .../ID` is asked on a `loop::timer` every `AI_3D_POLL` seconds until the job is completed or failed (`AI_3D_TIMEOUT` stops asking), `GET .../ID/content` is the model (a GLB must start with `glTF`; an STL is 84 bytes and 50 a face, as its count says), written by `_write_whole` and named by `model3d_output()` (`.glb` or `.stl`) and `free_name()`. The format `mesh` asks for `texture: false`, `stl` for `format: stl` and its `size_mm`, `hollow_mm` and `drain_mm` (an STL only; a drain only with a hollow). For the main agent the start (POST) is waited for, the tool answers the job's id at once, and the watch (`_watch_3d`) goes on on the event loop: it asks the state on a timer (its progress goes to the job's record, `note`, which `job` shows: the stage and step; a state that gets no answer, 0 or 502 to 504, is asked again with a progress note, and the poll waits 120 s; only the limit AI_3D_TIMEOUT ends such a watch, `_watch_3d`'s `$over`) and, when the job is done, downloads the model and writes it (`_finish_3d`, the job's finish). A sub-agent's call is one `tools::job` whose `start` chains the same requests (waited for by `_wait_job()`, handed back as it is). A stop during the start cancels the job (DELETE); a cancel of the chat's job while the start waits for the id is kept and the DELETE is sent when the id comes (no watch); after the start a stop of the turn does not stop the job (its requests are `keep_on_abort`), the end of the chat cancels it in the service (`jobs::end_local`), and so does a timeout (AI_3D_TIMEOUT; its DELETE's answer is checked: the error says whether the service cancelled it). A start with no answer (curl's timeout, or a 502 to 504 of the web server in front) is an error that says the job may be running in the service with no id here, so nothing is watched or cancelled (`_cancelled_3d` is the check of a DELETE's answer). An interrupted job is resumed by the service (POST `.../resume`, once). Offered by `AI_3D` like the other generators (the capability `3d`) |
| job | the jobs of this chat: the list, one job's state and result, or its cancel (see Jobs) | in-process (package `jobs`), no process |
| remote_list, remote_call | the typed tools of the account's remote agents (`remote_tools.pm`): `remote_list` the agents and their tools, `remote_call` one tool of one agent with its arguments as a JSON object. Offered only in the web interface, for a project of an account, with a broker to ask (`ui::broker_configured`). `remote_list` is not offered to a chat with helpers: `helpers` shows the same. Through `ui::_broker_ask` (the socket, or `$ui::BROKER_ASK` in the tests), synchronous for the main agent (`_remote_tool`), a job of the loop for a sub-agent. The output is cut at 64 KB |
| transcribe | `tools::_http` to `ai::asr_file_url()` (`AI_ASR_FILE_URL`, else `AI_ASR_URL`: the recognizer of `/voice`): a multipart body (`ai::multipart_body`, `ai::asr_parts`) with the file, the language and, for translate, the task; the text of the JSON answer |
| voices, create_voice | `tools::_http` to the speech service (`AI_SPEECH_URL`): `GET /v1/audio/voices` (the names and the words of their recordings, a name filter), `POST /v1/audio/voices` (multipart: the WAV, `ref_text`, `name`; 409 is a name the service has) |
| agent | `agent::launch` + `agent::wait` |

Tools are called natively by default: the request has their JSON schemas (from
the same table: the names and the properties in the order of the syntax), and
the server returns the calls as tool_calls. The result of such a call is a
message with role "tool" and the id of the call. The text syntax above is the
fallback (AI_TOOL_CALLS=text, or a model that writes it): calls are parsed from
the answer, the /// header and a code fence before it are optional.

There is no confirmation step, by choice. The file tools are confined to the
workspace (`$ai::WORKSPACE`, set by `ai::set_workspace()` at start from
`AI_WORKSPACE` or the current directory; `@ai::WORKSPACE_ALLOW`).
`tools::_resolve()` finds where a path really leads, name by name: a symbolic
link is read with `readlink` and replaced by its target, `..` drops the name
before it, a name that does not exist is kept as it is (so new files and
links to nowhere resolve too). `tools::_path()` dies with "outside of the
workspace" unless that place is under an allowed root. Never judge a path by
a pattern over its text: a regex cannot see symlinks (`new/../link_out/x`),
`t/66_workspace.t` has the cases.
Forked tools (`bash`, `perl`, `grep`) are confined by the kernel:
`ai::sandbox_child()` is a `@utils::CHILD_INIT` hook, it runs in the child of
`utils::fork_child()` after the output is redirected and before the settings
are wiped, and calls `sandbox::confine(ai::sandbox_policy())`. `package
sandbox` (utils.pm) is Landlock through `syscall()`: create a ruleset for the
write rights (and read rights with `AI_SANDBOX_READ`), allow each path (opened
with `O_PATH`, file rules get only file rights), `prctl(NO_NEW_PRIVS)`,
restrict. It is per process, inherited, and cannot be taken back, so it must
only ever run in a forked child, or in a session worker (`worker::confine()`, the
worker's own process: the chat of a session, with its tools' children inheriting
the limit: the workspace, the temp directory, the sandbox devices and the
session's own directory; reads everywhere). Never in the master. The policy is
empty (no sandbox) for `AI_SANDBOX=off`, no workspace, or the workspace `/`.

## Commands

One table, `@ai::COMMANDS` (`run`, `help`, `usage`, `complete`), drives
execution (`handle_command()`), `/help` and TAB completion
(`setup_commands()` builds `$ai::cmds` from it). Add a command there and
nowhere else. `handle_command()` returns undef for chat text, 0 for a handled
command, 1 to leave; a command line never reaches the LLM. `/retry` and
`/rewind` use `rewind_chat()`: it only cuts the end of the conversation (to
`chat.archive`), the start stays as it is.
What counts as the user's input is `is_user_input()`: a user message that is not a tool result, not
a summary of the context, not a job's result (`[job J1 (`), and not a tool's picture (the image tool's
`Image: NAME` lines that carry the pictures). `rewind_chat()` takes the exchanges out from the last of
these on, so a revert takes the question with everything after it: the calls, the pictures and the answers.
The page's revert (`POST /rewind`) is the same. A revert while an answer runs cancels that turn, as the stop does
(`worker::_message` sets `$::ABORT`), and the exchanges come out when the turn has ended, before the next input is
taken (`$ui::PENDING_REWIND`, `ui::_apply_rewind` at the start of `ui::input`): the request is not refused, and a
message that waits behind it is the next input.
`/restart` (and the page's restart button, `POST /restart`) makes the request that failed
again: `restart_turn()` takes an answer that was cut short off the end of the chat (into
`chat.archive`) and runs `run_turn()` on what is left, so the tool runs before it stay. A request
that fails sets the marker file `failed` in the session dir (`_failed()`, `failed_turn()`, a
`restart` event on each change); a revert clears it. The page gets its restart as the input item
`{restart => 1}` (the worker queues it, `ui::input()` passes it, `chat_loop` runs it in the turn
flow). Only the last turn of a session can be restarted, and only while nothing came after it.

`redo` (the page's redo button, `POST /redo`) makes the last request again with its answer taken out. The page's button shows
"ok" and "cancel" on the first click, and is enabled on the last exchange only, as revert is. The worker queues `{redo => 1}`
(`worker::_message`, refused with "wait for the answer" while a turn runs); `ui::input()` passes it and `chat_loop` runs
`redo_turn()` (ai.pm): the messages after the last `is_user_input` are archived, the chat is written without them, the `failed`
marker is cleared, their jobs are dropped (`jobs::drop`), a `redo` event tells the page to take the answer off (the question's
pictures stay), and `run_turn()` makes the request again. t/159_redo.t.

A tool's result on the page is a summary line (`output: N lines, X KB`) that opens to the whole output on a click, with a
download button. Up to `AI_TOOL_INLINE` bytes (64 KB) the whole output goes in the event (`full`); a larger one is kept in
`<session>/outputs/<call id>.txt` and fetched by `GET /output?session=&id=[&download=1]` (`ui::_output`, with the owner check
of `_file`). The model still gets the cut copy (`AI_TOOL_MAX_OUTPUT`). Helpers: `output_key`, `output_summary`, `output_view` in
ai.pm; `$LAST_OUTPUT` is set by `execute_tool`. t/157_tool_output.t.

## Sessions

`meta` (JSON lines, `record_meta()`, `meta_of()`): the thinking and the usage line of each kept
answer, for the web page's history. Never in the chat messages (the model would get them). A line
matches its message by index and by a hash of the answer, so a rewind or a compaction makes it
unused without any clean-up.

`$AI_DIR/sessions/<name>/` with `chat` (conversation), `prompt` + `template`
(system prompt and the template it came from), `model`, `history` (readline,
saved and loaded by `use_session()` when the session changes).
Names match `^[A-Za-z0-9_][A-Za-z0-9_.-]*$`, checked by
`valid_session_name()` everywhere a name comes in. There is always a current
session: `delete_session()` of the current one moves on to a new, empty one,
`reset_session()` empties it in place.

Sessions must not pile up, and conversations must not vanish:
`%AUTO_SESSION` has the sessions this process made up a name for, at `END`
`drop_empty_sessions()` removes those in which nothing happened
(`session_info()->{empty}`: only the system prompt, no model, usage, archive,
undo or agents). `tidy_sessions()` at start removes empty made-up sessions
older than a day (crash leftovers; a younger one may belong to a running
process). A session with a conversation, or one the user named, is only
removed on request: `/session delete`, `/session prune` (asks via
`ai::confirm()`), `AI_SESSION_KEEP_DAYS`. `use_session()` notes the
working directory in `cwd`; `last_session()` finds the most recent session of
a directory for `-c`. `chat_completion()` returns true when the turn ended
with an answer, `one_shot()` makes the exit code of `-p` out of that. It waits
for the jobs the turn started and gives their results a turn (`job_turn()`), at
most `AI_JOB_TURNS` of them.

## Providers

The chat has one main provider (`chat_setup`: `AI_PROVIDER`, the key's prefix,
or `AI_LOCAL_SERVER`), kept in `$MAIN_PROVIDER`, `$MAIN_ENDPOINT`, `$MAIN_KEY`.
Every other provider with a key of its own (`AI_API_KEY_<NAME>`, from
`provider_keys()`) is reached too: `provider_names()` lists them, `use_provider()`
makes one the chat's (endpoint, key, `$AI_URL` from `ai_url()`), `with_provider()`
does it for the time of a call. `all_models()` lists every provider as
`[provider, id]` pairs (`@ALL_MODELS`), and the label is `provider/id`
(`model_label()`, `current_label()`). `resolve_model()` and `choice_pair()` read a
choice: a label of the list, a bare id (the chat's provider first, else the one
provider that has it), or a label of a provider the list does not have. `set_model()`
writes the session's `model` and `provider` files, `read_session_provider()` reads
the second on `use_session()`. The context is keyed `"provider/id"` in `%MODEL_CONTEXT`.
The web page gets the list as `models` events (`ui::_send_models`); its choices
come as `POST /model` and are switched in the chat's flow (`ui::input()`).
The menu's thinking select (the session's own; on default the account's setting applies, see the
account's settings) posts `POST /thinking` (`{"level"}`); the worker calls
`ai::set_thinking()` at once (the session's `thinking` file), which emits `thinking`
(`{level}`: `thinking_session()`, '' for the default) to every page; `/thinking` and
the model's `thinking` tool go the same way, and the state carries `thinking`.

`%ai::PROVIDERS` (URL, key prefix) and a `provider::<name>` package with
`req()` (chat request) and `raw()` (raw completion request). All are OpenAI
compatible streaming APIs: cerebras, openrouter, nvidia, openai, lemonade, and `local`
for `AI_LOCAL_SERVER`. `anthropic` is the Messages API: `provider::anthropic`
has its own `req()` and `headers()` (the `x-api-key` header, see
`provider_headers()`), and `ai::new_stream()` reads its events (`message_start`,
`content_block_delta`, `message_delta` for the usage).
The local server's request (`provider::local::req`) names the sampling values the user did not set in `sampling_fallback`, so
the model's own value wins; the stream keeps `finish_detail` (`ai::repetition_of`, the loop guard: one copy of a repeated reply
by `ai::trim_repetition`, its calls not run, a note; in `run_turn` and the sub-agents' `response()`). With `after_reasoning` (the thinking looped first) the
reply goes and is asked once more with thinking off (`ai::thinking_again`, the page's event `again`); so is a reply with no answer
after its thinking (the plain ask, `$nudged`). Only a local server gets the thinking off.
Other APIs are reached through an OpenAI compatible gateway, such as LiteLLM or OpenRouter.

## Tests

| file | covers |
|------|--------|
| `t/10_sessions.t` | `ai.pl` as a process: sessions, startup checks, `--help` |
| `t/15_logging_privileges.t` | stdout/stderr/`AI_LOG`, who to become when started as root |
| `t/20_response_tool_handling.t` | tool call parsing on real model output |
| `t/30_prompt.t` | generated tools prompt, examples parse |
| `t/40_chat_loop.t` | agent loop, streaming, thinking, errors, abort (scripted LLM) |
| `t/45_http_e2e.t` | real curl against a fake server: loop, rate limit headers, usage, parallel sub-agents, `ai.pl` end to end |
| `t/50_commands.t` | slash commands, input readers, completion |
| `t/55_session_cleanup.t` | empty sessions removed at exit and start, `/session prune`, `AI_SESSION_KEEP_DAYS`, the session list |
| `t/60_tools.t` | `fork_run`, environment, bash/perl/Safe/read/write/grep |
| `t/65_file_tools.t` | lines, replace, the ed engine, edit, delete, move, mkdir, list, find (`walk_tree` options) |
| `t/67_sandbox.t` | Landlock for forked tools: writes, reads, child processes, extra paths, fallbacks (skipped without kernel support) |
| `t/66_workspace.t` | workspace confinement: `..`, absolute paths, symlinks, every file tool, `/workspace` |
| `t/70_retry_usage_context.t` | retry/backoff, rate limits, usage, budget, context management |
| `t/80_agents.t` | sub-agents (parallel, limits, errors, abort), the status line |
| `t/82_footer.t` | the footer (`tui.pm` bar mode, line fallback, resize, close), `fmt_k`, speeds, cached tokens, the info line from a mocked request |
| `t/84_providers.t` | providers: detection by key, OpenAI and Anthropic requests and stream, the curl shim, tool calls in the text, the logging of server calls |
| `t/86_native_tools.t` | native tool calls: tools in the request, calls and results, pieces of arguments, errors, the text fallback, sub-agents |
| `t/87_images.t` | pictures: the formats, the `image` tool (workspace, refusals, size), the picture message in a turn, its form for OpenAI and Anthropic, the estimate |
| `t/92_convert.t` | ImageMagick: the `convert` tool (its colours, gray and sepia, given only when asked for; another one refused) and the shrinking of `image`, with a stand-in program (arguments, environment, refusals, failures, sub-agent) and the real one when it is installed (formats, crop, turn, quality, the policy) |
| `t/93_thinking_view.t` | the thinking view: spin, text or off (AI_THINKING_VIEW, AI_SHOW_THINKING, `/thinking-view`), the printer in each, a whole turn without the thinking in the chat |
| `t/94_perl_prompt.t` | the `perl` template: what it asks of the agent for Perl, that it names no project module, that a session built from it has it |
| `t/96_grounding_loop.t` | the `devel` tool (profiles, filter, cache, a missing program, the counts: the version line is no entry, a missing program not counted, no rock said so, the built lists, the system prompt without a module list) and loop control (`stuck_check()`: the same errors stop, different errors and successes do not) |
| `t/88_markdown.t` | markdown of the answer: headings, emphasis, code, lists, tables, streaming, the printer |
| `t/89_context_thinking.t` | the reasoning setting (the order: the session's, the account's, `AI_THINKING`; levels: `reasoning_effort`, OpenRouter's `reasoning`; `set_thinking()` and its event; the `thinking` tool), what the request says, the first request through compactions, `/context` |
| `t/97_live.t` | a real model, only when `AI_LIVE_SERVER` is set (`AI_LIVE_MODEL`, optional `AI_LIVE_SEARXNG`): one answer, a native tool call, the thinking setting, search. Skipped otherwise |
| `t/100_ui.t` | the web interface: routes, the token, origin check, body limits, the input queue, the event stream on socket pairs; the listen addresses (IPv4, IPv6, `::`), stop and start on the same port, TLS with a generated certificate (a https request, the Secure cookie), the state of the speech recognizer; then `ai.pl --ui` as a child, a message in and the streamed answer out, Ctrl-C |
| `t/193_login_page.t` | the login page's code field (in the form, the one-time-code form), its 429 text with Retry-After, the 401 text and the cleared code; the page asks `/auth/me` when it opens and a session goes to the chat with `location.replace`, and a login replaces the page too (the back button does not show it); nginx's two login locations are limited by the login zone and answer the throttle with 429 (`limit_req_status`) |
| `t/192_totp.t` | the two-step login of auth.pl (TOTP, RFC 6238): the RFC 4226 and RFC 6238 vectors, base32 (RFC 4648), the steps accepted (the one before and after, each once, two away refused), the secrets file (0600, no password in it), the enrollment on the terminal (`user totp`: a wrong code turns nothing on, the right one does and is not accepted again at once, a second enrollment refused, `totp off`, `user del` takes it away), the login (password first, then the code; a wrong or missing code 401; a code counted by the throttle: 429 after five; an account with no second step ignores the code); PAM is a stub |
| `t/191_auth_throttle.t` | the brute-force throttle of auth.pl: an account waits after AI_AUTH_FAIL_LIMIT failures, the wait doubling and capped (AI_AUTH_LOCK_BASE, AI_AUTH_LOCK_MAX), a success and a quiet day clear it, a refused try is 429 with Retry-After and no failure and no PAM call; a source address waits after AI_AUTH_SOURCE_LIMIT failures in its window (another address not held back); a name that is no account counts for its source only; the state is a 0600 file with no password; old entries dropped; `user unlock`; the status line of a 429. PAM is a stub |
| `t/122_auth_password.t` | the password rules of auth.pl (length, printable, not the name, AI_AUTH_MINLEN), the SHA-512 crypt hash (rounds, salt, it checks), set_password asked twice (no echo on a terminal, refused when they differ or break the rules), the hash given to chpasswd -e on standard input and not the password |
| `t/124_remote_agents.t` | a remote agent end to end: a broker process (its listener and its Unix socket) and an `ai.pl --agent` process; a job with the agent's tags runs in the agent's project directory and its output and exit code come back; a job with no tags, a bad tag, a timeout over the limit, another account's project, and an operation the broker does not have are refused |
| `t/225_bound_project.t` | the bound project (`--project`, `AI_AGENT_PROJECT`): the checkout is the work directory itself, another project of the account runs under `$AI_DIR/work`, the project's name announced to the broker, the model's delete and move tools refuse the workspace's own directory |
| `t/228_repetition.t` | the local server's request: `sampling_fallback` with the sampling names the user did not set (four, or three with AI_TOP_K; none for openai, openrouter, nvidia); the loop guard: `trim_repetition` (a loop, none, UTF-8, period 0 and too large), a streamed reply ending as a loop (one copy kept, the note on the terminal and as a notice of the page, one request), a half-written call of a loop never runs (a whole call in a loop of text does), a sub-agent's trimmed answer with its error and no retry; a loop that began in the thinking (`after_reasoning`): asked once more with thinking off, the chat and a sub-agent |
| `t/128_agent_routes.t` | the web interface's agent routes with a stand-in broker: a token for the login's user (no login: refused, nothing asked), the list, a revocation (a name needed), a refusal of the broker (502 with its reason) |
| `t/127_enroll_e2e.t` | the enrollment end to end (a machine section: one machine credential serves two agents, a revoked machine stops both, a job names its agent): a broker with its state file, the user's token and list over the socket, `ai.pl --enroll` (a wrong token refused, the right one keeps agent.json 0600, the token not printed), `ai.pl --agent` with that file and no token on its command line runs a job, a revocation stops it; an unwritable AI_DIR or work directory refused before the token is used (the same token enrolls after), AI_AGENT_WORK as the work directory and --work over it |
| `t/224_agent_sh.t` | `agent.sh`, `pods/run.sh` and `pods/entrypoint.sh` with a stand-in `docker` (its arguments recorded): two steps per start (the enrollment step gets only the flavor and build options; the agent step the directory, AI_AGENT_WORK, AI_DIR and AI_AGENT_PROJECT), the machine file in its volume and an older one moved there, no mount from the home directory, one volume per flavor, the first start and the later ones, the enrollment's defaults (name, tags), refusals before anything starts, running and stopped containers, `--stop`, `-d`, two directories of one name, a directory with a space, run.sh's defaults unchanged and its overrides, AI_AGENT_WORK in the entrypoint, the sudo chown of AI_DIR; shellcheck of the scripts when installed |
| `t/233_restart_agent.t` | the restart of an agent: the hub keeps its restart level (0, 1 or 2) and auto_update, and refuses other values; the agent's restart request (no valid ID, old, no AI_AGENT_RESTART, an update at level 1, the ID kept in restart.last is ignored, an unwritable state directory, a job that finishes first, a job that does not, exit 75 or 76); the announce; the control mailbox's request and the master's write; the master's restart (the named machine, this server refused, the busy sessions and helper tasks named and force, its own turn answered at once and sent after it, a detached agent's update refused, an old agent, the wait for the start, the cancel, the version words) |
| `t/235_stream_resume.t` | the event stream after a cut connection: the events kept with their IDs, what a page missed (one account's only, pieces of a text joined), an ID not known any more (the whole chat), the running answer for a page that opens the chat in the middle of a turn |
| `t/238_web_security.t` | the cookie's name and the old one, the role of the gate, nginx's rules (the login not passed on, the limits, the log), and no inline code in the pages (the policy's hash of the import map) |
| `t/126_enrollment.t` | the enrollment without sockets: a user's token (only its hash kept, a new one replaces it, used once: a second use is refused), agents enrolled with it (own token, hash only), the names and tags checked, the list of a user, revocation (owner only, the token stops), the state file over a restart |
| `t/135_error_display.t` | the errors of a tool read whole on the page (a line is not cut at the terminal width there; an error has up to 40 lines, a result 8) |
| `t/154_ocr.t` | the ocr tool: the text of a picture (tesseract's program stood in, the OCR service's job stood in); the text saved beside the picture as NAME.txt (a folder, a taken name goes to the next free one, a write that fails keeps the text and says why, non-ASCII bytes); the result is the text, its `[aicli file]` line and the note for the model last (`tools::ocr_result`, `ocr_split`, `ocr_block`); the engine, the language, the page mode, the prompt, the job's states |
| `t/237_job_text.t` | a job's text, progress, file names and list note reach the page once encoded (`jobs::detail`, `jobs::view`): the characters of a quote, a dash, a bullet, é, €, 日本 are not double-encoded, and a cut at 65536 characters is between characters; the OCR block's data the same way |
| `t/134_history_tools.t` | the OCR block of the page once in the history (a job's message `[job J1 (ocr): done]`, not a message of the user; tesseract's text on its tool's item, after its result); the whole call of a tool line (`full`: each argument in full, a multi-line value indented), a result is the one of its own answer (an id may come again), the history of a session on the page: the tool calls of the chat with their results, in their place between what was said and the answers, a call without a result yet has none |
| `t/133_favicon.t` | the icon of the pages: favicon.ico (16, 32, 48, 64, 256 pixels) and favicon.svg, a strawberry drawn for aicli (not emoji artwork); both pages link it; nginx serves it publicly; the local interface answers it without a login |
| `t/136_api_token.t` | the API tokens of the services (`/auth/api/token`, aud=flm): issued from a login only, verified with `?aud=flm` (a login refused for it, an API token refused for the page), no renewal, a user that is not an account, a token past its time, the end at logout |
| `t/137_agent_defaults.t` | the enrollment defaults: the name is a random UUID version 4 (each new), no tags are made from programs (the tags are the enrollment's own, `--tags`) |
| `t/144_web_files.t` | the files of a session on the page: `GET /file` (a picture or a sound inline, the rest an attachment, sandboxed; a login sees the projects of its own account only; a link or `..` out of the project, an absolute path, a bad session name and a folder refused; the size limit; only GET), the history's `files` (a call that wrote a file still there, not a failed call, not one without its result; a job's start call has the job's file, from the session's `jobs` file, `jobs::files_in`), the master's `file` event (the active session only, with its session) |
| `t/155_vision.t` | the tools that need a server capability: the image tool (`vision`), `generate_image` (`image`), `generate_audio` (`audio`), `generate_3d` (`3d`). The server's model list gives each model its capabilities (`%MODEL_CAPS`, kept by `fetch_models`); each tool is offered by its flag (`AI_VISION`, `AI_IMAGE`, `AI_AUDIO`: 1 always, 0 never, `ai::flag_allows()`), unset when the provider's list has a model with that capability (for any chat model of the provider, not per model), not offered without one; the generators also need their URL; no list at all: off unless the flag says 1 |
| `t/156_look.t` | the look tool: a workspace picture goes to a vision model for one question and its text comes back. The model is the picture default (the page's setting, else the chat's own when it sees pictures, else Qwen3.5-4B) or the one the call names (a listed vision model; another model is refused); no look without a listed vision model, none for a sub-agent. `request_completion` is stubbed |
| `t/154_ocr.t` | the `ocr` tool: the OCR model (`loop::http` stand-in: the job's POST, state and content; the URL and body; the default engine choice; `AI_IMAGE_URL` as the address and `AI_OCR_URL` winning; the engine `tesseract` forced; the model unavailable named; `prompt` passed, `language` ignored; 429; a failed job with the tesseract hint; empty and non-ASCII text; GIF converted, skipped without ImageMagick; cancel sends DELETE) and the tesseract path: the text of a picture with its language and page mode (English and mode 3 by default; `eng+nld` joined; the arguments in order), no text is said, a failure of the program is an error with its output, the temp file removed in each case, refusals (a language that is not a name, a page mode above 13 or not a number, a file that is not a picture, no such file, a path out of the workspace, no picture named), not offered without tesseract on the PATH; a stand-in program, the real tesseract not tested here (no picture with text is made in the tests) |
| `t/153_qr.t` | the QR tools: `qr_encode` (qrencode: the text after `--`, the size and level, the defaults, a taken name goes to the next free one, the refusals, the file offered in a turn), `qr_decode` (zbarimg: the text, no code as the answer "no code", a failure with its output, a non-picture refused, a path out of the workspace refused); stand-in programs, the real qrencode round trip, the real zbarimg round trip when installed; no program on the PATH: the tool is not offered |
| `t/152_binary_display.t` | a tool result that is not text (NUL bytes, or not UTF-8) is shown as its size in both displays (`ai::binary_note`, `ai::is_binary`), the model still gets all of it; a text read shows its lines; a change to a binary file (`_changing`: old or new binary) is "a binary file" in the diff, a text change keeps its diff |
| `t/175_revert_running.t` | a revert while a turn runs (worker.pm, ui.pm): the turn is cancelled (`$::ABORT`), the exchange stays until it has ended, then it comes out before the next input is taken (the history goes to the page), the revert is not refused; a revert with no turn takes the exchange out at once; a count that is not a number does nothing |
| `t/177_datetime.t` | the `datetime` tool: offered with its three optional arguments (sub-agents too), the result is the clock in the user's zone (this machine's when none) with its zone name, then UTC (the clock is now); a native and a text call both run it; the zone argument, a clock time converted between zones (fixed dates), TZ put back, refusals (a zone not known, a time not a date and a clock) |
| `t/186_remote_call_e2e.t` | a typed tool of a remote agent end to end: the broker and `ai.pl --agent --tools FILE` as processes; the agent's tools seen by the account (no flags, no programs), a call's argv built from the spec (fixed args, the flag, the positional word, a boolean false), the exit code, the job in the project's directory on the agent; refused: a range, a required argument, a value with a leading `-`, an unknown argument, a tool or an agent that is not there, another account's project |
| `t/185_remote_call_tool.t` | the chat's `remote_list` and `remote_call` (`ai.pm`): offered only in the web interface, in a project of an account, with a broker; `remote_list` asks `remote_tools` and says the agents and their tools; `remote_call` asks `call` with the arguments as a JSON object and the session; the output is the result, a non-zero exit or a refusal the error; a bad argument is refused before anything is asked; a long output is cut; a sub-agent's call is a job |
| `t/184_remote_call_hub.t` | the typed tools at the broker, without sockets: an agent announces its tools (checked, its own token, kept in the state file across a restart), the account's `remote_tools` (another account sees none), a `call` is checked against the agent's tools and refused before it is queued (an unknown agent, tool or argument, another account, a bad name, a timeout, no connection), a call goes to the named agent only (the other one's poll is not given it), its job has the tool and its arguments and no argv, its answer comes back, a named agent not connected is refused at once |
| `t/189_pods_fetch.t` | the pods' fetch stage (`pods/Dockerfile`): the pin is the same in `pods/docker-bake.hcl`, the modules the install line copies are the main image's modules, and when the clone has the pinned commit, that commit has exactly those modules (a pin not moved with the install line fails here) |
| `t/188_live_web.t` | the web page's live mic (`ui.pm`'s `/voice/live` WebSocket): no token (401), a plain GET (400), another site's origin (403), no recognizer (101, then the open message with code 503 and close 1000), a server with no live streams (open with code 501, `live` false), a stream's words (one behind the pieces, the done text after the end, its close, the speech server's close), an odd length (the done message's error, close), the limit (the error past 120 s), audio after the end (refused), an idle socket (ended, its stream closed on the speech server), the lag (a slow speech server: the seconds not taken yet), a socket the page closes (its stream closed). Against `t/lib/FakeStreams.pm` (the live option, a server for each socket) and `t/lib/WSSocket.pm` |
| `t/188_random_number.t` | `random_number`: whole numbers from a true random source, in the range asked (the bounds included, swapped when given the wrong way round), as many as asked; its arguments checked; `tool_seed` (empty or `random`: a random seed, else the whole number given) |
| `t/190_thinking_menu.t` | the page's thinking menu, the master's side: the page's state has the session's own setting (its `thinking` file: a level, a budget, '' for the default), a session's `thinking` event goes to the page only while the page is on that session. The route is in `t/100_ui.t`, the worker's message in `t/101_worker.t` |
| `t/189_websocket.t` | the WebSocket of the live mic at the frame level (`ui.pm`'s `_ws_*`, RFC 6455): the accept key of the RFC's example, the refused handshakes (version, key, upgrade, connection: 400), the frames the page sends (unmasked, reserved bits, a reserved opcode, a continuation with no message, a split or long control frame: 1002; a ping answered, an unasked pong ignored, the page's close answered), a text message that is not JSON or of an unknown type (1003), the audio's bytes as sent at each length (2, 126, 4000, 70000: masked), a message split in frames (one message), the end split in two text frames (one end), a message past the limit (1009). Against `t/lib/FakeStreams.pm` (the live option) with `live_speech::push_audio` and `end_audio` replaced, and `t/lib/WSSocket.pm` |
| `t/187_live_speech.t` | `/live`: a WAV file's PCM (16-bit mono at 16 kHz, else the reason), the stream's pushes (the audio that is there in one, at most `$PUSH_MAX` each, a slow server's backlog in one push of whole pieces, `?final=1` on the last only, the stream deleted when done), the words as the events leave them (a replacement in place, the final ones, a removal), the done text, the footer's line (the tentative ones grey, the newest that fit), the errors (no server, no audio, no live streams, a word event that names no word, a stream that ends before its text), the backlog (the audio not answered yet), cancel, and `/live`'s printed text. Against `t/lib/FakeStreams.pm`, a forked speech server |
| `t/183_remote_tools.t` | `remote_tools.pm`: the agent's full specs (its program is a name or a path, a mutating tool refused, the parameters' names, types, flags, patterns, choices and ranges checked), the public form (no program, no flags), a call's arguments (types, ranges, choices, patterns, a leading `-`, unknown or missing ones, a JSON boolean or `1`), the argv (fixed args, flags, positional values in order, a boolean as its flag), and the agent's own check of a call (a tool it does not have, arguments that do not fit: refused, nothing started) |
| `t/182_speech_model.t` | the mic's recognizers (`check_voice`: each endpoint of AI_ASR_URL and AI_ASR_FILE_URL is asked once, the mic is there when one answers, `unreachable` when none does, `none` when neither is set, the list from the whole-recording route); the speech model and language of the mic: the default (`AI_ASR_MODEL`, else whisper-v3:turbo), the language (en by default, `AI_ASR_LANGUAGE`, auto sends none, a choice that is not a code), the model of an account kept in `speech.json` (a bad or empty one), the account's speech language (in the settings, `t/176`) and the `language` field of each request (`asr_parts`, `transcribe`, not twice for the tool), the `lang` of a `/voice` item, the recognizer's list (its `/v1/models`, the models of kind transcription or with that capability, a list that does not answer gives none), `POST /settings/speech` (a model the list has, another is 400, an account with no session 409, GET 405, an empty model takes the choice back), the state's `speech`, a recording queued with its account's model, the worker recognizing it with that model (the default with none) |
| `t/178_geocode.t` | the place's look-up: the geocoder's request (`geo_url`: UTF-8 percent-coded, `AI_GEO_URL`), its answer checked (`geo_answer`: no answer, HTTP error, not JSON, no place, a position out of range, numbers), the route `POST /settings/locate` with a stand-in `loop::http`: the proxy and the User-Agent, one look-up at a time (429), a second within a second (429), the answer on the loop, a closed connection, refusals (no city, marks, not JSON, another account 409, GET 405), the page's button |
| `t/182_agent_tools.t` | the model settings (vision, sub-agent, speech recognition: the account first, then the environment); the `agent` tool's `tools`: the names become the sub-agent's allowed tools; none: all but agent and image; agent, image or an unknown name is an error; the sub-agent's request offers only its tools.
| `t/181_picture_check.t` | a turn whose pictures another model reads: that model is asked about each picture as a request of its own (`tools::ask_vision`, no history, no tools), its answer is a tool result in the chat (`picture_check`), the chat's model answers, and the pictures stay out of its requests (`wire_message`, `seen_by`); a redo asks again.
| `t/180_vision_env.t` | the page's vision model setting names the model of the pictures (AI_VISION_MODEL is not read): it wins over a chat model that sees pictures too (`vision_label`); unset, unlisted, or AI_VISION=0 as before.
| `t/179_location.t` | the `location` tool: offered with no argument (sub-agents too); nothing set (the defaults, where the user sets them); a place, a zone and the units of the account's settings; a zone alone (no place: the hint); a session made before a change keeps its prompt while the tool has the settings as they are now; a native and a text call run it |
| `t/181_pixel_font.t` | the pixel font of the page's font choice: VT323 in `ai/ui/vendor/fonts` (its licence there, the file is the one `NOTICE` names by its SHA-256, a WOFF2), the page's `@font-face` and `data-font="pixel"` (its size raised by `--fscale`), the menu's choice (default, pixel; default sets nothing), the agent's `GET /vendor/fonts/NAME.woff2` behind the login as `font/woff2`, 401 without the login, 404 for a missing file, a path out of the directory, or another extension |
| `t/180_device_position.t` | the device's position: the fix's rules (six decimals, the accuracy whole metres, the rules), kept per account with the server's time, fresh for `AI_POSITION_MAX_AGE` (not from the future), not the settings file; the `location` tool's first line from the device, the settings' place after it, a stale fix not reported, not in a session's prompt; `POST /settings/position` (the account's session, 409 for another, a bad value 400, GET 405) and the page's state |
| `t/176_locale.t` | the locale of an account: the units and the place (the defaults, the case of a unit, the refusals: a unit or measures that are not listed, marks in the city, a city over 80 characters, a latitude without a longitude, coordinates out of range), kept per account (one file; a file that is not JSON gives the defaults; a name that is not an account is not kept), the account of a directory under the root, the prompt's line (the units always, the place when given), a session made after a change has it and one made before keeps it; `GET`/`POST /settings` (the active session's account, the local operator's view, another account refused with 409, a bad value 400, the state's `locale`, PUT 405); the thinking (a level, on, off, a budget, '' the default; other values refused; a save without it keeps it; `thinking_default` from `AI_THINKING`) and `speech_language` (kept in lower case, `auto` kept, a value that is not a code or a list refused, empty is the default, `speech_language_default` for the page's placeholder); `POST /settings` with one field (the rest stay as kept, a lone latitude refused, an empty object changes nothing) |
| `t/174_watch_file.t` | `watch-file.sh`: a file that appears runs the command after it and is taken away; no file, no run; usage (exit 2); a failing command is logged with its exit code and the watch goes on; a touch during a run starts the next run; an interrupt of the group during a run leaves no file; the log: the default `watch-file.log` in the directory it runs in, `-l` names another, the command's stderr in it, the stop line; the option with no value refused (exit 2) |
| `t/173_capture.t` | `TestAI::capture`: what a block printed, an error in the block, and no capture file left behind, not even when the test is killed |
| `t/172_sse_reader.t` | the event reader the tests share (`t/lib/SSE.pm`, used by t/100 and t/102): a keep-alive comment (": ping") in the same read as an event, in front of it or between events, does not hide the events behind it |
| `t/171_picture_revert.t` | a picture the image tool showed the model is no input of the user (`is_user_input`): a turn with the image call, the picture's message and the answer, then one revert takes the whole exchange out; the user's own words with a picture (an upload) are input; a message of only `Image:` lines with no picture is input |
| `t/170_upload_pictures.t` | a picture the page uploaded goes to a model that sees pictures: the chat's own when its list entry has vision, else a listed vision model for that turn only (the page's setting names one, else Qwen3.5-4B, else the first listed); the chat keeps its model; the next message's model gets the picture's name, not the picture; a notice when no model sees it; not for a file that is not a picture, out of uploads/ (or with ..), not there; two pictures; AI_VISION=0 turns it off |
| `t/151_upload.t` | the "+" upload (`POST /upload`): a file kept in the active session's project under `uploads/` (any kind, the bytes as they were), a name taken gets the next free one, a name is only its last part (no folders, no hidden names, nothing with no name left), another account's session refused (403), `uploads` as a link refused, no session refused, a body over `$MAX_UPLOAD` refused by the reader (413) |
| `t/150_request_stamp.t` | the request stamp (UTC time, the user: the project's account or `local`, the checksum: SHA-256 of the body, the same body the same checksum); in web mode the retries are in the log stamped and not events for the page; the page's error for a failed request names the request by its stamp |
| `t/149_model_timeout.t` | the start with a model server that takes the connection and never answers: the model list and the context time out (`ai::LIST_TIMEOUT`), the error says so, the start goes on with no models |
| `t/148_stream_size.t` | the page's event stream stays small: a client sent more than 1 MB unread is closed (`ui::_queue`), the history of a session keeps to a budget (the newest exchanges), a call's arguments are cut, and an event too big has its long texts cut before it is queued |
| `t/204_multi_files.t` | a call or a job offers more than one file: the tool's own file and each `[aicli file] NAME` line of a result of any tool, in order, each once; a missing file, a name out of the project (`..`, an absolute path), a folder are not offered; two file events live, both in the history, the model's result has the lines and the page's not; a job's record (`file` the first, `files` all), its row, its detail (each file's size), the history file, its start call's history; an old record with only `file` |
| `t/205_translate.t` | the translate tool: offered with a translation model in the list (not to a chat model that is one, not without one); the smallest translation model first and the default, a bigger one by a loose name (27b); a text with both languages goes alone, no tools, thinking off, as TranslateGemma's one item with the codes (a name as its code); pt_BR, a name with a region; no source: the template's instruction in a plain turn; a picture as the image item with the codes (a data: URL), no source: the picture with an instruction; a GIF, a missing picture, text and a picture, a model without vision refused; a document in parts of `AI_TRANSLATE_PART`, the translations joined, `output` written and offered; an unknown language, no text, no target, a model that is not one, a loose model name, none listed; the translation model as the chat's model: no tools, no system prompt, an uploaded document as its text after the words (a picture not), cut with a note, the history unchanged, another model keeps both |
| `t/206_read_document.t` | read_document: a .docx (lines, tabs, breaks, entities, UTF-8; field codes and deleted text left out), an .odt, an .ods, a .pptx (slides in number order), an .xlsx (shared and inline strings); a .doc and RTF to catdoc (a stand-in on the PATH), no catdoc names its package; a PDF by pdftotext; plain text; a binary, another zip, no file, no path refused; a long text cut with its length, `output` written whole; `read` gives a document's text, plain files and other zips as they are |
| `t/147_bash_pictures.t` | a bash call on the web page: the pictures and sounds it made or changed are offered (a file event with a version, the model's result lists them, the history has them), a change to anything else and a failed call offer nothing |
| `t/168_3d_cleanup.t` | the end of the chat with a 3D job in a real service: a forked fake 3D service over HTTP (real curl, the real loop) gets the start and a state with its progress, then the DELETE that `jobs::end_local` sends: the job is cancelled in the service, and no model is written |
| `t/167_job_watch_3d.t` | a 3D model's job of the chat as the job tool shows it: its stage and step while it runs; a check of the running job in a turn (native and in the text) gets one answer and the turn ends (its calls not run); a check of a job that is done goes on; a stop of the turn does not fail the job (its watch goes on, its model is written); the end of the chat cancels it in the service (DELETE), and no model is written |
| `t/166_job_cancel_http.t` | a cancel (and a revert) of a running HTTP job (an image, a speech): the transfer is out of the loop and the connection closed (a listening socket that never answers, the real loop and curl), the job cancelled, its finish not run and nothing delivered; `loop::http_abort` on no request or a finished one changes nothing; a stop of the turn ends a transfer that is not kept, and not one with `keep_on_abort` |
| `t/156_generate_3d.t` | the generate_3d tool (the call answers at once, the watch writes the model when the loop runs, the job tool's progress, the states: done, failed, interrupted and resumed, a timeout (AI_3D_TIMEOUT) cancelled in the service, a timeout the service does not cancel (said so), a start with no answer (a timeout, 504: no id, nothing asked after it), a state with no answer (a timeout, 502: asked again, the model written), states that never answer (only the limit ends the watch), a busy state (429) ends it, the stop during the start (DELETE when the id comes), the stop after it (the job goes on), the end of the chat (DELETE)) (a textured GLB, the mesh alone, an STL with its size, a hollow STL with its walls and drain): the job's requests (the start's body: the picture in base64 and the options as the service names them; the state asked until it is done; the download), the GLB written whole and journaled, the default name (the picture's name), a name taken goes to the next free one, the refusals (no request made), the service's refusals and failures (busy, too large (413), a reason, no job id, a failed job, a lost job, a download that is not a model), a sub-agent's call (a job of the loop), the file offered |
| `t/161_restart.t` | a restart of a failed request: the request sent again is the one that failed, byte for byte, and the tool runs before it are not run again; a cut answer is taken out (kept in `chat.archive`) and the request is the one before it; a restart with no failure does nothing; the failure marker (set by a failed request, cleared by a restart or a revert, the `restart` events); the `/restart` command; the page's restart as the input item `{restart => 1}` |
| `t/165_thinking_only.t` | a reply with only its thinking (a `<think>` block, nothing else) and no call: asked once more, plainly, for that request only; a second one is an error for the page and marks the failure; after a tool result; a call in the answer to the ask runs |
| `t/164_job_detail.t` | the jobs of the page: the list has the running jobs first, then the archived ones (the newest first), with a first line of text and no text; the detail (`jobs::detail`): the whole text of a job that ended (cut at 64 KB), its input by the tool's argument names, its seconds, its file and the file's size, a running job's progress |
| `t/169_job_history.t` | the job history of a session (the file `jobs`): written as the jobs change, read again after a restart (a running job is cancelled, the results not in the chat yet are delivered with the next message, the ids go on), a revert takes its jobs out of the file, `AI_JOB_HISTORY` keeps the newest archived jobs, each session has its own history (a switch ends the running jobs of the process) |
| `t/163_job_watch.t` | a job the model only asks about, in native calls and in the text: a turn whose calls are all checks of running jobs gets one answer in text (asked with `tool_choice none`; a call in it is not run) and ends; a check of a job that is done, a cancel and a turn with another call go on with the model; `jobs::watching` with no calls |
| `t/162_jobs.t` | jobs (package jobs): a call answers its job's id at once, parallel jobs, the cap (AI_MAX_JOBS), a result delivered once (a user message with the id and state), a failed job, a cancel (the job tool; a late answer is nobody's), the job tool's list, status and refusals, the wake of an idle chat and no wake of a busy one, a start that dies takes no slot, a local job ends with the process, and a remote one is cancelled in its service too, the web master's idle check keeps a worker with jobs |
| `t/160_highlight.t` | syntax highlighting: the languages (tags, extensions), the tokens of each language (lossless, the classes), the lines, the terminal colours; diffs as rows (`ai::diff_rows`: the old or new text per line, the gaps, the maximum) and as the terminal draws them; the page's `diff` event (show_changes with an event sink, a binary file by its name); with node: the page's highlighter gives the same tokens as highlight.pm |
| `t/159_redo.t` | the redo of the last request: its answer is taken out (archived), the question stays once, and the request is made again; `redo_turn()`.
| `t/158_model_view.t` | the 3D view of a model on the page: `/viewer.js` and the `.js` files of `ai/ui/vendor/three` behind the login (nothing else of that directory, no `..`), `GET /file` sends a `.glb` and an `.stl` as downloads, the page's import map and no script from outside, the vendored files as `NOTICE` names them (checksums, no other `.js`, the MIT license); with node: the parsers of the viewer (a binary STL, a glTF with its own data, a glTF with a web address: no request leaves the page) |
| `t/157_tool_output.t` | a tool's output on the page: the summary line, the whole output inline up to `AI_TOOL_INLINE`, and a larger one fetched by `/output` (`ui::_output`).
| `t/157_voice_tools.t` | transcribe (the multipart request: the file, the language, the task; the text; no text; a 413 said as the size sent; refusals), voices (the names and their words, a filter, none), create_voice (the request; a name the service has, a refusal with its reason; refusals) |
| `t/157_ask_medical.t` | the `ask_medical` tool: a question (and a picture, when the model sees pictures) to a model the server lists with the capability `medical`, its answer the tool's text; the model named loosely; a picture to a model without `vision` refused; its thinking `AI_MEDICAL_THINKING` (off by default); not offered without a medical model, nor when the chat's model is medical; and `models_fresh`: the model list asked again past `AI_MODELS_MAX_AGE` |
| `t/146_generate_audio.t` | the generate_audio tool: the clip is a job (`POST /v1/audio/jobs`, its states polled, its WAV fetched) and the WAV written whole and journaled, a name taken goes to the next free one, the request (the seconds, steps and seed, the defaults), the refusals (no request made), a busy (429) or failed job and a non-WAV answer leave no file, the file offered |
| `t/143_speech.t` | the speech tool: the WAV written whole (a temp name renamed when whole), a name taken goes to the next free one and the file there stays, the request, the default name, the refusals (no request made), an answer that is not a WAV leaves no file, the file offered |
| `t/142_generate_image.t` | the generate_image tool: the PNG written whole and journaled, a name taken (a folder too) goes to the next free one and the file there stays, the request (the URL's slash, the size, steps and seed; another model named in the request and the result; qwen-image-1 is a job: POST `/v1/images/jobs` with the PNG asked for, its state polled until it is completed, then its content; with no steps the job has none; a busy and a failed job are errors with their reasons, and write no file), the default names, refusals (no request made), the service's errors leave no file, the file offered, a chat turn sends the `file` event, a failed call none |
| `t/145_multi_calls.t` | several tool calls in one answer: the same index for all of them, none, or one each, and interleaved argument pieces, are separate calls (`stream_call()`), each answered with its own id, in order; a failing call leaves the others to run; the calls are kept in one assistant message; each call's time and the totals in the usage (also the sub-agent's calls), `/usage` lists them |
| `t/141_create_session.t` | the model makes a session: the name made by the worker, the master makes it in the asking session's project and lists it, a switch to it in the same answer is accepted, the same name or a bad one is refused, not for a sub-agent or the terminal |
| `t/140_switch_session.t` | the model lists its project's sessions (this one marked, the empty ones and other projects left out, a filter) and switches the page: checked (same project, exists, not this one), kept by the master, the page's state has it, done when the turn is over only if the page is still on this session, refused as a failure when the target is gone |
| `t/139_rename_session.t` | the model's session rename: the tool (web only, not for a sub-agent; the name checked, its own name and a taken one refused), the master keeps the request, the page's state has it (a refresh too), it is done when the turn is over and nothing is queued, a name taken by then is refused and the page is told |
| `t/138_login_home.t` | a login's page starts in its own work: the stream's connect makes the account's newest session active (or a new one in its first project) when the active one is not its own; the local operator and an account with no project keep what they had |
| `t/132_account_id.t` | the account ID of a login in the passwd comment: the fifth subfield, the other subfields kept, made once, read back without the dashes, the UUID's form and version, a login not in the passwd refused |
| `t/131_login_accounts.t` | the page's account of a request: the account ID nginx sends (`X-Aicli-Account`, behind the gate only); a missing or bad one owns nothing; the local operator sees all; a login with a dash or an address has an ID like any other |
| `t/129_page_accounts.t` | the page's accounts: the login's name (none, a bad one, the local operator), what an account sees (its sessions, projects, busy list, the page's state), the events (each to its account, the models to all, a failure of a session to its account), the routes an account may not use (message, switch, delete, rename, pod, a session in another's project) |
| `t/130_project_admin.t` | the page's projects: created in the login's account and switched to (names checked, a taken name, a login with no account), renamed with their sessions (same account; a busy session refuses), deleted with its sessions and files only on force, the page moves off a project it is on first, nothing of another account touched; the local operator's account/project |
| `t/125_agent_pin.t` | the agent's arguments: a pin of the form sha256//BASE64 (others refused), the token (a short one, none refused) |
| `t/130_agent_about.t` | what an agent says about its machine (`remote_agent::about`): the known keys only, no host or user name or path, the GPU word from the KFD node (`gfx1151`), the programs on PATH (a stand-in directory), NVIDIA names from a stand-in nvidia-smi, a slow one cut at 1.5 s, strings the broker would refuse left out |
| `t/123_remote_hub.t` | the hub without sockets: the about of an agent (kept, cleared by a start without one, each refusal named: unknown key, a number, a string or item over its limit, a character outside the allowed set, more than 4 KB), the machines (one enrollment token once, a machine token per machine, its agents per directory, a revoked machine), the bound project of an agent (validated, announced at each start), the config of the agents (names, tags, token hashes), the bearer tokens that get in (403, a token of no agent, no token, not a bearer token), a held poll and a job for its tags, the answer (from the right agent only, once), busy polls (409), bad answers (400, 404), no agent for the tags, no agent connected, held polls ending (204), a job no agent takes, an agent that does not answer, an output over the cap |
| `t/117_qr_login.t` | `auth.pl`'s login from another device: a ticket for a live session only, lasts `QR_TTL`, used once, kept as a hash, at most `QR_MAX` open per user; peek uses nothing; redeem gives the phone its own session with the account's TOTP code (the test's account has one); the QR code is an SVG |
| `t/194_qr_totp.t` | the QR login's second step: `qr/new` is 403 for an account with no TOTP (no ticket kept), 200 for one with it; redeem without a code or with a wrong one is 401 and uses the ticket up; the right code gives the phone its session; a code step is used once; an account that lost its TOTP is refused (403) and keeps the ticket; five wrong codes make the throttle's 429 with Retry-After and keep the ticket, which works after the wait. Skipped unless the accounts `daemon` and `nobody` exist |
| `t/201_totp_crypt.t` | the encrypted two-step secrets file: the key (64 hex digits), seal and open (a new IV each time, the MAC refuses a changed byte, a wrong or missing key opens nothing and seals nothing), the file's bytes (IV, ciphertext, MAC), the logins refused while the file cannot be opened, a file in clear encrypted at the start (and left alone without the key), its RFC code still checked after that, and the default token lifetime (seven days) |
| `t/203_job_timeout.t` | the time limit of a job tool's child (`tools::tool_timeout`): `convert` runs a stand-in that sleeps 2 s past AI_TOOL_TIMEOUT=1 under the tool's 10 s (the chat's job and a sub-agent's call), AI_CONVERT_TIMEOUT wins over the row and stops it with the timeout as its reason, 0 is no limit, a value that is no number is not taken; bash keeps AI_TOOL_TIMEOUT (AI_BASH_TIMEOUT is not read); `_run`'s own `timeout` option (1 s, 0 for none, in the job it hands back) |
| `t/206_slice_tools.t` | the slice tools with a stand-in stl2goo: jobs, offered only with the program (PATH or `AI_STL2GOO`); stl2goo's arguments (absolute paths in the workspace, the slices folder made, inspect's `--scale`, `--progress` for inspect, plan and export), `STL2GOO_PROFILES` in the child and no `AI_` variable; the result's JSON without `files` and an `[aicli file]` line each (one out of the workspace not offered); slice_plan's fields as the choices JSON, or `choices` as given; a refusal (exit 2) as the error with its options; the tool's own refusals before stl2goo runs (a missing job, a path out of the workspace, bad ids, sides, supports, hollow, hash, name, printer, layer, a scale out of range or with a scene); the progress of a running job, stage by stage, from the stand-in's stderr (the result without the lines, its warnings kept). With `STL2GOO` set to the real program, a cube through all three steps, a resin made and calibrated (a measured hole too), and a shipped resin calibrated: its copy in the workspace's `slices/profiles`, the shipped file unchanged |
| `t/212_tunnel_hub.t` | the tunnel of the hub without sockets: a model request of an agent is refused (503) with no host of its account, taken by the host on its held poll, the pieces read back from their byte offset (held reads), the end (its status and the headers an agent uses only, the request gone after its end was read), another host or an agent that did not make the request refused, the refusals before any host (the path, the method, the body, its size), a cancel (the host is told on its poll, its next piece is 410), a request no host takes in a minute, a silent host in two minutes, a held read ending with 204, the answer's size cap, an ended request dropped after its keep time |
| `t/213_tunnel_e2e.t` | the tunnel end to end: a broker process, a host with the provider's key, the chat's client (`utils::http` to `tunnel:/v1/...`) and a fake provider: the answer in pieces, the key on the host only, the provider's 429 and its Retry-After, two requests at once, an abort that stops the provider's request on the host, a token that is no agent's refused |
| `t/216_agent_chat_ui.t` | a project's chat on an agent through the web interface, end to end: a broker, the web interface (`ai.pl --ui`), an agent (`ai.pl --agent`) and the fake provider as processes. Enrollment and the chats on by default; a project bound to the agent runs there (the file in the agent's work directory, not in the server's project); back to this server (the file in the project); the agent killed and started again; the agent down (the clear failure, nothing runs); a bind to this server while it is down; the chat's copies (three turns on both sides, the request has all the earlier turns, the server's chat has them all); a chat over 1 MB; the agent's session directory deleted and the conversation going on; a model chosen on the page and asked of the provider; another account refused |
| `t/217_hub_internal.t` | the broker's internal host without sockets: `host_token` makes `_master-<account>` (a new one replaces the old), it is not saved, not listed, not sent an exec and not revoked, an enrollment cannot make a `_` name, its start time, a mailbox read from what is kept, a read past the end is 410 |
| `t/218_host_queue.t` | the web master's host of an account (`ui.pm` `_host_for`) with `$ui::BROKER_ASK`: one `host_token` request in flight per account, the other callers wait and are called back with its answer (the token or the error); a later caller is answered at once |
| `t/220_version.t` | the version the agent logs at its start (`utils::version`): the image's file `version`, a git checkout's commit, else unknown |
| `t/221_loop_latency.t` | a request starts at once with a curl module that has no timeout() (WWW::Curl, the images): ten in a row do not wait 0.2 s each, and an idle wait does not spin |
| `t/226_helper_files.t` | the files between a helper and its chat (`helper_files.pm`) with the real worker code on temporary project directories: a read in pieces (0 bytes, one piece, 1 MB + 1, the checksum), refused paths (absolute, `..`, `.git`, a directory, a link out, no project), a file that grows during a read, a write into uploads/ under the next free name, name cleaning, a wrong checksum, offset or piece size, uploads as a link, temporary files removed after each failure and after expire(); the master's copy both ways through a queue, the limits (10 files, 200 MB, 64 MB), a hostile worker (an event from another worker or with an unknown xid, a piece too big), a worker that never answers (the timer), a file that grows during a copy, a source not connected; the Files line and the files argument |
| `t/222_helpers.t` | the helpers (`helpers.pm`) with stand-ins, no processes: a file the chat does not have fails the call before the helper starts, a file of the same place is used as it is and the task names it, the report's Files line gives "Files here", the short form of an agent's about, a GPU word or a program naming the one connected machine (refused when two have it), the machine lines of the helper tool (five machines and 720 characters at most; a line with other characters left out), the machine's choice (a bound project's checkout chooses its agent; a name, a unique prefix or a tag, this server, the one connected agent, several or none: the error lists them, a helper keeps its place, a helper at the chat's place needs the machine named); the names and the machine words; the task made, queued, started and its report (the helper's last answer after its task's message); the same helper again; a task with no answer fails with the helper's last failure; the queue (one at a time, ten waiting); the worker gone; a cancel (waiting or running); the progress lines (one per 2 s, 120 characters); the events a worker may not send (another account's project, a helper's own chat, a bad id, a bad name, an empty or too big task, an unknown op); the list and the search; the hello; AI_HELPER_TIMEOUT; the worker's side (the job, its report as the result, the list) and the worker's messages |
| `t/227_helpers_page.t` | the helpers on the page (stage 4) with stand-ins, no processes: the row's states (running, waiting, talking, idle), its order, the first line of a task, the doing line, the seconds, a helper of another project not in the row, at most 12; the chat a helper belongs to (its running task's asker, its last task's, its parent, the newest chat when it is gone, after a rename); the event per account (another account and the local operator), coalesced to one timer; the stop (running with its waiting tasks, a talk turn, nothing runs); the words of the user in the report (before the first words, after a correction with no answer before it, the last three with their answers, emptied); the note at the chat's next message (the exact block, once, the right chat only, a helper whose turn runs keeps its words, the markers defused, 4 KB, cleared by note_taken); the history without the blocks |
| `t/223_helpers_e2e.t` | the helpers end to end (the machine error lists each agent with its cores; files: a file of this project goes to a helper on strix and on pi with the same bytes, a file a helper makes comes back into this server's uploads/, a helper on this server makes a file for a chat bound to strix): two agents (strix, pi), a broker, the web interface and FakeLLM as processes: a report wakes the main chat, the same helper with its growing history, two helpers at once, the machine error, a chat bound to an agent using helpers here and on pi, an agent killed during a task and restarted, a new session finds the helper, another account refused, the page's session never jumps, the time zone and the thinking level reach the agent, a helper's file reaches the chat's session (event stream and GET /file); the page's helper (stage 4): the page opens a helper, its words, the page goes back, the chat's next message carries the talk once, a stop of a running task (the chat gets it as the job's error), 409 and 400, another account's stop refused |
| `t/219_image_modules.t` | every local module the programs load (directly or through another) is in both COPY lines of the main `Dockerfile` and in `pods/Dockerfile`'s install line |
| `t/215_remote_chat.t` | a chat on a device end to end: a broker, a tunnel host (`ai.pl --tunnel-host`, a fake provider), an agent with `--chat`, and the page's side (`remote_chat::open_session`): the session's answer comes back with its bash call run on the device, the project is in the agent's work directory, the device ends the session's worker when the page closes it |
| `t/214_tunnel_host.t` | `ai.pl --tunnel-host` as a process: refused with `--ui` and with no provider, and a request through it to the chat's provider (AI_LOCAL_SERVER) |
| `t/211_strength_check.t` | strength_check with a stand-in stl-strength: its own gate (AI_STL_STRENGTH or the PATH, independent of stl2goo), the exact argv (`-z` values, several fix and load, the folder, the name derived from the file, `--progress`), the checks before anything runs (each refused with nothing run), the files (report.html first, the JSON without its files list), the program's refusal and failure as errors. With `STL_STRENGTH` set to the real program, a small box with a fixed face and a load, with a safety factor |
| `t/207_openscad.t` | the openscad tool with a stand-in program: offered only with the program (PATH or `AI_OPENSCAD`), the arguments and defines, the result (size, volume, bodies, echo and warnings), an error of the file with its line (the old STL stays), the refusals before anything runs, no temp folder left; `_stl_check` on cubes made in the test. With `OPENSCAD` set to the real program (or on the PATH): real parts, their volumes, the picture |
| `t/210_python_tool.t` | the python tool: offered only with python3 on the PATH; the script runs in the workspace, `-I` (PYTHONPATH not read), no AI_ variable, matplotlib's Agg and cache folder, the temp folder removed (after a failure too); an exception is the error with the traceback; an empty script refused; AI_TOOL_TIMEOUT stops it; on the web page a picture it saved is offered and named in the model's result; with numpy, scipy and matplotlib installed: a linear fit of a CSV file, a t-test, a plot; with trimesh and manifold3d: a box with a hole cut (closed, its volume), saved as STL and GLB |
| `t/209_calc.t` | the calc tool: offered (sub-agents too), the order of the operators (`^` right to left, `-2^2`, `n!`), the functions and constants, degrees (a multiple of 90 exact), the format (15 digits, no -0), statements with names, the errors (each line its own, the call an error with the other results; domains, division by zero, out of range, argument counts, syntax, a character it does not know such as `"` or `$`), the limits, a native and a text call |
| `t/208_openscad_fit.t` | the openscad_fit tool: the refusals before anything runs (files, a place that is not moves with numbers, too many triangles), a run that fails; with `OPENSCAD` set to the real program (or on the PATH): a lid that fits, its clearance, one too big, one far away, a part not centred on its axis is not turned; with BOSL2 a screw cap, its turn found and held along z; a nub in a groove, and the sleeve without it, which turns freely |
| `t/207_models_stale.t` | the page's model list: the master keeps the last list and sends it to a page as it connects; a list older than `AI_MODELS_MAX_AGE` (60 s; 0: always; off: never) is asked for again then |
| `t/202_logout_page.t` | the chat page's logout: it asks `POST /auth/logout`, then goes to the login page with `location.replace`, so back after a logout does not show the chat (no `location.href` to the login page anywhere in the page) |
| `t/198_totp_setup.t` | the two-step login set up on the page (auth.pl): `GET /auth/me` (401 without a login; `totp` and `fresh` by the account and the sign-in's age, `AI_AUTH_FRESH`); `POST /auth/totp/setup` (401 without a login, 403 for a sign-in that is not recent, 409 when the account has a second step; the secret, its otpauth link and QR code, `Cache-Control: no-store`; nothing kept before the code); `POST /auth/totp/confirm` (401 without a login, 403 for an old sign-in even with the right code, 400 with no set-up under way or one of ten minutes and more, 401 for a wrong code (kept nothing, still under way), 401 for five digits, 200 for the app's code: the secret kept at 0600, the QR login then works, 409 after) |
| `t/197_login_providers.t` | the login page's sign-in buttons: `GET /auth/providers` says which of Google and GitHub are set up (none, one, both: `true` only for a sign-in with its client ID, secret and redirect), no secret or client ID in the answer, answered without a login; the page's buttons and divider start hidden, its script shows the ones the server sets up, and no answer means no buttons; nginx's `/auth/` has no login gate |
| `t/196_github_login.t` | the sign-in with GitHub (auth.pl): 503 when not set up; the start redirects to GitHub with the app, the callback, the e-mail scope, no sign-up, and a state (kept per provider: a Google state is refused by the GitHub callback and a GitHub state by the Google one, each left for its own); a state of ten minutes that ran out is refused; the refusals before any token (no code or state, a state never made, GitHub's "no", the state used once even by a refused code); the exchange (a POST with the app's secret and the callback, asks for JSON) and the addresses (a GET with the token as a Bearer header; the token in no answer); the first verified address an account has is the login (not case; an unverified one, an address with no account, no addresses: 403, no session); GitHub's failures (a 500, an empty token, a code it does not take: 401, a non-JSON answer, the addresses failing or not a list: 502); `user email` for both providers; the curl configuration's header lines (the token escaped, the User-Agent, a line break refused) and a stand-in curl that gets the token in its configuration, not on its command line |
| `t/195_google_login.t` | the sign-in with Google (auth.pl): the start redirects to Google with the client, the callback, the scopes, a state and a nonce kept once (a state that was never made, no code, a state used again, Google's "no" are refused before any token); the ID token checked (the signature with Google's keys, the issuer with or without its scheme, the client, the expiry, a token from the future, the nonce, the verified address, an HS256 header, another key, a key Google does not publish, no address); a valid token gives the cookie of the account whose stored address is the verified one (not case), and no account with that address is refused (403, no session); a failed exchange or an answer with no token is 502; `user email` (lower case kept, another account's address refused, a bad address, an account that does not exist, off), the file 0600, a file that is not JSON is an error; the https runner with a stand-in curl (the POST, the quoted secret, https only, the status and the body, a failed run is 0) |
| `t/116_session_delete.t` | the web interface deletes a session: its directory goes; deleting the active one makes a new session (the page follows); the others are left alone |
| `t/115_meta.t` | the meta file of a session (the thinking and usage of an answer, never sent to the model): a line matches its message by index and by a hash of the answer; a line whose message is gone (a rewind, a compaction) is not used |
| `t/114_auth_session.t` | `auth.pl`'s sessions: a token is renewed in its second half (a new cookie, the roles read again); a session ends a month after its login; logout revokes every token of it; deleting a user or changing its password revokes the user's sessions |
| `t/113_gate.t` | `ui.pm`: the agent accepts a request nginx has checked (`AI_GATE_SECRET` in `X-Aicli-Gate`), and keeps its own token for a request without nginx |
| `t/112_auth_accounts.t` | `auth.pl`'s account files: the four files of `/etc` that PAM uses are copied to the state after a change and back at a start; the admin commands refuse bad names and roles before any change; the system commands are recorded, not run |
| `t/111_auth.t` | `auth.pl`: the RSA key and the JWT (create, verify, refusals), request and form parsing, roles, login refusals, the verify answers (401, 403, 200 with the user and roles), the HTTP service over a socket |
| `t/110_deploy_env.t` | `deploy.sh`'s writing of `.env` and `.agent.env`: the secrets are made once and kept, a required value is refused when missing, a stale broker address is dropped |
| `t/107_broker.t` | the broker without sockets (its dispatch): not JSON and unknown operations refused (the pod ones are gone), a job's checks (tags, argv, timeout, project names), a job for an agent that is not connected or of another account refused, the user's enrollment token and agents |
| `t/106_image_files.t` | the image gets every program file of the repository: each module in the root is in the Dockerfile's `COPY` lines (a missing one only shows at run time); stl-slicer pinned to a whole commit, checked after its fetch, stl2goo on the PATH, built before the code's `COPY` |
| `t/104_projects.t` | the projects under the root (hidden and files left out), a session made in one with its AGENTS.md and its workspace in its prompt, the switch to a project (the newest session, or a new one), the root |
| `t/105_wrapper.t` | `aicli.sh --root`: the root mounted, the container started in the current project and named for the root; a directory outside the root refused; `--broker` mounts the broker's socket volume with no root needed and no pod root; without `--root` as before (a fake docker records the arguments) |
| `t/102_sessions.t` | `ai.pl --ui` with two sessions: a worker each, two turns at the same time, a switch while one is busy, the abort of the active one only, ctrl-C ends the interface and its workers |
| `t/103_worker_sandbox.t` | a session worker confined by landlock: writes in its workspace and session only, reads everywhere, a tool's child inherits the limit (the probe file is outside the test's temp directory); with reads limited (`AI_SANDBOX_READ`) and the state directory outside them, the account's data read before the sandbox closes: the thinking, the `datetime` tool's zone, the `location` tool's place and position, the prompt's locale line, and the master's message that changes them |
| `t/101_worker.t` | a session worker over a socket pair: the state and the events of a turn, the message in the session's chat file, the models, a slash command refused, the end when the socket closes |
| `t/99_models.t` | the models: what each one is (a list with kinds and capabilities: the models tool's words, the generators' tools; a 3D or image model refused by `model` and `set_model`, left out of the page's choices), every page of the list (Anthropic), one list for the others, several providers in one list (`provider/id`, the keys of each), resolving a choice, the session's provider, the context per provider, the `models` tool (a filter on the ids or the kinds, the current model, the context), the `model` tool (switch, an unknown id refused), the sub-agents without them |
| `t/98_voice.t` | speech: the multipart upload, the recorder child stopped by SIGINT, the text of the recognizer, its errors (endpoint not reachable, HTTP status, no text), `/voice` |
| `t/95_cli.t` | `-p` (one request, exit codes, stdin) and `-c` (continue per directory), as a process |
| `t/85_web.t` | proxy selection, HTML to text, fetch (its size and text limits; with `output`: a PDF, a text, octet-stream for a `.pdf` path, saved whole, a name taken, the file offered, the refusals: another type named, a PDF type that is no PDF, `AI_WEB_SAVE_MAX`, out of the workspace, a folder), search (mocked HTTP layer), a real fetch, `/retry`, `/rewind` |
| `t/90_prompt_display_undo.t` | project file in the prompt, no date (an old session's stored date line is read without it: `drop_prompt_date`), byte-stable request prefix, brief display, diffs, `/undo` |

The tests are run by hand, twice: with the Debian packages (`prove -I. t`,
`WWW::Curl`), and inside the image of the Dockerfile (Ubuntu 24.04, dev stage,
`WWW::Curl`) as a normal user. There is no CI (no GitHub Actions workflow). The tests of
`auth.pl`'s two-step login (`t/117`, `t/192`, `t/194`, `t/198`, `t/201`) skip without `Crypt::Rijndael`
(`libcrypt-rijndael-perl`, in `Dockerfile.auth`); the other tests need nothing beyond the image. Each test
has its own `TMPDIR` (`TestAI::setup`), so the suite runs in parallel too (`prove -I. -j4 t`); a stand-in
program that writes outside the workspace and that folder needs `AI_SANDBOX_WRITE` for it.

`TestAI::mock_http` scripts the main agent (`utils::http`),
`TestAI::mock_agent_http` answers the sub-agents (`loop::http`).

## Testing the page in a browser

There is a headless browser here: Firefox, through Playwright. Chromium is not installed
here (its install did not finish in this sandbox), so use Firefox. Playwright is installed globally
(`/usr/local/lib/node_modules/playwright`); its Firefox is in `/opt/ms-playwright/firefox-*`.
Check it with `node -e "require('playwright').firefox.launch().then(b => b.close())"` from
any directory with `NODE_PATH=$(npm root -g)`.

The checks are in `tools/ui-check/`:

- `start-server.sh`: starts `ai.pl --ui` on port 8770 (`AICLI_CHECK_PORT` changes it) with
  the session `s1` (two exchanges, no model needed) and a project root with the account
  `acme`. It prints the address, the token (`abc123`), the state dir and the log. It saves the
  server's PID in the state dir, so stop it with `kill -INT $(cat <state>/server.pid)`. The speech
  recognizers are its environment: `AICLI_CHECK_ASR` (AI_ASR_URL, the live streams), `AICLI_CHECK_FILE`
  (AI_ASR_FILE_URL, the whole-recording route); unset both, the mic is off.
- `revert.js`: the revert button of the chat. Only the last exchange's is enabled (on its answer, or on its question when no answer follows it); the first
  click shows "sure?", the second reverts it. Prints the buttons, the chat file and the page errors.
- `revert-wake.js`: a revert confirmed while its answer runs. "bigpicture" makes the picture a job of 25 s, so
  its result wakes the chat with a turn of its own on the same exchange; the revert is confirmed then, the page
  says the answer is cancelled, and the exchange is taken out when the turn has stopped. Needs `AI_IMAGE=1`, the
  fake services and a fresh fixture.
- `revert-picture.js`: a picture the model looked at (the image tool, after a job's result: "inspect" in the
  question) is not a question of the user: one revert takes the whole exchange out, and a reload shows it gone.
  Needs `AI_IMAGE=1 AI_VISION=1`, the fake services and a fresh fixture.
- `settings.js`: the settings group of the menu on a project of the account `acme`: the defaults, each field saved when it
  changes (a select at once, a text field at Enter; a latitude with no longitude is not saved and stays in its field while
  another is saved), the values after a reload, a bad city refused, and a new session whose system prompt ends with the locale line.
  The time zone, the look-up's failure (`AI_GEO_URL` on a closed port) and a refused zone too.
- `textsize.js`: the chat's text size on a phone and a desktop: the default of each (the simple look 14 px and 16 px, the cards look 15 px and 17 px), the menu's size (small, large, auto) kept by a reload, the text box at 16 px (iOS zooms on less).
- `theme-msx.js`: the `msx` theme (the MSX screen's colours, the monospace font): it is in the theme list, choosing it paints the page, a reload keeps it, system takes it back. It writes a screenshot (`AICLI_SHOT`) at deviceScaleFactor 2.
- `font.js`: the font choice of the menu: default leaves the page's font alone, pixel is VT323 (the file loads behind the login, the size is raised by a fifth), a reload keeps it, default takes it back. It writes a screenshot (`AICLI_SHOT`) of the msx theme with the pixel font at deviceScaleFactor 2.
- `input-bottom.js`: the message box (the form) is flush with the bottom of the screen in a new, empty chat and at the end of a long one (desktop and a phone-sized view). With the text box focused and the keyboard up (a stand-in for `window.visualViewport`: 300 px covered) it rises by that much; a tap on send keeps the focus there; the focus leaves and it is back at the bottom; a toolbar that shrinks the visual viewport with no focus does not lift it; a pinch zoom does not either. It writes screenshots (`AICLI_SHOTS`, a directory) at deviceScaleFactor 2. The page's layout: `body` and `#page` are flex columns at least a screen tall, `main` and `#log` fill them, and `form` is sticky at `bottom: var(--kb)`. `keyboardRise()` sets `--kb` from the visual viewport, but only while a text box or input has the focus (`focusin`/`focusout`): a mobile browser's toolbar changes the visual viewport while the page scrolls, and that is no keyboard. A tap on a button of the form keeps the focus in the text box (`keepFocus`: `pointerdown` and `mousedown` are cancelled on a button, the click still happens), so the keyboard stays up and the form does not drop under the finger. `main`'s bottom padding is `var(--kb)`, so the form is flush at the bottom of the screen with no keyboard, and the end of the chat scrolls above the raised form with one. `keyboardRise()` scrolls to the end again when the keyboard changes while the reader is at the end.
- `follow.js`: the page follows a streamed answer on a phone (390 x 844): a new session of ten exchanges, then "slow please" streams for seven seconds; with no keyboard, and with the keyboard up (the text box focused, 300 px covered by the same stand-in), the newest line is above the form in every sample and the page moves with the answer. The stop is tapped with the keyboard up: the focus stays in the text box and the form stays in place. The keyboard case fails on the page before the keyboard padding (checked against HEAD's `index.html`). It writes screenshots with `AICLI_SHOTS`. The fake model is needed (`AICLI_CHECK_LLM`).
- `refresh.js`: the refresh button of the header sits next to the menu's ☰ (12 px apart, on the same line; phone and desktop), and a click loads the page again with the chat as it was (a new window, the same questions). The reload ends the event stream, which is no page error. The page sets `history.scrollRestoration` to `manual`, so a reload does not put back a scroll position over the chat's end. It writes header screenshots with `AICLI_SHOTS`. No model is needed (the fixture's session has two exchanges).
- `mic-rec.js`: the mic button while it records: a solid bright red disc (`#f0202c`) with a white mic, the ring pulses, and the pointer over it keeps the red; not with reduced motion (`prefers-reduced-motion`); back to the bar's look when stopped. Headless Firefox has no microphone, so the check sets the page's recording state (the class `rec` and `aria-pressed`). It writes screenshots of the bar with `AICLI_SHOTS`.
- `live-mic.js`: the web mic's live input in headless Firefox with the fake microphone. Mode `live` (the default): the words come into the box while it records, the box is read-only then; a click on the mic stops it, the last words come and the message is sent with no Enter; a second recording is stopped by Enter, which stops the mic and sends once the last words are in; Enter on the empty box sends nothing. Mode `legacy`: no live stream (501), the box untouched, the WAV sent on stop, no error line in the chat. Mode `fileonly`: AI_ASR_URL not set, only AI_ASR_FILE_URL (`AICLI_CHECK_FILE`): the mic is on, the recording goes as WAV, no error line. Mode `livedown`: AI_ASR_URL does not answer, AI_ASR_FILE_URL does: the failed live open is said in the chat, the recording still goes as WAV. The modes and their servers are in the file's header. Env: `AICLI_URL`, `AICLI_TOKEN`, `AICLI_STATE`, `AICLI_LIVE_LOG` (the speech server's log, live mode), `AICLI_SIM_AUDIO=1` (the stand-in audio graph; this container's Firefox does not run an AudioContext). The speech server is `perl tools/ui-check/live-streams.pl [PORT [LOG [no-streams]]]` (`no-streams` for the legacy, fileonly and livedown modes)
- `usage-scroll.js`: the chat's end after an answer, with no scrolling by the check: eight exchanges on a desktop (1280 x 800) and a phone (390 x 844), then the last line (the usage line) is above the message box and the page is at its end; a window 100 px shorter and taller keeps the end; a reader at the top stays there when the window changes; then a question the model answers late (`slow late`, five seconds before its first word) at the top: the waiting line is above the box and the page at its end. It fails on HEAD before the fix (the usage line 22 px behind the box on a desktop and 48 px on a phone, the page short of its end; a window made shorter leaves the line behind the box too). Needs the fake services and a server started with `AICLI_CHECK_LLM`.
- `speech.js`: the speech model of the mic (a fresh fixture with the fake recognizer: `AICLI_CHECK_ASR`, fake-services.py's ASR at 8783): the project acme/speech offers the default and the models that transcribe (the chat model left out), a choice is kept for the account and kept after a reload, a silent recording is said to be nothing heard, a sound one is recognized with the chosen model (the text says which: "fake words from parakeet-v3"), the default takes the choice back. The language is a setting of the account: the field in the settings group, saved with the settings' button; `nl` is kept and the next recording is recognized "in nl" (the fake recognizer says which language a request named), `auto` sends none ("in auto"), and an empty one takes the default back (en).
- `posit.js`: "use my position" with Playwright's fixed geolocation: the position is shown, kept for the account (its position file,
  not the settings), still shown after a reload. Needs a fresh fixture.
  Needs a fresh fixture (`start-server.sh`).
- `menu.js`: the session menu (rename from the name box, delete with "sure?" and "cancel")
  and the project menu (create, rename, delete). It changes the state dir.
- `qr-phone.js`: the login on another device on a phone-sized view and a desktop one: the menu's QR box is on
  the screen, its code can be tapped, `copy link` is on the screen, and an error (429) is shown in the box. The local
  interface has no auth service, so the check answers `/auth/qr/new` itself, with a real code (qrencode).
- `totp-setup.js`: the two-step login set up on the menu, phone and desktop: without one the other-device button is greyed out with the set-up button and the reason beside it; the set-up shows the QR code and the secret, a wrong code is refused, the app's code turns it on; an old sign-in is told to log in again; no answer from /auth/me greys the button out. The auth answers are stubs (the code is 123456).
- `login-back.js`: the login page and the back button, against stubs of the auth service (no local interface needed): a logged-in browser that opens the login page goes to the chat, back from there does not show the login page, a login does not leave it in the history, a sign-in with GitHub (its link replaces the page, the provider's redirect ends in the chat) does not either, a logged-out browser stays on the form, and a QR ticket is not sent away from a logged-in browser.
- `qr-countdown.js`: the QR box's count next to the code ("valid for N s", a short ticket of 6 s from the check): at zero the box is reverted (no code, no link, the button asks again); a second request and close stop the count. Needs the fake route only (no qrencode).
- `labels.js`: the project and session selects show a project by its name (`acme/lab` is `lab`, the session
  is `[lab]`), and the full names where two accounts have one name. The values keep `account/project`. Needs a fresh fixture.
- `common.js`: the shared part (the address, the token, Firefox, the page errors).
- `jobhistory.js`: the job history on the page: an archived job has its ok icon; a click opens its detail (input, output, stats, the file's link); a revert takes it out; after a restart of the server it is still there; a new session has no jobs and the first one's history is back after the switch. It restarts the server itself, with the same settings and state dir.
- `vision.js`: an uploaded picture with a message: the chat's model sees none, the list's vision model (fake-vision) answers the picture for that turn, the page says so in a note, the next message goes back to the chat's model with the picture's name only. The fake model's list has fake-model (text) and fake-vision (vision); "describe" in the message makes it say how many pictures it got and which model.
- `jobs.js`: the jobs status: a running job is shown with a cancel, a reload keeps it, a cancel writes no picture, the cancelled job is archived as stopped, a revert
  takes out the exchange of a running job with its job, and on a phone the status is above the chat. It needs the fake
  services and a server with `AI_IMAGE=1` (the image tool is offered by the flag when the model list has no capability).
- `fake-services.py`: a fake chat (it asks for `generate_image` for each new message of the user, and answers in text after a tool result; "sound" in the message asks for `generate_audio`, "copy" for a bash call that copies a picture), a fake image service (a 256 pixel PNG) and a fake audio service (a WAV clip, made as a job: `POST /v1/audio/jobs`, its state, then `.../content`), so a turn runs without a model.
  The fake speech recognizer (`python3 tools/ui-check/fake-services.py LLM IMAGE AUDIO ASR`, ASR 8783 by default): its `/v1/models` (two transcription models and a chat one) and, for a recording, the text "fake words from MODEL" (the model the request named); `start-server.sh` takes it as `AICLI_CHECK_ASR`.
- `audio.js`: a clip a tool made plays (the audio element) and downloads, live and after a reload. It needs the fake services with the audio service (`AICLI_CHECK_AUDIO`).
- `files.js`: a picture a tool wrote is shown inline and downloads, live and after a reload; a tool line opens to the whole call; a follow-up picture goes to a new name and each entry keeps its own.
- `cancel.js`: a cancelled exchange can be reverted: a question cancelled before its first word or while the model is thinking ("slow think"), an answer cut short, and a stopped tool call ("sleep": a bash call that takes 25 s), each with its revert at the end of its exchange, which takes the exchange out of the chat file and the page; a stop leaves no empty answer. It needs the fake services ("slow", "late", "think", "sleep"; "bigpicture" is a slow picture) and a fresh fixture.
- `photo.js`: the camera button: a 34 MB photo (noise, the worst case) through the camera input comes up as a JPEG of 3072 x 2304, upright, smaller than the photo, named in the next message. It needs a fresh fixture, like `upload.js`.
- `upload.js`: the "+" picks files (any kind): they go to the project's `uploads/` (a chip with a link each), and the next message names them; the chat file has the message. Needs a fresh fixture (the session runs in the root).
- `revert-scroll.js`: reverting the last answer of a long chat keeps the page at its end, on a desktop and a phone-sized view (needs a fresh fixture: it adds long exchanges to the chat before the page opens). The history is built off the page and put in place in one step, then the page scrolls once to its end.
- `bashfiles.js`: "copy the picture" makes the fake model ask for a bash call (`cp live.png copy.png`): the copy is shown inline with its download, live and after a reload, and the result on the page has no list of files.
- `restart.js`: "failnext" makes the fake model fail its first request (a server error): the error line, the revert and the restart in its tag; a reload keeps the restart; the restart makes the same request again, which answers, and the chat keeps the question once. It needs the fake services and a server started with `AI_RETRIES=0` and `AICLI_CHECK_LLM`, on a fresh fixture.
- `diff.js`: "diffdemo" makes the fake model write `demo.pl` twice (the second time one line changed): the page shows the write as a diff, its rows tinted and the code in the highlight classes (keywords, variables, numbers, strings, comments). It needs the fake services with the LLM port and a server started with `AICLI_CHECK_LLM` (the first lines of fake-services.py say how).
- `multi.js`: "draw two cubes" makes the fake model answer with two calls at index 0: two tool lines, two pictures, each result's time, the header's totals (the times are live, not kept with the chat). It needs the fake services and a server started with `AICLI_CHECK_LLM` and `AICLI_CHECK_IMAGE` (the first lines of the file say how).
- `model.js`: the 3D view of a model: a tool call that wrote an `.stl` gets the page's "view in 3D" button, the
  module `/viewer.js` and its parser run in the browser, and the click draws the model or says why not. Headless
  Firefox has no WebGL here, so the expected result is "3D view: ... WebGL context"; a browser with WebGL shows a canvas.
  Start it on a fresh fixture (`start-server.sh`), then `AICLI_URL=... AICLI_STATE=<state dir> node model.js`.

Run them from `tools/ui-check/` with the server's settings:

```
AICLI_CHECK_STATE=$(mktemp -d) sh tools/ui-check/start-server.sh
# the script prints the state dir; then, from tools/ui-check:
AICLI_URL=http://127.0.0.1:8770 AICLI_STATE=<state dir> NODE_PATH=$(npm root -g) node revert.js
AICLI_URL=http://127.0.0.1:8770 AICLI_STATE=<state dir> NODE_PATH=$(npm root -g) node menu.js
```

A new state dir for each run: `menu.js` renames and deletes the fixture. What they do not
cover: a turn with a real model (`fake-services.py` stands in for one, so `files.js` checks the page's part only), the login through nginx, the looks in a desktop browser, and the microphone. To check the model's own tools (rename, list,
switch, create a session), the server needs a model: `AI_LOCAL_SERVER` or a cloud key. The
tool calls and the sub-agents then show in the page's chat as usual.

Writing a new check: `common.js` opens the page (`open()`) and gives the page's errors, the
state dir's sessions and projects, and the chat file. Use `waitForFunction` for what the page
draws, not fixed waits, and look at the element with `document.elementFromPoint` when a click
does nothing: that tells whether something covers the button.

## Known gaps

See PLAN.md. The proxies and the SearXNG search have only been tested with a
mocked HTTP layer, never against a real proxy or instance. The bigger ones: `Net::Curl` is the preferred curl module, but the
tests have only run with `WWW::Curl` since the event loop exists, the image included; no tool
confirmation or allow-list (by choice);
the privilege drop itself (as root) is not covered by a test, only the plan.
