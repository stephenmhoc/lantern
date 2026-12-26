# SPDX-License-Identifier: GPL-3.0-or-later

# The library's part of the bridge's end-to-end check (sourced by bridge-e2e.sh, which has built
# the bridge into $WORK and found $PY). LIB_MODE is --fake-library (a stand-in lantern-zim) or
# --library (the real one, LANTERN_ZIM_BIN, against LIB_FOLDER, which must not change).

lib_bridge() { # dir port, then env assignments → LIB_PID
  local dir=$1 port=$2; shift 2
  mkdir -p "$dir"
  env LANTERN_BRIDGE_DIR="$dir" LANTERN_BRIDGE_PORT="$port" LANTERN_BRIDGE_BONJOUR=off \
    LANTERN_BRIDGE_UPSTREAM=http://127.0.0.1:9 "$@" \
    "$WORK/lantern-bridge" serve >>"$dir/bridge.log" 2>&1 &
  LIB_PID=$!
  PIDS+=($LIB_PID)
}

cat >"$WORK/libcommon.py" <<'EOF'
import hashlib, http.client, json, os, re, socket, ssl, subprocess, sys, time, urllib.parse
failures = []
def check(ok, what):
    print(("ok    " if ok else "FAIL  ") + what, flush=True)
    if not ok: failures.append(what)
def finish():
    print("library e2e:", "ok" if not failures else f"{len(failures)} failed")
    sys.exit(1 if failures else 0)

class Unix(http.client.HTTPConnection):
    def __init__(self, dir, **kw): super().__init__("bridge", **kw); self.dir = dir
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX); self.sock.connect(os.path.join(self.dir, "admin.sock"))
def admin(dir, method, path, body=None):
    c = Unix(dir, timeout=60)
    c.request(method, path, body=json.dumps(body) if body is not None else None)
    r = c.getresponse(); data = r.read()
    return r.status, (json.loads(data) if data.strip() else None)
def https(port, method, path, body=None, token=None):
    ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
    c = http.client.HTTPSConnection("127.0.0.1", port, context=ctx, timeout=120)
    headers = {"Content-Type": "application/json"}
    if token: headers["Authorization"] = "Bearer " + token
    c.request(method, path, body=json.dumps(body) if body is not None else None, headers=headers)
    r = c.getresponse(); data = r.read()
    return r.status, (json.loads(data) if data.strip() else None)
def wait_bridge(dir):
    for _ in range(100):
        try:
            if admin(dir, "GET", "/status")[0] == 200: return
        except OSError: pass
        time.sleep(0.2)
    raise SystemExit("the bridge didn't start")
def pair(dir, port):
    _, offer = admin(dir, "POST", "/pairing")
    q = urllib.parse.parse_qs(urllib.parse.urlparse(offer["link"]).query)
    code, p = https(port, "POST", "/lantern/v1/pair", {"code": q["code"][0], "device": "Library E2E"})
    assert code == 200, code
    return p["token"]
def library(dir):
    return admin(dir, "GET", "/library")[1]
def wait_state(dir, want, timeout=30, what=None):
    t0 = time.time(); last = None
    while time.time() - t0 < timeout:
        last = library(dir)
        if (last["state"] in want) if isinstance(want, (list, tuple, set)) else (last["state"] == want): return last
        time.sleep(0.3)
    check(False, f"{what or want}: still {last['state']} ({last['message']!r}) after {timeout} s")
    return last
def listing(path, depth=1):
    """Names, sizes and modified times under path (and the folder's own), to compare."""
    out = []
    try: st = os.stat(path); out.append((".", st.st_size if depth else 0, st.st_mtime_ns))
    except FileNotFoundError: return [("missing",)]
    for root, dirs, files in os.walk(path):
        level = root[len(path):].count(os.sep)
        if level >= depth: dirs[:] = []
        for n in sorted(dirs + files):
            p = os.path.join(root, n)
            try: st = os.lstat(p); out.append((os.path.relpath(p, path), st.st_size, st.st_mtime_ns))
            except OSError: pass
    return sorted(out)
EOF

if [ "$LIB_MODE" = "--fake-library" ]; then
LIBF="$WORK/libfake"
LIB_PORT=$((PORT + 6))
mkdir -p "$LIBF/ctl" "$LIBF/zims" "$LIBF/empty-folder"
PYBIN=$(command -v "$PY")

# The archives: small files with old modified times (a file changed in the last minute waits).
for f in urban-prepper_en_all_2026-11a mdwiki_en_all_2025-11 wikipedia_en_medicine_maxi_2026-10 \
         gutenberg_mul_all_2026-11c wikipedia_en_all_maxi_2026-08 wikipedia_en_all_nopic_2026-06 \
         stackoverflow.com_en_all_2026-07 broken_2020-01; do
  head -c $(( ${#f} * 100 )) /dev/zero >"$LIBF/zims/$f.zim"
  touch -t 202601010000 "$LIBF/zims/$f.zim"
done
echo "not a zim" >"$LIBF/zims/notes.txt"

# What the stand-in helper answers, by file: its metadata, and its articles. A search answer is
# canned by query, already ranked (ranking is the helper's), filtered to the archives it's given.
"$PY" -I - "$LIBF/library.json" <<'PYEOF'
import json, sys
def meta(name, title, date, pages, fulltext=True, **kw): return {"name": name, "title": title, "date": date, "pages": pages, "fulltext": fulltext, **kw}
data = {
  "files": {
    "urban-prepper_en_all_2026-11a.zim": meta("urban-prepper_en_all", "Urban Prepper", "2026-11-27", 126),
    "mdwiki_en_all_2025-11.zim": meta("mdwiki_en_all", "MDWiki Medical Encyclopedia", "2025-11-14", 71701, description="Healthcare articles", language="eng"),
    "wikipedia_en_medicine_maxi_2026-10.zim": meta("wikipedia_en_medicine", "WikiMed Medical Encyclopedia", "2026-10-10", 104217),
    "gutenberg_mul_all_2026-11c.zim": meta("gutenberg_mul_all", "Project Gutenberg Library", "2026-11-13", 286364, False),
    "wikipedia_en_all_maxi_2026-08.zim": meta("wikipedia_en_all", "Wikipedia", "2026-08-25", 10923207),
    "wikipedia_en_all_nopic_2026-06.zim": meta("wikipedia_en_all", "Wikipedia", "2026-06-17", 8516991),
    "stackoverflow.com_en_all_2026-07.zim": meta("stackoverflow.com_en_all", "Stack Overflow", "2026-07-02", 31516764),
    "wikivet.net_en_all_maxi_2026-07a.zim": meta("wikivet.net_en_all", "WikiVet", "2026-07-09", 6995),
  },
  "search": {
    "frostbite treatment": [["mdwiki_en_all", "Frostbite", "Frostbite", "Frostbite is an injury to skin."],
                            ["wikipedia_en_medicine", "Cold_injury", "Cold injury", "Cold injury is damage from cold."],
                            ["wikipedia_en_all", "Frostbite_(band)", "Frostbite (band)", "A band."],
                            ["mdwiki_en_all", "Trench_foot", "Trench foot", "Trench foot is a foot injury."],
                            ["stackoverflow.com_en_all", "questions/9/cold", "Cold starts", "Slow first launch."],
                            ["mdwiki_en_all", "Hypothermia", "Hypothermia", "Low body temperature."]],
    "parvo": [["wikivet.net_en_all", "Parvovirus", "Canine parvovirus", "Parvo is a virus."]],
    "moby dick": [["gutenberg_mul_all", "index/book_2489", "Moby Dick; Or, The Whale", ""]],
  },
  "pdfs": ["Field_manual.pdf"],
  "articles": {
    "wikipedia_en_medicine_maxi_2026-10.zim": {"Frostbite": {"title": "Frostbite", "text": "Frostbite is an injury to skin. " * 300,
        "sections": {"Signs and symptoms": "Numbness first.", "Treatment": "Rewarm in water at 37 to 39 °C. " * 40, "Prognosis": "Mostly good."}}},
  },
}
json.dump(data, open(sys.argv[1], "w"))
PYEOF

# The stand-in lantern-zim, speaking its protocol 1 (Packages/ZimKit/README.md): newline-
# delimited JSON-RPC 2.0 on stdio, each request on a thread of its own (answers in any order),
# canned from library.json. `open` lists the folder as the real one does (one edition per Name,
# fewest pages first, a file changed within `settle` seconds waiting). Control files in ctl/:
# hang-search and hang-read (seconds), silent (it answers nothing more, ping included). Each call
# goes to calls.log, its arguments to env-<pid>, its pid to pids.
cat >"$LIBF/lantern-zim" <<ZIMEOF
#!$PYBIN -I
import json, os, re, sys, threading, time
CTL = "$LIBF/ctl"
DATA = json.load(open("$LIBF/library.json"))
json.dump({"argv": sys.argv[1:]}, open(os.path.join(CTL, "env-%d" % os.getpid()), "w"))
open(os.path.join(CTL, "pids"), "a").write("%d\n" % os.getpid())
lock = threading.Lock()
silent = [False]
library = {"folder": None, "sources": []}
def log(rec):
    with lock: open(os.path.join(CTL, "calls.log"), "a").write(json.dumps(rec) + "\n")
def send(msg):
    with lock:
        sys.stdout.write(json.dumps(msg) + "\n"); sys.stdout.flush()
def flag(name):
    p = os.path.join(CTL, name)
    return float(open(p).read() or 0) if os.path.exists(p) else None
class Fail(Exception):
    def __init__(self, code, message, reason): self.code, self.message, self.reason = code, message, reason
def open_folder(folder, settle):
    if not os.path.isdir(folder): raise Fail(-32001, "The folder isn't there.", "folder_missing")
    try: names = os.listdir(folder)
    except PermissionError: raise Fail(-32002, "Listing the folder was refused.", "no_access")
    good, bad, waiting = [], [], []
    for n in sorted(names):
        p = os.path.join(folder, n)
        if not n.endswith(".zim") or not os.path.isfile(p): continue
        st = os.stat(p)
        if 0 <= time.time() - st.st_mtime < settle: waiting.append(n); continue
        m = DATA["files"].get(n)
        base = {"file": n, "bytes": st.st_size, "mtime": int(st.st_mtime)}
        if m is None:
            bad.append(dict(base, id=re.sub(r"_\d{4}-\d{2}[a-z]?$", "", n[:-4]), title=n[:-4], search="none", searched=False, error="Not a ZIM archive."))
        else:
            good.append(dict(base, id=m["name"], title=m["title"], description=m.get("description", ""), language=m.get("language", ""),
                             pages=m["pages"], date=m["date"], search="full" if m["fulltext"] else "titles", searched=True))
    by = {}
    for g in sorted(good, key=lambda g: (g["date"], -g["bytes"]), reverse=True): by.setdefault(g["id"], []).append(g)
    out = []
    for i in sorted(by, key=lambda i: by[i][0]["pages"]):
        out.append(by[i][0])
        out += [dict(d, searched=False, duplicate=True) for d in by[i][1:]]
    library.update(folder=folder, sources=out + bad)
    return dict(library, waiting=waiting, ms=1)
def call(m, p):
    if m == "open": return open_folder(p["folder"], p.get("settle", 60))
    if m == "sources": return dict(library, waiting=[], ms=0)
    if library["folder"] is None: raise Fail(-32003, "No folder is open.", "not_open")
    active = {s["id"]: s for s in library["sources"] if s["searched"]}
    if m == "search":
        time.sleep(flag("hang-search") or 0)
        hits = [h for h in DATA["search"].get(p["query"].lower(), []) if h[0] in active]
        return {"results": [{"id": a + "/" + path, "title": t, "source": active[a]["title"], "source_id": a, "excerpt": e[: p.get("excerpt", 500)], "score": 50}
                            for a, path, t, e in hits[: p.get("limit", 5)]], "searched": len(active), "ms": 3}
    if m == "passages":
        hits = [h for h in DATA["search"].get(p["query"].lower(), []) if h[0] in active][:3]
        return {"results": [{"id": a + "/" + path, "title": t, "source": active[a]["title"], "source_id": a, "excerpt": "PASSAGE " + e} for a, path, t, e in hits],
                "searched": len(active), "ms": 3}
    if m == "read":
        time.sleep(flag("hang-read") or 0)
        sid, _, path = p["id"].partition("/")
        if not path: raise Fail(-32602, "An id is <source>/<path>.", "bad_params")
        if sid not in active: raise Fail(-32004, "There's no source “%s” in the library." % sid, "not_found")
        arts = DATA["articles"].get(active[sid]["file"], {})
        if path in DATA.get("pdfs", []): raise Fail(-32005, "“%s” is a PDF, not text." % path, "not_text")
        entry = next((k for k in arts if k.lower() == path.lower()), None)
        if entry is None: raise Fail(-32004, "There's no article “%s” in %s." % (path, active[sid]["title"]), "not_found")
        a = arts[entry]
        n = p.get("length", 8000)
        out = {"id": sid + "/" + entry, "title": a["title"], "source": active[sid]["title"], "source_id": sid, "sections": list(a["sections"])}
        text = a["text"]
        if p.get("section"):
            s = next((k for k in a["sections"] if k.lower() == p["section"].lower()), None)
            out["section"], out["section_found"] = s or p["section"], s is not None
            if s: text = a["sections"][s]
        out["text"] = text[:n]
        if len(text) > n: out["total"] = len(text)
        return out
    raise Fail(-32601, "Unknown method.", "no_method")
def handle(msg):
    m, mid, p = msg.get("method"), msg.get("id"), msg.get("params") or {}
    if os.path.exists(os.path.join(CTL, "silent")):
        silent[0] = True
        try: os.rename(os.path.join(CTL, "silent"), os.path.join(CTL, "silent.used"))
        except OSError: pass
    if silent[0]: return
    if m in ("open", "search", "passages", "read"): log({"pid": os.getpid(), "id": mid, "method": m, "params": p})
    if m == "notifications/cancelled": log({"pid": os.getpid(), "cancelled": p.get("requestId")})
    if mid is None: return
    try:
        if m == "initialize": r = {"protocolVersion": "2025-06-18", "serverInfo": {"name": "lantern-zim", "version": "0.1.0"}, "capabilities": {}, "protocol": 1, "libzim": "9.8.2"}
        elif m == "ping": r = {}
        else: r = call(m, p)
        send({"jsonrpc": "2.0", "id": mid, "result": r})
    except Fail as e:
        send({"jsonrpc": "2.0", "id": mid, "error": {"code": e.code, "message": e.message, "data": {"reason": e.reason}}})
for line in sys.stdin:
    try: msg = json.loads(line)
    except ValueError: continue
    threading.Thread(target=handle, args=(msg,), daemon=True).start()
os._exit(0)  # stdin closed: the bridge has gone or is stopping it
ZIMEOF
chmod +x "$LIBF/lantern-zim"

cat >"$WORK/library_fake.py" <<'PYEOF'
import sys; sys.path.insert(0, sys.argv[4]); from libcommon import *
DIR, PORT, LIBF = sys.argv[1], int(sys.argv[2]), sys.argv[3]
CTL = os.path.join(LIBF, "ctl"); ZIMS = os.path.normpath(os.path.join(LIBF, "zims"))
def touch(name, value=""): open(os.path.join(CTL, name), "w").write(value)
def rm(name):
    try: os.remove(os.path.join(CTL, name))
    except FileNotFoundError: pass
def calls():
    try: return [json.loads(l) for l in open(os.path.join(CTL, "calls.log"))]
    except FileNotFoundError: return []
def server_pid():
    try: pids = [int(p) for p in open(os.path.join(CTL, "pids")).read().split()]
    except FileNotFoundError: return []
    return [p for p in pids if subprocess.run(["kill", "-0", str(p)], capture_output=True).returncode == 0]
def wait_restart(old, timeout=20):
    t0 = time.time()
    while time.time() - t0 < timeout:
        now = server_pid()
        if now and now != old and library(DIR)["state"] == "ready": return now
        time.sleep(0.3)
    return server_pid()
def search(q, **kw): return https(PORT, "POST", "/lantern/v1/library/search", {"query": q, **kw}, token=token)
def read(id, **kw): return https(PORT, "POST", "/lantern/v1/library/read", {"id": id, **kw}, token=token)
wait_bridge(DIR)
token = pair(DIR, PORT)

# No folder.
_, st = admin(DIR, "GET", "/status")
l = library(DIR)
check(st["version"] == "0.5.0" and l["state"] == "none" and l["sources"] == [] and l["waiting"] == 0 and "homebrew" not in l, f"bridge {st['version']}, no folder: {l['state']}")
code, cat = https(PORT, "GET", "/lantern/v1/models", token=token)
check(code == 200 and cat.get("library", {}).get("state") == "none", "the catalog has the library: none")
code, e = search("frostbite")
check(code == 503 and e["error"]["code"] == "library_unavailable" and e["error"]["message"].endswith("."), f"search with no library: {code} {e['error'].get('code')} ({e['error']['message']})")
code, e = admin(DIR, "PUT", "/library/folder", {"path": os.path.join(LIBF, "nowhere")})
check(code == 400, f"a folder that isn't there: {code} ({e['error']['message']})")
code, e = admin(DIR, "PUT", "/library/folder", {"path": "relative/zims"})
check(code == 400, "a relative path: 400")

# The helper missing from this build: failed, saying so. Then there.
code, l = admin(DIR, "PUT", "/library/folder", {"path": ZIMS})
check(code == 202 and l["folder"] == "zims" and l["path"] == ZIMS, f"folder chosen: 202, {l['state']}")
l = wait_state(DIR, "failed", 15)
check(l["state"] == "failed" and "missing" in l["message"], f"no helper: {l['state']} ({l['message']})")
os.symlink(os.path.join(LIBF, "lantern-zim"), os.path.join(LIBF, "bin-lantern-zim"))
admin(DIR, "POST", "/library/restart")
l = wait_state(DIR, "ready", 15)
check(l["state"] == "ready" and l["server"] == "0.1.0", f"Restart with the helper there: {l['state']}, lantern-zim {l['server']}")

# The sources, in search order.
ids = [(s["id"], s["searched"], s["search"]) for s in l["sources"]]
want = [("urban-prepper_en_all", True, "full"), ("mdwiki_en_all", True, "full"), ("wikipedia_en_medicine", True, "full"),
        ("gutenberg_mul_all", True, "titles"), ("wikipedia_en_all", True, "full"), ("wikipedia_en_all", False, "full"),
        ("stackoverflow.com_en_all", True, "full"), ("broken", False, "none")]
check(ids == want, f"sources in search order: {ids}")
wp = [s for s in l["sources"] if s["id"] == "wikipedia_en_all"]
check(wp[0]["date"] == "2026-08-25" and wp[1].get("duplicate") and wp[1]["file"] == "wikipedia_en_all_nopic_2026-06.zim" and wp[0]["pages"] == 10923207,
      "the newest Wikipedia searched, the older copy listed after it, not searched")
code, cat = https(PORT, "GET", "/lantern/v1/models", token=token)
dl = cat["library"]
check(dl["state"] == "ready" and dl["folder"] == "zims" and "path" not in dl and all("file" not in s for s in dl["sources"]),
      "devices see the folder's name, never a path or a file")
code, dl2 = https(PORT, "GET", "/lantern/v1/library", token=token)
check(code == 200 and dl2 == dl, "GET /lantern/v1/library: the same object")

# A search: the archives given in search order, the duplicate and the unreadable one never.
code, r = search("frostbite treatment")
got = [(h["id"], h["source"]) for h in r["results"]] if code == 200 else []
check(got == [("mdwiki_en_all/Frostbite", "MDWiki Medical Encyclopedia"), ("wikipedia_en_medicine/Cold_injury", "WikiMed Medical Encyclopedia"),
              ("wikipedia_en_all/Frostbite_(band)", "Wikipedia"), ("mdwiki_en_all/Trench_foot", "MDWiki Medical Encyclopedia"),
              ("stackoverflow.com_en_all/questions/9/cold", "Stack Overflow")], f"search: the helper's order, ids <archive>/<path>, sources by title: {got}")
check(r["searched"] == 6 and set(r) == {"results", "searched"} and set(r["results"][0]) == {"id", "title", "source", "excerpt"}, f"searched {r['searched']}; no skipped, source_id or score")
p = [c for c in calls() if c.get("method") == "search"][-1]["params"]
check(p == {"query": "frostbite treatment", "limit": 5, "excerpt": 500}, f"the helper asked {p}")
o = [c for c in calls() if c.get("method") == "open"][-1]["params"]
check(o == {"folder": ZIMS, "settle": 60}, f"the folder opened with {o}")
code, r = search("frostbite treatment", limit=2, excerpt=60)
check(code == 200 and len(r["results"]) == 2 and all(len(h["excerpt"]) <= 60 for h in r["results"]), "limit 2, excerpt 60: passed on")
search("frostbite treatment", excerpt=5000)
p = [c for c in calls() if c.get("method") == "search"][-1]["params"]
check(p["excerpt"] == 2000, f"excerpt 5000 asked: the helper's 2000 at most ({p['excerpt']})")
code, r = search("frostbite treatment", question="my toes are numb", length=8000)
p = [c for c in calls() if c.get("method") == "passages"][-1]["params"]
check(code == 200 and r.get("passages") is True and len(r["results"]) == 3 and r["results"][0]["excerpt"].startswith("PASSAGE ")
      and p == {"query": "frostbite treatment", "question": "my toes are numb", "length": 8000}, f"with a length: passages, picked for the question ({p})")
c = Unix(DIR, timeout=10); c.request("POST", "/library/install"); code = c.getresponse().status
check(code in (404, 405), f"POST /library/install is gone: {code}")
code, r = search("Moby Dick")
check(code == 200 and r["results"][:1] and r["results"][0]["id"] == "gutenberg_mul_all/index/book_2489", "Gutenberg, by title")
code, r = search("nothing like this")
check(code == 200 and r["results"] == [], "no results: 200, empty")
code, e = search("  ")
check(code == 400 and e["error"]["code"] == "bad_request", "no query: 400")
code, _ = https(PORT, "POST", "/lantern/v1/library/search", {"query": "frostbite"})
code2, _ = https(PORT, "POST", "/lantern/v1/library/read", {"id": "x/y"})
check(code == 401 and code2 == 401, "no token: 401")

# Reads.
code, a = read("wikipedia_en_medicine/Frostbite")
check(code == 200 and a["title"] == "Frostbite" and a["source"] == "WikiMed Medical Encyclopedia" and a["sections"] == ["Signs and symptoms", "Treatment", "Prognosis"]
      and len(a["text"]) == 8000 and a["total"] == 9600, f"read: {len(a.get('text', ''))} of {a.get('total')} characters, sections {a.get('sections')}")
code, a = read("wikipedia_en_medicine/frostbite", section="treatment", length=200)
p = [c for c in calls() if c.get("method") == "read"][-1]["params"]
check(code == 200 and a["id"] == "wikipedia_en_medicine/Frostbite" and a["text"].startswith("Rewarm") and a["total"] > 200
      and p == {"id": "wikipedia_en_medicine/frostbite", "section": "treatment", "length": 200} and "section_found" not in a,
      f"a section, the entry's own path in the id: {a.get('id')}, {a.get('text', '')[:20]!r}, total {a.get('total')}")
code, a = read("wikipedia_en_medicine/Frostbite", section="Prognosis")
check(code == 200 and a["text"] == "Mostly good." and "total" not in a, "a short section: no total")
code, e = read("wikipedia_en_medicine/Frostbite", section="Etymology")
check(code == 404 and e["error"]["code"] == "not_found" and e["error"]["sections"] == ["Signs and symptoms", "Treatment", "Prognosis"]
      and e["error"]["message"] == "“Frostbite” has no section “Etymology”.", f"a missing section: 404, error.sections, a sentence: {e['error']}")
code, e = read("wikipedia_en_medicine/Nothing_here")
check(code == 404 and e["error"]["code"] == "not_found" and "sections" not in e["error"] and e["error"]["message"] == "There's no article “Nothing_here” in WikiMed Medical Encyclopedia.",
      f"an unknown entry: 404 ({e['error']['message']})")
code, e = read("nosuch_archive/Frostbite")
check(code == 404 and e["error"]["code"] == "not_found", "an unknown archive: 404")
code, e = read("wikipedia_en_medicine/Field_manual.pdf")
check(code == 404 and e["error"]["code"] == "not_found" and "PDF" in e["error"]["message"], f"not text: 404 ({e['error']['message']})")
n = len(calls())
for bad in ("wikipedia_en_medicine/../../../etc/hosts", "wikipedia_en_medicine//etc/hosts", "wikipedia_en_medicine/a/../../x", "wikipedia_en_medicine"):
    code, e = read(bad)
    check(code == 404, f"{bad}: {code}")
check(len(calls()) == n, "those never reach the helper")

# Files added and removed; a file still being written waits.
vet = os.path.join(ZIMS, "wikivet.net_en_all_maxi_2026-07a.zim")
open(vet, "wb").write(b"\0" * 500)
time.sleep(6); library(DIR); time.sleep(1.5)
check("wikivet.net_en_all" not in [s["id"] for s in library(DIR)["sources"]], "a file modified in the last minute waits")
os.utime(vet, (time.time() - 3600, time.time() - 3600))
time.sleep(5.5); library(DIR); time.sleep(1.5)
l = library(DIR)
check([s["id"] for s in l["sources"]][:2] == ["urban-prepper_en_all", "wikivet.net_en_all"] and l["state"] == "ready", f"then it's listed, in its place by pages: {[s['id'] for s in l['sources']][:3]}")
pid_before = server_pid()
code, r = search("parvo")
check(r["results"] and r["results"][0]["id"] == "wikivet.net_en_all/Parvovirus" and server_pid() == pid_before, "and searched, without a restart")
os.remove(vet)
time.sleep(5.5); library(DIR); time.sleep(1.5)
check("wikivet.net_en_all" not in [s["id"] for s in library(DIR)["sources"]], "a file removed drops out")

# The folder gone, and back; no access; empty.
os.rename(ZIMS, ZIMS + "-away")
l = wait_state(DIR, "folder_missing", 15)
check(l["state"] == "folder_missing" and "“zims” isn't there" in l["message"] and l["sources"] == [], f"folder gone: {l['message']}")
os.rename(ZIMS + "-away", ZIMS)
check(wait_state(DIR, "ready", 15)["state"] == "ready", "back: ready")
os.chmod(ZIMS, 0)
l = wait_state(DIR, "no_access", 15)
check(l["state"] == "no_access" and "isn't allowed to read" in l["message"], f"no access: {l['message']}")
os.chmod(ZIMS, 0o755)
wait_state(DIR, "ready", 15)
admin(DIR, "PUT", "/library/folder", {"path": os.path.join(LIBF, "empty-folder")})
l = wait_state(DIR, "empty", 15)
check(l["state"] == "empty" and "No ZIM files" in l["message"] and l["waiting"] == 0, f"an empty folder: {l['message']}")
# A folder whose only ZIM is still being copied: empty, saying so, with the count.
copying = os.path.join(LIBF, "copying")
os.makedirs(copying, exist_ok=True)
open(os.path.join(copying, "wikivet.net_en_all_maxi_2026-07a.zim"), "wb").write(b"\0" * 500)
admin(DIR, "PUT", "/library/folder", {"path": copying})
l = wait_state(DIR, "empty", 15)
check(l["waiting"] == 1 and l["message"] == "1 file in “copying” is still copying.", f"a file still copying: waiting {l['waiting']}, {l['message']!r}")
os.utime(os.path.join(copying, "wikivet.net_en_all_maxi_2026-07a.zim"), (time.time() - 3600, time.time() - 3600))
l = wait_state(DIR, "ready", 15, "copied")
check(l["waiting"] == 0 and [s["id"] for s in l["sources"]] == ["wikivet.net_en_all"], f"copied: ready, waiting {l['waiting']}")
admin(DIR, "PUT", "/library/folder", {"path": ZIMS})
wait_state(DIR, "ready", 15)

# On demand: with nothing asked for IDLE (10 s here), the helper stops, the library stays ready
# with its sources, and nothing in the folder is held open. The app's polling (a look every 2 s
# here) doesn't keep it running. A search starts it again and is answered.
def wait_stopped(timeout=25):
    t0 = time.time()
    while time.time() - t0 < timeout:
        library(DIR)  # polled, as the Mac app does
        if not server_pid(): return True
        time.sleep(0.5)
    return False
before = library(DIR)
t0 = time.time()
stopped = wait_stopped()
l = library(DIR)
check(stopped and time.time() - t0 >= 8, f"idle: the helper stopped after {time.time() - t0:.0f} s, polled all along")
check(l["state"] == "ready" and l["sources"] == before["sources"], f"idle: still {l['state']} with its {len(l['sources'])} sources")
held = subprocess.run(["lsof", "+D", ZIMS], capture_output=True, text=True).stdout.strip()
check(not held, "idle: nothing in the folder held open" + (f": {held}" if held else ""))
code, cat = https(PORT, "GET", "/lantern/v1/models", token=token)
check(cat["library"]["state"] == "ready" and len(cat["library"]["sources"]) == len(before["sources"]) and not server_pid(), "idle: devices see it ready, no helper started")
t0 = time.time()
code, r = search("frostbite treatment")
check(code == 200 and len(r["results"]) == 5 and server_pid(), f"a search on an idle library starts the helper: {code} in {time.time() - t0:.2f} s")
code, a = read("wikipedia_en_medicine/Frostbite", section="Prognosis")
check(code == 200 and a["text"] == "Mostly good.", "and reads")
# While stopped, the folder is only looked at: gone, then back.
check(wait_stopped(), "idle again")
os.rename(ZIMS, ZIMS + "-away")
l = wait_state(DIR, "folder_missing", 15, "gone while idle")
check(l["sources"] == [] and not server_pid(), f"gone while idle: folder_missing, no helper started ({l['message']})")
os.rename(ZIMS + "-away", ZIMS)
l = wait_state(DIR, "ready", 15, "back while idle")
check(len(l["sources"]) == len(before["sources"]), f"back: the helper opened it again ({len(l['sources'])} sources)")
n = len([c for c in calls() if c.get("method") == "open"])
time.sleep(5); [library(DIR) for _ in range(3)]
check(len([c for c in calls() if c.get("method") == "open"]) == n, "nothing changed: polling opens nothing")

# Slow is not dead: a search or read past its deadline is 504; a busy helper (answering pings) is
# left alone.
pid = server_pid()
touch("hang-search", "9")
t0 = time.time()
code, e = search("frostbite treatment")
check(code == 504 and e["error"]["code"] == "library_slow" and time.time() - t0 < 7, f"a search overrunning its deadline: {code} after {time.time() - t0:.1f} s")
time.sleep(0.5)
check(any(c.get("cancelled") for c in calls()), "the late call cancelled (notifications/cancelled)")
rm("hang-search")
touch("hang-read", "14")
t0 = time.time()
code, e = read("wikipedia_en_medicine/Frostbite")
check(code == 504 and e["error"]["code"] == "library_slow" and time.time() - t0 < 11, f"a slow read: {code} after {time.time() - t0:.1f} s")
time.sleep(6)  # past the silence allowed (4 s here): pings keep a busy helper alive
rm("hang-read")
check(server_pid() == pid and library(DIR)["state"] == "ready", "and the helper was left alone")

# A silent helper (answers nothing, not even a ping) is killed and started again.
touch("silent")
t0 = time.time()
code, e = search("frostbite treatment")
check(code in (503, 504), f"a silent helper: search {code} ({e['error']['message']})")
new = wait_restart(pid)
check(new and new != pid and library(DIR)["state"] == "ready", f"killed after its silence and started again ({time.time() - t0:.1f} s): pid {pid} → {new}")
code, r = search("frostbite treatment")
check(code == 200 and len(r["results"]) == 5, "it answers again")

# Killed: started again.
pid = server_pid()
subprocess.run(["kill", "-9", str(pid[0])])
wait_restart(pid)
check(server_pid() and server_pid() != pid and library(DIR)["state"] == "ready", f"killed: started again ({pid} → {server_pid()})")

# Folder forgotten: the helper stops.
code, l = admin(DIR, "PUT", "/library/folder", {"path": ""})
time.sleep(3)
check(code == 202 and library(DIR)["state"] == "none" and server_pid() == [], "folder forgotten: none, no helper")
admin(DIR, "PUT", "/library/folder", {"path": ZIMS})
wait_state(DIR, "ready", 15)
finish()
PYEOF

server_pids_alive() { local n=0; for p in $(cat "$LIBF/ctl/pids" 2>/dev/null); do kill -0 "$p" 2>/dev/null && n=$((n+1)); done; echo $n; }

echo "== the library: bridge on :$LIB_PORT with a stand-in lantern-zim"
lib_bridge "$WORK/libbridge" "$LIB_PORT" LANTERN_ZIM_BIN="$LIBF/bin-lantern-zim" LANTERN_LIBRARY_SILENCE=4s LANTERN_LIBRARY_IDLE=10s LANTERN_LIBRARY_LOOK=2s
"$PY" -I "$WORK/library_fake.py" "$WORK/libbridge" "$LIB_PORT" "$LIBF" "$WORK" || { tail -30 "$WORK/libbridge/bridge.log"; exit 1; }

# SIGTERM: the helper goes with the bridge. SIGKILL: it exits when its stdin closes.
kill "$LIB_PID"; wait "$LIB_PID" 2>/dev/null || true
sleep 0.5
[ "$(server_pids_alive)" = 0 ] && echo "ok    the bridge stopped: no helper left" || { echo "FAIL  a helper outlived the bridge"; exit 1; }
lib_bridge "$WORK/libbridge" "$LIB_PORT" LANTERN_ZIM_BIN="$LIBF/bin-lantern-zim" LANTERN_LIBRARY_SILENCE=4s LANTERN_LIBRARY_IDLE=10s LANTERN_LIBRARY_LOOK=2s
for _ in $(seq 50); do [ "$(server_pids_alive)" = 1 ] && grep -q "library: ready" "$WORK/libbridge/bridge.log" && break; sleep 0.2; done
[ "$(server_pids_alive)" = 1 ] && echo "ok    started again with the bridge, on the folder kept in settings.json" || { echo "FAIL  no helper after the bridge started again"; exit 1; }
kill -9 "$LIB_PID"; wait "$LIB_PID" 2>/dev/null || true
sleep 1
[ "$(server_pids_alive)" = 0 ] && echo "ok    the bridge killed: the helper exited with its stdin closed" || { echo "FAIL  a helper outlived a killed bridge"; exit 1; }
fi

if [ "$LIB_MODE" = "--library" ]; then
REAL="$WORK/libreal"
LIB_PORT=$((PORT + 7))
[ -d "$LIB_FOLDER" ] || { echo "library e2e: no folder at $LIB_FOLDER"; exit 1; }
cat >"$WORK/library_real.py" <<'EOF'
import sys; sys.path.insert(0, sys.argv[4]); from libcommon import *
DIR, PORT, FOLDER = sys.argv[1], int(sys.argv[2]), sys.argv[3]
HOME = os.path.expanduser("~")
before = {"folder": listing(FOLDER), **{d: listing(os.path.join(HOME, d), 3) for d in (".cache", ".local", ".config")}}
wait_bridge(DIR)
token = pair(DIR, PORT)
t0 = time.time()
l = wait_state(DIR, "ready", 120, "started")
check(l["state"] == "ready" and l["server"], f"ready in {time.time() - t0:.1f} s: lantern-zim {l['server']}, {len(l['sources'])} files")
for s in l["sources"]:
    print(f"      {s['id']:<36} {s['search']:<6} {'searched' if s['searched'] else 'not searched'} {s['pages']:>9} pages {s['bytes'] / 1e9:6.1f} GB {s['date']}")
searched = [s for s in l["sources"] if s["searched"]]
dups = [s for s in l["sources"] if s.get("duplicate")]
check(len(searched) == len({s["id"] for s in l["sources"] if s["search"] != "none"}) and all(d["file"] != max([x for x in l["sources"] if x["id"] == d["id"]], key=lambda x: x["date"])["file"] for d in dups),
      f"{len(searched)} of {len(l['sources'])} searched, one edition per name (older copies: {[d['file'] for d in dups]})")
def search(q, **kw):
    t = time.time()
    code, r = https(PORT, "POST", "/lantern/v1/library/search", {"query": q, **kw}, token=token)
    r = r if code == 200 else {"results": [], "searched": 0}
    print(f"      “{q}” ({time.time() - t:.2f} s, {r['searched']} searched):")
    for h in r["results"]: print(f"        {h['source'][:30]:<30} {h['title'][:50]:<50} {h['excerpt'][:60]!r}")
    return code, r, time.time() - t
code, r, dt = search("frostbite treatment")
srcs = [h["source"] for h in r["results"]]
titles = [h["title"].lower() for h in r["results"]]
check(code == 200 and titles[:1] == ["frostbite"] and srcs[0] in {"MDWiki Medical Encyclopedia", "WikiMed Medical Encyclopedia"} and titles.count("frostbite") == 1 and dt < 3,
      f"frostbite treatment: a specialist's Frostbite first, only one Frostbite, {dt:.2f} s")
code, r, dt = search("Moby Dick")
check(any(h["source"] == "Project Gutenberg Library" and "moby" in h["title"].lower() for h in r["results"]), "Moby Dick: the book, by title, in Gutenberg")
code, r, dt = search("swift actor reentrancy")
check(r["results"][:1] and r["results"][0]["source"] == "Stack Overflow", "swift actor reentrancy: Stack Overflow first")
code, r, dt = search("tourniquet")
check(r["results"][:1] and r["results"][0]["title"] == "Tourniquet" and r["results"][0]["source"] == "MDWiki Medical Encyclopedia"
      and not any(h["source"] in ("Urban Prepper", "Canadian prepper", "Stack Overflow") for h in r["results"]),
      "tourniquet: MDWiki's Tourniquet first, no prepper video or Stack Overflow in the five")
t = time.time()
code, a = https(PORT, "POST", "/lantern/v1/library/read", {"id": "wikipedia_en_medicine/Frostbite", "section": "Treatment"}, token=token)
check(code == 200 and "rewarm" in a["text"].lower() and "content_offset" not in a["text"], f"read Frostbite › Treatment ({time.time() - t:.2f} s): {a.get('text', '')[:80]!r}")
code, a = https(PORT, "POST", "/lantern/v1/library/read", {"id": "wikipedia_en_medicine/Frostbite"}, token=token)
check(code == 200 and a.get("total", 0) > 8000 and len(a["text"]) <= 8000 and "Treatment" in a["sections"] and "Content truncated" not in a["text"],
      f"read Frostbite: {len(a.get('text', ''))} of {a.get('total')} characters, sections {a.get('sections')}")
code, a = https(PORT, "POST", "/lantern/v1/library/read", {"id": "wikipedia_en_medicine/frostbite", "section": "treatment"}, token=token)
check(code == 200 and a["id"] == "wikipedia_en_medicine/Frostbite", "a wrong-case id and section still land")
code, e = https(PORT, "POST", "/lantern/v1/library/read", {"id": "wikipedia_en_medicine/../../.zshrc"}, token=token)
check(code == 404, "../ refused")
pids = subprocess.run(["pgrep", "-f", "^" + re.escape(os.environ["LANTERN_ZIM_BIN"])], capture_output=True, text=True).stdout.split()
rss = max([int(subprocess.run(["ps", "-o", "rss=", "-p", p], capture_output=True, text=True).stdout.strip() or 0) for p in pids] or [0]) / 1024
check(0 < rss < 400, f"the helper's memory: {rss:.0f} MB")
# Idle (5 s here): the helper stops, nothing in the folder stays open, a search starts it again.
t0 = time.time()
while subprocess.run(["pgrep", "-f", "^" + re.escape(os.environ["LANTERN_ZIM_BIN"])], capture_output=True).returncode == 0 and time.time() - t0 < 30:
    library(DIR); time.sleep(0.5)
held = subprocess.run(["lsof", "+D", FOLDER], capture_output=True, text=True).stdout.strip()
l = library(DIR)
check(time.time() - t0 < 30 and not held and l["state"] == "ready" and len(l["sources"]) == len(searched) + len(dups) + len([s for s in l["sources"] if s["search"] == "none"]),
      f"idle: the helper stopped, nothing in {FOLDER} held open, still ready with {len(l['sources'])} sources" + (f": {held}" if held else ""))
code, r, dt = search("tourniquet")
check(code == 200 and r["results"] and r["results"][0]["title"] == "Tourniquet" and dt < 3, f"a search after idle starts it again: {dt:.2f} s")
json.dump(before, open(os.path.join(DIR, "before.json"), "w"))
finish()
EOF
cat >"$WORK/library_unchanged.py" <<'EOF'
import sys; sys.path.insert(0, sys.argv[3]); from libcommon import *
DIR, FOLDER = sys.argv[1], sys.argv[2]
HOME = os.path.expanduser("~")
before = {k: [tuple(x) for x in v] for k, v in json.load(open(os.path.join(DIR, "before.json"))).items()}
after = {"folder": listing(FOLDER), **{d: listing(os.path.join(HOME, d), 3) for d in (".cache", ".local", ".config")}}
check(before["folder"] == after["folder"], f"{FOLDER} unchanged: {len(after['folder']) - 1} entries, names, sizes and modified times")
for d in (".cache", ".local", ".config"):
    new = sorted(set(x[0] for x in after[d]) - set(x[0] for x in before[d]))
    check(not new, f"nothing new in ~/{d}" + (f": {new}" if new else ""))
finish()
EOF
[ -n "${LANTERN_ZIM_BIN:-}" ] && [ -x "$LANTERN_ZIM_BIN" ] || { echo "library e2e: set LANTERN_ZIM_BIN to a built lantern-zim (Packages/ZimKit)"; exit 1; }
export LANTERN_ZIM_BIN
echo "== the real library: $LANTERN_ZIM_BIN in a bridge on :$LIB_PORT, reading $LIB_FOLDER"
lib_bridge "$REAL" "$LIB_PORT" LANTERN_LIBRARY_FOLDER="$LIB_FOLDER" LANTERN_LIBRARY_IDLE=5s
"$PY" -I "$WORK/library_real.py" "$REAL" "$LIB_PORT" "$LIB_FOLDER" "$WORK" || { tail -30 "$REAL/bridge.log" "$REAL/library.log"; exit 1; }
kill "$LIB_PID"; wait "$LIB_PID" 2>/dev/null || true
sleep 0.5
if pgrep -f "^$LANTERN_ZIM_BIN" >/dev/null; then echo "FAIL  the helper outlived the bridge"; exit 1; fi
echo "ok    the bridge stopped: no helper left"
"$PY" -I "$WORK/library_unchanged.py" "$REAL" "$LIB_FOLDER" "$WORK" || exit 1
fi

if [ "$LIB_MODE" = "--remount" ]; then
# A drive pulled and plugged back in, with the real helper: a disk image (APFS) holding a copy of
# the smallest ZIM in LIB_FOLDER (read only; the copy keeps its modified time, then is dated in
# the future, which must count as settled), attached, force-detached and attached again at the
# same mount point. First the helper alone (an I/O error reopens the archive; a folder gone
# closes every archive), then through a bridge (an idle helper holds nothing, so a plain eject
# works; the library follows the drive away and back; a search after a forced eject and replug).
[ -n "${LANTERN_ZIM_BIN:-}" ] && [ -x "$LANTERN_ZIM_BIN" ] || { echo "library e2e: set LANTERN_ZIM_BIN to a built lantern-zim (Packages/ZimKit)"; exit 1; }
export LANTERN_ZIM_BIN
SMALL=$(ls -S "$LIB_FOLDER"/*.zim | tail -1)
[ -f "$SMALL" ] || { echo "library e2e: no ZIM in $LIB_FOLDER"; exit 1; }
SIZE_MB=$(( $(stat -f %z "$SMALL") / 1048576 + 64 ))
RM="$WORK/remount"
mkdir -p "$RM/mnt"
hdiutil create -quiet -size "${SIZE_MB}m" -fs APFS -volname LanternRemountE2E "$RM/drive.dmg"
DISK=$(hdiutil attach -nobrowse -mountpoint "$RM/mnt" "$RM/drive.dmg" | awk 'NR==1 {print $1}')
mkdir "$RM/mnt/zims"
cp -p "$SMALL" "$RM/mnt/zims/"
touch -t 203001010000 "$RM/mnt/zims/$(basename "$SMALL")"
hdiutil detach -quiet "$DISK"
echo "== a drive pulled and plugged back in: $(basename "$SMALL") on a ${SIZE_MB} MB disk image"
cat >"$WORK/library_remount.py" <<'EOF'
import sys; sys.path.insert(0, sys.argv[4]); from libcommon import *
import re, select
RM, PORT, BIN = sys.argv[1], int(sys.argv[2]), sys.argv[3]
IMG, MNT = os.path.join(RM, "drive.dmg"), os.path.join(RM, "mnt")
ZIMS = os.path.join(MNT, "zims")
def attach():
    out = subprocess.run(["hdiutil", "attach", "-nobrowse", "-mountpoint", MNT, IMG], capture_output=True, text=True, check=True).stdout
    return out.split()[0]
def detach(disk, force=True):
    return subprocess.run(["hdiutil", "detach", disk] + (["-force"] if force else []), capture_output=True, text=True)
def held():
    return subprocess.run(["lsof", "+D", MNT], capture_output=True, text=True).stdout.strip()

class Helper:
    def __init__(self):
        self.p = subprocess.Popen([BIN], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.n = 0
    def call(self, method, params=None):
        self.n += 1
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params or {}}) + "\n"); self.p.stdin.flush()
        r, _, _ = select.select([self.p.stdout], [], [], 60)
        msg = json.loads(self.p.stdout.readline())
        return msg.get("result"), msg.get("error")
    def close(self):
        self.p.stdin.close(); self.p.wait(5)

QUERY = None
disk = attach()
try:
    # 1. The helper alone.
    h = Helper()
    h.call("initialize")
    lib, err = h.call("open", {"folder": ZIMS, "settle": 60})
    src = lib and lib["sources"][0]
    check(lib and len(lib["sources"]) == 1 and lib["waiting"] == [] and src["searched"], f"a file dated in the future has settled: {lib and lib['waiting']}, {src and src['id']}")
    full = src and src["search"] == "full"
    QUERY = (src["title"] or src["id"]).split()[0] if src else "a"
    res, err = h.call("search", {"query": QUERY, "limit": 3})
    hits = res["results"] if res else []
    check(bool(hits), f"search “{QUERY}”: {len(hits)} results ({'full text' if full else 'titles'})")
    first = hits[0]["id"] if hits else src["id"] + "/x"
    detach(disk); disk = attach()
    # Nothing asked before, so nothing comes from a cache: the dead descriptors are read.
    res, err = h.call("search", {"query": "horse", "limit": 3})
    check(res is not None and res["results"], f"forced eject and replug, no open: a new search reopens the archive ({err and err['message']})")
    last = hits[-1]["id"] if hits else first
    a, err = h.call("read", {"id": last, "length": 200})
    check(a is not None, f"and reads {last} ({err and err['message']})")
    detach(disk); disk = None
    _, err = h.call("open", {"folder": ZIMS, "settle": 60})
    check(err and err["data"]["reason"] == "folder_missing", f"the drive gone: open says folder_missing")
    _, err = h.call("search", {"query": QUERY})
    check(err and err["data"]["reason"] == "not_open", f"and every archive is closed: search says {err and err['data']['reason']}")
    disk = attach()
    lib, err = h.call("open", {"folder": ZIMS, "settle": 60})
    res, err2 = h.call("search", {"query": QUERY, "limit": 3})
    check(lib and len(lib["sources"]) == 1 and res and res["results"], f"plugged back: open and search ({err2 and err2['message']})")
    h.close()

    # 2. Through a bridge: idle after 4 s, the folder looked at every 1 s when asked.
    DIR = os.path.join(RM, "bridge")
    wait_bridge(DIR)
    token = pair(DIR, PORT)
    def search(q): return https(PORT, "POST", "/lantern/v1/library/search", {"query": q, "limit": 3}, token=token)
    def helper_pids(): return subprocess.run(["pgrep", "-f", "^" + re.escape(BIN)], capture_output=True, text=True).stdout.split()
    l = wait_state(DIR, "ready", 30)
    code, r = search(QUERY)
    check(code == 200 and r["results"], f"bridge: ready, search {code}")
    t0 = time.time()
    while helper_pids() and time.time() - t0 < 20: library(DIR); time.sleep(0.5)
    check(not helper_pids() and not held(), f"bridge idle: no helper, nothing on the drive held ({held()!r})")
    d = detach(disk, force=False)
    check(d.returncode == 0, "a plain eject works" + (f": {d.stderr.strip()}" if d.returncode else ""))
    disk = None if d.returncode == 0 else disk
    l = wait_state(DIR, "folder_missing", 10, "the drive ejected")
    check(l["state"] == "folder_missing" and l["sources"] == [], f"the library follows: {l['message']}")
    disk = disk or attach()
    l = wait_state(DIR, "ready", 15, "the drive back")
    code, r = search(QUERY)
    check(l["state"] == "ready" and code == 200 and r["results"], f"plugged back: ready, search {code}")
    detach(disk); disk = attach()  # forced, while the helper runs
    code, r = search(QUERY)
    check(code == 200 and r["results"], f"forced eject and replug with the helper running: search {code} {r if code != 200 else ''}")
finally:
    if disk: detach(disk)
finish()
EOF
lib_bridge "$RM/bridge" "$((PORT + 8))" LANTERN_LIBRARY_FOLDER="$RM/mnt/zims" LANTERN_LIBRARY_IDLE=4s LANTERN_LIBRARY_LOOK=1s
st=0
"$PY" -I "$WORK/library_remount.py" "$RM" "$((PORT + 8))" "$LANTERN_ZIM_BIN" "$WORK" || st=$?
kill "$LIB_PID"; wait "$LIB_PID" 2>/dev/null || true
mount | grep -q "$RM/mnt" && hdiutil detach -quiet -force "$RM/mnt"
[ $st = 0 ] || { tail -30 "$RM/bridge/bridge.log"; exit 1; }
fi
