#!/usr/bin/env python3
"""jobs.example.internal -- what the agent job tier is doing. Read-only, by design.

docs/agent-jobs-plan.md §10. One file, stdlib only, in the shape of
agent-submit.py, reading the LAB_KV ledger that `job_admit`, `job_queue_watch`
and `job_watch` write. No database, no framework, no build step.

    /              queued, running, and the last 24 hours
    /api/summary   counts, for the dash.example.internal tile
    /healthz       200 while the ledger is readable

## Why this gets a `*.example.internal` name when the submit form does not

`agent-submit.py` is loopback-only and published on the tailnet, because it
QUEUES JOBS RUNNING WITH PERMISSIONS SKIPPED. This page performs no action at
all, which is the whole distinction.

⚠️ **The rule to hold: this page never grows a submit control.** The moment it
does, it belongs on the tailnet like the form, and the LAN bind below becomes
wrong. There is deliberately no POST handler here to extend.

## Two things that are not stylistic

**`do_HEAD` is implemented.** Homepage's `siteMonitor` sends HEAD and the
method is hardcoded -- `method:"HEAD"` in its siteMonitor.js, with no config
option. Three healthy services showed red dots on this dashboard's first run
for exactly this reason (lab/ops/compose/config/homepage/services.yaml). curl
uses GET and will tell you everything is fine.

**The ledger is read fresh per request, and a read failure is a 503**, not an
empty page. An empty list and "NATS is unreachable" look identical on a
dashboard, and the second one is the interesting answer.
"""

from __future__ import annotations

import asyncio
import html
import json
import sys
import threading
import time
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, "/opt/rc-worker")

import labfn  # noqa: E402
from labfn import jobs as labjobs  # noqa: E402
from workflows.job_admit import INDEX_KEY, ledger_key, limit_why  # noqa: E402

BIND = ("0.0.0.0", 8098)
RECENT = timedelta(hours=24)

# ⚠️ ONE EVENT LOOP, FOR THE LIFE OF THE PROCESS, ON ITS OWN THREAD.
#
# `labfn/nats.py` caches its connection in module-level globals and reuses it --
# correct for a worker, which is one long-lived loop. A naive `asyncio.run()`
# per request looks equivalent and is not: the second call builds a NEW loop and
# finds a connection bound to the first one, which has already closed. The
# symptom is not an error, it is **`nats: timeout`** on every request after the
# first, so the page comes up healthy, passes its own install check, and then
# serves 503 forever. Found exactly that way on 2026-09-20.
#
# A single background loop keeps the cached connection valid, and it is also
# what `ThreadingHTTPServer` requires: two threads each calling `asyncio.run()`
# would race on those same globals.
_loop = asyncio.new_event_loop()
threading.Thread(target=_loop.run_forever, name="labfn-nats", daemon=True).start()


def run(coro, timeout: float = 15.0):
    """Run a coroutine on the one loop that owns the NATS connection."""
    return asyncio.run_coroutine_threadsafe(coro, _loop).result(timeout=timeout)


# A dashboard tile, a browser and a siteMonitor probe all land within seconds of
# each other. One read serves them; the page refreshes every 30s anyway, so
# five seconds of staleness is invisible and the spine sees one query instead
# of three.
_CACHE_TTL = 5.0
_cache: dict = {"at": 0.0, "data": None}
_cache_lock = threading.Lock()

LIVE = ("queued", "admitted")
_NEVER = datetime.min.replace(tzinfo=timezone.utc)
STATE_CLASS = {
    "queued": "q", "admitted": "run", "completed": "ok",
    "failed": "bad", "timeout": "bad", "overran": "bad",
    "refused": "warn", "expired": "warn",
    # Its own colour, not "bad": nothing broke, a usage limit stopped it part
    # way, and it is waiting for a person to resume it or not.
    "limited": "lim",
}


def _dt(iso: str):
    try:
        when = datetime.fromisoformat(iso)
    except (TypeError, ValueError):
        return None
    return when.replace(tzinfo=timezone.utc) if when.tzinfo is None else when


def _age(iso: str) -> str:
    when = _dt(iso)
    if when is None:
        return "?"
    seconds = (datetime.now(timezone.utc) - when).total_seconds()
    past, seconds = seconds >= 0, abs(seconds)
    if seconds < 90:
        text = f"{int(seconds)}s"
    elif seconds < 5400:
        text = f"{int(seconds // 60)}m"
    else:
        text = f"{seconds / 3600:.1f}h"
    return f"{text} ago" if past else f"in {text}"


async def _read() -> dict:
    """The index plus the authoritative record for anything still live.

    Live jobs are re-read by id because the index is best effort -- one key,
    rewritten on every state change, and `kv_put` is last-write-wins. For a
    finished job a stale row costs nothing; for a queued one it could show a
    deadline that has already passed.
    """
    index = await labfn.kv_get(INDEX_KEY, {}) or {}
    rows = list(index.get("jobs") or [])
    for i, row in enumerate(rows):
        if row.get("state") in LIVE and row.get("job_id"):
            record = await labfn.kv_get(ledger_key(row["job_id"]))
            if record:
                rows[i] = {**row, **record}
    # The usage-limit marker, off local disk like lab-jobs reads it: it is
    # agent-runner's file, not the ledger's, and it is the answer to "why has
    # nothing started" (docs/agent-jobs-plan.md §5, "A limit is not a slot").
    limit = labjobs.read_limit()
    until = labjobs.limit_until(limit)
    return {"updated": index.get("updated"), "jobs": rows,
            "limit": {**limit, "holds_until": until.isoformat(),
                      "why": limit_why(until, limit)} if until else None}


def read_cached() -> dict:
    """`_read()` behind a short TTL. Raises on a read failure -- never returns stale."""
    with _cache_lock:
        now = time.monotonic()
        if _cache["data"] is not None and now - _cache["at"] < _CACHE_TTL:
            return _cache["data"]
        data = run(_read())
        _cache.update(at=now, data=data)
        return data


def summarise(data: dict) -> dict:
    """Counts for the dashboard tile. Pure, so the tile's numbers are testable."""
    rows = data.get("jobs") or []
    cutoff = datetime.now(timezone.utc) - RECENT
    queued = [r for r in rows if r.get("state") == "queued"]
    running = [r for r in rows if r.get("state") == "admitted"]
    recent = [r for r in rows
              if r.get("state") not in LIVE and (_dt(r.get("at", "")) or cutoff) >= cutoff]
    failed = [r for r in recent if r.get("state") in ("failed", "timeout", "overran")]
    limited = [r for r in recent if r.get("state") == "limited"]
    oldest = min((_dt(r.get("at", "")) for r in queued if _dt(r.get("at", ""))),
                 default=None)
    return {
        "queued": len(queued),
        "running": len(running),
        "done_24h": len(recent),
        "failed_24h": len(failed),
        "limited_24h": len(limited),
        # When a usage limit holds the queue, until when; null otherwise.
        "limit_until": (data.get("limit") or {}).get("holds_until"),
        # The number that says whether the queue is healthy or stuck. A queue
        # is fine; a queue nothing leaves is not.
        "oldest_queued_min": (
            int((datetime.now(timezone.utc) - oldest).total_seconds() // 60)
            if oldest else 0
        ),
    }


def _rows_html(rows: list[dict]) -> str:
    if not rows:
        return '<tr><td colspan="4" class="none">nothing</td></tr>'
    out = []
    for row in rows:
        state = row.get("state", "?")
        # "held" only while the reset is ahead; after it, the job is waiting
        # on a slot again and its own deadline is the answer.
        if state == "queued" and (_dt(row.get("limited_until", "")) or _NEVER) > datetime.now(timezone.utc):
            when = f"held, starts {_age(row['limited_until'])}"
        elif state == "queued" and row.get("expires_at"):
            when = f"expires {_age(row['expires_at'])}"
        elif state == "limited" and row.get("resets_at"):
            when = f"resets {_age(row['resets_at'])}"
        else:
            when = _age(row.get("at", ""))
        note = row.get("queued_why") or row.get("refused") or row.get("why") or ""
        out.append(
            f'<tr><td class="id">{html.escape(str(row.get("job_id", "?")))}</td>'
            f'<td><span class="s {STATE_CLASS.get(state, "warn")}">'
            f'{html.escape(state)}</span></td>'
            f'<td class="when">{html.escape(when)}</td>'
            f'<td class="p">{html.escape(str(row.get("prompt", ""))[:110])}'
            + (f'<div class="why">{html.escape(str(note)[:140])}</div>' if note else "")
            + "</td></tr>"
        )
    return "\n".join(out)


def page_html(data: dict) -> str:
    rows = data.get("jobs") or []
    cutoff = datetime.now(timezone.utc) - RECENT
    queued = [r for r in rows if r.get("state") == "queued"]
    running = [r for r in rows if r.get("state") == "admitted"]
    recent = [r for r in rows
              if r.get("state") not in LIVE and (_dt(r.get("at", "")) or cutoff) >= cutoff]
    s = summarise(data)
    limit = data.get("limit")
    banner = (f'<div class="banner">{html.escape(limit["why"])} &middot; '
              f'{html.escape(_age(limit["holds_until"]))}. Queued jobs are held until '
              f'then; nothing resumes a job the limit stopped.</div>'
              if limit else "")
    return f"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>lab jobs</title>
<meta http-equiv="refresh" content="30">
<style>
:root{{--bg:#11131a;--fg:#e6e8ef;--dim:#8b93a7;--line:#242836;--card:#171a23}}
*{{box-sizing:border-box}}
body{{margin:0;padding:24px 16px;background:var(--bg);color:var(--fg);
font:14px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace}}
.wrap{{max-width:900px;margin:0 auto}}
h1{{font-size:16px;margin:0 0 4px;letter-spacing:.04em}}
.sub{{color:var(--dim);font-size:12px;margin-bottom:20px}}
.tiles{{display:flex;gap:10px;flex-wrap:wrap;margin-bottom:22px}}
.tile{{background:var(--card);border:1px solid var(--line);border-radius:8px;
padding:10px 14px;min-width:92px}}
.tile b{{display:block;font-size:22px;font-weight:600;line-height:1.1}}
.tile span{{color:var(--dim);font-size:11px;text-transform:uppercase}}
h2{{font-size:12px;color:var(--dim);text-transform:uppercase;letter-spacing:.08em;
margin:22px 0 8px;font-weight:600}}
table{{width:100%;border-collapse:collapse}}
td{{padding:7px 8px;border-top:1px solid var(--line);vertical-align:top}}
.id{{color:var(--dim);white-space:nowrap}}
.when{{color:var(--dim);white-space:nowrap}}
.p{{width:52%}}
.why{{color:var(--dim);font-size:12px;margin-top:2px}}
.none{{color:var(--dim);border-top:1px solid var(--line)}}
.s{{padding:1px 7px;border-radius:99px;font-size:11px;text-transform:uppercase}}
.q{{background:#3a2f0b;color:#f2cc60}} .run{{background:#0e2f3d;color:#6fd3f2}}
.ok{{background:#10301a;color:#68d391}} .bad{{background:#3b1418;color:#f28b82}}
.warn{{background:#2b2b33;color:#b6bccd}} .lim{{background:#2a1f3d;color:#c3a6ff}}
.banner{{background:#2a1f3d;border:1px solid #4a3a6b;color:#e2d6ff;border-radius:8px;
padding:10px 14px;margin-bottom:18px}}
footer{{color:var(--dim);font-size:11px;margin-top:26px;border-top:1px solid var(--line);
padding-top:12px}}
</style></head><body><div class="wrap">
<h1>lab jobs</h1>
<div class="sub">the agent host &middot; ledger updated {html.escape(_age(str(data.get('updated') or '')))}
&middot; refreshes every 30s</div>
{banner}
<div class="tiles">
<div class="tile"><b>{s['queued']}</b><span>queued</span></div>
<div class="tile"><b>{s['running']}</b><span>running</span></div>
<div class="tile"><b>{s['done_24h']}</b><span>done 24h</span></div>
<div class="tile"><b>{s['failed_24h']}</b><span>failed 24h</span></div>
</div>
<h2>Queued</h2><table>{_rows_html(queued)}</table>
<h2>Running</h2><table>{_rows_html(running)}</table>
<h2>Last 24 hours</h2><table>{_rows_html(recent[:25])}</table>
<footer>Read-only. Budgets live in docs/job-policy.tsv and are the only thing
that admits a job; <code>systemctl --user stop lab-job-&lt;id&gt;</code> on the agent host is the
only thing that ends one early. The index is best effort &mdash; a missing row
means it is behind, never that the job does not exist.</footer>
</div></body></html>"""


class Handler(BaseHTTPRequestHandler):
    server_version = "lab-jobs-page"

    def log_message(self, fmt, *args):  # noqa: A003 -- journald has the unit
        pass

    def _send(self, code: int, body: bytes, ctype: str, head_only: bool = False) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if not head_only:
            self.wfile.write(body)

    def _handle(self, head_only: bool) -> None:
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        try:
            data = read_cached()
        except Exception as exc:  # noqa: BLE001
            # 503, never an empty page: "no jobs" and "the spine is down" look
            # identical on a dashboard, and the second is the interesting one.
            body = json.dumps({"error": str(exc)[:200]}).encode()
            self._send(503, body, "application/json", head_only)
            return

        if path == "/api/summary":
            self._send(200, json.dumps(summarise(data)).encode(),
                       "application/json", head_only)
        elif path == "/healthz":
            self._send(200, b"ok\n", "text/plain; charset=utf-8", head_only)
        elif path == "/":
            self._send(200, page_html(data).encode(),
                       "text/html; charset=utf-8", head_only)
        else:
            self._send(404, b"not found\n", "text/plain; charset=utf-8", head_only)

    def do_GET(self) -> None:  # noqa: N802
        self._handle(False)

    def do_HEAD(self) -> None:  # noqa: N802
        # ⚠️ Homepage's siteMonitor sends HEAD and the method is hardcoded. See
        # the module docstring -- without this the tile shows a red dot for a
        # page that is answering GET perfectly.
        self._handle(True)


def main() -> None:
    server = ThreadingHTTPServer(BIND, Handler)
    print(f"jobs page on {BIND[0]}:{BIND[1]}", flush=True)
    try:
        server.serve_forever()
    finally:
        # On the loop that owns the connection, not a fresh one -- the whole
        # point of `run()` above.
        run(labfn.close_nats(), timeout=5)


if __name__ == "__main__":
    main()
