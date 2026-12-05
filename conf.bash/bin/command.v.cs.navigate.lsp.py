#!/usr/bin/env python3
"""Ask csharp-ls the questions Ctrl+] answers in vim, from a terminal.

This is the same language server init.vim binds to <C-]> / <S-F12> / <leader>i:
Roslyn, real symbol resolution, not text matching. Symbols that exist only in
a referenced DLL (NuGet, framework) are decompiled with ILSpy and written
under ~/.cache/csharp-ls-decompiled/.

A solution of a few projects loads in ~11 s, and every query after that is
instant. One process per question; there is no daemon to keep alive.

    command.v.cs.navigate.lsp.py <solution.sln> symbol  <Name>
    command.v.cs.navigate.lsp.py <solution.sln> callers <Name>            declaration, then refs
    command.v.cs.navigate.lsp.py <solution.sln> def     <file> <line> <col>
    command.v.cs.navigate.lsp.py <solution.sln> refs    <file> <line> <col>
    command.v.cs.navigate.lsp.py <solution.sln> impl    <file> <line> <col>

line/col are 1-based, like the editor and like everything else in these notes.

LSPQ_QUIET=<seconds> raises how long the loader must be silent before a query
is sent. The default 10 was checked against a 60: same answers, so the shorter
wait is not cutting the solution load short.
"""
import json
import os
import re
import subprocess
import sys
import threading
import time
from pathlib import Path
from urllib.parse import unquote, urlparse

METHODS = {"def": "textDocument/definition",
           "refs": "textDocument/references",
           "impl": "textDocument/implementation"}

CACHE = Path.home() / ".cache" / "csharp-ls-decompiled"


def is_metadata_uri(uri):
    return isinstance(uri, str) and uri.startswith("csharp:")


def sanitize_name(name):
    cleaned = re.sub(r"[^A-Za-z0-9._-]+", "_", name or "")
    return cleaned.strip("._-") or "symbol"


def cache_file(assembly, symbol):
    return CACHE / sanitize_name(assembly) / f"{sanitize_name(symbol)}.cs"


def uri_to_path(uri):
    if not uri:
        return "?"
    if uri.startswith("file://"):
        return unquote(urlparse(uri).path)
    return uri


def loc_uri(item):
    loc = item.get("location", item) if isinstance(item, dict) else {}
    return loc.get("uri") or loc.get("targetUri") or ""


def loc_range(item):
    loc = item.get("location", item) if isinstance(item, dict) else {}
    return loc.get("range") or loc.get("targetSelectionRange") or loc.get("targetRange") or {}


def set_loc_uri(item, uri):
    loc = item.get("location", item)
    if "targetUri" in loc:
        loc["targetUri"] = uri
    else:
        loc["uri"] = uri


def format_path(path, root):
    if not os.path.isabs(path):
        return path
    try:
        relative = os.path.relpath(path, root)
    except ValueError:
        return path
    if relative.startswith(".." + os.sep) or relative == "..":
        return path
    return relative


def write_decompiled(assembly, symbol, source):
    path = cache_file(assembly, symbol)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(source or "", encoding="utf-8")
    return path


def main():
    if len(sys.argv) < 4:
        print(__doc__, file=sys.stderr)
        return 2
    sln = Path(sys.argv[1]).resolve()
    mode = sys.argv[2]
    root = sln.parent

    env = dict(os.environ)
    # GUI shells and cron do not inherit DOTNET_ROOT, and the csharp-ls apphost
    # needs it because .NET lives in /opt/dotnet here, not the platform default.
    env.setdefault("DOTNET_ROOT", "/opt/dotnet")
    server = Path.home() / ".dotnet/tools/csharp-ls"
    if not server.exists():
        print(f"csharp-ls not installed at {server}", file=sys.stderr)
        return 2

    proc = subprocess.Popen(
        [str(server), "-s", str(sln), "-l", "warning",
         "--features", "metadata-uris"],
        cwd=str(root), env=env, stdin=subprocess.PIPE,
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    lock = threading.Lock()
    replies, notes = {}, []
    next_id = {"n": 10}

    def send(method, params, mid=None):
        msg = {"jsonrpc": "2.0", "method": method, "params": params}
        if mid is not None:
            msg["id"] = mid
        body = json.dumps(msg).encode()
        with lock:
            proc.stdin.write(f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
            proc.stdin.flush()

    def alloc_id():
        next_id["n"] += 1
        return next_id["n"]

    def reader():
        while True:
            head = b""
            while b"\r\n\r\n" not in head:
                char = proc.stdout.read(1)
                if not char:
                    return
                head += char
            length = int([h for h in head.decode().split("\r\n")
                          if h.lower().startswith("content-length")][0].split(":")[1])
            msg = json.loads(proc.stdout.read(length))
            # csharp-ls asks workspace/configuration during initialize when
            # metadata URIs are on, and waits for the reply.
            if "id" in msg and "method" in msg:
                params = msg.get("params")
                if msg["method"] == "workspace/configuration":
                    items = params.get("items", [{}]) if isinstance(params, dict) else [{}]
                    result = [{"csharp": {"useMetadataUris": True}} for _ in items]
                else:
                    result = None
                body = json.dumps({"jsonrpc": "2.0", "id": msg["id"],
                                   "result": result}).encode()
                with lock:
                    proc.stdin.write(
                        f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
                    proc.stdin.flush()
                notes.append(msg)
            elif "id" in msg and ("result" in msg or "error" in msg):
                replies[msg["id"]] = msg
            else:
                notes.append(msg)

    threading.Thread(target=reader, daemon=True).start()

    send("initialize", {"processId": os.getpid(), "rootUri": root.as_uri(),
                        "capabilities": {
                            "workspace": {"symbol": {}},
                            "textDocument": {},
                            "experimental": {"csharp": {"metadataUris": True}},
                        }}, 1)
    started = time.time()
    while 1 not in replies and time.time() - started < 900:
        time.sleep(0.5)
    if 1 not in replies:
        print("csharp-ls did not answer initialize", file=sys.stderr)
        return 2
    send("initialized", {})

    # The server streams progress notifications while it loads the solution and
    # says nothing when it is done, so quiet is the only ready signal there is.
    quiet_for = int(os.environ.get("LSPQ_QUIET", "10"))
    last, quiet = len(notes), 0
    while time.time() - started < 900:
        time.sleep(2)
        if len(notes) == last:
            quiet += 2
        else:
            quiet, last = 0, len(notes)
        if quiet >= quiet_for and last > 0:
            break
    loaded = time.time() - started

    def ask(method, params, mid):
        send(method, params, mid)
        began = time.time()
        while mid not in replies and time.time() - began < 240:
            time.sleep(0.2)
        return replies.get(mid, {}).get("result")

    def open_file(path):
        send("textDocument/didOpen",
             {"textDocument": {"uri": path.as_uri(), "languageId": "csharp",
                               "version": 1, "text": path.read_text(errors="replace")}})
        time.sleep(1)

    def materialize_uri(uri):
        info = ask("csharp/metadata", {"textDocument": {"uri": uri}}, alloc_id())
        if not info:
            return None
        return write_decompiled(info.get("assemblyName") or "assembly",
                                info.get("symbolName") or "Symbol",
                                info.get("source"))

    def rewrite_metadata(results):
        if not results:
            return results
        items = results if isinstance(results, list) else [results]
        seen = {}
        for item in items:
            uri = loc_uri(item)
            if not is_metadata_uri(uri):
                continue
            if uri not in seen:
                seen[uri] = materialize_uri(uri)
            path = seen[uri]
            if path is None:
                continue
            set_loc_uri(item, path.resolve().as_uri())
            item.setdefault("name", path.stem)
        return results

    def show(results, note=""):
        items = results if isinstance(results, list) else [results]
        for r in items:
            if not isinstance(r, dict):
                continue
            path = uri_to_path(loc_uri(r))
            line = loc_range(r).get("start", {}).get("line", 0) + 1
            print(f"{format_path(path, root)}:{line}  {r.get('name', note)}")

    if mode == "symbol":
        results = rewrite_metadata(ask("workspace/symbol", {"query": sys.argv[3]}, 2) or [])
        print(f"# loaded in {loaded:.0f}s, {len(results)} symbols", file=sys.stderr)
        show(results)
    elif mode == "callers":
        name = sys.argv[3]
        symbols = ask("workspace/symbol", {"query": name}, 2) or []
        # The declaration is the symbol whose name IS the query; everything else
        # matching is a field or a parameter of that type.
        exact = [s for s in symbols if s.get("name") == name]
        if not exact:
            print(f"# loaded in {loaded:.0f}s, no symbol named {name}", file=sys.stderr)
            proc.kill()
            return 1
        target = exact[0]["location"]
        path = Path(uri_to_path(target["uri"]))
        open_file(path)
        results = rewrite_metadata(ask("textDocument/references",
                      {"textDocument": {"uri": path.as_uri()},
                       "position": target["range"]["start"],
                       "context": {"includeDeclaration": False}}, 3) or [])
        print(f"# loaded in {loaded:.0f}s, {os.path.relpath(path, root)}:"
              f"{target['range']['start']['line'] + 1} has {len(results)} references",
              file=sys.stderr)
        show(results, name)
    elif mode in METHODS:
        path = Path(sys.argv[3]).resolve()
        line, col = int(sys.argv[4]) - 1, int(sys.argv[5]) - 1
        open_file(path)
        params = {"textDocument": {"uri": path.as_uri()},
                  "position": {"line": line, "character": col}}
        if mode == "refs":
            params["context"] = {"includeDeclaration": False}
        results = rewrite_metadata(ask(METHODS[mode], params, 2) or [])
        count = len(results) if isinstance(results, list) else (1 if results else 0)
        print(f"# loaded in {loaded:.0f}s, {count} results", file=sys.stderr)
        show(results)
        if count == 0:
            proc.kill()
            return 1
    else:
        print(f"unknown mode {mode}", file=sys.stderr)
        proc.kill()
        return 2

    proc.kill()
    return 0


if __name__ == "__main__":
    sys.exit(main())
