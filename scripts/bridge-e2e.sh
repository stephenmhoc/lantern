#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# The bridge's end-to-end check, on the Mac: bridges of its own (temporary folders, their own
# ports, no Bonjour), then everything a device and the Mac app do through them:
#
#   1. In front of a Splash already running (adopted): pair by QR code and by typed code (pinning
#      the certificate, checking the bridge's proof), a wrong code refused, an unpaired request
#      refused, the catalog (just the served model, no switching), Splash's model listed with what
#      it can do, a streamed answer with thinking on and off, a tool call, an image, the drafter's
#      numbers in the status, and the pair response's tailnet part (no key: devices sign in).
#   2. With a stand-in Splash and Homebrew (no model, no network): Splash missing, installed,
#      a model downloaded with progress, served, a model this Splash can't serve downloaded in one
#      request (update_splash: Splash updated first; still too old; cancelled while it updates),
#      Splash updated, a newer model downloaded (and a download cancelled), the Mac switched to
#      it, the old model's id refused as model_changed, serving stopped. The stand-in is shaped
#      like the real one (a launcher and its engine child, which ignores SIGINT for 2.5 s):
#      switching shows Unloading then Loading, rapid switches, a switch during an update, a
#      download whose installer loads a model (serving paused), the bridge SIGKILLed and started
#      again, and an engine orphaned by its launcher; after each, exactly one Splash tree, and
#      never one starting while any of another is alive. Then a Mac with 16 GB: offered only
#      Inkling's compact variant (UD-Q2_K_XL), no Qwen 4 (refused for its memory, which no update
#      fixes), the big Inkling already downloaded shown as too big rather than broken, and a
#      download and a switch asked by the big Inkling's id going to the compact one; and a Mac
#      with 24 GB: Inkling's UD-IQ3_XXS.
#
#   3. The library (bridge-e2e-library.sh), with a stand-in lantern-zim: no folder, the helper
#      missing, the sources in search order (an older edition not searched, one without an index
#      by titles, one unreadable), a search (the archives the helper is given, ids, limit and
#      excerpt), reads (a section, the entry's own path, 404s with the sections, ../ refused),
#      files added and removed, a file still copying (`waiting`), the folder gone and back, no
#      access, empty, the helper stopped when idle (the library still ready, polling opening
#      nothing, nothing held open) and started again by a search, the folder gone and back while
#      it's stopped, a slow search or read 504 without the helper killed, a silent helper killed
#      and started again, one killed, and no helper left when the bridge goes (SIGTERM or SIGKILL).
#
#   scripts/bridge-e2e.sh            against Splash at BRIDGE_E2E_UPSTREAM (http://127.0.0.1:8000)
#   scripts/bridge-e2e.sh --fake     only the stand-in runs (2 and 3)
#   scripts/bridge-e2e.sh --fake-library   only the library's stand-in run (3)
#   LANTERN_ZIM_BIN=<lantern-zim> scripts/bridge-e2e.sh --library [folder]   the real library: a
#                                    temporary bridge runs the helper on the folder (~/Offline);
#                                    fails if the folder, ~/.cache, ~/.local or ~/.config change
#   LANTERN_ZIM_BIN=<lantern-zim> scripts/bridge-e2e.sh --remount [folder]   a drive pulled and
#                                    plugged back in: the smallest ZIM in the folder (read only)
#                                    copied to a disk image, force-detached and attached again,
#                                    with the helper alone and through a bridge (an idle helper
#                                    lets a plain eject work)
#   scripts/bridge-e2e.sh --spawn    also let a bridge start its own Splash (the installed Inkling,
#                                    offline) on a spare port, answer once, and stop it (~20 GB)
#
# It never touches the bridge Lantern for Mac runs (port 11443 and its folder) and prints no
# tokens or codes.
set -euo pipefail
SCRIPTS=$(cd "$(dirname "$0")" && pwd)
cd "$SCRIPTS/../Bridge"
UPSTREAM=${BRIDGE_E2E_UPSTREAM:-http://127.0.0.1:8000}
PORT=${BRIDGE_E2E_PORT:-11453}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/bridge-e2e.XXXXXX")
PIDS=()
cleanup() {
  for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

go build -o "$WORK/lantern-bridge" .
# A Python whose TLS has 1.3 (the bridge takes nothing older; Xcode's python3 has LibreSSL 2.8).
PY=
for p in python3.14 python3.13 python3.12 /opt/homebrew/bin/python3.14 /opt/homebrew/bin/python3.13 python3; do
  if command -v "$p" >/dev/null && "$p" -c 'import ssl, sys; sys.exit(not ssl.HAS_TLSv1_3)' 2>/dev/null; then PY=$p; break; fi
done
[ -n "$PY" ] || { echo "bridge e2e: needs a Python with TLS 1.3 (brew install python)"; exit 1; }
sips -s format jpeg -Z 256 /System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/AlertStopIcon.icns \
  --out "$WORK/image.jpg" >/dev/null

start_bridge() { # dir port [upstream] → the bridge's pid in BRIDGE_PID
  mkdir -p "$1"
  env LANTERN_BRIDGE_DIR="$1" LANTERN_BRIDGE_PORT="$2" LANTERN_BRIDGE_BONJOUR=off \
    LANTERN_BRIDGE_UPSTREAM="${3:-}" LANTERN_TAILNET_HOST=e2e-mac.tail0000.ts.net \
    "$WORK/lantern-bridge" serve >"$1/bridge.log" 2>&1 &
  BRIDGE_PID=$!
  PIDS+=($BRIDGE_PID)
}

cat >"$WORK/client.py" <<'EOF'
import base64, hashlib, hmac, http.client, json, os, secrets, socket, ssl, sys, time, urllib.parse

DIR, PORT, IMAGE = sys.argv[1], int(sys.argv[2]), sys.argv[3]
ONLY_ONE_ANSWER = len(sys.argv) > 4
failures = []
def check(ok, what):
    print(("ok    " if ok else "FAIL  ") + what)
    if not ok: failures.append(what)

class Unix(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX); self.sock.connect(os.path.join(DIR, "admin.sock"))
def admin(method, path, body=None):
    c = Unix("bridge", timeout=60)
    c.request(method, path, body=json.dumps(body) if body is not None else None)
    r = c.getresponse(); data = r.read()
    return r.status, (json.loads(data) if data.strip() else None)

def https(method, path, body=None, token=None, pin=None, stream=False):
    ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    c = http.client.HTTPSConnection("127.0.0.1", PORT, context=ctx, timeout=300)
    c.connect()
    cert = c.sock.getpeercert(binary_form=True)
    if pin and hashlib.sha256(cert).hexdigest() != pin:
        raise SystemExit("the bridge's certificate isn't the pinned one")
    headers = {"Content-Type": "application/json"}
    if token: headers["Authorization"] = "Bearer " + token
    c.request(method, path, body=json.dumps(body) if body is not None else None, headers=headers)
    r = c.getresponse()
    if stream: return r
    data = r.read()
    return r.status, (json.loads(data) if data.strip() else None)

# Wait for the bridge and for Splash behind it.
for _ in range(600):
    try:
        status, s = admin("GET", "/status")
        if s["splash"]["state"] == "ready": break
    except OSError: pass
    time.sleep(1)
status, s = admin("GET", "/status")
check(s["splash"]["state"] == "ready", f"Splash {s['splash'].get('version')} ready at {s['splash']['url']} (adopted={s['splash']['adopted']})")
fp = s["fingerprint"]

# Pair by QR code. The tailnet part names where the Mac is on it (LANTERN_TAILNET_HOST stands in
# for its name), and carries no key: devices sign in to Tailscale themselves.
_, offer = admin("POST", "/pairing")
q = urllib.parse.parse_qs(urllib.parse.urlparse(offer["link"]).query)
check(q["fp"] == [fp] and q["v"] == ["1"] and q.get("addr"), "QR link carries v, fp and addresses")
code, p = https("POST", "/lantern/v1/pair", {"code": q["code"][0], "device": "E2E QR"}, pin=q["fp"][0])
t = p["tailnet"] if code == 200 else {}
check(code == 200 and p["token"] and t.get("status") == "ok" and t.get("address", "").endswith(f":{PORT}") and "auth_key" not in t,
      f"paired by QR code: tailnet {t.get('status')} at {t.get('address')}, no key")
qr_token = p["token"]
code, _ = https("POST", "/lantern/v1/pair", {"code": q["code"][0], "device": "again"}, pin=fp)
check(code == 403, "a QR code works once")

code, _ = https("GET", "/v1/models")
check(code == 401, "an unpaired request is refused")
code, _ = https("GET", "/lantern/v1/models")
check(code == 401, "an unpaired catalog request is refused")

# Pair by typed code, as the device does it (README: "Pairing with a typed code").
_, shown = admin("POST", "/pairing/code")
typed = shown["code"]
check(len(typed) == 9 and typed[4] == "-" and all(ch in "ABCDEFGHJKMNPQRSTVWXYZ23456789" for ch in typed.replace("-", "")), "a code to type, grouped ABCD-EFGH")
def key_for(code, fingerprint):
    norm = "".join(ch for ch in code.upper() if ch.isascii() and ch.isalnum())
    return hashlib.pbkdf2_hmac("sha256", norm.encode(), ("lantern-pair-code-v1:" + fingerprint.lower()).encode(), 100_000, 32)
def mac(key, msg): return hmac.new(key, msg.encode(), hashlib.sha256).hexdigest()
nonce = secrets.token_hex(32)
wrong = key_for("ABCD-EFGH" if typed != "ABCD-EFGH" else "ABCD-EFGJ", fp)
code, _ = https("POST", "/lantern/v1/pair-code", {"nonce": nonce, "proof": mac(wrong, "lantern device " + nonce), "device": "E2E typed"}, pin=fp)
check(code == 403, "a wrong code is refused")
impostor = key_for(typed, "00" * 32)  # the right code, but proved for another certificate
code, _ = https("POST", "/lantern/v1/pair-code", {"nonce": nonce, "proof": mac(impostor, "lantern device " + nonce), "device": "E2E typed"}, pin=fp)
check(code == 403, "a proof made for another certificate is refused")
key = key_for(typed.lower(), fp)  # typed in lower case: the same code
nonce = secrets.token_hex(32)
code, p = https("POST", "/lantern/v1/pair-code", {"nonce": nonce, "proof": mac(key, "lantern device " + nonce), "device": "E2E typed"}, pin=fp)
check(code == 200 and hmac.compare_digest(p["proof"], mac(key, "lantern bridge " + nonce + " " + p["token"])), "paired by typed code; the bridge's proof checks out")
check("auth_key" not in p["tailnet"] and p["tailnet"]["status"] == "ok", "the typed code's pair response has the tailnet's address, no key")
code, _ = admin("GET", "/pairing/code")
check(code == 404, "the typed code is used up")
_, shown = admin("POST", "/pairing/code")
for i in range(5):
    n = secrets.token_hex(32)
    code, _ = https("POST", "/lantern/v1/pair-code", {"nonce": n, "proof": "00" * 32, "device": "guess"}, pin=fp)
check(code == 429 and admin("GET", "/pairing/code")[0] == 404, "five wrong tries use the code up")
token = p["token"]

# The catalog: what the Mac serves. Adopted, it's just the model Splash lists, and can't switch.
code, cat = https("GET", "/lantern/v1/models", token=token)
served = [m for m in cat.get("models", []) if m.get("state") == "serving"] if code == 200 else []
adopted = s["splash"]["adopted"]
check(code == 200 and len(served) == 1 and cat["current"] == served[0]["id"] and served[0]["vision"] and served[0]["thinking"],
      f"catalog: {cat.get('current')} serving (bridge {cat.get('bridge')}, can_switch {cat.get('can_switch')}, splash {cat.get('splash')})")
if adopted:
    check(cat["can_switch"] is False and len(cat["models"]) == 1, "adopted Splash: only its model, no switching")
    code, e = https("POST", "/lantern/v1/models/select", {"id": "unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M"}, token=token)
    check(code == 409 and e["error"].get("code") == "cannot_switch", "adopted Splash: select is 409 cannot_switch")
else:
    q4 = next((m for m in cat["models"] if m["id"].startswith("unsloth/Qwen4")), {})
    check(cat["can_switch"] and q4, f"own Splash: switchable; Qwen 4 {q4.get('state')} ({q4.get('message')})")
code, e = https("POST", "/lantern/v1/models/select", {"id": ""}, token=token)
check(code == 400, "select with no id is 400")

# The model, as the app reads it.
code, models = https("GET", "/v1/models", token=token)
m = models["data"][0] if code == 200 and models["data"] else {}
info = m.get("lantern", {})
check(info.get("vision") and info.get("tools") and info.get("thinking"), f"/v1/models: {m.get('id')} vision, tools, thinking; efforts {info.get('reasoning_efforts')}")
model = m.get("id")

def chat(body, label):
    body = {"model": model, "stream": True, "stream_options": {"include_usage": True}, **body}
    t0 = time.time()
    r = https("POST", "/v1/chat/completions", body, token=token, stream=True)
    if r.status != 200:
        check(False, f"{label}: HTTP {r.status} {r.read()[:200]!r}"); return {}
    out = {"content": "", "reasoning": "", "calls": [], "chunks": 0, "first": None, "usage": None}
    for raw in r:
        line = raw.decode().strip()
        if not line.startswith("data: ") or line == "data: [DONE]": continue
        ch = json.loads(line[6:]); out["chunks"] += 1
        if ch.get("usage"): out["usage"] = ch["usage"]
        for choice in ch.get("choices") or []:
            d = choice.get("delta") or {}
            if (d.get("content") or d.get("reasoning_content")) and out["first"] is None: out["first"] = time.time() - t0
            out["content"] += d.get("content") or ""
            out["reasoning"] += d.get("reasoning_content") or ""
            for call in d.get("tool_calls") or []:
                if call.get("function", {}).get("name"): out["calls"].append(call["function"]["name"])
    out["seconds"] = time.time() - t0
    return out

def reasoning_tokens(o): return ((o.get("usage") or {}).get("completion_tokens_details") or {}).get("reasoning_tokens")

on = chat({"messages": [{"role": "user", "content": "What is 17 times 23? Answer briefly."}], "reasoning_effort": "high", "max_tokens": 800}, "thinking on")
check("391" in on.get("content", "") and on.get("reasoning"), f"thinking on: streamed in {on.get('chunks')} chunks, first after {on.get('first') or 0:.2f} s, {reasoning_tokens(on)} thinking tokens, answer {on.get('content','').strip()[:40]!r}")
off = chat({"messages": [{"role": "user", "content": "What is 17 times 23? Answer briefly."}], "reasoning_effort": "none", "max_tokens": 800}, "thinking off")
check("391" in off.get("content", ""), f"thinking off (\"none\", sent as minimal): {reasoning_tokens(off)} thinking tokens, answer {off.get('content','').strip()[:40]!r}")

_, s = admin("GET", "/status")
d = s["splash"].get("drafter") or {}
check(d.get("draft_n", 0) > 0, f"drafter in status: {d.get('draft_n_accepted')} of {d.get('draft_n')} accepted ({100*d.get('accept_rate',0):.0f}%), {d.get('tokens_per_step', 0):.2f} tokens per step, {d.get('tokens_per_second', 0):.0f} tokens/s")

if not ONLY_ONE_ANSWER:
    tool = {"type": "function", "function": {"name": "web_search", "description": "Search the web for current information.",
            "parameters": {"type": "object", "properties": {"query": {"type": "string", "description": "What to search for"}}, "required": ["query"]}}}
    calls = chat({"messages": [{"role": "user", "content": "Search the web for today's top news headline."}], "tools": [tool], "reasoning_effort": "low", "max_tokens": 800}, "tool call")
    check("web_search" in calls.get("calls", []), f"tool call streamed: {calls.get('calls')}")

    image = base64.b64encode(open(IMAGE, "rb").read()).decode()
    seen = chat({"messages": [{"role": "user", "content": [{"type": "text", "text": "What shape and colour is this icon? One sentence."},
                {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + image}}]}], "reasoning_effort": "low", "max_tokens": 600}, "image")
    check(bool(seen.get("content", "").strip()), f"image: {seen.get('content','').strip()[:90]!r}")

    code, _ = admin("DELETE", "/devices/" + next(x["id"] for x in admin("GET", "/status")[1]["devices"] if x["name"] == "E2E QR"))
    code, _ = https("GET", "/v1/models", token=qr_token)
    check(code == 401, "a removed device is refused")

print("bridge e2e:", "ok" if not failures else f"{len(failures)} failed")
sys.exit(1 if failures else 0)
EOF

MODE=${1:-}
if [ "$MODE" = "--library" ] || [ "$MODE" = "--fake-library" ] || [ "$MODE" = "--remount" ]; then
  LIB_MODE=$MODE LIB_FOLDER=${2:-$HOME/Offline} source "$SCRIPTS/bridge-e2e-library.sh"
  exit 0
fi

if [ "$MODE" != "--fake" ]; then
  echo "== bridge on :$PORT in front of $UPSTREAM"
  start_bridge "$WORK/bridge" "$PORT" "$UPSTREAM"
  "$PY" -I "$WORK/client.py" "$WORK/bridge" "$PORT" "$WORK/image.jpg" || { tail -20 "$WORK/bridge/bridge.log"; exit 1; }
  kill "$BRIDGE_PID"; wait "$BRIDGE_PID" 2>/dev/null || true
fi

# 2. A stand-in Splash and Homebrew. `brew install` puts Splash 1.7.3 in a Cellar of its own
# (bin/splash and libexec/install/{families.py,suggested-models.tsv,models.py}, as the real one
# lays them out), `brew upgrade` 1.7.7, whose families.py knows Qwen 4. Its `splash serve` is a
# Python server that's ready after a moment; its installer "downloads" in a couple of seconds.
FAKE="$WORK/fake"
FAKE_PORT=$((PORT + 4))
FAKE_SPLASH_PORT=$((PORT + 5))
mkdir -p "$FAKE/bin" "$FAKE/procs" "$FAKE/models"
PYBIN=$(command -v "$PY")
cat >"$FAKE/brew" <<EOF
#!/bin/bash
# brew update | brew install incoai/tap/splash | brew upgrade incoai/tap/splash
set -e
make() { # version, families
  local v=\$1 dir="$FAKE/Cellar/splash/\$1"
  mkdir -p "\$dir/bin" "\$dir/libexec/install" "\$dir/libexec/python/bin"
  ln -sf "$PYBIN" "\$dir/libexec/python/bin/python3"
  cp "$WORK/fake_models.py" "\$dir/libexec/install/models.py"
  printf '%s\n' "\$2" >"\$dir/libexec/install/families.py"
  printf '# MODEL\tNAME\tMEMORY\tSIZE\tABOUT\nunsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M\tInkling-2-Mini\t36\t18\tx\nunsloth/Inkling-2-Mini-GGUF:UD-IQ3_XXS\tInkling-2-Mini\t24\t13\tx\n' >"\$dir/libexec/install/suggested-models.tsv"
  printf '#!/bin/bash\n[ "\$1" = --version ] && { echo "Splash %s"; exit 0; }\nexec "%s" -I "%s" "\$@"\n' "\$v" "$PYBIN" "$WORK/fake_splash.py" >"\$dir/bin/splash"
  chmod +x "\$dir/bin/splash"
  echo "==> Pouring splash \$v"; sleep 1
  ln -sfn "../Cellar/splash/\$v/bin/splash" "$FAKE/bin/splash"
  echo "==> splash \$v installed"
}
case "\$1" in
  update) echo "Already up-to-date." ;;
  install) [ -e "$FAKE/brew-fail" ] && { echo "Error: no bottle available for splash"; exit 1; }; make 1.7.3 'ModelFamily("Inkling-2-Mini", "incoai/Inkling-2-Mini-DFlash2")' ;;
  upgrade) if [ -e "$FAKE/upgrade-old" ]; then make 1.7.5 'ModelFamily("Inkling-2-Mini", "incoai/Inkling-2-Mini-DFlash2")'
    else make "\$(cat "$FAKE/upgrade-to" 2>/dev/null || echo 1.7.7)" 'ModelFamily("Qwen4-35B-A3B", "RadixArk/Qwen4-35B-A3B-Dflash2")
ModelFamily("Inkling-2-Mini", "incoai/Inkling-2-Mini-DFlash2")'; fi ;;
  *) echo "Error: unexpected brew \$*"; exit 1 ;;
esac
EOF
chmod +x "$FAKE/brew"

cat >"$WORK/fake_models.py" <<EOF
# install/models.py --model <id> [--draft-model <d>] link | prepare --json-progress
import json, os, signal, sys, time
signal.signal(signal.SIGINT, lambda *a: os._exit(130))
args = sys.argv[1:]
model = args[args.index("--model") + 1]
draft = args[args.index("--draft-model") + 1] if "--draft-model" in args else None
link = os.path.join("$FAKE/models", model.replace("/", "_").replace(":", "_") + ("+" + draft.replace("/", "_") if draft else ""))
if "link" in args:
    if os.path.exists("$FAKE/slow-link"): time.sleep(2)  # widens the run loop's window before Splash starts
    print(link); sys.exit(0)
families = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "families.py")).read()
family = "Qwen4-35B-A3B" if "Qwen4" in model else "Inkling-2-Mini"
if family not in families:
    print(json.dumps({"event": "error", "kind": None, "message": f"no DFlash2 draft is known for the {family} family"}), flush=True)
    print(f"error: no DFlash2 draft is known for the {family} family", file=sys.stderr); sys.exit(1)
print("Selected the model.", flush=True)  # the installer's own words: not JSON
for repo, total in [(model.split(":")[0], 8000), (draft or "draft", 2000)]:
    for i in range(11):
        print(json.dumps({"event": "download", "repo": repo, "done": total * i // 10, "total": total}), flush=True)
        time.sleep(0.15)
if os.path.exists("$FAKE/prepare-loads"):  # an installer that loads the model after downloading it
    import subprocess; subprocess.run([sys.executable, "-I", "$FAKE/engine/splash", "serve-native", model, "--prepare"])
os.makedirs(link, exist_ok=True)
open(os.path.join(link, "model.json"), "w").write("{}")
print(json.dumps({"event": "prepared", "outcome": "updated"}), flush=True)
EOF

cat >"$WORK/fake_splash.py" <<EOF
# splash serve --model <id> ... --port <p>: shaped like the real one, a launcher (which holds the
# port) and its engine child (libexec/engine/splash serve-native, no --port, holding the "model").
# Ready after a moment. On SIGINT or SIGTERM the launcher passes SIGTERM to the engine and exits at
# once, without waiting for it (the worst a launcher can do), and the engine takes a few seconds
# to go: a bridge that waits only for the launcher starts the next beside it. Any Splash process
# still alive when another launcher starts is an overlap, written to overlap.
import json, os, signal, subprocess, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
args = sys.argv[1:]
model, port = args[args.index("--model") + 1], int(args[args.index("--port") + 1])
procs = "$FAKE/procs"
for other in os.listdir(procs):
    try: os.kill(int(other), 0); open("$FAKE/overlap", "a").write(f"{os.getpid()} started while {other} ({open(os.path.join(procs, other)).read()}) ran\n")
    except (OSError, ValueError): pass
mine = os.path.join(procs, str(os.getpid())); open(mine, "w").write("launcher " + model)
open("$FAKE/serves.log", "a").write(" ".join(args) + "\n")
# Its own pipes, as the real launcher gives it: it holds none of the bridge's.
engine = subprocess.Popen([sys.executable, "-I", "$FAKE/engine/splash", "serve-native", model],
                          stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def bye(*a):
    try: engine.send_signal(signal.SIGTERM)
    except OSError: pass
    try: os.remove(mine)
    except OSError: pass
    os._exit(0)
signal.signal(signal.SIGINT, bye); signal.signal(signal.SIGTERM, bye)
started = time.time()
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_GET(self):
        if self.path == "/ready":
            return self.reply(200, {"status": "ready" if time.time() - started > 1.5 else "loading"})
        if self.path == "/v1/models":
            return self.reply(200, {"object": "list", "data": [{"id": model, "context_length": 4096, "vision": True,
                "reasoning": {"thinks": True, "efforts": ["minimal", "high"], "default": "high"}}]})
        self.reply(404, {})
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        self.reply(200, {"model": body.get("model"), "choices": [{"message": {"role": "assistant", "content": "ok"}}]})
ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
EOF

# The engine: serve-native <model> [--prepare]. Ignores SIGINT and SIGTERM, then exits 2.5 s after
# the first, as an engine giving its memory back does. With --prepare (an installer that loads the
# model), it checks after a moment that no Splash is serving beside it, then exits.
mkdir -p "$FAKE/engine"
cat >"$FAKE/engine/splash" <<EOF
import os, signal, sys, threading, time
procs = "$FAKE/procs"
mine = os.path.join(procs, str(os.getpid()))
def leave(*a):
    try: os.remove(mine)
    except OSError: pass
    os._exit(0)
if "--prepare" in sys.argv:
    time.sleep(1.5)  # the bridge freezes it here, stops serving, and lets it go on
    for other in os.listdir(procs):
        try: os.kill(int(other), 0); open("$FAKE/overlap", "a").write(f"a model loaded by a download while {other} ({open(os.path.join(procs, other)).read()}) ran\n")
        except (OSError, ValueError): pass
    time.sleep(0.5); sys.exit(0)
open(mine, "w").write("engine " + sys.argv[2])
going = []
def slowly(*a):
    if not going:
        going.append(1); threading.Timer(2.5, leave).start()
signal.signal(signal.SIGINT, slowly); signal.signal(signal.SIGTERM, slowly)
while True: time.sleep(1)
EOF

cat >"$WORK/fake_client.py" <<'EOF'
import glob, hashlib, http.client, json, os, shutil, signal, socket, ssl, subprocess, sys, time, urllib.parse
DIR, PORT, FAKE, RESTART = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
INK, Q4 = "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M", "unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M"
failures = []
def check(ok, what):
    print(("ok    " if ok else "FAIL  ") + what)
    if not ok: failures.append(what)
class Unix(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX); self.sock.connect(os.path.join(DIR, "admin.sock"))
def admin(method, path, body=None):
    c = Unix("bridge", timeout=60)
    c.request(method, path, body=json.dumps(body) if body is not None else None)
    r = c.getresponse(); data = r.read()
    return r.status, (json.loads(data) if data.strip() else None)
def https(method, path, body=None, token=None):
    ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
    c = http.client.HTTPSConnection("127.0.0.1", PORT, context=ctx, timeout=60)
    headers = {"Content-Type": "application/json"}
    if token: headers["Authorization"] = "Bearer " + token
    c.request(method, path, body=json.dumps(body) if body is not None else None, headers=headers)
    r = c.getresponse(); data = r.read()
    return r.status, (json.loads(data) if data.strip() else None)
def catalog(): return admin("GET", "/models")[1]
def entry(c, id): return next(m for m in c["models"] if m["id"] == id)
def wait(what, cond, seconds=30):
    seen = []
    for _ in range(seconds * 10):
        c = catalog()
        seen.append(c)
        if cond(c): return c, seen
        time.sleep(0.1)
    check(False, f"{what} (last: splash {c['splash']}, models {[(m['name'], m['state'], m['message']) for m in c['models']]})")
    return c, seen
def splash_procs():
    """The stand-in Splash's processes now: (launchers, engines), each [(pid, ppid, pgid, model)]."""
    out = subprocess.run(["ps", "-axww", "-o", "pid=,ppid=,pgid=,stat=,command="], capture_output=True, text=True).stdout
    launchers, engines = [], []
    for line in out.splitlines():
        f = line.split()
        if len(f) < 5 or f[3].startswith("Z") or FAKE not in line and "fake_splash.py" not in line: continue
        cmd = f[4:]
        if any(a.endswith("fake_splash.py") for a in cmd):
            launchers.append((int(f[0]), int(f[1]), int(f[2]), cmd[cmd.index("--model") + 1]))
        elif any(a.endswith("/engine/splash") for a in cmd) and "--prepare" not in cmd:
            engines.append((int(f[0]), int(f[1]), int(f[2]), cmd[-1]))
    return launchers, engines
def one_tree(what, model):
    """Exactly one stand-in Splash, launcher and engine in its process group, serving model."""
    launchers, engines = splash_procs()
    ok = (len(launchers) == 1 and len(engines) == 1 and launchers[0][3] == model and engines[0][3] == model
          and launchers[0][2] == launchers[0][0] and engines[0][2] == launchers[0][0] and engines[0][1] == launchers[0][0])
    check(ok and not os.path.exists(os.path.join(FAKE, "overlap")),
          f"{what}: one Splash tree ({len(launchers)} launcher, {len(engines)} engine{'' if ok else f': {launchers} {engines}'})"
          + (f", overlap: {open(os.path.join(FAKE, 'overlap')).read().strip()}" if os.path.exists(os.path.join(FAKE, "overlap")) else ""))
def bridge_pid():
    return int(open(os.path.join(FAKE, "bridge.pid")).read())
def restart_bridge():
    subprocess.run([RESTART], check=True)
    for _ in range(100):
        try: admin("GET", "/status"); return
        except OSError: time.sleep(0.1)
def states(seen, id): return [s for i, s in enumerate(entry(c, id)["state"] for c in seen) if i == 0 or s != entry(seen[i - 1], id)["state"]]

for _ in range(100):
    try: admin("GET", "/status"); break
    except OSError: time.sleep(0.1)
_, offer = admin("POST", "/pairing")
q = urllib.parse.parse_qs(urllib.parse.urlparse(offer["link"]).query)
_, p = https("POST", "/lantern/v1/pair", {"code": q["code"][0], "device": "E2E fake"})
token = p["token"]

c, _ = wait("Splash missing", lambda c: c["splash"]["state"] == "missing")
check(c["splash"]["state"] == "missing" and c["splash"]["homebrew"] and c["can_switch"] and c["current"] == INK,
      f"no Splash: {c['splash']}, current {c['current']}")
code, e = https("POST", "/lantern/v1/models/download", {"id": INK}, token=token)
check(code == 503, f"download while Splash is missing: {code} {e['error']['message']!r}")

open(os.path.join(FAKE, "brew-fail"), "w").close()
code, _ = admin("POST", "/splash/install")
c, _ = wait("a failed install shown", lambda c: "install_error" in c["splash"] and c["splash"]["state"] == "missing")
check("no bottle" in c["splash"].get("install_error", ""), f"Install Splash failed: install_error {c['splash'].get('install_error')!r}")
os.remove(os.path.join(FAKE, "brew-fail"))

code, _ = admin("POST", "/splash/install")
c, seen = wait("Splash installed: idle", lambda c: c["splash"]["state"] == "idle")
check("install_error" not in c["splash"], "an install that works clears install_error")
check(code == 202 and any(s["splash"]["state"] == "installing" for s in seen) and c["splash"]["version"] == "1.7.3",
      f"Install Splash: installing ({next((s['splash']['message'] for s in seen if s['splash']['state'] == 'installing'), '')!r}) → idle, Splash {c['splash']['version']}")
check(os.path.exists(os.path.join(DIR, "install.log")) and "brew update" in open(os.path.join(DIR, "install.log")).read(), "install.log written, brew update first")
ink, q4 = entry(c, INK), entry(c, Q4)
check(ink["state"] == "not_installed" and ink["current"] and ink["download_bytes"] == 18 * 10**9, f"Inkling: {ink['state']}, current, {ink['download_bytes']} bytes")
check(q4["state"] == "unsupported" and "update Splash" in q4["message"] and q4["min_memory_gb"] == 24 and q4.get("update_splash"),
      f"Qwen 4 on Splash 1.7.3: unsupported ({q4['message']}), update_splash {q4.get('update_splash')}")

for body, want, what in [({"id": Q4}, (409, "unsupported"), "select unsupported"), ({"id": INK}, (409, "not_installed"), "select not downloaded"),
                         ({"id": "nope/nope"}, (404, None), "select unknown"), ({"id": ""}, (400, None), "select empty")]:
    code, e = https("POST", "/lantern/v1/models/select", body, token=token)
    check((code, (e or {}).get("error", {}).get("code")) == want, f"{what}: {code} {(e or {}).get('error', {}).get('code')}")
code, e = https("POST", "/lantern/v1/models/download", {"id": Q4}, token=token)
check(code == 409 and e["error"]["code"] == "unsupported", "download unsupported: 409")
code, e = https("GET", "/v1/models", token=token)
check(code == 503, f"/v1/models while idle: 503 {e['error']['message']!r}")

code, c = https("POST", "/lantern/v1/models/download", {"id": INK}, token=token)
check(code == 202 and entry(c, INK)["state"] == "downloading", "download Inkling: 202, downloading")
c, seen = wait("Inkling downloaded and serving", lambda c: entry(c, INK)["state"] == "serving")
progress = [entry(s, INK).get("progress") for s in seen if entry(s, INK).get("progress") is not None]
check(any(0 < x < 1 for x in progress) and states(seen, INK)[-2:] == ["loading", "serving"],
      f"Inkling: {' → '.join(states(seen, INK))}, progress seen {min(progress):.2f}…{max(progress):.2f}")
ink = entry(c, INK)
check(ink["vision"] and ink["thinking"] and ink["context_length"] == 4096 and c["splash"]["state"] == "ready", "serving: capabilities from Splash")
check("--offline" in open(os.path.join(FAKE, "serves.log")).read().splitlines()[-1], "served with --offline")
code, m = https("GET", "/v1/models", token=token)
check(code == 200 and m["data"][0]["id"] == INK, "/v1/models: Inkling")
code, r = https("POST", "/v1/chat/completions", {"messages": [{"role": "user", "content": "hi"}]}, token=token)
check(code == 200 and r["model"] == INK, "a chat without a model goes to the current one")

# One click for a model this Splash can't serve: a download with update_splash updates Splash and
# then downloads it, in the bridge. Cancelled while Splash updates, it isn't downloaded after; a
# Splash that's still too old after the update fails it, saying so.
open(os.path.join(FAKE, "upgrade-old"), "w").close()
code, c = https("POST", "/lantern/v1/models/download", {"id": Q4, "update_splash": True}, token=token)
q4 = entry(c, Q4)
check(code == 202 and q4["state"] == "downloading" and q4["message"] == "Updating Splash…" and c["splash"]["state"] == "installing",
      f"download Qwen 4 with update_splash: {code}, {q4['state']} {q4['message']!r}, Splash {c['splash']['state']}")
c, seen = wait("Splash 1.7.5, still too old", lambda c: c["splash"]["version"] == "1.7.5" and entry(c, Q4)["state"] == "unsupported"
               and entry(c, INK)["state"] == "serving")
q4 = entry(c, Q4)
check("newest Homebrew has" in q4["message"] and q4.get("update_splash"), f"Splash still too old after the update: {q4['message']!r}")
os.remove(os.path.join(FAKE, "upgrade-old"))
open(os.path.join(FAKE, "upgrade-to"), "w").write("1.7.6")  # 1.7.7 comes below, its installer not yet asked
code, c = https("POST", "/lantern/v1/models/download", {"id": Q4, "update_splash": True}, token=token)
code, c = https("POST", "/lantern/v1/models/cancel-download", {"id": Q4}, token=token)
check(code == 200 and entry(c, Q4)["state"] == "unsupported" and c["splash"]["state"] == "installing",
      f"cancelled while Splash updates: {entry(c, Q4)['state']}, Splash {c['splash']['state']}")
code, c = https("POST", "/lantern/v1/models/download", {"id": Q4, "update_splash": True}, token=token)  # joins the install
check(code == 202 and entry(c, Q4)["state"] == "downloading", f"asked again during the update: {code} {entry(c, Q4)['state']}")
c, seen = wait("Qwen 4 downloaded after the update", lambda c: entry(c, Q4)["state"] == "installed" and entry(c, INK)["state"] == "serving")
progress = [entry(s, Q4).get("progress") for s in seen if entry(s, Q4).get("progress") is not None]
os.remove(os.path.join(FAKE, "upgrade-to"))
check(c["splash"]["version"] == "1.7.6" and any(0 < x < 1 for x in progress) and c["current"] == INK,
      f"update_splash: Splash {c['splash']['version']}, Qwen 4 {' → '.join(states(seen, Q4))}, Inkling still current")
for d in glob.glob(os.path.join(FAKE, "models", "unsloth_Qwen4*")): shutil.rmtree(d)  # as if never downloaded, for below

# Stop Serving in the moment between Splash coming back from an update and starting the model
# (its installer asked, slowly, where Inkling is): nothing may start, and the state is idle.
open(os.path.join(FAKE, "slow-link"), "w").close()
started = len(open(os.path.join(FAKE, "serves.log")).read().splitlines())
code, _ = admin("POST", "/splash/install")
check(code == 202 and catalog()["splash"]["state"] == "installing", "Update Splash: installing")
for _ in range(300):
    if "splash 1.7.7 installed" in open(os.path.join(DIR, "install.log")).read(): break
    time.sleep(0.05)
time.sleep(0.8)
code, c = admin("POST", "/models/select", {"id": ""})
time.sleep(3)
c = catalog()
check(code == 202 and c["current"] == "" and c["splash"]["state"] == "idle" and not os.listdir(os.path.join(FAKE, "procs"))
      and len(open(os.path.join(FAKE, "serves.log")).read().splitlines()) == started,
      f"Stop Serving before Splash starts: idle, no Splash started ({c['splash']['state']}, current {c['current']!r})")
os.remove(os.path.join(FAKE, "slow-link"))
code, c = admin("POST", "/models/select", {"id": INK})
c, seen = wait("Splash updated, serving again", lambda c: c["splash"]["version"] == "1.7.7" and entry(c, INK)["state"] == "serving")
check(code == 202, f"Update Splash, Inkling picked again: serving on {c['splash']['version']}")
check(entry(c, Q4)["state"] == "not_installed", f"Qwen 4 on Splash 1.7.7: {entry(c, Q4)['state']}")

code, _ = https("POST", "/lantern/v1/models/download", {"id": Q4}, token=token)
time.sleep(0.3)
code, c = https("POST", "/lantern/v1/models/cancel-download", {"id": Q4}, token=token)
check(code == 200 and entry(c, Q4)["state"] == "not_installed", "a download cancelled")
https("POST", "/lantern/v1/models/download", {"id": Q4}, token=token)
https("POST", "/lantern/v1/models/download", {"id": Q4}, token=token)  # idempotent
c, seen = wait("Qwen 4 downloaded", lambda c: entry(c, Q4)["state"] == "installed")
check(entry(c, INK)["state"] == "serving", "Qwen 4 downloaded beside the serving Inkling")

code, c = https("POST", "/lantern/v1/models/select", {"id": Q4}, token=token)
check(code == 202 and c["current"] == Q4 and entry(c, Q4)["state"] == "loading", f"select Qwen 4: 202, {entry(c, Q4)['state']}")
code, e = https("GET", "/v1/models", token=token)
check(code == 503 and e["error"]["message"] == "Qwen 4 35B-A3B is starting.", f"while switching: {code} {e['error']['message']!r}")
c, seen = wait("Qwen 4 serving", lambda c: entry(c, Q4)["state"] == "serving")
check(entry(c, INK)["state"] == "installed", "Inkling: installed, not serving")
code, e = https("POST", "/v1/chat/completions", {"model": INK, "messages": [{"role": "user", "content": "hi"}]}, token=token)
err = (e or {}).get("error", {})
check(code == 409 and err.get("code") == "model_changed" and err.get("model") == Q4, f"the old model's id: {code} {err.get('code')} {err.get('message')!r}")

one_tree("Qwen 4 serving after the switch", Q4)

# Switching stops the whole Splash tree first: the catalog says so, and the next starts only once
# the old engine (which takes 2.5 s) has gone.
code, c = admin("POST", "/models/select", {"id": INK})
c, seen = wait("Inkling serving again", lambda c: entry(c, INK)["state"] == "serving")
phases = []
for x in seen:
    m = entry(x, INK).get("message", "")
    if entry(x, INK)["state"] == "loading" and m and (not phases or phases[-1] != m): phases.append(m)
check(phases[:1] == ["Unloading Qwen 4 35B-A3B…"] and phases[-1:] == ["Loading Inkling 2 Mini…"]
      and all(entry(x, INK).get("phase") in ("unloading", "loading") for x in seen if entry(x, INK)["state"] == "loading"),
      f"switching: {' → '.join(phases)}")
one_tree("switched back to Inkling", INK)

# Rapid switches: A → B → A, each before the last has loaded.
for id in (Q4, INK, Q4, INK):
    code, _ = admin("POST", "/models/select", {"id": id})
    time.sleep(0.3)
c, _ = wait("Inkling serving after rapid switches", lambda c: entry(c, INK)["state"] == "serving", 60)
time.sleep(1)
one_tree("rapid switches Qwen 4 → Inkling → Qwen 4 → Inkling", INK)

# A switch while Splash is being updated: it waits for the install, then starts once.
code, _ = admin("POST", "/splash/install")
time.sleep(0.2)
code, _ = admin("POST", "/models/select", {"id": Q4})
c, _ = wait("Qwen 4 serving after a switch during an update", lambda c: c["splash"]["state"] == "ready" and entry(c, Q4)["state"] == "serving", 60)
time.sleep(1)
one_tree("a switch during an update", Q4)

# A download whose installer loads the model: serving pauses (the job frozen until the Splash
# serving has gone), then starts again.
for d in glob.glob(os.path.join(FAKE, "models", "unsloth_Inkling*")): shutil.rmtree(d)
open(os.path.join(FAKE, "prepare-loads"), "w").close()
code, _ = admin("POST", "/models/download", {"id": INK})
c, seen = wait("Inkling downloaded, Qwen 4 serving again", lambda c: entry(c, INK)["state"] == "installed" and entry(c, Q4)["state"] == "serving", 60)
os.remove(os.path.join(FAKE, "prepare-loads"))
paused = [entry(x, Q4).get("message") for x in seen if entry(x, Q4).get("phase") == "paused"]
preparing = [entry(x, INK).get("message") for x in seen if entry(x, INK).get("phase") == "preparing"]
check(paused[:1] == ["Paused while Inkling 2 Mini is prepared."] and preparing[:1] == ["Preparing Inkling 2 Mini… (Qwen 4 35B-A3B is paused)"],
      f"a download that loads a model pauses serving: {paused[:1]} {preparing[:1]}")
time.sleep(1)
one_tree("serving again after that download", Q4)

# The bridge killed (SIGKILL: no chance to stop Splash) and started again: the Splash it left is
# found (splash.pid, and its --port) and stopped, all of it, before one starts.
os.kill(bridge_pid(), signal.SIGKILL)
time.sleep(0.5)
restart_bridge()
c, seen = wait("Qwen 4 serving after the bridge was killed", lambda c: entry(c, Q4)["state"] == "serving", 60)
check(any(entry(x, Q4).get("message") == "Unloading Qwen 4 35B-A3B…" for x in seen), "the Splash left running shown unloading")
time.sleep(1)
one_tree("the bridge killed and started again", Q4)

# Worse: the bridge and the launcher both killed, leaving the engine alone (its parent launchd).
# It has no --port: it's found by splash.pid (its pid and process group) and stopped.
launchers, engines = splash_procs()
os.kill(bridge_pid(), signal.SIGKILL)
os.kill(launchers[0][0], signal.SIGKILL)
time.sleep(0.5)
orphan = engines[0][0]
_, engines = splash_procs()
check(any(e[0] == orphan and e[1] == 1 for e in engines), f"an orphaned engine (pid {orphan}, parent launchd)")
restart_bridge()
c, _ = wait("Qwen 4 serving after its launcher was killed", lambda c: entry(c, Q4)["state"] == "serving", 60)
time.sleep(1)
one_tree("an orphaned engine stopped before the next start", Q4)
check(all(e[0] != orphan for e in splash_procs()[1]), "the orphaned engine has gone")

code, c = admin("POST", "/models/select", {"id": ""})
check(code == 202 and c["current"] == "" and c["splash"]["state"] == "idle", "Stop Serving: nothing current, idle")
code, e = https("GET", "/v1/models", token=token)
check(code == 503, f"nothing served: 503 {e['error']['message']!r}")
check(json.load(open(os.path.join(DIR, "settings.json"))).get("model") == "", "settings.json keeps it")
c, _ = wait("Splash stopped", lambda c: not any(splash_procs()))
check(splash_procs() == ([], []), "Splash stopped, its engine too")
check(not os.path.exists(os.path.join(FAKE, "overlap")), f"one Splash at a time ({len(open(os.path.join(FAKE, 'serves.log')).read().splitlines())} started)")
print("bridge e2e (stand-in Splash):", "ok" if not failures else f"{len(failures)} failed")
sys.exit(1 if failures else 0)
EOF

echo "== bridge on :$FAKE_PORT with a stand-in Splash and Homebrew"
mkdir -p "$WORK/fakebridge"
# Starts the bridge (again, after the client kills it), its pid in fake/bridge.pid.
cat >"$WORK/start-fake-bridge.sh" <<EOF
#!/bin/bash
env LANTERN_BRIDGE_DIR="$WORK/fakebridge" LANTERN_BRIDGE_PORT="$FAKE_PORT" LANTERN_BRIDGE_BONJOUR=off \\
  LANTERN_SPLASH_PORT="$FAKE_SPLASH_PORT" LANTERN_SPLASH_BIN="$FAKE/bin/splash" LANTERN_BREW_BIN="$FAKE/brew" LANTERN_MEMORY_GB=64 \\
  "$WORK/lantern-bridge" serve >>"$WORK/fakebridge/bridge.log" 2>&1 </dev/null &
echo \$! >"$FAKE/bridge.pid"
EOF
chmod +x "$WORK/start-fake-bridge.sh"
"$WORK/start-fake-bridge.sh"
fake_cleanup() { # whatever the fake run left, if it failed: the last bridge, then any stand-in Splash
  kill "$(cat "$FAKE/bridge.pid" 2>/dev/null)" 2>/dev/null || true
  sleep 4
  pkill -9 -f "$FAKE/engine/splash" 2>/dev/null || true
  pkill -9 -f "$WORK/fake_splash.py" 2>/dev/null || true
}
"$PY" -I "$WORK/fake_client.py" "$WORK/fakebridge" "$FAKE_PORT" "$FAKE" "$WORK/start-fake-bridge.sh" \
  || { tail -40 "$WORK/fakebridge/bridge.log"; fake_cleanup; exit 1; }
BRIDGE_PID=$(cat "$FAKE/bridge.pid")
kill "$BRIDGE_PID"; while kill -0 "$BRIDGE_PID" 2>/dev/null; do sleep 0.2; done

# A smaller Mac (LANTERN_MEMORY_GB), with the same stand-in Splash and its downloads: the big
# Inkling is downloaded from the run above.
small_mac() { # GB, then the check (Python, given the bridge's folder)
  local dir="$WORK/mac$1"
  mkdir -p "$dir"
  env LANTERN_BRIDGE_DIR="$dir" LANTERN_BRIDGE_PORT="$FAKE_PORT" LANTERN_BRIDGE_BONJOUR=off \
    LANTERN_SPLASH_PORT="$FAKE_SPLASH_PORT" LANTERN_SPLASH_BIN="$FAKE/bin/splash" LANTERN_BREW_BIN="$FAKE/brew" LANTERN_MEMORY_GB="$1" \
    "$WORK/lantern-bridge" serve >"$dir/bridge.log" 2>&1 &
  BRIDGE_PID=$!
  PIDS+=($BRIDGE_PID)
  "$PY" -I - "$dir" "$FAKE" <<<"$(cat "$WORK/small_common.py"; cat)" || { tail -30 "$dir/bridge.log"; exit 1; }
  kill "$BRIDGE_PID"; while kill -0 "$BRIDGE_PID" 2>/dev/null; do sleep 0.2; done
}
cat >"$WORK/small_common.py" <<'EOF'
import http.client, json, os, socket, sys, time
DIR, FAKE = sys.argv[1], sys.argv[2]
INK, IQ3, Q2 = "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M", "unsloth/Inkling-2-Mini-GGUF:UD-IQ3_XXS", "unsloth/Inkling-2-Mini-GGUF:UD-Q2_K_XL"
Q4 = "unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M"
failures = []
def check(ok, what):
    print(("ok    " if ok else "FAIL  ") + what)
    if not ok: failures.append(what)
class Unix(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX); self.sock.connect(os.path.join(DIR, "admin.sock"))
def admin(method, path, body=None):
    c = Unix("bridge", timeout=60)
    c.request(method, path, body=json.dumps(body) if body is not None else None)
    r = c.getresponse(); data = r.read()
    return r.status, (json.loads(data) if data.strip() else None)
def catalog(): return admin("GET", "/models")[1]
def entry(c, id): return next((m for m in c["models"] if m["id"] == id), None)
def rows(c): return [(m["id"].split(":")[-1] if "Inkling" in m["id"] else m["name"], m["state"]) for m in c["models"]]
def wait(what, cond, seconds=30):
    for _ in range(seconds * 10):
        c = catalog()
        if cond(c): return c
        time.sleep(0.1)
    check(False, f"{what} (last: splash {c['splash']}, models {rows(c)})")
    return c
def last_serve(): return open(os.path.join(FAKE, "serves.log")).read().splitlines()[-1]
for _ in range(100):
    try: admin("GET", "/status"); break
    except OSError: time.sleep(0.1)
c = wait("Splash found", lambda c: c["splash"]["state"] not in ("missing", "installing") and c["splash"]["version"])
EOF

echo "== a Mac with 16 GB: Inkling's compact variant, no Qwen 4"
rm -rf "$FAKE"/models/unsloth_Qwen4*  # a 16 GB Mac never downloads it
small_mac 16 <<'EOF'
ids = [m["id"] for m in c["models"]]
q2, big = entry(c, Q2), entry(c, INK)
check(c["current"] == Q2 and q2 and q2["name"] == "Inkling 2 Mini" and q2.get("variant") == "compact" and q2["min_memory_gb"] == 16
      and q2["download_bytes"] == 10_800_000_000, f"16 GB: current is the compact Inkling ({q2 and q2.get('variant')}, {q2 and q2['download_bytes']} bytes)")
check(Q4 not in ids and IQ3 not in ids, f"16 GB: no Qwen 4, no 24 GB Inkling: {rows(c)}")
check(big is not None and big["state"] == "unsupported" and "36 GB" in big["message"] and "16 GB" in big["message"]
      and not big.get("update_splash") and not big.get("installed"),
      f"16 GB: the big Inkling, downloaded, too big: {big and big['state']} ({big and big['message']!r})")
check(set(ids) == {Q2, INK}, f"16 GB: offered exactly the compact Inkling (and the downloaded big one, shown too big): {rows(c)}")
code, e = admin("POST", "/models/download", {"id": Q4, "update_splash": True})
check(code == 409 and e["error"]["code"] == "unsupported", f"16 GB: download Qwen 4: {code} {e['error']['code']}")
code, c = admin("POST", "/models/download", {"id": INK})  # by the big one's id, as an older device might
check(code == 202 and entry(c, Q2)["state"] == "downloading", f"16 GB: download Inkling by the big id: {code}, compact {entry(c, Q2)['state']}")
c = wait("the compact Inkling serving", lambda c: entry(c, Q2)["state"] == "serving")
check(f"--model {Q2} " in last_serve() + " ", f"16 GB: Splash serves {last_serve().split()[2]}")
code, c = admin("POST", "/models/select", {"id": INK})
check(code == 202 and c["current"] == Q2, f"16 GB: select by the big id: {code}, current {c['current'].split(':')[-1]}")
sys.exit(1 if failures else 0)
EOF

echo "== a Mac with 24 GB: Inkling's UD-IQ3_XXS"
small_mac 24 <<'EOF'
ids = [m["id"] for m in c["models"]]
iq3, big = entry(c, IQ3), entry(c, INK)
check(c["current"] == IQ3 and iq3 and iq3["state"] == "not_installed" and iq3.get("variant") == "compact"
      and iq3["download_bytes"] == 13 * 10**9, f"24 GB: current is UD-IQ3_XXS ({iq3 and iq3['state']}, {iq3 and iq3['download_bytes']} bytes)")
check(Q2 not in ids and entry(c, Q4) and entry(c, Q4)["state"] == "not_installed" and big and big["state"] == "unsupported" and "36 GB" in big["message"],
      f"24 GB: no 16 GB Inkling, Qwen 4 offered, the big Inkling too big: {rows(c)}")
code, c = admin("POST", "/models/download", {"id": INK})
check(code == 202 and entry(c, IQ3)["state"] == "downloading", f"24 GB: download Inkling: {code}, UD-IQ3_XXS {entry(c, IQ3)['state']}")
c = wait("UD-IQ3_XXS serving", lambda c: entry(c, IQ3)["state"] == "serving")
check(f"--model {IQ3} " in last_serve() + " ", f"24 GB: Splash serves {last_serve().split()[2]}")
sys.exit(1 if failures else 0)
EOF

LIB_MODE=--fake-library source "$SCRIPTS/bridge-e2e-library.sh"

if [ "${1:-}" = "--spawn" ]; then
  SPAWN_PORT=$((PORT + 2))
  SPLASH_PORT=$((PORT + 3))
  mkdir -p "$WORK/spawn"
  echo "{\"splashPort\": $SPLASH_PORT}" >"$WORK/spawn/settings.json"
  echo "== bridge on :$SPAWN_PORT starting its own Splash on :$SPLASH_PORT"
  start_bridge "$WORK/spawn" "$SPAWN_PORT"
  "$PY" -I "$WORK/client.py" "$WORK/spawn" "$SPAWN_PORT" "$WORK/image.jpg" once \
    || { tail -20 "$WORK/spawn/bridge.log" "$WORK/spawn/splash.log"; exit 1; }
  kill "$BRIDGE_PID"; wait "$BRIDGE_PID" 2>/dev/null || true
  if lsof -nP -iTCP:"$SPLASH_PORT" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "FAIL  Splash still listening on :$SPLASH_PORT after the bridge stopped"; exit 1
  fi
  echo "ok    Splash stopped with the bridge"
  grep -E "splash: (started|ready)" "$WORK/spawn/bridge.log" | sed 's/^/      /'
fi
