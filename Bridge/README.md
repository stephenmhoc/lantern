# lantern-bridge

Connects Lantern on an iPhone, iPad or another Mac to the model on the serving Mac. The bridge
starts Splash (`splash serve`, on 127.0.0.1 only) with the model picked from its catalog, keeps it
running, switches it when a device picks another, and stops it with itself. It serves it to paired
devices as the OpenAI API on port 11443: TLS 1.3 with its own self-signed certificate, which
devices pin by SHA-256, and a token per device. It also downloads models, installs or updates
Splash with Homebrew, and joins the Mac's tailnet as a Tailscale node of its own.

```sh
go build -o lantern-bridge .
lantern-bridge serve               # Splash starts with it
lantern-bridge pair                # QR code in the terminal
lantern-bridge pair --code         # a code to type on the device instead
lantern-bridge status              # Splash, the drafter, the tailnet, devices
lantern-bridge models              # the catalog
lantern-bridge serve-model <id>    # switch Splash to a model (`none` stops serving)
lantern-bridge tailscale login     # sign in to Tailscale: prints the URL to open
lantern-bridge tailscale logout
lantern-bridge library             # the library: its folder, state and sources
lantern-bridge library folder <path>   # use a folder of ZIM files ("" forgets it)
lantern-bridge library search <query>  # search it, as a device does
lantern-bridge library read <id> [section]
lantern-bridge library restart
../scripts/bridge-e2e.sh [--fake | --spawn]  # end to end (see the script's header)
```

Its folder is `~/Library/Application Support/Lantern/Bridge` (`LANTERN_BRIDGE_DIR`): `cert.pem`,
`key.pem`, `devices.json` (token hashes), `settings.json` (`name`, `port`, `splashPort`, `model`),
`tailnet/` (the Tailscale node's state, 0700), `admin.sock`, `splash.log`, `splash.pid`,
`download.log`, `install.log`, `tailnet.log`, `library.log` (the library helper's stderr).

`serve` takes its port before anything else. Another `lantern-bridge` on it (Lantern for Mac 1.x
ran one as the app's child, which outlives the app; an update leaves the old binary running) is
stopped with SIGTERM and the port tried again for 8 s; anything else on it is an error naming it.
1.x's folder is the same and its `cert.pem`, `key.pem` and `devices.json` read as they are, so
devices paired with it carry on (its `settings.json` keys are ignored, and its `tailscale.json`
is no longer read).

For development: `LANTERN_BRIDGE_PORT` and `LANTERN_SPLASH_PORT` set the ports,
`LANTERN_BRIDGE_UPSTREAM=http://127.0.0.1:8000` uses a Splash already running instead of starting
one (adopted: its one model, no switching or downloads), `LANTERN_BRIDGE_BONJOUR=off` doesn't
advertise, `LANTERN_SPLASH_BIN` and `LANTERN_BREW_BIN` stand in for `splash` and `brew`,
`LANTERN_MEMORY_GB` for the Mac's memory, `LANTERN_TAILNET_HOST` for the Mac's MagicDNS name,
`LANTERN_ZIM_BIN` for `lantern-zim`, `LANTERN_LIBRARY_FOLDER` for the library's folder (for a run)
and `LANTERN_LIBRARY_SILENCE` (`4s`) for how long a helper may say nothing before it's killed.

## Splash

`splash` (`brew install incoai/tap/splash`, 1.7.3 or later) is looked for on the PATH, then in
`/opt/homebrew/bin` and `/usr/local/bin`. Its installer is beside it: the binary's real folder
`/../libexec` (`install/models.py`, `install/families.py`, `install/suggested-models.tsv`, and the
Python in `python/bin/python3`).

### The catalog

The models a Mac can serve are in `catalog.go`, one at a time. A model may come in variants for
less memory (the memory is Splash's `suggested-models.tsv`'s, the smallest Mac each is meant for):
a Mac is offered, per model, the first variant its memory fits, and nothing of a model none fits.

| | id | drafter | needs |
|---|---|---|---|
| Inkling 2 Mini | `unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M` | `incoai/Inkling-2-Mini-DFlash2` | Splash 1.7.3, 36 GB |
| Inkling 2 Mini · compact | `unsloth/Inkling-2-Mini-GGUF:UD-IQ3_XXS` | the same | Splash 1.7.3, 24 GB |
| Inkling 2 Mini · compact | `unsloth/Inkling-2-Mini-GGUF:UD-Q2_K_XL` | the same | Splash 1.7.3, 16 GB |
| Qwen 4 35B-A3B | `unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M` | `RadixArk/Qwen4-35B-A3B-Dflash2` | Splash 1.7.6, 24 GB |

Each variant is a model id of its own (its own download and installation, and what Splash lists
and requests name); they share `name` and carry `variant` ("compact") beside it. The 16 GB one
isn't in Splash's list: under a 16 GB Mac's 12 GiB budget it loads with vision, its routed
experts streaming, at a 66K-token context (about 10.8 GB to download). An id of another variant
than the Mac's, asked to `select` or `download` (a device that saw it elsewhere), means the Mac's
variant; at start the current model moves to the Mac's variant too. A variant too big for the
Mac is listed only while it's downloaded (or current): `unsupported`, "Needs a Mac with 36 GB of
memory (this one has 16 GB).", which no update fixes.

The current model is `settings.json`'s `model`: absent means the first (a Mac that served before
carries on), `""` none. A model is **supported** when the Mac has the memory, Splash is at least
its version, and Splash's installer names its family (`families.py` or `suggested-models.tsv`);
a start or download that fails with "no DFlash2 draft is known" marks it unsupported for that
Splash version. It's **installed** when the folder `models.py --model <id> --draft-model <d> link`
prints holds `model.json`. Without the installer (a Splash laid out differently), every model
counts as installed and Splash downloads what it needs as it starts, as before.

Splash serves only what's installed, and never downloads by serving:

```
splash serve --model <id> --draft-model <drafter> --offline
             --host 127.0.0.1 --port 11480 --idle-release off --no-webui
```

(`splashArgs`). A current model that isn't installed leaves Splash idle. Until the model is
ready, chats get 503 "Qwen 4 35B-A3B is starting." The bridge waits for `/ready`, and restarts
Splash when it exits: after 2 s, doubling to 5 minutes; when Splash gives up (exit 69) straight to
5 minutes, with its `error:` line as the status message. Splash refuses to start while another
Splash serves the same port, so the bridge has its own (11480).

**One Splash, ever, and never two models in memory** (`procs.go`). `splash serve` is a Python
launcher that holds the port and starts the native engine as its child (`libexec/engine/splash
serve-native <model>`, no `--port`), which holds the model's memory. The bridge starts it in a
process group of its own, with `SPLASH_APP_PID` set to the bridge's pid (Splash stops itself if
the bridge dies), and stops it as a tree: SIGINT to the group once, up to 20 s (longer than the
15 s Splash gives its engine), then SIGKILL, and it's stopped only when the launcher, the engine
and every other descendant have exited. Only the run loop starts Splash, one start at a time:
picking another model, Stop Serving and an install each stop the Splash serving and the loop
starts the next only after that. While it stops, the current model is `loading` with
`phase: "unloading"` ("Unloading Inkling 2 Mini…"), then `"loading"` ("Loading Qwen 4
35B-A3B…"). Before any start, and when the bridge starts, any Splash on its port it isn't running
is stopped the same way: the one in `splash.pid` (JSON: the bridge, port, model, process group
and the tree's pids, rewritten every few seconds; a bridge removes it only while it's its own),
its engine even if its launcher has gone (by pid or process group), any `splash … --port
<ours>`, and a Splash holding the port. A Splash on another port (the user's own on :8000) is
never touched. On SIGTERM (launchd) the bridge stops Splash before it exits; the agent's
`ExitTimeOut` is 60 s for that.

**Downloads** are explicit, one at a time in the order asked, beside the serving Splash:
`models.py --model <id> --draft-model <d> prepare --json-progress`, whose `download` events
(`repo`, `done`, `total`) are summed into the model's progress; `prepared` ends it, `error` keeps
its message on the model. Cancelling sends SIGINT; what was fetched stays in the Hub's cache.
A finished download never switches the Mac, but a current model that wasn't installed starts.
The installer fetches files and asks the engine only for light checks (`model-check`,
`vision-check`, `families`: Splash 1.7.3 and 1.7.7 load no model). Should one ever start the
engine for anything else, the bridge freezes the download (SIGSTOP), stops the Splash serving,
lets it go on (SIGCONT), and serves again when it's done: the downloading model shows
`phase: "preparing"` ("Preparing Qwen 4 35B-A3B… (Inkling 2 Mini is paused)"), the current one
`phase: "paused"`.

**Installing Splash**: `brew update`, then `brew install incoai/tap/splash` (missing) or `brew
upgrade incoai/tap/splash` (installed: the newest, for models an older Splash can't serve), from
`/opt/homebrew/bin/brew` or `/usr/local/bin/brew`, with `NONINTERACTIVE=1`. The Splash serving
stops for it (all of it has exited before Homebrew runs) and starts again after. Its output goes to `install.log`; its last line is
`splash.message` while it works, and a failure stays in `splash.install_error` until an install
works.

**One click for a model this Splash can't serve** (or any model, with no Splash yet): a download
asked for with `"update_splash": true` starts installing or updating Splash (or joins the install
already running) and waits for it, as `downloading` with the message "Updating Splash…" ("Installing
Splash…") and no progress. When the install is done the bridge downloads it itself, so it carries on
with the app closed: if the new Splash can serve it, it downloads as any other; if not, it fails
saying so ("Splash 1.7.5 is the newest Homebrew has, and it can't serve Qwen 4 35B-A3B yet."), as
does a failed install (its `install_error`). Cancelling it while Splash updates takes it off; the
install goes on. A Mac without the memory a model needs is never offered this: no Splash fixes that.

### The catalog object

`GET /lantern/v1/models` (and the admin `GET /models`, and `catalog` in the admin status):

```json
{"name": "Mac Studio", "bridge": "0.3.3", "can_switch": true,
 "current": "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M",
 "tailnet_address": "lantern-mac-studio.tail1234.ts.net:11443",
 "splash": {"state": "ready", "message": "", "version": "1.7.3", "homebrew": true},
 "models": [
  {"id": "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M", "name": "Inkling 2 Mini",
   "state": "serving", "installed": true, "current": true, "message": "",
   "download_bytes": 18000000000,
   "vision": true, "tools": true, "thinking": true, "context_length": 1010000},
  {"id": "unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M", "name": "Qwen 4 35B-A3B",
   "state": "unsupported", "installed": false, "current": false,
   "message": "Needs Splash 1.7.6 or later: update Splash.",
   "download_bytes": 37000000000, "min_memory_gb": 24, "update_splash": true}]}
```

- `splash.state`: `missing | outdated | installing | idle | starting | ready | failed` (`idle`:
  installed, nothing to serve). `message`: why, or the installer's last line. `install_error`
  (omitted when none): how the last Install or Update Splash failed, until one works.
  `homebrew`: whether Install Splash can work (else: get Homebrew from brew.sh).
- `models[].state`: `serving | loading | installed | not_installed | downloading | unsupported |
  failed`. `progress` (0–1), `bytes_done` and `bytes_total` only while downloading (a queued
  download is `downloading` without them); capability fields only while serving.
  `variant` (0.3.3 on; omitted for the model's own): a smaller variant of it, shown beside the
  name ("compact"). `download_bytes` is Splash's own figure when it lists the model, else the catalog's;
  `min_memory_gb` is the memory the model needs, when it names one (a Mac with less shows it
  `unsupported`: "Needs a Mac with 24 GB of memory (this one has 16 GB)."). `update_splash`
  (0.3.1 on; omitted when false): Splash is missing or too old for the model and Homebrew is
  here, so a download with `update_splash` installs or updates Splash first (above); a model
  waiting for that is `downloading` with its message. `phase` (0.3.2 on; omitted otherwise):
  `unloading` or `loading` on a `loading` model (the last Splash still exiting, then this one
  starting), `preparing` on a download that paused serving, `paused` on the current model then,
  `unloading` on the model whose Splash is stopping; `message` says it for people.
- `current` is the picked model, even while it isn't installed (Splash idle), and `""` after
  Stop Serving. `can_switch` is false for an adopted Splash, whose catalog is just the model it
  lists. `tailnet_address` is omitted when the Mac is on no tailnet.

## Device API (HTTPS, port 11443, and the same on the tailnet)

Everything but pairing needs `Authorization: Bearer <token>`. Errors are `{"error": {"message",
"code"}}`, `code` only where the app acts on it.

| | |
|---|---|
| `POST /lantern/v1/pair` | `{code, device}`: the QR code's one-time code → pair response |
| `POST /lantern/v1/pair-code` | `{nonce, proof, device}`: a typed code, proved → pair response |
| `GET /lantern/v1/info` | `{name, version, backends: [{id: "splash", name: "Splash"}], splash: {state, message, version}}` |
| `GET /lantern/v1/models` | the catalog; never 503 |
| `POST /lantern/v1/models/select` | `{id}` → 202 + catalog: Splash switches to it, for every device. 400 no id; 404 unknown; 409 `code` `not_installed`, `unsupported` or `cannot_switch` (adopted) |
| `POST /lantern/v1/models/download` | `{id, update_splash?}` → 202 + catalog; again while it runs changes nothing. With `update_splash: true` a model Splash is missing or too old for installs or updates Splash first, then downloads (above). 404 unknown; 409 `unsupported` (also for memory, whatever `update_splash`), `cannot_switch`, `no_homebrew`; 503 `splash_missing` |
| `POST /lantern/v1/models/cancel-download` | `{id}` → 200 + catalog |
| `GET /lantern/v1/library` | the library object (below; also the catalog's `library`) |
| `POST /lantern/v1/library/search` | `{query, limit?: 5 (1–20), excerpt?: 500 (50–2000), question?, length? (300–20000)}` → `{"results": [{"id", "title", "source", "excerpt"}], "searched": 12, "passages"?: true}`. With `length`, up to three articles whose excerpts are the passages that answer `question`, that many characters together (`passages` true; a bridge from before it gives plain results). A stopped helper is started first. 400 `bad_request` (no query); 503 `library_unavailable`; 504 `library_slow` (6 s) |
| `POST /lantern/v1/library/read` | `{id, section?, length?: 8000 (200–50000)}` → `{"id", "title", "source", "text", "sections": [], "total"?}` (`total` only when cut). 404 `not_found` (unknown source, article, or not text; a missing section's carries `error.sections`); 503; 504 `library_slow` (10 s); 502 `library_error` |
| `GET /v1/models` | Splash's model (below); 503 with a message while Splash isn't ready ("Inkling 2 Mini is starting.") |
| `POST /v1/chat/completions` | passed to Splash, streamed back event by event; 503 while it isn't ready. No `model`: the current one. Another model's id: 409 `{"error": {"message": "Mac Studio is serving Qwen 4 35B-A3B now.", "code": "model_changed", "model": "<current id>"}}` |

`/v1/models` lists each model as

```json
{"id": "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M", "object": "model", "owned_by": "splash",
 "lantern": {"backend": "splash", "backend_name": "Splash", "name": "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M",
             "vision": true, "tools": true, "thinking": true, "context_length": 1010000,
             "reasoning_efforts": ["minimal", "low", "medium", "high", "xhigh"],
             "default_reasoning_effort": "high"}}
```

Chat completions go to Splash as sent, except that for Inkling `"reasoning_effort": "none"`
becomes `minimal`: Splash takes `none`, but Inkling thinks anyway, and longer than at `minimal`. Splash
streams `delta.reasoning_content`, standard `delta.tool_calls`, `timings` (with `draft_n` and
`draft_n_accepted`) on the last choice chunk and `usage` plus `metrics` on the one after.
Images go as `image_url` data URLs.

### The pair response

Both ways of pairing answer 200 with

```json
{"device_id": "…", "token": "…", "name": "Mac Studio",
 "proof": "…hex…",                          // typed code only
 "addresses": ["mac-studio.local:11443", "lantern-mac-studio.tail1234.ts.net:11443", "192.168.1.20:11443"],
 "tailnet": {"status": "ok",                // or "not_configured", with "message"
             "host": "lantern-mac-studio.tail1234.ts.net", "ips": ["100.64.0.1"],
             "address": "lantern-mac-studio.tail1234.ts.net:11443"}}
```

The tailnet part is the bridge's own node when it's signed in, else the Mac's Tailscale app's
(if it's running). There's no key: a device signs in to the same tailnet itself, then reaches the
bridge at `tailnet.address` with the same pin and token. A QR code's wrong or used code is 403.

### Pairing with a typed code

The Mac shows a code like `K7QM-3XPA`: 8 characters from `ABCDEFGHJKMNPQRSTVWXYZ23456789`, good
for one device, 10 minutes and 5 wrong tries. The code can't carry the certificate's fingerprint
or the address, so the device finds the Mac by Bonjour and proves the code without sending it:

1. Browse `_lantern._tcp` on the local network. Each bridge's TXT record has `v=1` and
   `fp=<hex SHA-256 of its certificate's DER>`. Resolve the service to host and port.
2. Normalize what the user typed: upper case, keep only `A–Z` and `0–9` (`k7qm-3xpa` → `K7QM3XPA`).
3. `key = PBKDF2-HMAC-SHA256(password: normalized code (UTF-8), salt: "lantern-pair-code-v1:" + fp
   (lower-case hex), iterations: 100000, length: 32 bytes)` (`CCKeyDerivationPBKDF` on iOS).
4. `nonce` = 32 random bytes as 64 lower-case hex characters.
   `proof = hex(HMAC-SHA256(key, "lantern device " + nonce))`, lower case.
5. Over TLS that trusts only a certificate whose SHA-256 is `fp` (as the QR flow pins),
   `POST https://<host>:<port>/lantern/v1/pair-code` with
   `{"nonce": "<nonce>", "proof": "<proof>", "device": "<device name>"}`.
6. On 200, check `response.proof == hex(HMAC-SHA256(key, "lantern bridge " + nonce + " " + token))`
   (constant-time). Only if it matches keep `fp` as the pin and `token` as the device's token;
   otherwise throw the token away: that wasn't the Mac showing the code.
   - 403: wrong code (or none showing, or another certificate): with several bridges found, try
     the next; else ask the user to check the code.
   - 429: too many wrong tries; the code is gone and the Mac must show a new one.

Why it holds: the key depends on the code and on the fingerprint the device pinned. A spoofed
Bonjour advert with another certificate gets a proof for its own fingerprint, which the real Mac
refuses and which can't be turned into the code in 10 minutes (100 000 PBKDF2 rounds per guess,
30⁸ codes); and only something that knows the code can produce the bridge's proof.

## The tailnet

The bridge is a Tailscale node of its own (`tailscale.com/tsnet`, pure Go), named
`lantern-<this Mac>` (`lantern-mac-studio`), its state in `tailnet/`. It starts at launch when
it has signed in before, else on `POST /tailnet/login`, which answers with the URL to sign in at
(the Mac app opens it: "Sign in with Tailscale"). Once connected, it serves the device API on the
same port of its tailnet address, with the same certificate and tokens. Logging out signs the node
out and deletes `tailnet/`. Its own logs go to `tailnet.log` (and, as every Tailscale client's, to
Tailscale's log service).

While connected, a CONNECT proxy on `127.0.0.1:<port>` dials anything on the tailnet for whoever
sends `Proxy-Authorization: Basic base64("lantern:<token>")`: the Mac app's way to reach another
Mac's bridge over the tailnet. The port and token are new each start, and only in the admin status.

## The library

A folder of ZIM files (Kiwix's Wikipedia, Stack Overflow…) that the Mac's models, and devices'
chats answered by them, search. The bridge runs `lantern-zim` (`Packages/ZimKit`, beside the
bridge in `Contents/MacOS`) as a child: newline-delimited JSON-RPC 2.0 over stdio (`mcp.go`),
its protocol in `Packages/ZimKit/README.md`. The helper reads (libzim), ranks, keeps one
edition per `Name` and turns articles into text; it writes nothing anywhere. The bridge keeps the
folder (`settings.json`'s `libraryFolder`).

**The helper runs on demand**, so no ZIM stays open and the drive can be ejected: it's started
for a search or a read (which wait for it: about 40 ms plus `open`), for the first look at a
folder (the bridge started, a folder chosen, Restart) and when the folder is seen to have
changed, and stopped after 3 idle minutes (no search, read or open). While it's stopped the
library object doesn't change (`ready` with the last sources), and the bridge only looks at the
folder itself, a stat and a listing of its top-level `*.zim` (name, size, mtime, device, inode;
no ZIM opened), at most once a minute and only when someone asks for the library object (the
admin `/status` or `/library`, a device's catalog or `/library`): nothing runs on a timer while
nobody asks, so the Mac app's status poll neither wakes a sleeping drive nor keeps the helper
running. That look sets `folder_missing` or `no_access`; the folder back, changed, or with files
still copying, the helper opens it again (a fresh helper when the folder comes back).

It's supervised while it runs: restarted when it exits (2 s, doubling to 5 min) or when it has
said nothing for 60 s while answers are owed (it's pinged after 30 s of that, which a busy helper
answers). Stopping closes its stdin. A drive pulled and plugged back in recovers by itself: the
helper closes every archive when the folder is gone, keeps an archive only if its file has the
same device, inode, size and mtime, and reopens the library once when a read or search fails
with an I/O error (`scripts/bridge-e2e.sh --remount`). Development: `LANTERN_LIBRARY_IDLE`,
`LANTERN_LIBRARY_LOOK` and `LANTERN_LIBRARY_SILENCE` (durations) shorten the three.

The library object, in the catalog (`library`) and the admin status:

```json
{"state": "ready", "message": "", "folder": "Offline", "server": "1.0.0", "waiting": 0,
 "sources": [{"id": "mdwiki_en_all", "title": "MDWiki Medical Encyclopedia", "description": "…",
              "language": "eng", "pages": 71701, "bytes": 10752256261, "date": "2025-11-14",
              "search": "full", "searched": true},
             {"id": "wikipedia_en_all", "title": "Wikipedia", "…": "…", "searched": false, "duplicate": true}]}
```

`state`: `none` (no folder), `starting`, `ready`, `empty`, `folder_missing`, `no_access`,
`failed` (`message` says why, one sentence). `waiting` counts ZIM files not opened yet because
they're still being copied (modified in the last 60 s; a file dated in the future has settled);
with no sources and files waiting the state is `empty` and `message` says "1 file in “Offline”
is still copying." `sources` are in search order; `search` is `full`,
`titles` (no full-text index) or `none` (unreadable, with `error`). Devices never get a path: the
admin object adds `path` and each source's `file`.

## Admin API (`admin.sock`, this user only)

| | |
|---|---|
| `GET /status` | `name, version, port, fingerprint, addresses, splash, models, catalog, devices, tailnet, proxy, library, pairing_code_expires` |
| `GET /models` | the catalog |
| `POST /models/select` | `{id}`, as devices; `{"id": ""}` stops serving (Splash stops, the bridge stays) |
| `POST /models/download`, `POST /models/cancel-download` | `{id}` (`update_splash` too), as devices |
| `POST /splash/install` | 202: install or update Splash (above); 409 `no_homebrew` |
| `POST /splash/restart` | try starting Splash again now |
| `POST /tailnet/login` | start the node if needed; waits up to 15 s for `auth_url` → tailnet status |
| `POST /tailnet/logout` | 204 |
| `POST /pairing` | a QR code's link → `{link, expires}` |
| `POST /pairing/code` | a new code to type, replacing any → `{code: "ABCD-EFGH", expires}` |
| `GET /pairing/code` | the code showing now → `{code, expires}`, or 404 |
| `DELETE /pairing/code` | stop showing it |
| `DELETE /devices/{id}`, `POST /devices/{id}/name`, `PUT /name` | as before |
| `GET /library` | the library, with `path` and `file`s |
| `PUT /library/folder` | `{path}` → 202 + the library; 400 not an absolute path to a folder. `""` forgets it (the helper stops) |
| `POST /library/restart` | start the helper again now |
| `POST /library/search`, `POST /library/read` | as devices |

`status.tailnet` is `{state: "signed_out"|"starting"|"needs_login"|"connected"|"failed", auth_url,
message, host, ips, account, address}`, and `status.proxy` `{port, token}` while connected.

`status.splash` is `{state, message, version, url, model, adopted, restarts, since, drafter}`
(`state` as the catalog's `splash.state`, `model` the current model's id), and `drafter` (after a
reply) is `{draft_n, draft_n_accepted, accept_rate, cycles, tokens_per_step, tokens_per_second,
at}`: tokens per step is (accepted + cycles) / cycles from `metrics.speculation`.
