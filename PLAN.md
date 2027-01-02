# PLAN

Open work and ideas for aicli. What is built is described in README.md (the
user's view) and AGENTS.md (the code, and "Status" for the history), not here.
The rules and decisions the code follows are in AGENTS.md too.

## Next: history and deleting (agreed 2026-12-30)

1. **Pointers to the archive.** The summary of a compaction names what was archived, in numbered parts with a few words each, and
   a read-only tool `chat_history` lets the model search the archive or read one part (`ai::chat_timeline` has the messages).
2. **A complete `/session reset`.** It leaves `meta` (the thinking), `outputs/` and `jobs` behind today.
3. **Delete a chat with its generated files.** A choice at the delete: the chat only (the default), or with its files, listed first,
   without those another chat names, and with the inference server's copies of those jobs. An agent's copy of a session goes too:
   at once when it is connected, else when it connects again.
Not seen live: a compaction of a chat on a real agent coming into this server's archive (`ai::archive_replaced`, unit tests only).
Not seen live: the helper tabs' delete and offline marks with a real agent (`t/232_helper_delete.t` and `/data/node/helpers_delete_page.js`
only). The offline removal uses the account's last answer of the broker (at most 3 x `$AGENT_CHECK` old, at least 60 s); it does not ask again first.
Not seen live: a restart and an update of an agent by `agent.sh` (exit 75 and 76, `t/224` and `t/233` have stand-ins for docker and git), and the
server's automatic update. An agent is away while its image builds.

## To do: security of the login, nginx and the accounts (review of 2027-01-01)

From reading `auth.pl`, the nginx template, the compose file, `broker.pl`, the sandbox and `ui.pm`, with checks on throwaway state. In the
order to do them; only step 4 is built. A step is done with a test that fails without it.

**Step 1: the accounts apart from each other** (before anybody else gets a login)

- [ ] **The broker's socket asks who calls.** A secret only the master holds (sent on each request, or a peer check that a tool's process
      cannot pass); the sandbox does not cover Unix sockets. Session workers and tools go through the master, for their own account only.
      Test: a confined child gets a refusal for every operation.
- [ ] **Tools read only their own project.** A default `AI_SANDBOX_READ` in the stack: the system directories, the project, the temp
      directory. Check before: the workers, git, python, OpenSCAD, the slicer, ssh and the caches still work (`worker::read_account` is ready
      for it). Test: a tool of one account cannot read the other's project, sessions or the state directory.

**Step 2: the login service, small changes**

- [ ] **The limits per IPv6 /64**, in `source_of` and in nginx's `limit_req` zones (a `map` of the address). "Open: the stack", item 1.
- [ ] **The roles at each check**: `/auth/verify` reads them from the account, not from the token (today a change waits for the token's
      renewal, up to half of `AI_AUTH_LIFETIME`).
- [ ] **A `revoked.json` that cannot be read refuses the logins**, as the throttle's and the TOTP file do.
- [ ] **The sign-in starts** (`/auth/google/start`, `/auth/github/start`): nginx's login limit, and a maximum of open states.
- [ ] **The sign-in belongs to the browser that started it**: a short-lived cookie with the state, checked by the callback.
- [ ] **Enrollment tokens expire** (about 15 minutes; the page says until when).
- [ ] **The calls to Google and GitHub do not hold the service**: a child process, so that nginx's checks are answered meanwhile (a call
      may take 15 s). The password check (about 32 ms) can stay.
- [ ] **Google and GitHub accounts by their fixed user ID**: kept at the first sign-in by address, then the ID counts. (Their sign-in without a
      TOTP code is the user's decision: "Open: the stack", item 9.)

**Step 3: networks and containers** (changes the setup: plan the move with the user)

- [ ] **Separate networks**: nginx with auth; nginx with the agent; the agent with the broker, flm, searxng and the proxy. The auth service also
      wants a secret from nginx, and takes the source address from nginx only. "Open: the stack", item 2.
- [ ] **A key for the inference server** (rocm-hip: its nginx or the server), sent by aicli's master; at least for the routes that change
      something (loading, unloading, the GPU share). Until then: the host's firewall keeps its port inside (the user checks this).
- [ ] **The proxy refuses private and local addresses** (squid), with the services the tools need as exceptions.
- [ ] **Fewer rights**: `cap_drop: ALL` and `no-new-privileges` for nginx and the agent, with the few they need added back; see whether the agent
      still needs `SYS_PTRACE`.

**Step 4: nginx and the cookie** (built 2027-01-01: AGENTS.md, "auth.pl"). Left:

- [ ] In February 2027: the old cookie name goes (`$OLD_COOKIE` in `auth.pl`, its part of `t/238`). Until then another name under the same
      domain can still set that one.

**Step 5: Cloudflare in front** (asked for 2027-01-01; not built). One user for now, so this and step 3 come before step 1; step 1 stays
a condition for a second login. The choice: Cloudflare Tunnel (no open port; the address in the DNS is no longer a way in) with
Cloudflare Access (its login before any request reaches nginx), and aicli's own login stays behind it. Cost: the Free plan, and Access is
free up to 50 users. It does not help against a page or file that tricks the agent, nor for the inference server's port (step 3).

By the user, at Cloudflare:

- [ ] The domain's DNS at Cloudflare, a tunnel (its token goes in `.env`, never in the repository), the public name pointed at the tunnel.
- [ ] An Access application for the whole name, with one rule: the user's own address. The sign-in method with two-step login.
- [ ] Access applications with a bypass rule for the paths that have a token of their own and no browser: `/agents/`, `/api/flm/`, `/searxng/`
      (only those in use). Access service tokens instead would need the agents to send two more headers: later, if wanted.

Here:

- [ ] **A `cloudflared` service** in the compose file, off unless the token is set, on a network with nginx only. It also checks the Access
      token itself (its `access` setting: required, team name, audience), except on the bypassed paths, so a mistake in the rules at Cloudflare
      does not open the chat.
- [ ] **`deploy.sh` without the `AAAA` record**: with a tunnel the record is Cloudflare's, and the script would give nginx that address. In tunnel
      mode there is no look-up, no `dmz-aicli` address and no published port. Without the token everything stays as it is.
- [ ] **The certificate**: certbot's HTTP challenge no longer reaches the host. Either a Cloudflare origin certificate, or a listener without TLS
      that only the tunnel's network reaches; then `X-Forwarded-Proto` must still say https (the origin check and the sign-in callbacks use it).
- [ ] **The client's address**: nginx takes it from `CF-Connecting-IP` (`real_ip_header`), trusted from the tunnel's container only
      (`set_real_ip_from`). Without this `limit_req`, `limit_conn` and the login's own throttle count every client as one. Not trusted from
      anywhere else: a client could then choose its address.
- [ ] **The limits at Cloudflare**: a request without an answer's byte for about two minutes is cut off (524), an upload is at most 100 MB. To check:
      the events (a ping every 15 s), the live mic's WebSocket, the agents' polls (20 s), a 64 MB upload, a long `/api/flm/` answer (600 s here).
- [ ] **An Access session that ended while the page is open**: its requests get a redirect to another site, which the page cannot follow. The page
      should say so and offer a reload.
- [ ] Afterwards: the old `AAAA` record gone and the old address closed, checked from outside; the sign-in with Google and GitHub, the QR login
      and a remote agent tried through the tunnel.

Test: the template with the real nginx (the forwarded address counts from the tunnel's network, and is ignored from any other), and `deploy.sh`'s
two modes with a stand-in `docker` and `dig`.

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

- **Tool calls of qwen4: wrong calls and one at a time** (the user, 2027-01-02; to build). A bad native call is answered with "The arguments are a JSON
  object: ..." (`malformed_error`). Qwen4 never sees or writes JSON there: its template has `<function=bash><parameter=code>`, so the advice is for
  another format. Say it without a format ("the argument `code` was missing; call bash again with it"), and repair what is clear: an argument under
  another usual name (`command`, `cmd`, `script` for `code`) when the tool has one required argument. The server's repairs: rocm-hip's PLAN.md, item 9.
  Several calls in one answer: the server, the page and the tools take them (`t/145`), but nothing asks the model for them: no line in
  `ai/coder` or in the prompt's context. To try: one line in the system prompt (calls that do not need each other's results go in one answer),
  measured with the served model before and after. A line there changes the start of the prompt: one full prefill for each open chat.
  Measured 2027-01-02 on the served model (short chats, nothing executed): 0 bad calls in 41 answers. Several calls in one answer when the question had
  independent parts: 16 of 16 without a stream (the line in the prompt made no difference), 6 of 10 streamed with `ai/coder`, the same after 12
  single calls. So the path works, and the line may not be what is missing. The user's chats are about 190k tokens long and mostly work
  step by step: not measured. First count both in real chats: a log line for each answer with the number of calls and the wrong ones.
- **"Waiting for model" in its parts** (asked for 2027-01-01, not built). The one text (`emit(wait => ...)` and `$TUI->set('model', ...)` in
  `ai.pm`, also a helper's `activity`) becomes, on the page and in the terminal:
  1. `loading the model: 40%`: the model is not in memory yet. rocm-inference has it in `GET /v1/models` (`status.value` `loading`, with
     `status.progress` 0 to 1). That covers the read of the files; the steps after it, and the unloading of another model before it, have
     no percentage (after the read the status says `unloaded` until the model is loaded): then the text without one.
  2. `waiting for another job`: the request is held back while an image, audio or 3D job or another chat has the memory. To check
     what the server can tell about it; without that it stays "waiting for model".
  3. `reading the prompt: 35% (80% from the cache)`: the prefill. With `return_progress: true` in the request, rocm-inference's stream has
     `prompt_progress` chunks (`processed`, `total`, `time_ms`). aicli does not ask for them yet.
  Server side, in rocm-hip: a `cached` count in `prompt_progress` (known before the prefill starts), and whether `processed` counts
  the cached tokens: the percentage shown must be of the whole prompt, or of the part left to read, and say which. The cached share is in the
  final usage today (`cached_tokens`), too late for the wait.
  Other providers have none of this: ask only a server that is known to take `return_progress`, and keep "waiting for model" for the rest.
  Tests: a scripted server with a loading model, a prefill with and without a cache, and one that knows nothing of it; the page in
  Firefox (the line changes in place, no jump of the page).
- **The context's percentage on the live line** (asked for 2027-01-01, not built). The line under the message box (`#hwline`: the GPU's graph, load,
  temperature, power) also says how full this chat's context is, all the time: `ctx 64%`. The terminal has it (`$TUI->info(context => ...)`,
  "ctx 64% of 358k", after each request); the page does not.
  - The number: the last request's prompt and answer over `context_limit()`, as the terminal counts it. It moves during a turn too: the prompt
    when the prefill starts, then the answer's tokens as they come (an estimate until the usage arrives). At once after opening or switching a
    chat, a compaction, a revert and a change of model (another limit). No limit known: no percentage.
  - It belongs to the chat, the GPU's figures to the server: it comes with the chat's own events and the state, to that chat's pages only, not in
    the `hw` events. So it is shown also without a health route or GPU figures; today the whole line is hidden then.
  - Fixed width, as the rest of the line; on a phone there is room for `64%` at most, so choose what goes at 360 px. A colour when a
    compaction is near (from `manage_context`'s own threshold). A click on it opens the context panel ("What changed, as notices" and "Context
    views" in "Open: usage, context and billing per account"), `/context`'s text until there is one; the rest of the line opens the health panel.
  - Tests: the number after a turn, a compaction, a revert and a switch; another account's page gets none; 360 and 1280 px in Firefox.
- **A full prefill after each start of a chat's process** (seen 2027-01-01, after a deploy; to fix). In the server's log a chat of 228k tokens was
  read anew twice, 4.5 minutes each: 23:00 (reused 3072, prefilled 224849) and 23:05, in the same turn (reused 4096, prefilled 225279); the
  requests after that reused nearly everything. So the start of the prompt changed twice, in the tools' part. The tool texts of the two
  versions are the same. Likely cause: the `helper` tool's description. `helpers::hello` sends the connected machines in a second message,
  after it asked the broker; `tools::helper_machines` then rewrites the description. The first request can go out before that (without the
  machines), the second has them, and every tool and message after that text is read again. Not proven: by count the text sits near token
  5800 to 6100, the reuse points fit a change somewhat earlier.
  First the check: the tools of two requests in a row, compared (the next item). Then the fix: the list of machines out of the tool texts
  (the `helpers` tool gives it, or a line at the end of the conversation), or the first request waits for it, and the text then stays as
  it is for the life of the session, over restarts too. An agent that connects or leaves must not change it. Test: the encoded tools are the
  same before and after the machines message, and after a restart of the worker.
- **Say why a prompt was read anew** (asked for 2027-01-01, to investigate; the server's side is in rocm-hip's PLAN.md). aicli knows what it
  sent: a short hash of the system prompt, of each tool and of each message, kept from the last request of the session (in its directory, so it
  holds over a restart). A request whose start differs logs the first difference by name ("tool helper changed", "tool ask_medical is new",
  "message 3 of 412 changed", "compaction", "another model"), with no text of the chat. How the page shows it: "What changed, as notices" in "Open: usage, context and billing per account".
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

### Plan: helpers (the chat stays here, the agents work for it)

Status: stages 1 to 4 are built (2026-12-29 and 2026-12-30, see "Built" under each stage). It replaced a first plan the same day, in which
the chat itself moved from machine to machine (see "Not chosen" below).

**The idea.** The user talks to one chat, and it always runs on this server. When a part of the work belongs on another
machine (building a git repository on the ROCm box, a device on the Pi), the chat gives it to a *helper*: a chat of its own on
that agent, with its own history, files and checkout. A project can have five things going on, and one of them is the helper
"builds" on an agent. The user enrolls an agent once and manages nothing after that: the chat picks the machine, starts the
helper, goes on with other work, and says what came back.

**How it looks.** The user: "check that the firmware still builds". The chat finds the helper `builds` (it knows the checkout from
yesterday), gives it the task, and says so in a line. The helper pulls, builds, repairs what it may, and reports. The report
wakes the chat, which tells the user the result. Later: "why did it fail yesterday?" The chat looks it up in the helper's history.

**Who remembers what.** Sharing everything would fill the main chat with build logs, and sharing nothing would make it ask again. So:

- *A helper keeps its history* between tasks, days and restarts: on the agent, with a copy on this server (built: the
  session's mirror). It is why a helper is better than today's sub-agent, which forgets everything after one task.
- *The main chat gets the report*: what was done, the result, the commit, the files made, what is open. Not the log.
- *The main chat can look further*: it reads or searches a helper's history when the report is not enough.
- *The helper gets a brief*: the task, and what it needs from the conversation, written by the main chat. It can ask back: a
  report may be a question, and the main chat answers it, or asks the user.
- *The project knows its helpers*: name, machine, what it is for, the last task and result. A new session of the same
  project finds them, so the knowledge is the project's and not one conversation's.

**What is there to build on.**

- The chat on an agent (`remote_chat.pm`): a session with its own history, bash, files and git, its model requests through the
  tunnel, its copy here (`remote_bind.pm`). A helper is such a session, opened by the chat instead of by the page.
- The jobs (`package jobs`): a slow tool answers at once with a job, the chat goes on, the page shows the progress, and the result
  wakes an idle chat (`$jobs::WAKE`). A helper's task is such a job.
- `remote_list` knows the account's agents and which are connected.

**The tools the model gets.** Few, and simple enough for a small model:

- `helper {name, task, machine?, files?}`: gives a task to a helper of the project; one that does not exist is made. No machine named:
  the one it had, else the only one connected, else the call is answered with the list to choose from.
- `helpers {name?, search?}`: the helpers and the machines (connected or not, their programs, GPU, tags, the state of the checkout);
  with a name its last reports, or the lines of its history that match.

**Stage 1. A helper does a task and reports.** The two tools, in the web interface.

- The worker asks the master for the helper's session (a new event); the master checks the account and opens it. Its end of turn is the
  report, which goes back to the worker as the job's result. A stop of the job stops the helper's turn.
- One task at a time per helper; a second one waits in its queue. Several helpers work at the same time.
- A helper starts no helper (as a sub-agent starts no sub-agent), and a task has a limit of tool turns and time.
- The agent goes away in the middle: the job ends with "interrupted" and what was done so far; the next task goes on in the same
  history. A deploy of this server does the same for now (a job ends with its process).
- The account's settings (time zone, units, the chosen models) and the thinking level go to the agent at the open: missing today.
- Done when: "clone this repository on the agent and build it" works from the main chat with nothing chosen in a menu, a second task
  the next day uses the same checkout, and the main chat did other work meanwhile.

*Built (helpers.pm; AGENTS.md "Helpers"):* the tools `helper` (a job) and `helpers` (the list, a name, a search); the master picks
the place, keeps each helper's file and its last 20 tasks, queues (one running, ten waiting), starts the turn, ends the task
with the helper's last answer after its task's message (or its last failure), fails the tasks of a worker that goes away, and
stops a task at AI_HELPER_TIMEOUT. The account's settings and the thinking level go to an agent at its open. t/222 (108 checks)
covers the master and the worker side with stand-ins; t/223 (80 checks) runs the steps end to end with two agents, a broker and the web
interface. Fixed after the first build: a restart shows a cut-off task as interrupted, a cancel before the turn is aborted at the turn's
start, a failure keeps its reason, a report is bounded (24 KB to the chat, 64 KB in the file), the tools decode their arguments
(a task with non-ASCII text came out double-encoded), the file of a helper on this server goes to the chat's session, and the page
labels a helper "helper NAME (place)" with the UUID shortened.

*Not built or not verified yet (stage 1):* the page was checked by reading only (no browser here): the select label and the file
event are in the page code and in t/223 through the event stream, not seen on screen. The page's stop of a helper's task, the
tool-turns limit of a task (the time limit is built), and the first message of a remote worker is the hello after its mirror.

*The served model's choice of the tool* (qwen4-35b-a3b, the first call for 21 requests, 2026-12-29): 11 right with the first
texts, 17 to 18 with the present ones. Still wrong: "which GPU does the agent have?" (it runs nvidia-smi here) and "have the agent
build ... in the background" (it looks at the files here): it takes "the agent" for itself. The names of the connected machines in
the tool's text (stage 2) may repair that.
With the machines named (stage 2, 2026-12-29) the GPU question goes to the agent. Three build requests ("the other machine", "the remote
agent", "the agent ... in the background"), followed for five steps: the helper is reached in 7 of 9 (4 of 9 before the text said that
what the user names is there); the others look at the files here first and stop. A picture made here for a chat on an agent shows on the page, but the file stays here until stage 3.

**Stage 2. It picks the machine by itself.** *Built (2026-12-29):* at its start an agent tells what it has (`about`: OS, processor,
cores, memory, GPU, programs found on PATH, serial devices, the version of ai.pl; no host or user name, no path). `helpers` shows it,
a GPU word or a program names the one connected machine that has it, and the helper tool's text lists the connected machines once
at a worker's start. Agents already have short names (the name given at enrollment, such as `strix`), one enrollment per machine and
bound projects; a name a model can repeat is what they are. Still open: a nicer short name chosen by the user.

**Stage 3. Files, without being asked.** *Built (2026-12-29, `helper_files.pm`):* the helper tool takes `files` (paths of the
project, comma separated): they go to the helper's `uploads/` before its turn, and a file that cannot be sent fails the call with
its reason. A report ends with a `Files: path, path` line (or a list under `Files:`), and the files a helper's tools made while the
task ran are added: they are copied into the chat's `uploads/` before the report is given, and the report ends with "Files here: ...".
On the same place (both on this server) nothing is copied. The copy is the master's: piece by piece (256 KB, one in flight), with
a checksum, 64 MB a file, 10 files and 200 MB a task each way, 60 s without a piece ends it; the destination keeps the file under the
next free name with link(), and its temporary file goes when the transfer fails or is abandoned. Still open: a file of a helper on
this server for a chat on an agent is copied into the agent's project only when the chat's place is that agent (the tests cover
strix and pi); the page does not show the transfers' progress except as the task's progress lines; a file over 64 MB is not
sent. Source code goes by git. Pictures, sound, speech and 3D stay tools of the main chat, which runs here: "generate me a picture"
works as it always did, and the result can go to a helper as a file.

**Stage 4. The page.** The helpers stand under the project's session, with their machine and what they do now. A click opens the
helper's own conversation, live, and the user can write in it. The main chat is told what was said there.

*Built (2026-12-30, `helpers.pm`, `ui.pm`, `ai/ui/index.html`; AGENTS.md "Helpers"):* a row of tabs above the log (the chat, then a tab per
helper: its mark, name, place, seconds, a `!` for a failed last task, its doing line), from the event `helpers`; a click opens the helper
(POST `/session`); the stop of a running, waiting or talking helper with yes/no (POST `/helper/stop`: the task ends with "stopped by the
user on the page" for the chat); the words the user writes to a helper go into its report (before the first of them) and, when no task
runs, into the chat's next message as a block "[talked with helper NAME (PLACE) meanwhile]" (once, the right chat only, 4 KB; the history
shows it as "told: ..."); the box says whom it writes to, and keeps its draft per session; the menu leaves helpers out except the open one.
Checks: t/227 (72 checks, the master's side with stand-ins), t/223 (120 checks; its last section is the page's: 26 checks), and a jsdom run of the page
(`/data/node/helpers_page.js`, 48 checks, kept outside the repository).

*Still open (stage 4):* the row was seen in Firefox (Playwright, 360 and 1280 px, light and dark) with stand-in events, not on a
phone. The note is checked in the chat's file (the text the
worker takes), not in the request the model gets. A message to a helper on an agent that is not connected ends with the agent's reason
on the page (`_remote_connect` says so); no test drives that case.

**What happens to "runs on".** It stays as it is, for a chat directly on an agent. Nobody needs it for the above.

**Security.** Any connected agent of the account can be used: the user enrolled it for that. The main chat sees only the report and what
it looks up, marked as coming from that machine, so a harmful file there has less reach than with a chat that moves. An agent never gets
a key, cannot reach another agent, and cannot make the main chat do anything but read. Each task is in the audit log. A destructive
step (a force push, a deletion outside the checkout) is told to the helper as "report it, do not do it".

**Tests.** t/216's setup with a second agent: a task and its report; the same helper a second time (its history has the first task); two
helpers at once; a question back; the agent gone in the middle, then again; a stop; another account's agent refused; a new session finds the
helper. By hand, the part that decides whether it "just does": how often qwen4-35b-a3b uses a helper when it should, and does not when
it should not, on about 20 requests, before stage 2 is started.

**Not chosen: the chat moves (`switch_place`).** One conversation that goes on at another machine, in the middle of an answer. It has no
parallel work, puts all build logs in the main history, reads the whole prompt again at each switch (qwen4-35b-a3b: 5.8 s for 6,049 tokens,
measured 2026-12-29; the server's prompt and tools are 16,600), needs the picture and sound services at each agent, and the user has to
know where the chat is.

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
- **Scripts of the agent images.** `pods/entrypoint.sh`, `pods/run.sh`,
  `pods/usb-meter-nodes.sh` and `pods/hidraw-nodes.sh` serve the agent images, which are
  built outside this project; where they go is open.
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
  `docker buildx bake`, each a stage on the base (Ubuntu 24.04 with the general dev tools,
  as the claude-agent images of the same name): bash (the base image under its own name),
  dev (Go, rtl-sdr, Node.js, Playwright with Firefox, Rust, qemu-system-arm on amd64),
  espidf (ESP-IDF with the esp32/esp32s3 toolchains, amd64 only), arduino (arduino-cli,
  usb_logger, nrfutil with ble-sniffer), android (JDK 21, the SDK, Gradle), rocm (a Python
  venv with torch and the ROCm wheels). The `docker-bake.hcl` default group is the fast
  `bash` one; `local` builds every image of the platform (arm64 leaves out the amd64-only
  ones).
- **Run on a GPU: verified (2027-01-02, on the agent box "kers-orig-rocm-hip", an AMD
  Strix Halo-class APU).** An agent started from the `rocm` image reports, from its own
  tools: `torch 2.9.1+rocm7.13.0a20260513`, `cuda.is_available()` True, one device; the
  driver's ROCk is 6.19.4, the GPU is 0x1586 (gfx1151), and `rocm-smi` answers. `/dev/kfd`
  and `/dev/dri/renderD128` (root:992) open read-write for the agent. Not verified on
  another ROCm version or on a discrete card.
- **Serial ports: verified (2027-01-02, same box).** An agent started with `--serial`
  reaches `/dev/ttyUSB0` and `/dev/ttyACM0` (root:dialout, group 20) from its own tools:
  read-write open, `stty ... 115200 raw -echo` and a write all succeed. What comes back
  from the board is the board's own answer, not this project's.
- **Found and fixed on the way (2027-01-02): the tools of an agent are not confined by
  ai.pl's landlock sandbox.** With the policy on, every tool child was bound to the
  workspace, so `/dev/kfd`, the serial ports and the home directory were refused (EACCES)
  while the GPU was there. `pods/run.sh` now passes `AI_SANDBOX=none` to an agent's
  container; a value from the environment still wins, and `AI_SANDBOX_WRITE` still applies
  when the policy is on. `t/224` checks both.
- **Open on the device images:** the `dev`, `espidf`, `arduino`, `android`, `usb-meter`,
  `rtl-sdr` and `nrf` stages have not been built or started here, and neither have the
  EV3 brick, the camera, the SDR or the nRF sniffer. `AICLI_REF` in `pods/docker-bake.hcl`
  is the aicli commit the images pin; bump it with the images.
- **Run options.** `pods/run.sh` shares the claude-agent wrappers' options (`--dev`,
  `--espidf`, `--web`, `--ev3`, `--camera`, `--port`, `--restart`, `--force`, the proxy
  environment, `SSH_KNOWN_HOSTS`, `DOCKER_PLATFORM`) besides its device flags (`--usb`,
  `--rtlsdr`, `--nrf-sniffer`, `--bluetooth`, `--serial`). `aicli.sh` has no device flags.
  The groups reach the container by number (`--group-add`), so a missing `/etc/group`
  entry is never a problem; `agent.sh` is the wrapper for `pods/run.sh` and adds the
  enrollment, restart and update loop.
- **The thin image.** The `dev` stage of the main Dockerfile keeps only what every session
  needs: python3, make, cmake, pkg-config, the C/C++ toolchain, ImageMagick, ffmpeg, PDL,
  Audio::Wav, lame, qrencode and the pipewire recorder for voice. lua, strace and the
  device programs stay out; a device image is its own remote agent, with its tags
  (`arduino`, `rocm`, `android`, `usb-meter`, `rtl-sdr`, `nrf`).
- **Images.** The base's Rust, nodejs, go and rtl-sdr were removed; the `dev` device image
  adds them again (they are for an agent that builds Rust and Node projects, not for the
  main image). The android stage's JDK 21 is not checked against the Android Gradle
  Plugin it would build with.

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

**What changed, as notices** (asked for 2027-01-01, after a deploy was followed by two reads of a 228k chat from the start, 4.5 minutes each). The
context panel shows how the context is built, and next to it a list of notices, the newest first: the time, the part that changed, what it cost
(tokens read anew, seconds) and the cause. So the one prefix hash is not enough: a hash for the system prompt, for each tool and for each
message, and aicli's version, kept in the session's directory (a restart of the worker is just when it is needed). The causes: aicli was updated
(from which version to which), a tool came, went or has another text, the machines in the helper tool's text, the model or the thinking level,
a compaction, a revert, the project's AGENTS.md, or nothing of these (the server had dropped its cache; rocm-hip's PLAN.md, "the reason of a
long prefill"). A notice is a sentence: "aicli was updated: the text of 2 tools changed, so the whole chat was read again (4.5 minutes)". In the
chat itself one line at most, for a long read only. On the panel's bar: how far the cache reached in the last request. Can be built before the
ledger (phases 1 and 4, these parts only). Open: where its button goes on a phone, how many notices a session keeps. Tests: each cause gives
its notice, and a request that changed nothing gives none.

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
