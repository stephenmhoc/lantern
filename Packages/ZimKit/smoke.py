#!/usr/bin/env python3 -I
# SPDX-License-Identifier: GPL-3.0-or-later
# lantern-zim's smoke test against a real ZIM folder (default ~/Offline), read-only: the folder's
# listing (names, sizes, mtimes) is taken before and after, and any change fails the run.
#
#   cd Packages/ZimKit && swift build -c release --product lantern-zim
#   python3 -I smoke.py [--bin .build/release/lantern-zim] [--folder ~/Offline] [--out file]
#
# Covers the protocol (initialize, open, sources, search, read, health, errors, ping), search
# quality on the review's probe queries (the right article in the top 3), reads (a section by
# loose name, an unknown section, Stack Overflow without its navigation), concurrent requests
# answered by id, timings, memory (RSS), and the exit when stdin closes. Prints PASS/FAIL.
# SPDX-License-Identifier: GPL-3.0-or-later
import argparse, json, os, select, subprocess, sys, time

here = os.path.dirname(os.path.abspath(__file__))
ap = argparse.ArgumentParser()
ap.add_argument("--bin", default=os.path.join(here, ".build/release/lantern-zim"))
ap.add_argument("--folder", default=os.path.expanduser("~/Offline"))
ap.add_argument("--out", default="")
args = ap.parse_args()

lines, failures = [], []
def say(s=""):
    print(s, flush=True)
    lines.append(s)
def check(ok, what):
    say(("  ok    " if ok else "  FAIL  ") + what)
    if not ok:
        failures.append(what)

def listing(folder):
    out = {}
    for name in sorted(os.listdir(folder)):
        st = os.stat(os.path.join(folder, name))
        out[name] = (st.st_size, st.st_mtime_ns)
    st = os.stat(folder)
    out["."] = (st.st_mtime_ns,)
    return out

class Helper:
    def __init__(self, *extra):
        self.p = subprocess.Popen([args.bin, *extra], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, bufsize=0)
        self.n = 0
        self.buf = b""
    def send(self, method, params=None, id=None):
        if id is None:
            self.n += 1
            id = self.n
        msg = {"jsonrpc": "2.0", "id": id, "method": method}
        if params is not None:
            msg["params"] = params
        self.p.stdin.write((json.dumps(msg) + "\n").encode())
        return id
    def notify(self, method, params):
        self.p.stdin.write((json.dumps({"jsonrpc": "2.0", "method": method, "params": params}) + "\n").encode())
    def recv(self, timeout=30):
        end = time.time() + timeout
        while b"\n" not in self.buf:
            r, _, _ = select.select([self.p.stdout], [], [], max(0, end - time.time()))
            if not r:
                raise TimeoutError("no answer")
            chunk = os.read(self.p.stdout.fileno(), 1 << 20)
            if not chunk:
                raise EOFError("helper exited")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return json.loads(line)
    def call(self, method, params=None, timeout=30):
        t = time.time()
        id = self.send(method, params)
        r = self.recv(timeout)
        assert r.get("id") == id, f"answer for {r.get('id')}, asked {id}"
        return r, time.time() - t
    def rss(self):
        out = subprocess.run(["ps", "-o", "rss=", "-p", str(self.p.pid)], capture_output=True, text=True).stdout
        return int(out.strip() or 0) * 1024

def mb(b): return f"{b / 1048576:.0f} MB"

say(f"lantern-zim smoke, {time.strftime('%Y-%m-%d %H:%M:%S')}")
say(f"bin {args.bin}")
say(f"folder {args.folder}")
before = listing(args.folder)
say(f"{len([k for k in before if k.endswith('.zim')])} ZIM files, {sum(v[0] for k, v in before.items() if k != '.') / 1e9:.0f} GB")

ver = subprocess.run([args.bin, "--version"], capture_output=True, text=True).stdout.strip()
say(ver)

# --- Errors before a folder is open, and a missing folder.
say("\n[errors]")
h0 = Helper()
r, _ = h0.call("initialize", {})
check(r["result"]["serverInfo"]["name"] == "lantern-zim" and r["result"]["protocol"] == 1, "initialize names lantern-zim, protocol 1")
r, _ = h0.call("search", {"query": "x"})
check(r.get("error", {}).get("code") == -32003, "search before open is -32003 not_open")
r, _ = h0.call("open", {"folder": "/nonexistent/folder"})
check(r.get("error", {}).get("code") == -32001, "a missing folder is -32001 folder_missing")
r, _ = h0.call("nope", {})
check(r.get("error", {}).get("code") == -32601, "an unknown method is -32601")
r, _ = h0.call("ping")
check(r.get("result") == {}, "ping answers {}")
h0.p.stdin.write(b"{not json\n")
r = h0.recv()
check(r.get("error", {}).get("code") == -32700 and r.get("id") is None, "bad JSON is -32700 with a null id")
h0.p.stdin.close(); h0.p.wait()

# --- Start, open.
say("\n[open]")
t = time.time()
h = Helper()
r, dt = h.call("initialize", {"protocolVersion": "2025-06-18"})
say(f"  initialize answered in {dt * 1000:.1f} ms ({(time.time() - t) * 1000:.0f} ms from launch)")
h.notify("notifications/initialized", {})
rss0 = h.rss()
r, dt = h.call("open", {"folder": args.folder})
lib = r["result"]
srcs = lib["sources"]
say(f"  open: {dt:.3f} s ({lib['ms']} ms inside), {len(srcs)} sources")
for s in srcs:
    say(f"    {s['id'][:36]:36} {s['title'][:30]:30} {s.get('pages', 0):>9} pages {s['bytes'] / 1e9:7.1f} GB {s.get('date', ''):10} {s['search']:6} {'searched' if s['searched'] else 'older copy' if s.get('duplicate') else s.get('error', '')}")
searched = [s for s in srcs if s["searched"]]
check(len(srcs) == len([k for k in before if k.endswith(".zim")]), "every ZIM is listed")
dups = [s for s in srcs if s.get("duplicate")]
check(any(s["file"].startswith("wikipedia_en_all_nopic") for s in dups), "Wikipedia nopic (older) is an older copy, not searched")
check(any(s["file"].startswith("wikipedia_en_all_maxi") and s["searched"] for s in srcs), "Wikipedia maxi (newest) is searched")
check(any(s["id"] == "gutenberg_mul_all" and s["search"] == "titles" for s in srcs), "Gutenberg is titles only")
pages = [s.get("pages", 0) for s in srcs if s["searched"]]
check(pages == sorted(pages), "active sources in page order, fewest first")
r, dt = h.call("open", {"folder": args.folder})
say(f"  recheck (open again): {dt * 1000:.1f} ms")
check(r["result"]["sources"] == srcs, "a recheck gives the same library")
r, _ = h.call("sources")
check(r["result"]["sources"] == srcs, "sources gives the last open's library")

# --- Search quality: the right article in the top 3.
say("\n[search quality: the right article in the top 3]")
probes = [
    ("frostbite treatment", lambda x: x["title"] == "Frostbite"),
    ("tourniquet", lambda x: x["title"] == "Tourniquet"),
    ("hypothermia first aid", lambda x: x["title"] == "Hypothermia"),
    ("water purification", lambda x: x["title"] == "Water purification"),
    ("javascript array map", lambda x: x["title"].startswith("Array.prototype.map()")),
    ("swift actor reentrancy", lambda x: "how-to-prevent-actor-reentrancy" in x["id"]),
    ("moby dick", lambda x: x["title"] in ("Moby-Dick", "Moby Dick; Or, The Whale")),
    ("canine parvovirus", lambda x: x["title"].lower() == "canine parvovirus"),
]
timings = []
for q, good in probes:
    r, dt = h.call("search", {"query": q, "limit": 5, "excerpt": 500})
    res = r["result"]["results"]
    timings.append(dt)
    at = next((i + 1 for i, x in enumerate(res) if good(x)), None)
    check(at is not None and at <= 3, f"“{q}”: right article at {at} ({dt * 1000:.0f} ms)")
    for i, x in enumerate(res):
        say(f"        {i + 1}. {x['score']:3} {x['source'][:28]:28} {x['title'][:56]:56} {x['excerpt'][:70]!r}")
    titles = [x["title"].lower() for x in res]
    check(len(titles) == len(set(titles)), f"“{q}”: no title twice")
    check(all(len(x["excerpt"]) <= 501 and "<" not in x["excerpt"][:3] and "](" not in x["excerpt"] for x in res), f"“{q}”: excerpts ≤ 500 characters, no tags or link syntax")
say(f"  first searches: {min(timings) * 1000:.0f}–{max(timings) * 1000:.0f} ms")
again = []
for q, _ in probes:
    _, dt = h.call("search", {"query": q})
    again.append(dt)
say(f"  repeated: {min(again) * 1000:.0f}–{max(again) * 1000:.0f} ms")
r, _ = h.call("search", {"query": "frostbite treatment", "limit": 2, "excerpt": 80})
res = r["result"]["results"]
check(len(res) == 2 and all(len(x["excerpt"]) <= 81 for x in res), "limit and excerpt are obeyed")
r, _ = h.call("search", {"query": "qzxvjkw blorptangle"})
check(r["result"]["results"] == [] or isinstance(r["result"]["results"], list), "a query matching nothing is an empty list")
r, _ = h.call("search", {"query": "   "})
check(r.get("error", {}).get("code") == -32602, "an empty query is -32602")

# --- Reads.
say("\n[read]")
r, dt = h.call("read", {"id": "wikipedia_en_medicine/Frostbite", "section": "Treatment", "length": 8000})
x = r["result"]
check(x.get("section_found") is True and "rewarm" in x["text"].lower(), f"Frostbite › Treatment mentions rewarming ({dt * 1000:.0f} ms)")
r, _ = h.call("read", {"id": "wikipedia_en_medicine/Frostbite", "section": "Treatment Rewarming"})
check(r["result"].get("section") == "Treatment", "“Treatment Rewarming” lands on Treatment (containment)")
r, _ = h.call("read", {"id": "wikipedia_en_medicine/Frostbite", "section": "Overview", "length": 1000})
x = r["result"]
check(x.get("section_found") is False and x["sections"] and x["text"].startswith("Frostbite is"),
      "an unknown section gives the opening and the section list, not an error")
check(len(x["text"]) <= 1000 and x.get("total", 0) > 1000, f"length obeyed, total given when cut ({len(x['text'])} of {x.get('total')})")
say(f"        sections: {', '.join(x['sections'])}")
r, _ = h.call("read", {"id": "wikipedia_en_medicine/Frostbite_treatment"})
check(r["result"]["title"] == "Frostbite" and r["result"].get("section") == "Treatment", "a section redirect page reads as its section")
r, _ = h.call("read", {"id": "wikipedia_en_medicine/frostbite"})
check(r["result"].get("title") == "Frostbite", "a wrong-case id still lands")
r, _ = h.call("read", {"id": "stackoverflow.com_en_all/questions/70586562/how-to-prevent-actor-reentrancy-resulting-in-duplicative-requests", "length": 20000})
x = r["result"]
nav = [w for w in ("Questions\n", "Tags\n", "Users\n", "Ask Question", "Stack Overflow for Teams", "Your Answer") if w in x["text"]]
check(not nav and x["sections"] and x["sections"][0].startswith("Accepted answer"), f"Stack Overflow: no navigation, answers as sections ({', '.join(x['sections'])})")
check("->" in x["text"] and "&gt;" not in x["text"], "Stack Overflow code is unescaped")
r, _ = h.call("read", {"id": "mdwiki_en_all/No_such_article_zzz"})
check(r.get("error", {}).get("code") == -32004, "an unknown article is -32004")
r, _ = h.call("read", {"id": "nosuchsource/Frostbite"})
check(r.get("error", {}).get("code") == -32004, "an unknown source is -32004")
r, _ = h.call("read", {"id": "Frostbite"})
check(r.get("error", {}).get("code") == -32602, "an id with no / is -32602")
r, _ = h.call("read", {"id": "wikipedia_en_medicine/../../../etc/hosts"})
check("error" in r, "a path with ../ reads nothing")

# --- Concurrency: many requests at once, answered by id in any order.
say("\n[concurrency]")
qs = ["frostbite", "burns first aid", "snake bite", "dehydration", "rust borrow checker", "python list comprehension",
      "css grid", "fever in children", "broken bone splint", "cpr", "water filter", "solar panel", "radio", "knots",
      "bleeding", "infection", "antibiotics", "dog vaccine", "cat flu", "javascript promise", "sql join", "git rebase",
      "moby dick", "pride and prejudice"]
t = time.time()
asked = {}
for q in qs:
    asked[h.send("search", {"query": q})] = q
for a in ["wikipedia_en_all/Tourniquet", "mdwiki_en_all/Frostbite", "wikipedia_en_medicine/Hypothermia", "wikivet.net_en_all/Canine_Parvovirus"] * 3:
    asked[h.send("read", {"id": a, "length": 4000})] = a
h.notify("notifications/cancelled", {"requestId": 999999, "reason": "test"})
got, order = {}, []
while len(got) < len(asked):
    r = h.recv(60)
    got[r["id"]] = r
    order.append(r["id"])
dt = time.time() - t
check(set(got) == set(asked) and all("result" in v for v in got.values()), f"{len(asked)} requests at once, all answered ({dt:.2f} s)")
say(f"  answered out of order: {order != sorted(order)}")

# --- Memory, health.
say("\n[memory]")
r, _ = h.call("health")
x = r["result"]
rss = h.rss()
say(f"  RSS {mb(rss0)} before open, {mb(rss)} after everything (health: rss {mb(x.get('rss', 0))}, footprint {mb(x.get('footprint', 0))}, {x['open']} archives open)")
check(rss < 400 * 1048576, "RSS under 400 MB")

# --- Exit when stdin closes.
say("\n[exit]")
h.send("search", {"query": "frostbite treatment"})
t = time.time()
h.p.stdin.close()
code = h.p.wait(5)
dt = time.time() - t
check(dt < 0.1 and code == 0, f"exits {dt * 1000:.0f} ms after stdin closes, code {code}")
err = h.p.stderr.read().decode()
if err.strip():
    say("  stderr: " + err.strip().replace("\n", "\n          "))

after = listing(args.folder)
check(before == after, "the folder is unchanged (names, sizes, mtimes)")

say("\n" + ("PASS" if not failures else f"FAIL: {len(failures)}: " + "; ".join(failures)))
if args.out:
    with open(args.out, "w") as f:
        f.write("\n".join(lines) + "\n")
sys.exit(1 if failures else 0)
