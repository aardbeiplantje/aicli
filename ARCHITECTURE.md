# Architecture

How AI-CLI is built and how it works. This is the concept document: the design as it is, and where each part
lives. The rules that bind a change are in [AGENTS.md](AGENTS.md) (read them before editing), the settings in
[README.md](README.md), and what is open in [PLAN.md](PLAN.md).

## 1. The idea

AI-CLI is a coding agent in Perl. The model talks to a server over the OpenAI-style chat API, asks for tools, the
tools run in this process or in a child, their results go back to the model, and the loop repeats until the model
answers without a call. It has no framework and no threads: `fork()`, `exec()`, `select()`, libcurl.

Three ideas shape everything else:

- **The request is rebuilt from the disk each time.** A session's conversation is a file (`chat`, one JSON message
  per line). Nothing about the conversation lives only in memory, so a restart, a restart of a failed request, a
  redo and a revert all work on the same file.
- **The start of a conversation never changes.** The system prompt is built once per session and stored, and every
  request is the previous one plus new messages, byte for byte, so the provider's prefix cache keeps hitting.
- **One event loop, no blocking.** Everything that waits (HTTP, child processes, timers) is registered in one loop
  and one `select()` drives it. The web page, the terminal and sub-agents all run on it.

## 2. Processes

| Process | What it is | Where |
|---|---|---|
| `ai.pl` (terminal) | the chat in a terminal: `chat_loop` reads the input line by line | `ai.pl`, `ai.pm` |
| `ai.pl --ui` (web master) | the web interface: an HTTP/1.1 server on the event loop, headless, with no model of its own | `ui.pm` |
| session worker | one session's chat, forked by the web master and served over a socket (one JSON object per line) | `worker.pm` |
| tool child | a forked child for `bash`, `grep` and `perl` (eval, or a `Safe` compartment); its own session, clean environment, captured output, timeout | `utils.pm` (`loop::spawn`, `utils::fork_run`) |
| sub-agent | not a process: a state machine per agent on the event loop, its requests are curl handles | `ai.pm` (`package agent`) |
| `auth.pl` | the web logins (PAM) and the JWT that nginx checks on each request | `auth.pl` |
| `broker.pl` | the control plane of the remote agents: it routes jobs, runs no program, holds no project | `broker.pl`, `remote_hub.pm` |
| `ai.pl --agent` | a remote agent on a machine with devices: it polls the broker for jobs and runs their programs in its own work directory | `remote_agent.pm` |
| a helper (a session of the project at a machine) | the chat's `helper` tool is a job; the master (`helpers.pm`) picks the place, queues the task, starts the helper's turn and sends its last answer back as the job's result; the helper keeps its history and a file of its tasks | `helpers.pm`, `ai.pm` (`tools::helper_3e8a`, `helpers_c41d`), `worker.pm`, `ui.pm` (`_worker_event`) |
| a chat on an agent | the page's worker is a mailbox bridge to the agent (`open_session`); the agent runs the session as a worker of its own, its model requests through the tunnel; the server keeps a copy of the session's chat and meta | `remote_chat.pm`, `remote_bind.pm`, `worker.pm` (`_mirror_in`), `ui.pm` (`_remote_connect`) |

The web master forks one worker per session, and the worker runs the same chat loop as the terminal. Its input comes
from the socket instead of the HTTP routes, and its events go back over the same socket. A worker holds the API key,
so it is marked as a chat; tool children never get it (`utils::tool_env()`).

## 3. A turn

`ai::chat_completion($input)` (the terminal's and the worker's chat loop both call it):

1. The user message is appended to the session's `chat` file (unless the token budget is used up).
2. `manage_context()` compacts the conversation when it is over the threshold (the only time the start may change).
3. The request is built from the file and POSTed to `/v1/chat/completions` with `stream => true`.
4. The stream is parsed chunk by chunk (`new_stream()`). Thinking (`reasoning_content`, `<think>`) and the answer are
   shown in their own colours; the thinking is not kept in the history.
5. On an error, `classify_error()` decides: retry (with the backoff or the rate limit's own delay), compact (context too
   long), or give up.
6. The answer is appended as an assistant message and the usage is counted. A reply with no text and no call is asked
   once more, plainly, for that request only; a second such reply fails the turn.
7. The calls are run (`execute_tool()`; sub-agents start together and are waited for at the end) and their results are
   appended as user messages.
8. Back to 3 while there were calls (at most `AI_MAX_TURNS`). `stuck_check()` stops a loop that keeps failing the
   same way.

Three turn operations work on the same file:

- **Restart** (`/restart`, page button): the request that failed is made again. The cut answer is archived and the
  turn runs on what is left, so the tool runs before it stay.
- **Redo** (page button): the last answer goes (archived) and the same question is asked again. The question stays
  once; its pictures stay on the page.
- **Revert / rewind** (`/rewind`, `/rewind n`): the last exchange (or n) is taken out, with its calls, pictures and
  answers. A revert during a running turn cancels that turn first.

What counts as the user's input is `is_user_input()`: a user message that is not a tool result, not a context summary,
not a job's result, and not a picture a tool showed the model. Revert, redo and restart all cut at that point.

## 4. The event loop

`loop::step()` is one round: draw the status line, `select()` on the curl sockets and the children's pipes (at most
0.2 s), `multi->perform()`, then the finished transfers, the child output and exits, and the due timers. `loop::run($until)`
repeats it.

- `loop::http(...)` registers a request and returns a hash that fills in (`code`, `headers`, `body`, `error`).
- `loop::spawn($worker, $timeout, $on_done)` runs a child and reports its output and exit.
- `loop::timer($seconds, $cb)`.

The main flow waits with `utils::http` / `utils::fork_run` (register, then `run`), so its code reads top to bottom.
A callback (`on_done`, `on_data`, a timer) must not wait itself: it registers the next step and returns. Ctrl-C sets
`$::ABORT`, which stops everything that is registered.

## 5. The web interface

`ui.pm` is a small HTTP server with one token per start (a cookie, or a Bearer header). Input is `POST /message`, and it
goes into the queue that `chat_loop` reads (`ui::input()`). Output is server-sent events on `GET /events`
(`ui::publish`): `text`, `think`, `tool`, `result`, `file`, `usage`, `restart`, `redo`, `jobs`, `history`, and so on.

Routes that change a chat (`/rewind`, `/restart`, `/redo`, job actions) send a message to the session's worker and
return at once; the worker answers in events. Tool output over `AI_TOOL_INLINE` (64 KB) is kept in the session's
`outputs/` folder and fetched by `GET /output`; a file the session holds is fetched by `GET /file`, both with an owner
check. The page itself is `ai/ui/index.html` with `app.js` and `app.css` (plain JavaScript, no framework).

The account's data in a worker: a worker reads its account's settings and the device's position once, before its
sandbox closes (`worker::read_account`, `$ai::ACCOUNT`), and the master sends it the new data when a page saves them
(`ui::_send_account`). With `AI_SANDBOX_READ` a worker cannot read the state directory, and a read at each use gave the
defaults with no error. The master reads the files itself.

The settings of the menu are saved one field at a time, as it changes (`POST /settings` takes any of them and keeps
the rest). They are kept per account under `$AI_DIR/locale/`, and a new session's prompt carries them in one line; a
session keeps the prompt it was made with.

The mic: the page is on when one recognizer answers (`ui::check_voice` asks `AI_ASR_URL` and the whole-recording route,
`ai::asr_file_url()`, each once). With live streams, each utterance is a WebSocket, `GET /voice/live` (RFC 6455, `_ws_*`
in `ui.pm`; the token and the page's own origin needed): the page sends 16 kHz 16-bit mono PCM as binary messages and
`{"type":"end"}` at its end; the master opens a stream on the speech server (`live_speech.pm`: `POST /v1/audio/streams`,
the audio pushed one request at a time, each with the whole 80 ms pieces that came meanwhile, the words read from its
server-sent events) and sends back `open`, `words`, `lag` (the seconds of audio the server has not answered) and
`done`. The page ends an utterance at a pause (a level and a length of quiet, in the page) and opens the next socket. A
socket that closes cancels its stream, so the speech server drops the audio it has not taken. Without live streams (501)
or a live server (503) the page sends the whole recording to `POST /voice` when the mic stops. A push per piece fell
behind the mic, and so did a long revise window: the server falls behind while the GPU runs a chat's prefill.

## 6. Tools and providers

Tools are one table (`tools`): a name, its arguments, a sentinel tag for the parser, and an implementation. Two kinds:

- **In-process Perl** (file tools, `datetime`, `location`, `look`, and the rest): run in the chat process. File paths
  go through `tools::_path()` first.
- **Children** (`bash`, `grep`, `perl`): run through the loop. Web tools (`fetch`, `search`) are HTTP requests through `tools::_http`, also on the loop. Their result is what they print, cut to
  `AI_TOOL_MAX_OUTPUT` for the model; the page gets the whole output.

Jobs: a slow tool answers its job's id at once, and the result comes into the chat when the job ends (`package jobs`).
A job is either HTTP to a service (image generation, 3D, audio, speech) or a local program in a forked child (`convert`,
the slice tools: stl2goo). A job's child has the tool's own time limit (`AI_<TOOL>_TIMEOUT`, else the `timeout` of its
row, else `AI_TOOL_TIMEOUT`, `tools::tool_timeout`): it runs in the background, so the limit of an interactive tool would
cut it off. A revert drops the jobs of the exchange it takes out.

Files a tool wrote: the result can name them, one `[aicli file] NAME` line each (`bash` adds them for the pictures and
sounds it changed; a tool such as the slice tools writes its own). `tools::offered_files()` offers each one on the page
that is a file of the workspace (where it really leads, `_resolve`), with the file of a tool that names its output
(`%WRITES`), live, in the history, and in a job's record (`files`). The model sees the lines; every display drops them.

Vision: a model that lists the capability `vision` (or `AI_VISION=1`) gets pictures as image parts. When another model reads
the pictures of a turn (the page's vision model setting names one, or the chat model sees none), that model is asked about each picture as a request of its
own (`tools::ask_vision`: no history, no tools), and its answers go into the chat as a tool result (`picture_check`); the chat's
model answers with them, and the pictures stay out of its requests. `look` asks the same one-shot request for a question of its own.

Providers: one main provider (`AI_PROVIDER`, or the local server), plus any other with its own key. A model is named
`provider/id` in the UI; `resolve_model()` reads a choice. Each provider has its own request builder (`provider::<name>`).

## 7. Persistence

A session is a directory under `$AI_DIR/sessions/<name>/`:

| File or folder | Holds |
|---|---|
| `chat` | the conversation, one JSON message per line (the source of every request) |
| `chat.archive` | messages taken out of the conversation (kept, not sent): by compaction, by pruned tool output, and by a revert, redo or restart (each line says which, `ai::archive_messages`); `ai::chat_timeline` joins it with `chat` for the page |
| `prompt`, `template` | the system prompt and the template it came from (built once) |
| `model`, `cwd`, `history` | the model choice, the project, the input history |
| `failed` | a marker: the last request failed (the page offers a restart) |
| `jobs` | the job history |
| `outputs/`, `uploads/` | tool output too big for the event, and the files and pictures the user uploaded |

Projects are folders under the root (`account/project`); a session's project is in its `cwd` file. The file tools stay
inside the project.

## 8. Deployment

`docker-compose.yaml` runs these containers on a private network, with the public one only for nginx:

- **agent**: `aicli.sh --broker --ui`, the web master and the workers. Its settings are in `.agent.env`.
- **broker**: the control plane of the remote agents (Unix socket for the agent, TCP for remote agents on 9100).
- **auth**: the logins and the JWT check for nginx (`auth_request`).
- **nginx**: the public address and TLS (the certificate is made by `deploy.sh` with certbot).
- **flm**: FastFlowLM, the speech recognizer on the NPU (port 52625; `AI_ASR_URL`, `AI_ASR_FILE_URL`).
- **searxng**: the search engine for the `search` tool.
- **proxy**: squid, the agent's way to the web (`fetch`, `search`).

The logins (`auth.pl`): PAM checks the password, and everything around it is Perl in `auth.pl`, with its state in the
volume `aicli-auth`: the JWT key, the revoked sessions, the throttle, the two-step secrets (encrypted, AES-256 in CTR
mode with an HMAC), the sign-in addresses. The throttle counts per account and per source address and keeps its waits
over a restart; `pam_faillock` counts only the account, in `/run`, and cannot see the source. The TOTP is in `auth.pl`
for the same reason: its failures count in the same throttle (`pam_google_authenticator` would keep its own, and needs a
home directory the accounts do not have). A state file that is there and cannot be read is an error, never an empty
state: that would drop the waits or the second step. The QR login of another device needs the account's two-step code;
the sign-in with Google or GitHub takes the provider's verified address against the account's stored one, and the
provider's two-step is its second step.

Redeploy: on the host a `watch-file.sh` loop runs the compose command each time `.setup-trigger` appears in the checkout
(see README.md).

The inference server is not part of this repository: it is rocm-inference (`rocm-hip`), reached as
`AI_LOCAL_SERVER`. Its model list is what the page's model menu and the `look` tool read.

## 9. Tests

`t/` holds the Perl tests, numbered by the order they were added. `t/lib/TestAI.pm` gives a test a chat with a mocked
HTTP layer (`mock_http`, with canned SSE replies). The table of what each test checks is in
[AGENTS.md](AGENTS.md). Some tests do not run in the container this was written in: `t/100` and `t/166` hang, and `t/102` cannot run there (it clears `%ENV`).
