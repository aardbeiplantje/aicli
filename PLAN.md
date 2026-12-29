# PLAN

Open work and ideas for aicli. What is built is described in README.md (the
user's view) and AGENTS.md (the code, and "Status" for the history), not here.
The rules and decisions the code follows are in AGENTS.md too.

## Open: needs a real run

- **Speech language on the page.** On 2026-12-07 the page's English was heard as Icelandic: the request
  had no language, so flm's detection guessed. The default is now en (`AI_ASR_LANGUAGE`, the settings
  field per account; `auto` leaves the detection to the recognizer). Not checked: a real English sentence
  and one in another language through the page with the flm service, and whether flm honours the
  `language` field at all (it answers the `model` field with its own model, so it may ignore this one too).
  The check: a sentence in English, with the field on en and on auto, in the chat's text.
- **Voice with a real microphone.** Checked: a 16 s recording of real speech
  was recognized correctly with `AI_ASR_PROMPT`, and the pause send and the
  footer words ran in a pseudo-terminal. Not checked: Esc cancel and the level
  meter in a real terminal. The thresholds (speech and silence at peak 100,
  about -50 dBFS) were lowered after a quiet test recording; the same mic at
  full source gain then gave a clear one (peak -7 dBFS).
- **Privilege drop as a user other than 1000** (`AI_UID`, `AI_GID`,
  `AI_GROUPS`) in the docker wrapper. Only the plan is tested.
- **Proxies and search against the real thing:** `AI_PROXY`, `AI_WEB_PROXY`,
  and `search` with a real SearXNG. So far only with a mocked HTTP layer.
- **Cloud providers live** (NVIDIA, Cerebras, OpenRouter, Anthropic). NVIDIA
  works in real use. The others have only scripted tests so far.
- **Pictures with a real vision model** (checked 2026-11-27 with Qwen3.5-0.8B and its
  mmproj, served by rocm-inference, on a 960 x 300 picture of two printed lines). Through
  the chat endpoint the model reads both lines exactly, and a 14-line document page (DejaVu
  Sans, 22 px) is transcribed line for line: 14 of 14 exact. Through aicli (`image` tool,
  `AI_VISION=1`) the picture is attached and the lines are read (`t/97_live.t`, the vision
  block; run with `AI_LIVE_SERVER` and `AI_LIVE_MODEL`). Found, not fixed:
  - The `-p` output (see "Open: the terminal chat").
  - The 0.8B model called `write` on the picture instead of answering, and claimed the
    transcription was saved (the document page, one run). A bigger model is the test of
    that; the 4B has no mmproj here.
  - The live test's count check (`tool: the answer has the count`) fails with this model
    ("3 files" for two): the model's variance, not the harness.
  - Tesseract (the `ocr` tool) is not installed on this host: no comparison run yet.
- **ImageMagick.** Tested here with ImageMagick 6 (`convert`, Debian's package):
  the formats, the policy (`ai/imagemagick/policy.xml`: PostScript and PDF
  refused), the crop, the turn, the shrinking. The Docker image builds with it
  and `convert` is there. Not yet: ImageMagick 7 (`magick`).
- **The environment whitelist.** `utils::tool_env()` is a guess of what the
  programs of the tools need. Check each one: the voice recorder needs its
  runtime variables (XDG_RUNTIME_DIR, PIPEWIRE_REMOTE are in the list), a
  future program may need more. Every child gets the list (AGENTS.md).
- **Terminals other than tmux 3.4** for the footer (kitty and others). Emoji
  and wide-character widths may differ.

## Open: the terminal chat

- **`-p` in a pipe prints more than the answer.** The token line (`[tokens: ...]`,
  from `usage_line()`, printed after each answer when the footer is off) and the
  colour codes go to stdout next to the answer. AGENTS.md says a piped `ai.pl -p`
  gives the answer and nothing else, and `t/95_cli.t` does not check it. Check:
  `ai.pl -p 'x' | cat -A`. Fix: no usage line and no colour when stdout is not a
  terminal, and a test that a pipe gets the answer only.

## Open: the stack (registry, auth, deploy)

- **First real run on the host.** A login from another device (the QR code, its
  peek and redeem) ran on the host in December 2026. Not run here: the password
  login through the page, `user add` and `user passwd` with the terminal prompts,
  the `chpasswd -e` step inside the auth container, and the agent images' first
  pull from `AICLI_REGISTRY_HOST` with its login.
- **Brute force and the second step (built, AGENTS.md "Status" and "auth.pl").** Open:
  1. The per-address limit is weak against IPv6 (one client has a whole /64); the per-account
     limit is the one that holds there. A lock-out of a real user is the trade-off: the admin's
     `auth.pl user unlock NAME` is the way out, the wait is at most 30 minutes otherwise.
  2. The source address is nginx's X-Forwarded-For. The auth service is on `aicli-net` and not
     published, so a container on that network could send its own: nothing but nginx should reach it.
  3. A real login with a password and a code on the host (the sandbox's PAM refuses every password),
     and the wait's text for minutes on the page: not seen in a browser.
  4. Self-service enrollment on the page (a logged-in session shows the code and asks for the first
     one, like the QR ticket): not built; the admin's `user totp NAME` in the container is the way now.
  5. Recovery codes: not built. A lost device is `user totp off NAME`, then `user totp NAME`.
  6. The second step is optional (decided by the user, 2026-12-15). An account with no TOTP logs in as
     before, but gets no QR code for another device: the 2026-12-14 rule stands (decided again by the user,
     2026-12-15: a third person at the desk could take a logged-in session too easily, and a copied link can be
     mailed). Once an account has TOTP, a new login needs its code: the password (as now). A GitHub or Google
     sign-in does not ask it (item 9, a TODO). A renewal of a live session does not ask again. Open: `POST /auth/api/token` (a week-long API token, made from
     a live login) needs no second step yet; the same argument applies, so the question is whether it
     should ask the code too, and whether the page's "new API token" needs it.
  7. PAM's `pam_google_authenticator` was the other way to a second step. Not used (see AGENTS.md).
  8. Sign-in with Google and with GitHub (built, AGENTS.md, `t/195`, `t/196`; decided by the user, 2026-12-14): an
     extra way in next to the password, for an account whose stored address is one the provider verified. The
     provider's own two-step is the second step there, so no TOTP code. GitHub does not force two-step: a GitHub
     login is only as strong as the account's GitHub 2FA setting, and the token does not say whether 2FA was used.
     Open: a Google client and a GitHub OAuth app on the host (the redirect addresses; the Google consent screen's
     test user), a sign-in with each account's own login, whether a GitHub login should ask a TOTP code when the
     account has one (a TODO, not decided: item 9), and whether `POST /auth/api/token` (see 6) should ask a second step too.
  9. TODO: the second step at a GitHub or Google sign-in (not built; not decided). The user's view (2026-12-15):
     the OAuth sign-in is designed without a second step, and the TOTP code is there against someone at the
     keyboard, not against a session taken elsewhere. So a GitHub or Google sign-in does not ask the code, even
     for an account with TOTP, and that stays unless this is taken up again. If it is, the design is: when the verified address
     belongs to an account with TOTP, the sign-in does not set the cookie: the callback keeps a pending login
     (a 256-bit token, only its hash kept, five minutes, used once) and redirects to `login.html` with it in
     the fragment (not in a URL the server logs). The page asks the code and posts `{pending, code}` to
     `POST /auth/totp/finish`. The code is checked as the password login's is (`totp_check`: the steps, each
     once, the throttle's count and waits). A wrong code ends the pending login, as a wrong QR code uses its
     ticket up, and the sign-in starts again.
     The session is then the one a password login makes. An account with no TOTP is signed in at once, as now.
     Checks: `t/195`/`t/196` (the callbacks) get the pending path; a new `t/200_totp_login.t` for the finish.
  10. Session length (decided 2026-12-15, built: `AI_AUTH_LIFETIME` 604800). A token lasts seven days idle
     (it was a day), renewed in its second half, so an active session goes on. A login ends 30 days after it was
     made (`AI_AUTH_SESSION_MAX`, 2592000, unchanged). An API token lasts 7 days (`AI_AUTH_API_LIFETIME`, 604800).
  11. TOTP secrets encrypted (decided 2026-12-15, built: `totp_seal`, `t/201`; not yet run on the host). The
     set-up is user-configurable on the page (t/198). Not built: turning it off on the page (a fresh sign-in and
     a code), and item 9. The secrets file is ciphertext under `AI_AUTH_TOTP_KEY` (64 hex digits), made once by
     `deploy.sh` (kept in `.env`, like `AI_GATE_SECRET`). Cipher: `Crypt::Rijndael` (Debian
     `libcrypt-rijndael-perl`, approved; in `Dockerfile.auth`) in CTR mode with a random IV, then HMAC-SHA256 over
     the version, IV and ciphertext (encrypt then MAC); the two keys are HMAC-SHA256 of the master key with the
     labels `enc` and `mac`. Without the key, or with a wrong one, the file cannot be opened: the set-up is refused
     (503), and every login is refused while the file exists, the accounts without TOTP too (the file does not
     say which accounts it covers). A file in clear (the old format) is encrypted at the start (`totp_migrate`);
     without the key it is left and refused. A lost key loses the secrets: each TOTP account then needs
     `user totp off` and a new set-up. A key change needs a re-encrypt command (not built). The key in `.env`
     protects a copy of the volume alone, not a copy of the volume and `.env` together.
- **Git history** still has the domain and the public IPv6 prefix in older
  commits (removed from the tree). Rewriting `main` is undecided.
- **Logs.** The dev setup keeps the nginx access and error logs, the squid log and the
  searxng cache in small RAM mounts (a fixed size, gone at a restart), and caps each
  container's docker log (10 MB, 3 files). The squid tmpfs mounts belong to uid 13
  (`proxy`), which the image's own directories had. For a prod-like setup, logs go to the
  host's log process (syslog), not to Docker or the containers. The images' declared
  volumes are named or RAM, so compose makes no anonymous volumes; the old anonymous ones on
  a host are removed by hand (`docker volume rm`).

## Open: invitations (auth)

Decided by the user on 2026-12-15: copy-link invites, no mail. The admin copies a one-time link and
sends it through their own mail or messenger. The mail options that were weighed are below.

Why an invite at all: the Google and GitHub sign-in already signs in an existing account whose stored
address the provider verified (`account_of_address`). An invite adds what that cannot do: create the
account for a person the server does not know yet, with its name, address and roles set by the admin,
claimable once, and only by the verified address.

There is no admin portal yet. The admin acts in the auth container, as with `user add`. The commands
call the functions a portal would call later.

Admin side (`auth.pl`):
- `invite NAME ADDRESS [ROLE...]`: refuses a NAME that is valid and free (no account of that name) and an
  ADDRESS that no account has stored. Makes a 256-bit token and keeps only its SHA-256 and the invite
  (name, address, roles, expiry) in `invites.json` (0600, in the volume, as the TOTP file is). Prints the
  link once: `AI_AUTH_PUBLIC_URL` + `/login.html#invite=TOKEN`.
- `invite list`: the open invites (name, address, expiry). No token.
- `invite cancel NAME`: drops the open invite.

Invitee side:
1. The link opens `login.html`. The page reads the fragment (the server does not get it on the page
   load, so nginx's log does not have it). It says which address to sign in with, and shows only the
   providers the server has set up (`/auth/providers`, as now).
2. The page POSTs the token in a body to `POST /auth/invite/start` with `{"token","provider"}`, never in
   a URL (nginx logs URLs). The answer is the provider's authorize URL. The OAuth state
   (`oauth_state_new`) keeps the invite's hash next to the provider and the nonce.
3. The existing callbacks (`github_callback`, `google_callback`) find an invite on the state. The invite's
   address must be one of the provider's verified addresses. GitHub: any verified address of
   `/user/emails`, not only the first one (the current code takes the first). A mismatch is 403 and the
   invite stays open, so the right address can try before it expires.
4. On a match: create the account (`useradd -M -s /usr/sbin/nologin -U NAME`, the roles with `groupadd -f`
   and `gpasswd -a`, `ensure_account_id`, the password left locked: the account signs in with the
   providers only), store the address (`email_set`), delete the invite, `save_accounts()`, then
   `oauth_login`. The sign-in is fresh, so the page can set up the second step (`t/198`) at once.

Rules:
- Token: 256 bits, base64url, only its SHA-256 is kept (as the QR tickets: `_ticket_key`).
- Expiry: `AI_AUTH_INVITE_TTL`, default 3600 s, one hour (decided 2026-12-15).
- One use: the invite is deleted when the account is made. A refused sign-in does not use it.
- Kept across a restart (`invites.json`), unlike the QR tickets (memory only): an admin may make an
  invite and restart the service. A file that cannot be read or parsed refuses the invite, as the
  throttle and the secrets do.
- Roles: `aicli-user` unless the invite names others (decided 2026-12-15): an invitee gets the same
  non-admin role as any user. A role is a Unix group named `aicli-*` (`valid_role`; `auth.pl role add`).
  No admin role is defined yet, and no route checks a role today: nginx's gate needs only a login
  (`/auth/verify` without `role=`).
- Second step: optional (decided 2026-12-15, see "Open: the stack" 6, 8 and 9). The invite does not set it
  up. The invitee sets it up on the page after accepting (the sign-in is fresh, `t/198`), or the admin does it
  on the host (`user totp NAME`).
- The public address for the link: `AI_AUTH_PUBLIC_URL`, set by compose from `PUBLIC_DOMAIN` as the
  redirects are (decided 2026-12-15).

Checks to write (`t/199_invite.t`, with the stubs of `t/195` and `t/196`):
- admin: a taken name, a stored address, a bad name or address refused before any change; the token kept
  only as its hash; the file 0600; the link printed once and `list` without the token; `cancel`.
- start: an unknown, expired or used token refused; no provider set up is 503; the token in the body.
- callback: GitHub with the invite's address among several verified ones; Google with its address; a
  mismatch is 403 and the invite is still there; a match makes the account (a stub for `useradd`, the
  roles, the stored address, a locked password), the cookie, and a second use is refused; an expired
  invite refused; an open invite still there after a restart.
- nginx: `/auth/invite/` is under the login zone's limit (as `t/193` does for the logins).
- page: `tools/ui-check/invite.js`: the fragment shows the address and the buttons; no token in any request
  URL; no buttons when no provider is set up.

Not in this step: an admin page (it needs a role for admins, none is defined yet; `aicli-admin` is the
likely name), an invite by mail, requests from people who are not invited.

Mail: the options weighed on 2026-12-15, none chosen. Re-open when an invite must reach someone who cannot
be given a link in person.
- Cloudflare Email Sending on `purhie.aardbeiplantje.link`. Free: only verified addresses, and each one gets
  Cloudflare's own verification mail first. Any recipient needs Workers Paid ($5 a month, per the docs). It
  is SMTP (`smtp.mx.cloudflare.net:465`, user `api_token`) or REST. The apex of that domain has no SPF or MX
  record (checked 2026-12-15), and `_dmarc` is `p=reject`. DKIM was not checked (no selector). Check the
  onboarding in the dashboard before any mail is sent.
- The Proximus relay (`relay.proximus.be`, 587, STARTTLS): not tried. It may take mail only from the
  customer's own connection.
- Another transactional provider: free tiers and terms not checked.

## Open: web interface

- **Projects and `--root`:** built and tested with a fake docker and the socket
  tests, and the page's project and session controls were checked in a headless
  Firefox (Playwright). Not yet: a real `aicli.sh --root` run with the image, and
  the account of a request through nginx and auth in a desktop browser (the login
  from another device was checked on a phone).
- **Files on the page, what is left:** `replace` and `edit` do not offer their
  file (`write`, `convert`, `generate_image`, `generate_audio`, `speech`, `qr_encode` and
  `generate_3d` do; `WRITES` in `ai.pm`); a sub-agent's
  files are not offered (its calls are not in the page's chat); the page shows a
  file's link and picture, not a list of the session's files.
- **The image and speech services in a real setup:** the repo has no route for
  them (no nginx location, no compose service). `AI_IMAGE_URL` and `AI_SPEECH_URL`
  are whatever address the agent can reach. The comments that said nginx serves a
  `/rocm` prefix were wrong and are gone. Open: check a picture from the service
  on the page in the real setup.
- **Not started:** slash commands over `POST /command` (refused with 400 now).
- **The sync/flow issue** the user saw in the page: not investigated yet.
- **Thinking not shown in the page** for the user's model: the server emits
  `think` events for both forms (`reasoning_content` and `<think>` tags) in
  tests, and the page has a thinking block now. Not reproduced in a browser.
  Check: `/thinking` (a session setting can turn it off), the browser console.
- **The message box with a phone's keyboard open.** The form rises by the part of the screen the keyboard covers, while the text box has the focus (`keyboardRise()`, from `visualViewport`). A tap on a button of the form keeps the focus in the text box (`keepFocus`), so the keyboard stays up and the form does not drop under the finger. Checked with a stand-in for `visualViewport` (`tools/ui-check/input-bottom.js`, `follow.js`). Not checked on a phone with its keyboard open: iOS and Android move the visual viewport differently, and whether a button tap keeps the focus on Android is not seen on a device, so the real behaviour is open.
- **Not run in a real desktop browser:** the page in both looks, the microphone and the speech
  warnings, the TLS trust prompt for a self-signed certificate, and the desktop browser cookie with
  `SameSite=Lax` (the QR code and the page on a phone work, checked). The revert buttons, the menus,
  the dark theme, the session select, the msx theme, the pixel font and the text size were checked in headless Firefox only (AGENTS.md, "Testing
  the page in a browser").
- **TLS:** tested with a generated certificate and `openssl s_client`. Not
  yet: a certificate from a real CA, the key read after the privilege drop.

## Open: 3D models (generate_3d)

- **A start that gets no answer leaves a job nobody holds.** When the POST that
  starts a job gets no answer (the client's 600 s timeout, or a 502 to 504 of the web
  server in front of the service), the service may have started it. The chat then has
  no job id: the job is not watched, cannot be cancelled from here, and its model is
  never written. The error now says so (AGENTS.md, the generate_3d row). Which cause
  happened is not known: the start may take longer than 600 s, or the web server in
  front may give up earlier (its read timeout is not known from here). The sandbox
  cannot reach `inference.aardbeiplantje.link:8000`, so neither was checked. The real fix
  is on the service's side: the start answers its id before the work starts, or takes a
  client id, or the service has a job list to look up. The web server's read timeout is
  in the rocm-inference image, which is not in this repository.
- **A job's cancel does not check the service's answer.** The job's `cancel`
  (`generate_3d_4c9a`) and the end of the chat (`jobs::end_local`) send a DELETE and
  ignore its answer. The watch's timeout checks it (`_cancelled_3d`).
- **Not seen in a real run:** a start with no answer, and a timeout whose cancel the
  service refuses. The user's check on 2026-12-05 of a 3D job after the state-poll
  change says it works now.

## Open: remote agents (hardware attached to a project)

Decided: the hardware is reached through agents that call in. The broker never starts
an agent (it has no /dev); the user starts it on the machine that has the devices, and
it calls back. Built as AGENTS.md describes (`remote_hub.pm`, `remote_agent.pm`, the
enrollment, the transport through nginx).

Built, first cut (read-only): typed tools for the chat. An agent offers tools
(`ai.pl --agent --tools FILE`): each a program of the agent with a fixed argv and typed
parameters, never a shell. The chat sees two tools, `remote_list` (the account's agents,
connected or not, with their tools) and `remote_call` (agent, tool, arguments), so the
session picks the agent per call. Still open for it: mutating tools (a flag and a
confirmation on the page first), a tool's output that is a file (a streamed route, not the
broker's JSON), and the terminal chat (only the web interface has the tools for now).

Built: a project's chats on its agent. A project is bound to one home: this server, or an
agent (`POST /project/agent`, the "runs on" choice on the page). Its chats run on the agent
(the session's directory, its files and bash under `--work`); the model requests go through
the tunnel to this server's provider, so the device needs no key. The server keeps a copy of
each session's chat and meta (the session mirror, `remote_bind.pm`), the device takes it at each
open unless its own chat is ahead, and the model the page chooses is kept on the server. An
agent that goes away or starts again ends its sessions on the page at once. The sandbox is the
device's own.

### Plan: places (one project on several machines, the model switches between them)

Status: a plan (2026-12-29), nothing of it is built. It replaces the open items "Files between the two workspaces" and
"Jobs and files of a device on the page" below when it is built.

**Words.** A *place* is where a chat's tools run: "this server" or one agent of the account. A project has its *start
place* (today's "runs on") and a list of *allowed places*. A session has its *current place*. Each place has its own
working copy of the project (its own checkout); nothing is shared between them by itself.

**The choice made: the chat moves (a handover), the tools do not.** The model calls `switch_place`, the session's worker
ends at that point and the worker of the other place goes on with the same turn. Compared with the other way, the chat
staying on the server and each tool call naming its machine:

| | the chat moves | each call names a machine |
|---|---|---|
| the tools | unchanged, all of them work at any place | each one (edit, undo, diffs, jobs, pictures) needs a remote form |
| two machines in one answer | one after the other, or a sub-agent per place (stage 5) | in one answer |
| the model's part | one call, then it works as always | a machine name in every call: a small model forgets it |
| built already | the worker on the agent, the chat's copy, the tunnel | only `remote_call` |

**What is there to build on.** `remote_chat.pm` opens a session on an agent and `remote_bind.pm` keeps the chat's copy
(the newest copy wins). `run_turn` reads the chat file before each request, so a turn can go on in another process from
the chat alone; `restart_turn` does that already for a failed request. `_apply_pending` in `ui.pm` does things "when the
session's turn is over" (the model's own session switch and rename).

**What is missing today, found while planning:**

- The agent has none of the service tools (pictures, sounds, speech, 3D, web search): they are offered by the addresses in
  the environment (`AI_IMAGE_URL` and the others), which an agent does not have. The tunnel takes `/v1/...` with GET and
  POST only, sends it all to the chat's provider, and stops an answer at 16 MB.
- The files and the job list of an agent do not reach the page (`file`, `create`, `switch` and `rename` events are refused).
- At an open the agent gets the chat, meta and the model, but not the account's settings (place, units, time zone, the vision and
  speech models: sent only when they change) nor the session's thinking level.
- The binding is the project's, so all its sessions run at one place.
- Different tool lists cost time: with qwen4-35b-a3b the server's system prompt and tools are about 16,600 tokens, the
  agent's 6,000, and the model server reads about 1,050 tokens/s (measured 2026-12-29: 5.8 s before the first token of a
  fresh 6,049). The tools come first in the prompt, so a switch to another tool list reads the whole chat again.

**Stage 1. Everything works on an agent ("generate me a picture").**

- *Services through the tunnel.* A request names its service (`chat`, `image`, `audio`, `speech`, `3d`, `search`, `asr`), and the
  master's host maps the name to its own address. The agent never names an address or a host. Each service has its list of
  allowed methods and paths (DELETE for a job's cancel). The agent learns at the open which services there are.
- *Large answers.* They are streamed with a bound on what waits in the hub, not on the whole (a GLB can be over 16 MB).
- *Files to the page.* A file a tool offers is copied to the server's session directory, under its place
  (`files/<place>/...`), never into the server's project: a file of the same name there is not touched. `GET /file` takes the
  place. A limit per file and per session; a larger one is listed with its size and fetched on a click.
- *Uploads.* A picture or file uploaded on the page goes to the session's current place, so "edit this picture" works.
- *Jobs.* The `jobs` file joins the mirrored files, so the list and the finished jobs are there after a reload.
- *The open.* The account's settings and the thinking level go with it.
- Done when: "generate me a picture", an edit of an uploaded one, a sound and a 3D model work on an agent through the page.

**Stage 2. A session has its place.**

- The server keeps `place` in the session's directory. A new session begins at the project's start place. Two sessions of
  one project can then run on two agents at the same time.
- The menu: "runs on" for this session, "starts on" and the ticked allowed places for the project. The page's line and
  each answer show the place when it is not the server.
- An existing binding becomes the start place, with that agent allowed.

**Stage 3. The model switches: `switch_place` and `places`.**

- `places` lists the allowed places: name, connected or not, tags, a line of what it has (OS, the programs found, GPU,
  the version of ai.pl), and the state of the project's checkout there (branch, commit, changes not committed). An agent
  gets a short name the user sets: a UUID is hard for a model to repeat.
- `switch_place {place, reason}`. The steps:
  1. The source checks: no job of the session runs here (a local job would be lost), and it is the only call of the answer.
     Else the call is refused with the reason.
  2. The worker writes the call's result ("handing over"), sends the chat's copy and a `handover` event, and ends its turn
     without another request.
  3. The master checks the target (allowed, connected, same account), saves the new place, opens the session there and
     sends `resume`.
  4. The new worker appends what it found (its place, directory, branch, tools) to the call's result and goes on with the turn.
  - When the target cannot be opened within 20 s, the session goes on at the source and the result says why: a turn is
    never lost. A message typed meanwhile waits for the new worker.
- A limit of switches per turn (5), so that a model cannot go round in circles.
- *The same tools everywhere.* The master sends one list of tools and one system prompt for all the places of a session; what
  differs is said in the switch's result. The start of the prompt stays the same, so the model server's cache holds and a
  switch costs the new text only. A tool a place cannot run answers so.
- The stop button works during a handover. A revert takes back the chat's exchanges, but only the files of the place it runs
  at; for the others it names the files that stay.

**Stage 4. Files between places.** `transfer {paths, from, to}` for files and folders of the project: through the hub in pieces, with a
checksum, shown before it replaces a changed file, kept in the undo journal. For source code git stays the way: each place on a
branch of its own, pushed and pulled. Nothing is synchronised in the background: two places that changed one file would need
a merge nobody asked for.

**Stage 5. Several agents at once.** The `agent` tool takes a `place`: the main chat gives a task to a sub-agent that runs at
that place ("build it on the ROCm machine, run it on the Pi"), several at the same time, and gets their answers. It needs the
stages 1 to 3 but no handover: the main chat stays where it is.

**Security.** An agent's machine writes part of the chat the model reads (file contents, command output), so a harmful
file at one place could make the model act at another. Therefore: only the places the user ticked for the project; the
server checks each switch itself and does not trust the agent's event for it; a place gets its own requests, files and jobs only;
an agent never gets a key; each switch is in the audit log and on the page. The server is one of the places and can be
unticked too.

**Tests.** t/216's setup with a second agent: a turn that goes server, agent A, agent B, server with a file made at each; the target
down; the target dies during the handover; a switch to a place not allowed, or of another account; a running job; a
message typed meanwhile; stop; the prompt's start the same before and after (byte for byte). And by hand: how often
qwen4-35b-a3b picks the right place by itself.

**To decide** (the proposal is what is built when nothing else is said):

1. Which places may the model use? Proposal: only the ticked ones, at first the project's start place alone.
2. Does the page ask before a switch? Proposal: no, the ticks are the permission; the page shows each switch.
3. Does the session stay at the new place after the answer? Proposal: yes, until the next switch.

### Open

- **Files between the two workspaces.** A session on an agent works in the agent's copy of the
  project; the server's project is not synchronised with it (only the chat is). Moving files
  either way is not designed.
- **Jobs and files of a device on the page.** The page shows the chat of a device's session;
  the jobs it runs and the files it makes are not listed there yet.
- **The checkout on the agent.** A job carries a commit the agent should check out,
  but the agent does not check it out yet: it runs the program in its own work
  directory, empty by default (AGENTS.md, "Not built yet").
- **The result's large output.** A result carries the exit code, a capped log and the
  small results the job names. Larger output (a firmware image, a capture) stays on the
  agent; fetching it from there is a later step.
- **Private repos.** Each agent should have its own read-only git credential on its
  machine; the broker never holds it. Not built.
- **Platforms.** The bake file builds amd64 only. An arm64 agent needs its own images,
  chosen by its platform tag. A Pi Zero W (armv6, 512 MB) can run the agent but not a
  rocm or android job; the tags keep such jobs off it.
- **Agent updates.** How an agent is updated, and how its version is checked against
  the broker.
- **Arduino output.** How the arduino build output comes back, and whether the first
  step is the log only.
- **Roles.** Admins of projects and users, and sharing a project with another user, are
  not designed. Every logged-in user has an enrollment token for now.
- **Scripts of the agent images.** `pods/entrypoint.sh`, `pods/run.sh` and
  `pods/usb-meter-nodes.sh` serve the agent images, which are built outside this
  project; where they go is open.

## Open: accounts and ownership

Decided, and built (AGENTS.md, Layout): one broker; projects in
`<root>/<account>/<project>`; the account is the login's ID (`X-Aicli-Account`, the
`aicli=` subfield of the passwd comment). The page's lists and routes check the account.
Open:

- **The owner check of a job.** A job for a tag goes to an agent of the same account as
  the project, but it is not yet checked against the project's owner (AGENTS.md, "Not
  built yet").
- **Static agents of `broker.json`** have no account: they get no jobs for a project until
  they are given an owner.
- **Several active sessions at once.** One active session is shared by the page: an
  account that switches takes it over. One per account needs the active session per page
  connection instead of one for the master.
- **The host's flat projects.** Moving the existing flat projects of the host into
  `<root>/<account>/` is a host step, done by the user.

## Open: sub-agents

- **An empty reply.** A sub-agent sometimes ends with `finish reason: stop` and no text and no tool
  call, after a search result (seen with the weather question). The cause is not known. Built: an
  empty reply is asked once more, plainly; a second empty one is an error that gives the finish
  reason, the reasoning length and the bytes streamed. The retry fixed one run; the error will show
  the cause the next time it happens: many bytes and no text is a streaming bug (the parser lost the
  text), a reasoning length above zero is an answer that stayed in the reasoning (not used yet), few
  bytes is the model ending its reply. Tests t/80.
- **Loops.** The default limit is 20 tool turns (`AI_AGENT_MAX_TURNS`); the failing run used one.
  Not checked: what a long sub-agent does near the limit.

## Open: devel and hardware

- **Device images.** They are in `pods/` (not a separate repository) and build with
  `docker buildx bake`, each a stage on the slim base: arduino (arduino-cli, usb_logger,
  nrfutil with ble-sniffer), android (JDK 21, the SDK, Gradle), rocm (a Python venv with
  torch and the ROCm wheels). Built, not run: the rocm stage on a GPU, the devices
  themselves, and an agent started from a device image with its tags. rtl-sdr and nrf are
  not images yet.
- **Run options.** `pods/run.sh` still has the pods-era device flags (`--usb`,
  `--rtlsdr`, `--nrf-sniffer`, `--bluetooth`, `--serial`). `aicli.sh` has no device flags.
- **The thin image.** The `dev` stage keeps only what every session needs: python3, make,
  cmake, pkg-config, the C/C++ toolchain, ImageMagick, ffmpeg, PDL, Audio::Wav, lame,
  qrencode and the pipewire recorder for voice. lua, strace and the device programs stay
  out; a device image is its own remote agent, with its tags (`arduino`, `rocm`,
  `android`, `usb-meter`, `rtl-sdr`, `nrf`).
- **Images.** The base's Rust, nodejs, go and rtl-sdr were removed; a device image that
  needs one adds it itself. The android stage's JDK 21 is not checked against the Android
  Gradle Plugin it would build with.

## Open: jobs (slow tools)

The slow tools are jobs (AGENTS.md, "Jobs"). Open:

- **A result while the terminal waits.** The terminal chat takes a job's result at its next input:
  readline blocks while it waits, so a picture finished meanwhile is not shown until the user types.
  A wake-up needs readline's event hook running the event loop (Term::ReadLine::Gnu; not verified here).
  Open question: should the result print at once with a line, or wait for the next input?
- **A cancelled HTTP job's service may go on.** `job ... cancel` on `generate_image`, `speech` or
  `generate_audio` now closes the connection (`loop::http_abort`). Whether the image service stops its own
  work when the connection closes is not checked here; if it does not, a cancel saves only the transfer.
- **The job history is not an audit.** It is kept per session (the file `jobs`), and a revert removes the jobs of the
  exchange. A real audit trail (who started what, and what was removed) is later. `/clear` keeps the jobs (only a
  revert takes them out), and a job still running then delivers its result into the new conversation. Open: should
  `/clear` stop the running jobs, as a revert does?
- **A kill runs no cleanup.** A running 3D model is cancelled in its service when the chat ends (`jobs::end_local`);
  after a kill (SIGKILL, a crash) the service goes on with that job until it is done, and its model is not collected.
- **The web master's keep-alive is tested on its decision, not on a worker running a job.** An idle worker
  with pending jobs is kept (`_idle_check`); a job that never ends keeps its worker until the job's own
  timeout ends it (`AI_3D_TIMEOUT`; `AI_IMAGE_TIMEOUT`, `AI_SPEECH_TIMEOUT`, `AI_AUDIO_TIMEOUT`: an hour each).

## Open: usage, context and billing per account

Not built. Per account, and billing-grade: the counts are exact records a bill can be made from (per-account billing is
assumed). The account's view is what it used in the last 5 hours and in the last 7 days. There is no limit yet. Context
analytics says what fills each request.

**What exists.** Per session, in the file `usage`: requests, prompt and completion tokens, the tools' calls and seconds
(`record_usage`, `tool_stat`). Nothing there has a time, so no window can be made from it, and `/usage reset` clears it,
so it cannot be the account's count. The API's cached prompt tokens and llama.cpp's timings are read but not kept; the
reasoning tokens are not read at all. Not counted anywhere: bytes, request size, pictures sent, tool CPU, storage, the
service jobs' time, speech audio.

**What is counted.** Total tokens is the headline. The other columns are its parts, or other units kept apart:
- **New prefill:** prompt tokens the server had to compute (the prompt minus the cached ones).
- **Cached prefill:** prompt tokens from the cache (`prompt_tokens_details.cached_tokens`, llama.cpp `cache_n`,
  Anthropic `cache_read_input_tokens`). Anthropic's `cache_creation_input_tokens` is a column of its own.
- **Sent:** prompt tokens as the request has them (new plus cached). Kept beside the others: it is what a plain sum of
  the API's numbers gives, and it overstates the work (example below).
- **Output:** completion tokens, of which **thinking**: the server's `reasoning_tokens` when it sends them, else an
  estimate from the thinking's characters (marked `~`).
- **Images:** pictures sent and their tokens (an estimate: `chars_of` takes 6000 characters a picture).
- **Request size:** the body's bytes for each request (its messages and tool schemas too). Per window: the count, the
  mean and the largest.
- **Bandwidth:** bytes the agent sends and receives: model requests, the page (events out; uploads and `GET /file` in),
  web fetch and search, the job and speech services, live audio. Headers are not counted.
- **Storage:** two numbers. Stored now: the account's project files and the sessions of its projects (walked, cached
  60 s). Written in the window: new bytes of file contents from the file tools, uploads, job results and undo copies.
- **CPU:** seconds of tool children (bash, perl, grep, convert, the file tools' forks). In `loop::_child_done`, from
  `POSIX::times()` (its child fields) read around the `waitpid`: exact per child, 10 ms resolution. The chat's own CPU
  per turn from `times()`. The master's serving, per request: `times()` around each request it handles, charged to the
  account of that request. The box's CPU: the whole machine's busy share from `/proc/stat`, sampled every 10 s, set beside
  the accounts' seconds, so idle and unattributed CPU show.
- **GPU:** the server's compute seconds, from llama.cpp's `prompt_ms` and `predicted_ms`. These are the server's own
  times, not a GPU counter. Cloud providers report none: recorded as absent. Service jobs (image, audio, 3D, speech)
  record their wall seconds, since their GPU time is not reported.
- **Speed:** tokens over seconds, summed in the window (new prefill over prompt seconds, output over generation
  seconds). Not an average of rates.

**Which tokens.** An agent loop sends the whole conversation with each request. Example: 20 requests, the prompt starts at
10k tokens and grows by 1k with each one. Input sent: 20 x 10k + 1k x (0 + ... + 19) = 390k. New prefill, with the earlier
conversation in the cache: 10k + 19 x 1k = 29k. The headline is **total tokens**, as providers count and bill them: input
(cached included) plus output (thinking included). New prefill is the box's own work, kept beside it for capacity planning.
It is not what an account is billed.

**Context analytics.** What fills the context of each request, in parts, so that "why is it full" has an answer. The
parts are measured from the strings the request is built from, before it is sent:
- **System:** `system.base` (the session's stored prompt), `system.project` (the project's AGENTS.md,
  `project_instructions()`), `system.context` (the workspace and locale lines of `prompt_context()`), and
  `system.template` (the text tools section; text-call mode only).
- **Tools:** the native schemas (the `tools` field of the request, `tools::native_list()`). `tools.builtin` is aicli's own,
  with the size of each tool. `mcp` is the schemas of external MCP servers. aicli has no MCP client today (no code, no
  config), so the column is zero until one exists. The plan does not invent one.
- **Messages:** `user.text`, `user.pictures`, `user.jobs` (the results of jobs), `assistant.text` (the answer without its
  thinking, which the chat does not keep), `assistant.calls` (the names and arguments of the calls), `results.<tool>`
  (each result under the tool that made it), `summary` (the compaction summary and the pinned first request).
- **Overhead:** the server's prompt total minus the parts: the chat template's tokens, role markers, the call wrapping.
  It is the difference to what the server counted, so nothing is guessed there.

Tokens per part: characters over the model's `chars_per_token` (learned per model), scaled so that the parts plus the
overhead equal the server's prompt count. Characters are exact; tokens are estimates, marked `est` when the server reported
no prompt count. A picture is estimated at 1500 tokens (`chars_of`'s 6000 characters).

**Prefix and cache breaks.** The system and the tools are the start of every request of a session. Their bytes are hashed
per request (16 hex digits, like the request stamp's `sum`). A hash that changes within a session is a cache break: the
analytics counts them and shows why the cache missed (the prefix changed, or the cached tokens fell). This checks the
AGENTS.md rule ("never rewrite the start of a conversation") on real requests, not only in `t/90`.

**Thinking is not context.** The chat keeps the answer without its thinking, so the thinking tokens count as the output of
their request and never as prompt later.

**Store.** Each request's line in the ledger carries one object `ctx` (about 20 numbers, no text). The master keeps each
session's last request in memory (read back from the ledger's tail at start) for the page's "now" view. The daily rollups
keep the parts' sums per account, so the account's history of its context mix is there too.

**Where it is stored: files in the state volume, not Redis.** Redis, or any server, is the wrong tool at this size and for
this use:
- The stack already keeps its account state as files in the volume: `auth.pl` has the passwords, the throttle, the second
  steps' secrets and the revocation list there. Billing records beside them share their backup and their failure domain.
  No new container, no new secret, no new CPAN module.
- The size is small. A request line is about 0.5 KB with `ctx` (an estimate, to be measured). 1,000 requests a day for an
  account is about 0.5 MB a day raw; a daily rollup is about 100 bytes a model a day.
- One writer per account (the master; the terminal's own lines behind `flock`). That is the concurrency Redis would give.
- Redis is the right tool for live counters shared between processes or hosts, for example to refuse a request at the
  moment it is made across several agents. That is a later decision (below). Even then it would hold the live counts, not
  the bill: a bill needs records that a memory store can lose.
- The next step, if reports outgrow the files: SQLite through `DBD::SQLite` (Debian `libdbd-sqlite3-perl`; needs your
  approval, as `libcrypt-rijndael-perl` did). `ledger.pm` is the only module that touches the store, so the change stays there.

**Design.**
- **A ledger per account:** `$BASE_DIR/usage/<account>.jsonl`, one line per request, per tool run that used CPU or wrote
  bytes, per job end and per speech call. Keys: time (epoch seconds), session name, provider, model, the numbers above,
  and `est` for an estimated number. The account is the first part of the project's directory (what `_owns` compares),
  `local` for a terminal chat with no project. No prompt text, no file names, no address: the account ID only.
- **One writer per ledger.** A worker emits a `usage` event and the master's `_worker_event` writes it (a worker does not
  write the state directory). The terminal chat writes its own. An append takes `flock` (core `Fcntl`) and writes one line.
- **Rolling windows:** now minus 5 hours, now minus 7 days. The master keeps the sums in memory: rebuilt from the file at
  start, an entry leaves the sums when its time passes. A page state never reads the file.
- **Retention:** raw lines for 8 days. A day's raw lines are removed only after its daily rollup is written (a temp file,
  then a rename; see Billing). Checked at start and hourly.
- **`/usage reset` does not touch the ledger:** an account cannot reset its own count.
- **Failed or cut requests:** their bytes count (they were sent). Tokens count only when the server reported them.
  Each retry is a request of its own, and re-sends the prompt.
- **`AI_USAGE=0`** (no usage from the API): the numbers are estimates and are marked `est`.

**Billing (per account).** The account pays for what its projects' sessions do: chats, sub-agents, tool runs, jobs, speech
and the page's traffic. The `local` account (the terminal with no project, the operator) is not billed.
- **Prices are the operator's, not the account's, and not in the repo:** a file `$BASE_DIR/prices.json`. Per provider and
  model: three rates per million tokens, by class: new input, cached input (lower than new input), and output (thinking
  included). A fourth rate for cache writes, where a provider charges for them (Anthropic does). The sold unit is the total
  token count, priced by these classes. Per job: per image, per second of audio,
  per 3D model, per second of speech. Per GB of bandwidth, per GB-month of storage, per second of CPU and of server compute
  (zero by default). Each entry has a `from` day, and a day is priced with the entry in effect that day, so a price change
  does not rewrite the past.
- **The ledger holds counts, never money.** A bill is a period's counts times its prices.
- **Records are not edited.** A raw line is appended, and is removed only once its day is in a daily rollup. Each record
  has an id (the request stamp with its attempt; for jobs and speech, the job's id). The rollup skips ids it has already
  counted, so a replayed event is not counted twice.
- **Daily rollups:** `$BASE_DIR/usage/<account>.days.jsonl`, one line per UTC day and model, with all counts (the estimated
  ones apart, see below) and no ids. Kept for good: about 100 bytes a model a day. A day's rollup is written (temp file,
  then a rename) before its raw lines are pruned, so a crash in between counts the day once.
- **Periods are UTC days and months.** The page shows the account's time zone; a bill does not depend on it.
- **Estimates are marked and kept apart:** a count that is estimated (`AI_USAGE=0`, thinking tokens, pictures, the context
  parts) is in its own column. Whether a bill charges it is a decision (below).
- **What the account cannot do:** write the ledger (a worker has no write right to the state directory, and no tool path
  leads there: test it), reset it (`/usage reset` does not touch it), or delete its records. Deleting the account
  (`auth.pl user del`) keeps its rollups.
- **Remote agents:** a job on an agent runs on the user's own machine. Its numbers (CPU, storage, bandwidth of the job)
  reach the broker with the job's result and go to the account's ledger there. That is a later phase. The broker can
  only take what the agent reports, and whether those numbers are billed is a decision (below).

**Where it shows.** The page: a table in the menu, measures as rows, `5 h` and `1 w` as columns, and "the oldest counted
request leaves at HH:MM" in the account's time zone. `GET /usage` for the page's account, as the other routes. The
terminal: `/usage` adds the account's two windows under the session's. Not in the prompt: the model does not see it.

**Phases** (each with its tests; the next free test numbers are `t/203` on). The prices and the box's costs are not needed
for phases 1 to 5; phase 6 shows counts, and says the price is missing, until they are in their files:
1. **Capture.** `request_completion` keeps the bytes, timings, reasoning, cache creation, pictures, request size, the prefix
   hash and the context parts (`ctx`); `loop::_child_done` reads the CPU, and the master `times()` per request; `jobs::_finish` and the speech calls keep seconds
   and bytes. Tests: a fake stream with llama.cpp timings, OpenAI cached tokens, Anthropic cache read and creation, reasoning
   tokens; a stream with no usage (marked estimate); a child that burns CPU and one that sleeps; the parts with the overhead
   as the rest add up to the server's prompt count; a result counted under its tool's name; the prefix hash the same for the
   same system and tools, and changed by one tool's schema.
2. **`ledger.pm`:** `add` (with the id), `window`, `rollup(day)`, `prune` (only days already in a rollup), the `flock`, the
   line format; a bad line is skipped; no file means zero. Its file goes in the Dockerfile's `COPY` lines (`t/106` checks
   them). Test `t/203_ledger.t`: the window's edge, accounts kept apart, two writers, a replayed id counted once, the rollup
   before the prune, a rollup whose prune crashed counted once, the clock injected.
3. **Master and terminal:** the `usage` event, the lines of `/usage`, the reset that leaves the ledger. Test `t/204`.
4. **Context views:** the page's context panel (the session's last request by part, with bars; the tool results by tool;
   the cache breaks), and the same lines in `/context`. Tests `t/205` and `tools/ui-check/context.js`.
5. **Page account view:** the state's window sums, `GET /usage` for the page's account, the menu table; one account never
   sees another's (as `t/129`). Tests `t/206` and `tools/ui-check/usage.js` in headless Firefox.
6. **Billing:** `prices.json` (its checks and the `from` days), the bill of a period (counts and cost per model and
   measure), `GET /usage/bill?month=YYYY-MM` for the account, and the same report for the operator on the command line.
   Test `t/207_bill.t`: a price change does not rewrite past days; a month across the UTC midnight; estimates in their own
   column and not charged by default; a cached token is priced at the cached rate and a new one at the new rate; a model
   with no price shows its counts and says the price is missing.
7. **Storage walk:** cached 60 s, at most 100,000 files; past that the number is marked partial. Test on a tree of known size.
8. **Docs:** README (`/usage`, the context, the bill, the page), AGENTS.md (Layout: `ledger.pm`; Status; the test table),
   and this item moved to Status.

**Decisions to confirm** (per-account billing settles the account as the unit):
1. **Store:** files in the state volume, not Redis; SQLite later if the reports need it. [files]
2. **Windows:** rolling 5 hours and 7 days, not fixed blocks. [rolling]
3. **Headline (decided):** total tokens, as providers count them. Cached, thinking and new prefill are shown beside it.
   **Cached input is priced lower than new input (decided).**
4. **Prices:** you give the rates per million tokens per model (new input, cached input, output, and cache writes if a
   provider charges for them), and the per-job rates. I will not invent them. Until then a bill shows counts and no cost.
5. **Estimates in a bill:** charge only the reported counts, and show the estimated ones without a charge? [yes]
6. **Periods:** UTC days and months for bills. [UTC]
7. **Context in cost:** show each part's share of the prompt, or split the cost of new prefill across the parts pro rata
   (an approximation)? [share only, first]
8. **Deleted accounts:** keep their rollups with no end date? [keep]
9. **Limits:** none for now. A limit needs the same counts checked at request time. That is where shared live counters
   (Redis or the broker) would come in, if several hosts serve one account. [count and bill only]

**Risks.** Cloud numbers are the provider's usage, not our GPU. GPU seconds exist only for llama.cpp servers; the GPU time of
the image, 3D and speech services is unknown. Thinking tokens are estimated unless the server counts them. The master's own
CPU is attributed per request (see the CPU bullet), and the box's other CPU is shared. Storage walks cost disk reads on big trees: that is why they are cached. The context parts are
exact in characters and approximate in tokens: the per-model ratio is a guess for JSON schemas, which are denser than
prose. A remote agent's numbers are billed as it reports them, which is a trust decision, not a measurement.

## Open: selling capacity from this box (the statistics)

Assumed: the account's usage is sold, and the box (one Strix Halo machine, AMD gfx1151, 128 GB of unified memory) is the capacity.
The unit sold is total tokens, as other providers charge, priced by class: new input, cached input (lower), output. The NPU is left out; the CPU is in. Prices are
an operator file, as in the usage plan; so are the box's costs. The ledger keeps counts. Five layers, from the hardware up:

- **The box (device truth, not the server's word).** GPU busy percent, sampled every 10 s from the driver's sysfs
  (`gpu_busy_percent` on the AMD device), with memory in use (VRAM and GTT). Power and temperature where the driver shows
  them (a wall meter, if there is one, is the only true power). The CPU's busy share of the whole machine (`/proc/stat`), and per process (the master, each worker, the model servers).
  Unified memory: the GPU and the CPU share one 128 GB RAM, so memory is one number, with its parts (model weights, KV
  cache, the rest). The headroom is 128 GB minus what the loaded models and their caches take. Cold model loads,
  container restarts, throttling, free disk. Not checked: whether the container can see these files, and whether llama.cpp
  was started with `--metrics`. The `/metrics` route and `/slots` give queue, KV cache use and the requests deferred.
- **The service (per model and per service).** Prefill and decode tokens per second at the concurrency actually seen.
  Time to first token and end-to-end time as histograms per hour (p50 and p95 come from the buckets; raw values are not
  kept). Queue wait: the time before the server takes a request. In flight: the peak per hour, a day-by-hour heatmap. Errors by
  class (429, 5xx, timeout, context too long, stopped by the user), and retries. Cache hit rate: cached over prompt tokens,
  the biggest capacity saving, and at the lower cached rate it also sets the revenue per token. Speech: real-time factor and live lag. Jobs: time and failures per kind.
- **The buyers (per account).** The 5 h and 1 w total tokens first, then the other resources (the usage plan): the CPU
  seconds too. The mix: models, services, share of
  GPU seconds in the window. Context efficiency: prompt size, cache rate, cache breaks (the context analytics). Fair share
  under contention: the GPU share an account had in busy hours and the wait it got. Accounts: new, active, requests per
  account per day (the rollups; the account list from `auth.pl`).
- **The economics (operator inputs, not prices).** Cost per GPU hour (depreciation, power, space) from an operator file
  like `prices.json`. Idle cost: unsold GPU hours times that cost, the number that says whether the box pays. Cost per
  million total tokens at the measured throughput and utilization (computed, not stored), set against the providers'
  per-token prices. Break-even utilization: the share of
  hours that must be sold for the cost to be covered at the price file's rates. Headroom: the tokens per second at
  saturation against the busiest hour. Saturation is only measured by a load test, which the stack does not have yet.
- **The promise (what a buyer is told).** Endpoint availability from outside (a synthetic check through nginx, every
  minute), not from the box. Per model: the time-to-first-token and speed targets, and the share of requests that met them.

**Contention is the number a seller needs most.** The GPU serves chat prefill, speech, vision and the jobs at once. The
log of 2026-12-12 shows it: 12 s of audio took 30 s behind a 13,892-token prefill. So the queue wait is attributed to the
service that held the GPU, per hour, so that one service's load can be seen against another's latency.

**Build order** (cheapest with the most value first): the GPU and CPU busy shares from the box, and the first-token and queue times from
the chat's own timing; the per-account GPU seconds (phase 1 of the usage plan); the cache rate and the idle share; then the
economics, which need the box's cost numbers. The buyers see only their own numbers; the box's numbers are the operator's.

## Ideas, not started

- **Sub-agent roles:** a config file with endpoints and models, a `role`
  argument on `agent`, limits per endpoint.
- **Config file** (JSON or YAML) beside the environment variables, per session
  and global.
- **Sessions:** tagging and search, a generated title, export and import
  (history and context).
- **Git:** AI-assisted commit messages, branch suggestions.
- **Questions and plans:** the model asks a clarifying question when unsure,
  and can outline a plan before it acts.
- **Tools:** a side-by-side diff.
- **Live voice (built; the page's mic and `/live` in the CLI).** The words come as the
  speech server's live stream commits them: into the message box on the page (`/voice/live`,
  a WebSocket, `ui.pm`; `live_speech.pm`), and in the footer for `/live FILE.wav`. The page's
  mic is on when one of its recognizers answers (`check_voice`, 2026-12-14), and a recording
  with no live stream goes whole to `AI_ASR_FILE_URL` (FastFlowLM, say), as `/voice` does.
  The design and its checks are in AGENTS.md ("Status", the live mic). Open:
  1. The CLI has no live input: `/voice` records a whole recording (its footer preview re-sends
     batches to the file route, `voice_preview_start`), and `/live FILE.wav` only transcribes a file.
     A live `/voice` would push the recorder's audio to the stream as it comes.
  2. A real microphone through the page is not checked: `tools/ui-check/live-mic.js` runs in
     headless Firefox with its fake device and a stand-in audio graph (`AICLI_SIM_AUDIO=1`),
     because this container's Firefox never starts an AudioContext. The served recognizer's
     live streams (rocm-inference `--nemotron`) are checked only with the fake (`live-streams.pl`).
  3. A live server that is down is said in the chat as an error for each recording, before the
     whole recording goes through `/voice`. It could be said once per session.
  4. Comparing models: after a recording, "try" would send it to each transcription model the
     recognizer lists and show the texts side by side. No chat turn, nothing kept. Not started.
  The speech model setting cannot pick a model on flm: its `/v1/models` lists only chat models,
  and flm answers any requested `model` with the model it serves (checked 2026-12-07:
  `qwen3:0.6b` got whisper's text back), so the choice stays hidden there. Another recognizer
  whose list names its transcription models works with the setting. To try another model on flm,
  flm would have to serve it (`-a` in the flm service, `flm --help`; not tried).
- **Anthropic native tool calls.** Anthropic uses the text protocol for now.
- **Performance:** cache model listings; faster session I/O for long histories.

## Decided against

- **Pods** (a pod per agent or project, a model that picks the image, a base pod for
  the session's tools, pods with bluetooth or host networking). Removed: the `ai.pl`
  container holds the tools, and a remote job runs on its agent (AGENTS.md, "The tools
  run in the `ai.pl` container").
- **A registry run by the stack**, or a LAN nginx for it. The images are on
  `registry.aardbeiplantje.link`; the stack only pulls from it.
- **Passwords through the system `passwd`.** `auth.pl` sets them (its rules, its
  hash) and stores the hash with `chpasswd -e`.
- **A domain or a public address in the repo.** They are settings in `.env`.
- **Tool confirmation or an allow-list.** The container is the sandbox.
- **Sub-agents on FastFlowLM.** The NPU is kept for voice; the `agent` tool is
  not offered with `AI_PROVIDER=flm`.
- **curses or other CPAN UI modules.** The footer is VT100 escapes in
  `tui.pm`. More panes side by side only if they are ever needed.
- **Bedrock and other providers one by one.** Use LiteLLM or OpenRouter as the
  OpenAI compatible endpoint for those.
- **A model tool that deletes a session.** A deletion cannot be undone, and the model reads
  untrusted content (fetched pages, tool output), so an injected instruction could remove a
  conversation. The model gets create, list, switch and rename; delete stays on the page, behind
  "sure?". A deferred delete would still lose the conversation.
- **Browser dialogs in the page** (`confirm`, `prompt`). They did not show in the user's browser, so
  the page asks in its own buttons ("sure?" and "cancel", a name box) instead.
