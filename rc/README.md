# lab-rc — queued Claude Code Remote Control sessions

Ask for a session; one appears on your phone. The asking is cheap and works
from anywhere; the thing that can spend quota runs on one host with a budget in
front of it.

```bash
lab-rc "look at the drift findings"           # workspace: workspace-repo
lab-rc -w scratch "quick question about NATS"
lab-rc -m opus -e max "rewrite the ingress auth"
```

**The reason is the session's first prompt.** It arrives already working on what
you asked for, rather than idle with `needs: "send a prompt to start"` — which
would mean typing the same sentence again on a phone.

`-m/--model` takes `opus`, `sonnet`, `fable` or a full model name; `-e/--effort`
takes `low`, `medium`, `high`, `xhigh`, `max`. Both default to the workspace's
row in `rc-policy.tsv`, and **the request wins over the policy** — the columns
are defaults, not ceilings, or the flags would be silently inert. Effort is
validated in the client *and* in the worker, because the client is not the only
front door and a typo caught after a round trip arrives as "spawn exited 2".

⚠️ **The name you pass is not the name you see.** `rc_provision` computes
`<workspace>-<time>-<rand>` and that is what the notification and
`lab.rc.session.<short>.ready` carry. Claude Code names the *session* itself —
`nameSource: "auto"`, derived from the first prompt, so a seeded session shows up
as something like `phase 1 docs plan implementation`. An unseeded one has no name
at all and `claude agents` falls back to the short id, which is also what
`claude stop` takes.

```
lab-rc ─→ hook.example.internal ─→ lab.rc.request.<id>.submitted
                                     │ bridge
                            rc_provision            (lab-rc pool, the agent host)
                              ├─ under budget → provision now
                              └─ over budget  → page APPROVE / DENY, and
                                     rc_approval_watch waits durably for a tap
                                     │
                            claude --remote-control <name> --background
                                     │
                            lab.rc.session.<short>.ready + a link to your phone
```

Built by `lab/agent/rc/deploy.sh` from the workstation. Reasoning is in
[docs/rc-sessions-plan.md](../../../docs/rc-sessions-plan.md); policy is
[docs/rc-policy.tsv](../../../docs/rc-policy.tsv).

## What a Remote Control session actually is

`claude --remote-control <name> --background` starts an interactive session
detached, with Remote Control on. It dials **out** to Anthropic and then shows
up in the account — on the phone, and at `https://claude.ai/code/<bridge id>`.

There is no inbound port, no tunnel, nothing for the tailnet to carry, and no
credential to hand you. "Connection info" is one URL, and the session reaches
the phone whether or not anybody reads it. That is why the notification is
quiet (`-1`, ladder `none`): it is the thing you asked for arriving, not an
incident, and there is nothing to acknowledge.

## Four things established by running it, not by reading docs

All on 2026-09-16, on a test container. Each one would have produced a plausible bug.

**`state: "blocked"` is the normal idle state.** `claude agents --json` reports
a session waiting for its first prompt as blocked. The field that actually
separates healthy from stuck is `needs`: `"send a prompt to start"` is fine,
anything else is a dialog nobody can answer. `labfn/rc.py` keys off `needs`.

**The two state files spell the session id differently, and only one is a
working URL.**

```
~/.claude/jobs/<short>/state.json    bridgeSessionId = cse_01SFMq…
~/.claude/sessions/<pid>.json        bridgeSessionId = session_01SFMq…
```

Same ULID. The URL takes the `session_` form. A link built from `cse_` is a 404
that looks like a bug in Remote Control.

**`bridgeSessionId` is `None` until RC finishes connecting** — about 20 s.
Reading it immediately gets `None` and looks like a failed spawn, so
`wait_for_link` polls.

**A workspace that has never been trusted parks the session forever.** The
first hand-run session in `workspace-repo` sat with
`needs: "approve 1 new project MCP server (hatchet-docs) — attach to respond"`
and `bridgeSessionId: None`. It existed, held a slot, and never reached the
phone. That is what `ensure_project_trust` prevents.

## ⚠️ Pre-approval writes Claude Code's own state file

There is no supported command for this — `claude mcp` has add/get/list/remove
and no approve. A repo-level `.claude/settings.json` carrying
`enabledMcpjsonServers` was tried first and had **no effect**; that file was
deleted rather than left in place, because a settings file that looks like it
works and does not is a trap.

The approval is read from `~/.claude.json`, under `projects.<absolute path>`:

```json
"hasTrustDialogAccepted": true,
"enabledMcpjsonServers": ["hatchet-docs"]
```

`ensure_project_trust` writes exactly those two keys, atomically (a running
session shares that file), for the servers named in the workspace's
`mcp_servers` cell. **Every server in that cell is approved without a prompt** —
adding one is the same decision as tapping "Use this MCP server", made in
advance and visible in a diff. Named servers only, never
`enableAllProjectMcpServers`: a server a future commit adds to `.mcp.json`
should need its own decision.

## The budget, and why it is not a gate on everything

`docs/rc-policy.tsv` is default-deny — a workspace with no row **cannot** be
provisioned, the same rule `policy.tsv`, `power-policy.tsv`, `drift-map.tsv`
and `fleet.tsv` all follow. Within `max_concurrent` / `max_per_day` the
provisioning is automatic; above it the request waits for a human, with APPROVE
and DENY links in the notification.

Nothing about an interactive session is self-limiting: a retry loop, a typo or
an agent asking for "one more" spends real quota and leaves sessions to scroll
past. Gating *everything* would put a tap in the middle of the magic; gating
nothing has no ceiling. The budget is the middle, and it is the shape dbfleet's
remediation budget already proved here.

**Live sessions are counted by asking the box** (`claude agents --json`), not
from a ledger. A ledger drifts the first time a session is stopped from the
phone, and a budget fed by a drifted ledger refuses everything — which looks
exactly like the whole tier being broken.

## Why two Hatchet tasks

`rc_provision` is an ordinary task; `rc_approval_watch` is durable and **its
first statement is the wait**.

A durable task re-runs its Python from the top on every resume, and Hatchet
evicts a task whose sleep exceeds the eviction TTL — so anything with a side
effect before the wait happens again on every eviction. `gatus_escalate` lost
27 of 50 re-checks to exactly that (known-issues-resolved #27). Keeping the
page and the `awaiting-approval` publish in the non-durable task makes the
mistake unavailable rather than merely avoided.

The approve/deny links are HMACs, like `/ack`, but **the HMAC covers the
decision as well as the request id** — holding the APPROVE link tells you
nothing about the DENY link and neither can be edited into the other. An ack is
an observation; a decision is an instruction that creates something.

## Answering `lab/agent/README.md`'s "Why not Hatchet"

That README argues against putting the agent tier on Hatchet:

> Hatchet's workers run a CI-built image holding the read-only PVE/PBS tokens;
> this runs an agent with `--dangerously-skip-permissions`. Different trust
> boundaries, and merging them would quietly hand the agent the worker's
> credentials.

Right about the danger, wrong about the conclusion for *this* job:

- **Nothing is merged.** This is a separate pool, separate process, separate
  host, separate `.env`. It holds a Hatchet token, the ingress bearer, the `rc`
  NATS password and the Pushover pair — and **no PVE or PBS credential at
  all**. `install.sh` refuses to start if it finds one.
- **An RC session is not a headless agent.** It is interactive; you drive it
  from the phone and answer its own permission prompts. No
  `--dangerously-skip-permissions`, which was the specific thing that made the
  queued-job boundary hard.
- **"A directory and a path unit cost nothing" does not cover this.** True for
  fire-and-forget jobs. Not true of something that holds a request open for
  twelve hours waiting for a tap, survives a reboot while doing it, and then
  acts — that is durable execution, and hand-rolling it here is the
  lockfile-and-state-file antipattern functions-plan.md §1 exists to stop.

The `lab-task` queue is untouched.

A fourth NATS user, `rc`, was added for the same reason: the unrestricted `fn`
credential is documented as "the workflow host and nowhere else", and this pool needs
publish plus KV and **no event history at all**. See
[lab/nats/README.md](../../nats/README.md).

## This pool runs two families now

Since 2026-09-20 it also registers `job_admit` and `job_watch`, the execution
spine of [docs/agent-jobs-plan.md](../../../docs/agent-jobs-plan.md) — long-
running headless jobs in a git worktree each, operator view in
[../README.md](../README.md). Both families are here for the same reason and it
is not credentials: each needs something that exists only on this host. A
session needs `claude`; a job needs a git checkout and the `agent` user's
systemd manager. Neither could run on the workflow host whatever tokens it held.

The pool is still **named** `lab-rc`, which is now wrong, and the rename to
`lab-agent` is the first item of the next phase — it touches the unit name,
`HATCHET_WORKER_NAME` in `/etc/lab-rc/rc.env` **on the host**, `install.sh`,
`deploy.sh`, the registry and three READMEs, and that wants its own deploy
rather than sharing one with the thing being named.

Two host facts the job half adds, both written by `install.sh` and both
invisible until they are missing:

- **`loginctl enable-linger agent`**, or the user manager exits with the last
  login session and takes every running job with it.
- **`XDG_RUNTIME_DIR` / `DBUS_SESSION_BUS_ADDRESS`** in the worker's drop-in,
  because a system unit with `User=agent` inherits neither and `systemd-run
  --user` then cannot find the manager *even with linger on*.

## Operating it

```bash
systemctl status agent-rc-worker
journalctl -u agent-rc-worker -f
runuser -u agent -- bash -lc 'claude agents'          # what is actually running
runuser -u agent -- bash -lc 'claude stop <short-id>' # end one
# bash -lc, not a bare `runuser -u agent -- claude`: claude lives in
# /home/agent/.local/bin, which only a login shell puts on PATH (see below)

runuser -u agent -- systemctl --user list-units 'lab-job-*.service'   # jobs
loginctl show-user agent --property=Linger                            # must be yes
lab-jobs                                   # queued, running, recent, from the ledger
lab-jobs <id>                              # the authoritative record for one job
```

`lab-jobs` reads LAB_KV through this pool's venv and credentials, which is why
it is a shim `install.sh` writes rather than a script on PATH. It only reads —
it cannot start, stop or cancel anything. The `job.index` key it lists from is
best effort, since `kv_put` is last-write-wins, so a job missing from the
listing means the index is behind and never that the job does not exist; ask
for it by id, which reads `job.<id>` directly. `jobs.example.internal`
([plan §10](../../../docs/agent-jobs-plan.md)) replaces the listing, and this
stays as the thing you run when Caddy is what broke.

### Smoking the job tier

```bash
jobsmoke render burst      # what a round would submit; publishes nothing
jobsmoke submit burst      # three at once against max_concurrent 2
jobsmoke status            # page, ledger, units, worktrees, runner log
jobsmoke clean --yes       # drop the smoke worktrees and their branches
```

Four rounds, each asking one question a fixture cannot: `one` (does a job go
all the way through), `burst` (does the third of three queue, visibly, and then
start), `refuse` (three different refusals, none of which may cut a worktree),
`tight` (a 60s ceiling the executor actually hits, and `queue_ttl_s=0` refusing
instead of queueing). They submit against the `job-smoke` and `job-smoke-tight`
rows in [docs/job-policy.tsv](../../../docs/job-policy.tsv) — haiku, short
ceilings, the same repo as `workspace-repo` so a smoke branch shows up in the same
`git worktree list`.

Rounds publish straight to the ingress, so a green run exercises the same path
a human does — same subject, same bridge, same Hatchet event. There was a
`jobsmoke feed` subcommand and a `jobfeed.py` standing in for the NATS→Hatchet
hop while the the workflow host image lacked the `lab.job` route; the image was rebuilt on
2026-09-20 and both were deleted the same day. A stand-in left lying around is
how you stop being sure which one a green run exercised.

One thing that stand-in established is worth keeping: the `rc` credential is
publish-only, so `lab.job.>` comes back `nats: permissions violation for
subscription`. **119 cannot read the spine at all.** That is exactly why
`job_watch` reading `done/<id>.status` off local disk is not merely belt and
braces — on this box it is the only source of truth that does not depend on 117
being right.

**`sudo` is not installed on the agent host** and never was — Debian 13 minimal does not
ship it. Every `sudo -u agent` in this README and in `install.sh` was written
from the workstation, where it works, and the installer died on the first real
deploy because of it: `command -v claude` came back empty and the script
reported "the agent user has no 'claude' on PATH", which is a missing-sudo
failure wearing a missing-Claude costume. `install.sh` now picks `runuser`
(util-linux, always present) and falls back to `sudo` only if it finds it.

The pool runs as `agent`, the same unprivileged user as the queue. What it can
do: spawn `claude` in a directory named by the policy, and write
`~agent/.claude.json`. It holds no PVE or PBS API token and `install.sh` refuses
to start if it finds one.

⚠️ **It is no longer true that the agent user "holds no key to another host".**
On 2026-09-20 `/home/agent/.ssh/id_ed25519` was authorized as **root on
hypervisor-01 and on every running LXC**, at the operator's request, for parity with
the workstation. The API-token boundary this pool was built around still holds
and is still worth holding — but an RC session can now `ssh root@hypervisor-01`
and run `pct`, so the container is no longer the blast radius. See
`lab/agent/README.md`.

## Traps

### ⚠️ Restarting this worker ends every live RC session

Found on 2026-09-20, by a deploy that did it. `claude --remote-control
--background` is spawned **by** this worker, so it inherits the unit's cgroup
and stays there even after reparenting to pid 1 — `ps` shows `PPID 1` and hides
this completely; only `/proc/<pid>/cgroup` tells the truth. With systemd's
default `KillMode=control-group`, `systemctl restart agent-rc-worker` SIGTERMs the
whole cgroup, and `deploy.sh` restarts the worker every time. Sessions were
dying on the phone and it looked like they were doing it on their own.

`KillMode=process` is now set and the processes survive. **That is not
sufficient**, and the same deploy proved it: `PrivateTmp=true` gives the unit a
private `/tmp` that systemd replaces on restart, so a surviving session is left
holding a `/tmp` that no longer matches what new processes see — Claude Code
keeps its daemon sockets and per-session state there, and the session came
apart on the next shell it opened.

Until `labfn/rc.py` spawns through `systemd-run --user --scope` — giving each
session its own cgroup under the agent user manager, exactly as a **job**
already gets (`labfn/jobs.py`) — treat restarting this unit as an operation
that ends every live session, and do it deliberately. That fix is the real one;
both settings above are mitigations.

`deploy.sh` now says so on the phone (2026-09-30). Before it restarts anything
it asks 119 which sessions are live, puts them in `lab.deploy.rc-worker.started`,
and waits `NOTICE_LEAD_S` (15 s, 0 when nothing is live) while
`fn/deploy_notice` on **117** pages "lab-rc going down" with the list, then
"back up" or "deploy FAILED" when it ends. It runs on the workflow host because a notice sent
by the pool being restarted can be cut off by its own restart. A session that
ended stays ended; `claude respawn <id>` (nsenter form) brings one back.

`claude agents` lists dead sessions too, so the list is only sent when a
`claude` process is actually in this unit's cgroup. The first run of this named
three sessions that had been dead for hours; with no process there it now says
nothing ends. And until 2026-09-30 `install.sh` never restarted the worker at all
(`enable --now` only starts a stopped unit), so `deploy.sh` now also fails the
deploy unless the PID changed.

### Found by the first deploy, 2026-09-20

Six, in the order a deploy meets them. All are fixed. Not one was a design
error and not one was findable without running it against the real host — the
tier worked on the first request after the last of them.

**`CLAUDE_BIN` fell back to bare `claude`, which a systemd unit cannot find.** A
service gets a minimal PATH and Claude Code lives in `~agent/.local/bin`, so
every provision died on `FileNotFoundError: [Errno 2] No such file or directory:
'claude'` — *after* the policy read had already succeeded, which made it look
like a Claude Code problem rather than a PATH one. `install.sh` had known the
absolute path since its own preflight check and only logged it; it now writes it
into a `agent-rc-worker.service.d/10-claude-bin.conf` drop-in, rather than
hardcoding a path in the unit, so a host that installs Claude Code somewhere
else still gets a correct value.

This is the **third** appearance of one trap: a non-login context does not have
the agent's PATH. It also bit `runuser -u agent -- claude` (needs `bash -lc`)
and `install.sh`'s own preflight. If something on this box cannot find `claude`,
check PATH before anything else.

**`sudo` is not installed on the agent host.** `install.sh` used it seven times. See the
note under "Operating it" above.

**httpx does not use the system CA store, so every policy read failed TLS.**
`labfn/repo.py` fetches `rc-policy.tsv` from `https://git.example.internal`. the agent host
trusts the Caddy root, and `images/lab-base/Dockerfile` installs it and runs
`update-ca-certificates` with a build-time check — and none of that reaches
httpx, which verifies against **certifi's** bundle inside site-packages:

```
httpx.ConnectError: [SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed
```

The build-time guard passed the whole time because it checked that the *file*
arrived, not that anything could use it. Fixed twice: `SSL_CERT_FILE` is set in
`agent-rc-worker.service` for this pool, and in `lab-base` itself as an `ENV` so
every image built from it is fixed at the source — that second half **needs a CI
rebuild of lab-base to take effect.**

**`GITEA_TOKEN` was empty, and a private repo makes that a 404.** Gitea does not
answer 401 for an unauthenticated read of a private repo; it answers "not
found", indistinguishable from a renamed file. `repo.py`'s error said "if it was
renamed, the function that reads it needs updating too", which sends you to the
wrong place. It now checks for an empty token and says so. **117's worker has the
same empty `GITEA_TOKEN`** — harmless today, because `rc_provision` is
`repo.py`'s only caller anywhere, and a latent trap for the next workflow that
reads policy.

**`StartLimitIntervalSec` was in `[Service]`, where systemd ignores it** and
says so on every `daemon-reload`. The rate limit was therefore the default —
five starts in ten seconds, then the unit stays dead — which is exactly what
`Restart=always` was chosen to prevent. Moved to `[Unit]`.

**`lab-rc` was installed nowhere**, neither on the workstation nor on the agent host, and
its `find_token` resolved the repo fallback relative to its own file — so once it
*was* on PATH it looked in `$HOME/functions/compose/.env` and reported no
`INGRESS_TOKEN` on the one machine that has one. Both fixed; it also now goes in
as root and drops to `agent`, because nothing is authorized for `agent@119`.

### A session that never connects is retried, then paged (2026-09-30)

On 2026-09-29 two requests were accepted, ran, and never reached the phone —
`bridgeSessionId` stayed null. One timed out in `wait_for_link`, the task raised,
Hatchet's retry hit `claim_once` and finished in 2 ms as "duplicate delivery",
and the session carried on for 70 minutes unlinked with nobody told. The other
came back "blocked" ten seconds in, because `needs` is also written by the
session in its own words ("send the task whenever ready") and was being read as
a dialog.

Now: `_provision` stops a session that misses the 90 s window
(`claude stop`, **not** `rm` — the transcript is the only record of why),
spawns a fresh one, and tries up to three times. Retries do not spend extra of
`max_per_day`. When they run out it publishes `lab.rc.request.<id>.failed` and
pages at priority 0, naming the abandoned ids and anything it could not stop, and
**returns** rather than raises so there is no retry left to swallow it. Each
abandoned attempt publishes `lab.rc.session.<short>.abandoned`. Only a `needs`
ending "attach to respond" counts as a dialog; anything else without a bridge id
keeps being waited on. That marker is one observed phrasing — a dialog worded
differently costs three attempts and then a page carrying its `needs`, not a
silent hang.

**Why it connects or not is still unknown.** This makes the failure visible and
usually recoverable; it does not explain it.

### Standing traps

**Every `path` in rc-policy.tsv must exist on the agent host.** The paths shipped assume
`/home/agent/workspace/…`; a request naming a workspace whose directory is
missing is refused by `spawn`, which is the right failure but reads as a policy
error rather than a missing directory. Both were created on 2026-09-20 —
`workspace-repo` as a **second checkout**, separate from the queue's
`/home/agent/src/workspace`, because `agent-runner` fast-forwards its own
before every job and would fight a session holding uncommitted work.

**Claude Code has to be logged in as `agent`.** `install.sh` checks for the
state directory, but a session whose credential expired fails at provision time
the same way queued jobs do — `lab/agent/README.md` documents that failure mode
and it applies here unchanged.

**`lab-rc` exits non-zero if the ingress refuses**, deliberately unlike
`lab/lab-publish`, which always exits 0. Telemetry must never break the thing
it reports on; a *request* that silently did not happen leaves you waiting for
a session nobody asked for.

**The source is rsynced to the agent host**, which `functions/README.md` refuses to do for
117. That rule exists because the workflow host runs a CI-built image, so the image is the
answer to "what is running". 119 runs native Python under systemd — no image,
so no second version of the truth. The deploy publishes its git sha so the
question stays answerable.
