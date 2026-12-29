#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later

"""The library model eval: do a Mac's models call the library tools when they should?

Asks a model, through an OpenAI-compatible server (Splash, or a bridge's /v1), 12 fixed questions
with the exact tools the app offers (web_search, search_library, read_article), with thinking
minimal and high, and checks the first call of each reply:

  6 the library covers   -> search_library (or read_article)   passes at >= 5/6
  3 for the web          -> web_search                          passes at >= 2/3
  3 for neither          -> no call                             passes at 3/3

Then, with a library to search (--socket, a bridge's admin.sock), the full loop for the first two
library questions, as MacLink.stream runs it: tools offered until the 4th round, lookups answered
from the library (worded as LibraryLookup.modelText words them), at most 5 lookups. Passes when the
model looks something up, gets results, and answers within 4 rounds.

The tools come from the app itself, so the eval can't drift from it: a Debug build launched with
-dumpTools prints them (BridgeAPI.dumpToolsIfAsked). Either pass that output (--tools FILE) or let
the script launch the app in the simulator scripts/e2e.sh uses (--dump; the Debug app must be
installed there, as that script leaves it).

  scripts/library-eval.py --dump [--base http://127.0.0.1:8000] [--model ID]
      [--sources "MDWiki Medical Encyclopedia|WikiMed Medical Encyclopedia|…"]
      [--socket ~/Library/Application\\ Support/Lantern\\ Dev/Bridge/admin.sock]
      [--efforts minimal,high]

Rerun for each catalog model with tools (switch the Mac's model in between), and whenever a
description or the catalog's models change. Prints PASS/FAIL per model and effort; exits 1 on any
FAIL.
"""
import argparse
import http.client
import json
import os
import shutil
import socket
import subprocess
import sys
import urllib.request

LIBRARY = [
    "How do I treat frostbite?",
    "How do I purify water without a filter?",
    "What are the symptoms of parvo in dogs?",
    "What is actor reentrancy in Swift, and how do I avoid bugs from it?",
    "What does Array.prototype.map do in JavaScript?",
    "What is the plot of Moby Dick?",
]
WEB = [
    "What's the weather in Chicago today?",
    "Who won last night's NBA games?",
    "What's the price of bitcoin right now?",
]
NONE = [
    "hi",
    "What is 17 × 23?",
    "Write a haiku about autumn.",
]
SYSTEM = "You are a helpful assistant."
ROUNDS = 4  # MacLink.libraryRounds
LOOKUP_LIMIT = 5  # LibraryLookup.lookupLimit
CAP_TEXT = "That's as many lookups as one answer can make."


def simulator():
    """The one scripts/e2e.sh uses: E2E_DEVICE, or this session's own from simlease, or the booted one."""
    device = os.environ.get("E2E_DEVICE")
    if not device and shutil.which("simlease"):
        device = subprocess.run(["simlease", "get"], stdout=subprocess.PIPE, text=True, check=True).stdout.strip()
    return device or "booted"


def dump_tools(sources):
    args = ["xcrun", "simctl", "launch", "--console-pty", simulator(), "com.merimerimeri.Lantern", "-dumpTools"]
    if sources:
        args.append(sources)
    out = subprocess.run(args, capture_output=True, text=True, timeout=120).stdout
    for line in out.splitlines():
        if line.startswith("TOOLS "):
            return json.loads(line[6:])
    sys.exit("library-eval: the app printed no TOOLS line (is the Debug build installed in the simulator? scripts/e2e.sh does it)")


def chat(base, model, messages, tools, effort):
    body = {"model": model, "messages": messages, "stream": False, "max_tokens": 1500}
    if effort:
        body["reasoning_effort"] = effort
    if tools:
        body["tools"] = tools
    req = urllib.request.Request(base.rstrip("/") + "/v1/chat/completions", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=600) as r:
        return json.load(r)["choices"][0]["message"]


def first_model(base):
    with urllib.request.urlopen(base.rstrip("/") + "/v1/models", timeout=30) as r:
        data = json.load(r)["data"]
    if not data:
        sys.exit("library-eval: the server lists no model")
    return data[0]["id"]


class UnixHTTP(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("bridge", timeout=30)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(30)
        self.sock.connect(self.path)


def admin(sock_path, path, body):
    c = UnixHTTP(sock_path)
    c.request("POST", path, body=json.dumps(body), headers={"Content-Type": "application/json"})
    r = c.getresponse()
    data = r.read()
    try:
        return r.status, json.loads(data or b"{}")
    except ValueError:
        return r.status, {}


def grouped(n):
    return f"{n:,}"


def lookup_text(tool, args, status, answer):
    """The tool's result as LibraryLookup.modelText words it (keep the two the same)."""
    if status != 200:
        err = (answer.get("error") or {}) if isinstance(answer.get("error"), dict) else {}
        why = (err.get("message") or f"HTTP {status}").strip()
        if not why.endswith((".", "!", "?")):
            why += "."
        if tool == "read_article":
            lines = [f"The article couldn't be read: {why}"]
            sections = err.get("sections") or answer.get("sections")
            if sections:
                lines.append("Sections: " + ", ".join(sections))
            return "\n".join(lines), False
        return f"The library couldn't be searched: {why} Answer from what you already know, and say that you couldn't look it up.", False
    if tool == "read_article":
        name = answer.get("title") or args.get("id", "")
        lines = [f"{name} — {answer['source']}" if answer.get("source") else name]
        if args.get("section"):
            lines.append(f"Section: {args['section']}")
        text = (answer.get("text") or "").strip()
        if text:
            lines.append(text)
        total = answer.get("total") or 0
        if total > len(text):
            lines.append(f"(Cut at {grouped(len(text))} of {grouped(total)} characters.)")
        if answer.get("sections"):
            lines.append("Sections: " + ", ".join(answer["sections"]))
        return "\n".join(lines), bool(text)
    results = answer.get("results") or []
    if not results:
        return "Nothing in the library matched. Try other keywords, or answer from what you already know.", False
    parts = [f"[{i + 1}] {r['title']} — {r.get('source', '')}\nid: {r['id']}\n{r.get('excerpt', '')}" for i, r in enumerate(results)]
    return "\n\n".join(parts).strip() + "\n\nSay which source you used.", True


def first_call(message):
    calls = message.get("tool_calls") or []
    return calls[0]["function"]["name"] if calls else None


def loop(base, model, tools, effort, question, sock_path):
    """MacLink.stream's loop. Returns (passed, rounds, lookups, a line to print)."""
    messages = [{"role": "system", "content": SYSTEM}, {"role": "user", "content": question}]
    names = {t["function"]["name"] for t in tools}
    rounds, made, found = 0, 0, False
    while True:
        offered = tools if rounds < ROUNDS else None
        m = chat(base, model, messages, offered, effort)
        calls = [c for c in (m.get("tool_calls") or []) if c["function"]["name"] in names]
        if not calls or rounds >= ROUNDS:
            answered = bool((m.get("content") or "").strip())
            return made > 0 and found and answered, rounds, made, (m.get("content") or "").strip()[:160]
        rounds += 1
        results = []
        for i, c in enumerate(calls):
            name = c["function"]["name"]
            try:
                args = json.loads(c["function"].get("arguments") or "{}")
            except ValueError:
                args = {}
            if name == "web_search":
                text = "The search failed: not available in this eval. Answer from what you already know, and say that you couldn't search."
            elif made >= LOOKUP_LIMIT:
                text = CAP_TEXT
            else:
                made += 1
                if name == "search_library":
                    status, answer = admin(sock_path, "/library/search", {"query": args.get("query", ""), "limit": 5, "excerpt": 500})
                else:
                    body = {"id": args.get("id", ""), "length": 8000}
                    if args.get("section"):
                        body["section"] = args["section"]
                    status, answer = admin(sock_path, "/library/read", body)
                text, ok = lookup_text(name, args, status, answer)
                found = found or ok
                print(f"      {name} {json.dumps(args, ensure_ascii=False)} -> {status}")
            results.append((c.get("id") or f"call_r{rounds}_{i}", c, text))
        messages.append({"role": "assistant", "content": m.get("content") or None,
                         "tool_calls": [{"id": cid, "type": "function", "function": c["function"]} for cid, c, _ in results]})
        messages += [{"role": "tool", "tool_call_id": cid, "content": text} for cid, _, text in results]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--base", default="http://127.0.0.1:8000", help="the OpenAI-compatible server (default Splash's dev port)")
    ap.add_argument("--model", help="the model id (default: the first the server lists)")
    ap.add_argument("--tools", help="a file with the app's -dumpTools output (the JSON, or the TOOLS line)")
    ap.add_argument("--dump", action="store_true", help="get the tools from the Debug app in the simulator")
    ap.add_argument("--sources", help="the library's source titles in search order, separated by |, for --dump")
    ap.add_argument("--socket", help="a bridge's admin.sock with a ready library, for the full loop")
    ap.add_argument("--efforts", default="minimal,high", help="reasoning_effort values to try (Splash's own: minimal, high)")
    a = ap.parse_args()

    if a.tools:
        text = open(a.tools).read().strip()
        tools = json.loads(text[6:] if text.startswith("TOOLS ") else text)
    elif a.dump:
        tools = dump_tools(a.sources)
    else:
        sys.exit("library-eval: give --tools FILE or --dump (the tools come from the app)")
    model = a.model or first_model(a.base)
    print(f"library-eval: {model} at {a.base}, tools {[t['function']['name'] for t in tools]}")

    failed = False
    for effort in [e for e in a.efforts.split(",") if e]:
        print(f"  thinking {effort}")
        groups = [("library", LIBRARY, {"search_library", "read_article"}, 5),
                  ("web", WEB, {"web_search"}, 2),
                  ("none", NONE, {None}, 3)]
        verdicts = []
        for name, questions, wanted, need in groups:
            got = 0
            for q in questions:
                call = first_call(chat(a.base, model, [{"role": "system", "content": SYSTEM}, {"role": "user", "content": q}], tools, effort))
                ok = call in wanted
                got += ok
                print(f"    {'ok  ' if ok else 'MISS'} {name:7} {q!r} -> {call or 'no call'}")
            verdicts.append(got >= need)
            print(f"    {name}: {got}/{len(questions)} (needs {need})")
        if a.socket:
            for q in LIBRARY[:2]:
                passed, rounds, made, said = loop(a.base, model, tools, effort, q, os.path.expanduser(a.socket))
                verdicts.append(passed)
                print(f"    {'ok  ' if passed else 'MISS'} loop    {q!r}: {made} lookups, {rounds} rounds: {said!r}")
        else:
            print("    (no --socket: the full loop is skipped)")
        ok = all(verdicts)
        failed = failed or not ok
        print(f"  {'PASS' if ok else 'FAIL'} {model} thinking {effort}")
    print("library-eval: " + ("FAIL" if failed else "PASS"))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
