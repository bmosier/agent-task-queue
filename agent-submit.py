#!/usr/bin/env python3
"""A one-box-tall text form for queueing agent tasks from a phone.

`lab-task` over ssh is the real interface and this is not trying to replace it.
It exists because the off-LAN case is a phone, and typing a paragraph-long
prompt into a phone ssh client is miserable in a way that a browser textarea is
not. Everything it does, lab-task does better from a keyboard.

BOUND TO LOOPBACK, ON PURPOSE. Reachability comes from `tailscale serve`, which
terminates TLS with the tailnet's own cert and will only ever answer devices on
the tailnet. There is deliberately no Caddy route and no *.example.internal name: a
form that queues jobs running with --dangerously-skip-permissions has no
business being reachable from the LAN, where every guest and every device on
the wifi could hit it. See README.md.

Anyone on the tailnet can queue a task here. That is the whole auth model --
Tailscale identity, no second password. It is the right level for a personal
tailnet of one laptop and one phone and would be the wrong level for a tailnet
with anyone else on it.

Stdlib only. This runs on a box whose job is to have a working Python for
whatever the agent needs; adding a web framework to it for 200 lines of form
handling would be a dependency the agent then has to reason around.
"""

from __future__ import annotations

import html
import json
import os
import random
import re
import string
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

QUEUE = Path(os.environ.get("AGENT_QUEUE", "/var/lib/agent/queue"))
PORT = int(os.environ.get("AGENT_SUBMIT_PORT", "8099"))
DEFAULT_CWD = os.environ.get("AGENT_CWD", "/home/agent/src/workspace")
ID_RE = re.compile(r"\A[0-9]{8}T[0-9]{6}Z-[a-z0-9]{4}\Z")

CSS = """
:root{color-scheme:light dark;--fg:#1a1a1a;--bg:#fdfdfc;--mut:#666;--line:#ddd;
--accent:#1c6ea4;--code:#f2f2ef;--ok:#1a7f37;--bad:#b3261e}
@media(prefers-color-scheme:dark){:root{--fg:#e6e6e6;--bg:#161618;--mut:#9a9a9a;
--line:#333;--accent:#5aa9dd;--code:#1e1e21;--ok:#4ac26b;--bad:#ff6b5e}}
*{box-sizing:border-box}
body{font:16px/1.5 system-ui,-apple-system,sans-serif;color:var(--fg);
background:var(--bg);margin:0;padding:1rem;max-width:44rem;margin-inline:auto}
h1{font-size:1.1rem;margin:0 0 .75rem}
h1 span{color:var(--mut);font-weight:400}
textarea{width:100%;min-height:9rem;font:inherit;padding:.6rem;border-radius:8px;
border:1px solid var(--line);background:var(--bg);color:var(--fg);resize:vertical}
.row{display:flex;gap:.5rem;flex-wrap:wrap;margin:.5rem 0}
select,input{font:inherit;padding:.45rem;border-radius:8px;border:1px solid var(--line);
background:var(--bg);color:var(--fg);flex:1;min-width:7rem}
button{font:inherit;font-weight:600;padding:.6rem 1.2rem;border:0;border-radius:8px;
background:var(--accent);color:#fff;width:100%;margin-top:.25rem}
ul{list-style:none;padding:0;margin:1rem 0 0}
li{border-top:1px solid var(--line);padding:.6rem 0;font-size:.9rem}
a{color:var(--accent)}
.s{font-weight:600;font-size:.75rem;letter-spacing:.04em}
.ok{color:var(--ok)}.bad{color:var(--bad)}.run{color:var(--accent)}
.m{color:var(--mut);font-size:.8rem}
pre{background:var(--code);padding:.75rem;border-radius:8px;overflow-x:auto;
font-size:.8rem;white-space:pre-wrap;word-break:break-word}
"""

PAGE = """<!doctype html><meta charset=utf-8>
<meta name=viewport content="width=device-width,initial-scale=1">
<title>lab agent</title><style>{css}</style>
<h1>lab agent <span>&mdash; the agent host</span></h1>
{body}
"""


def _read(p: Path, limit: int = 200_000) -> str:
    try:
        return p.read_text(errors="replace")[:limit]
    except OSError:
        return ""


def _recent(n: int = 20) -> list[dict]:
    out = []
    done = QUEUE / "done"
    if done.is_dir():
        files = sorted(done.glob("*.status"), key=lambda f: f.stat().st_mtime, reverse=True)
        for f in files[:n]:
            try:
                out.append(json.loads(f.read_text()))
            except (OSError, ValueError):
                continue
    return out


def _pending() -> list[tuple[str, str]]:
    """Queued and running jobs, so a phone can tell 'not started' from 'lost'."""
    rows = []
    for state in ("running", "inbox"):
        d = QUEUE / state
        if not d.is_dir():
            continue
        for f in sorted(d.glob("*.job")):
            try:
                job = json.loads(f.read_text())
            except (OSError, ValueError):
                continue
            rows.append((state, job))
    return rows


def _index(msg: str = "") -> str:
    banner = f"<p class=m>{html.escape(msg)}</p>" if msg else ""
    form = f"""{banner}
<form method=post action=/submit>
<textarea name=prompt autofocus placeholder="What should the agent do?"
 required></textarea>
<div class=row>
  <select name=model>
    <option value="">default model</option>
    <option value="opus">opus</option>
    <option value="sonnet">sonnet</option>
    <option value="haiku">haiku</option>
  </select>
  <select name=timeout>
    <option value=3600>1 hour</option>
    <option value=900>15 min</option>
    <option value=7200>2 hours</option>
  </select>
</div>
<input name=cwd value="{html.escape(DEFAULT_CWD)}" aria-label="working directory">
<button type=submit>Queue it</button>
</form>"""

    items = []
    for state, job in _pending():
        cls = "run" if state == "running" else "m"
        label = "RUNNING" if state == "running" else "QUEUED"
        prompt = html.escape(str(job.get("prompt", ""))[:110])
        items.append(f'<li><span class="s {cls}">{label}</span><br>{prompt}</li>')

    for st in _recent():
        ok = st.get("status") == "completed"
        cls, label = ("ok", "DONE") if ok else ("bad", str(st.get("status", "?")).upper())
        tid = html.escape(str(st.get("id", "")))
        res = html.escape(str(st.get("result", ""))[:160])
        dur = st.get("duration_s", 0)
        items.append(
            f'<li><span class="s {cls}">{label}</span> '
            f'<span class=m>{dur}s &middot; <a href="/task/{tid}">{tid}</a></span>'
            f"<br>{res}</li>"
        )

    listing = "<ul>" + "".join(items) + "</ul>" if items else "<p class=m>nothing queued yet</p>"
    return PAGE.format(css=CSS, body=form + listing)


def _task(tid: str) -> str:
    log = _read(QUEUE / "done" / f"{tid}.log")
    if not log:
        log = "(no transcript yet — still queued or running)"
    body = (
        f'<p><a href="/">&larr; back</a></p>'
        f"<pre>{html.escape(log)}</pre>"
    )
    return PAGE.format(css=CSS, body=body)


def _submit(fields: dict) -> str:
    prompt = (fields.get("prompt", [""])[0] or "").strip()
    if not prompt:
        return ""
    tid = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-" + "".join(
        random.choices(string.ascii_lowercase + string.digits, k=4)
    )
    try:
        timeout = max(60, min(int(fields.get("timeout", ["3600"])[0]), 21600))
    except ValueError:
        timeout = 3600

    job = {
        "id": tid,
        "prompt": prompt,
        "cwd": fields.get("cwd", [DEFAULT_CWD])[0] or DEFAULT_CWD,
        "model": fields.get("model", [""])[0],
        "timeout": timeout,
        "pull": True,
        "resume": "",
        "submitted_by": "web",
        "submitted_at": datetime.now(timezone.utc).isoformat(),
    }

    # Dotfile then rename, same as lab-task: agent-queue.path globs *.job and
    # must not fire on a half-written file.
    inbox = QUEUE / "inbox"
    inbox.mkdir(parents=True, exist_ok=True)
    tmp = inbox / f".{tid}.tmp"
    tmp.write_text(json.dumps(job))
    tmp.rename(inbox / f"{tid}.job")

    # No systemctl nudge here. agent-queue.path fires on the rename above, and
    # this process runs as `agent` with NoNewPrivileges -- it could not start a
    # system unit even if the path unit were not doing the job.
    return tid


class Handler(BaseHTTPRequestHandler):
    server_version = "agent-submit"

    def _send(self, body: str, code: int = 200, ctype: str = "text/html; charset=utf-8"):
        raw = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(raw)))
        # This form has exactly one origin and no reason to be framed or sniffed.
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/":
            self._send(_index())
        elif path.startswith("/task/"):
            tid = path[len("/task/"):]
            # Validated against the id grammar rather than just stripping "..":
            # this interpolates into a filesystem path, and an allowlist is the
            # only version of that check that is obviously correct.
            if not ID_RE.match(tid):
                self._send(PAGE.format(css=CSS, body="<p>bad id</p>"), 400)
                return
            self._send(_task(tid))
        elif path == "/healthz":
            self._send("ok\n", ctype="text/plain; charset=utf-8")
        else:
            self._send(PAGE.format(css=CSS, body="<p>not found</p>"), 404)

    def do_POST(self):
        if urlparse(self.path).path != "/submit":
            self._send(PAGE.format(css=CSS, body="<p>not found</p>"), 404)
            return
        try:
            n = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            n = 0
        if n <= 0 or n > 256 * 1024:
            self._send(PAGE.format(css=CSS, body="<p>bad request</p>"), 400)
            return
        fields = parse_qs(self.rfile.read(n).decode("utf-8", "replace"))
        tid = _submit(fields)
        # POST/redirect/GET so a phone pull-to-refresh does not requeue the job.
        self.send_response(303)
        self.send_header("Location", "/" if tid else "/")
        self.end_headers()

    def log_message(self, fmt, *args):
        # Default goes to stderr and systemd captures it; keep it one line.
        print("agent-submit: " + fmt % args, flush=True)


def main() -> None:
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(f"agent-submit: listening on 127.0.0.1:{PORT}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
