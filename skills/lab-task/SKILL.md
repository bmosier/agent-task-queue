---
name: lab-task
description: Launch an unattended Claude Code job on the homenet lab agent box (the agent host) — it runs headless in its own git worktree and reports to the user's phone when done. Use when the user wants work done in the background, says "run this on the lab", "kick off a job", or says /lab-task. Works from any directory on any lab machine — it does not need the workspace-repo repo.
allowed-tools: Bash, Read
---

# lab-task — work that outlives the session that asked for it

Submitting **publishes one event and returns**. Nothing runs here. `job_admit`
on the agent host reads the policy, cuts a git worktree, and hands the job to systemd,
which owns it from there. The laptop can sleep, the wifi can drop, this session
can end: the job keeps running and the result reaches the user's phone.

`lab-job` is the right command. It has worked end to end on the real path since
**2026-09-20**, when the the workflow host image was rebuilt with the `lab.job` route.

If a submission ever comes back **ACCEPTED BUT NOT ADMITTED**, that route is the
first thing to check — it is the one that has actually been missing:

```bash
ssh root@functions.example.internal 'docker exec fn-bridge grep -c "lab\.job" /app/bridge.py'
```

`0` means the bridge image has regressed to one without the route and **no** job
submission can reach Hatchet; the fix is a the workflow host image rebuild, nothing on the agent host.
Non-zero means look at the worker instead: `systemctl status agent-rc-worker` and
`journalctl -u agent-rc-worker -n 50`, both on the agent host.

## Do this

```bash
lab-job "re-verify registry.tsv against the live hosts"
lab-job -w job-smoke "prove the plumbing works"   # haiku, 10-minute ceiling
lab-job -m opus -e max "rewrite the ingress auth" # override the row's defaults
```

Pass the user's own words as the prompt, expanded only as far as they asked for.
The job is headless with no one to ask, so a vague prompt comes back as a vague
result two hours later. If the request is genuinely ambiguous, resolve it with
the user **before** submitting, not after.

`lab-job` prints the id, then waits for `job_admit` to record it and prints the
ledger row. **Report what it actually said.** A submission that is accepted but
never admitted is the failure mode this tier has really had — see below.

## Defaults you may override, ceilings you may not

`-m/--model` and `-e/--effort` override the workspace's row for that one job.
Effort is `low|medium|high|xhigh|max` and is validated locally, before anything
is published. The **budgets** — `max_concurrent`, `max_per_day`, `timeout_s` —
have no flags, deliberately: a submission that could raise its own ceiling is
not a ceiling. To change one, pick a workspace whose row already says what you
want, or edit `docs/job-policy.tsv`, which is read at runtime from Gitea and
takes effect on the next submission with no redeploy.

Pass these when the user asks. Otherwise leave the policy default alone rather
than choosing for them.

| workspace | model | ceiling | for |
|---|---|---|---|
| `workspace-repo` | policy default | 2h | real work on the lab repo |
| `job-smoke` | haiku | 10 min | proving the plumbing |
| `job-smoke-tight` | haiku | 60 s | exercising the timeout path |

A workspace with no row **cannot** run a job — default-deny. If the user names
one you do not recognise, submit it and let the policy refuse it.

## Watching it

```bash
lab-job status <id>     # the authoritative ledger record
lab-job list            # queued, running, recent
lab-task log <id>       # the rendered transcript, once it has one
```

`https://jobs.example.internal/` is the same thing as a page. Queued, running, done and
failed counts are also a tile on the lab homepage.

A job over `max_concurrent` is **queued**, not refused — visibly, with a
deadline — and starts when a slot frees. That is the system working. Do not
resubmit it.

## ⚠️ "Accepted" is not "running"

A 202 from the ingress means the event reached the spine. It does not mean
anything ran. If `lab-job` ends with **ACCEPTED BUT NOT ADMITTED**, no worktree
was cut and nothing is running — do not tell the user it is working, and do not
assume it will start later.

Diagnose in this order, and the first one has actually been wrong:

```bash
ssh root@functions.example.internal 'docker exec fn-bridge grep -c "lab\.job" /app/bridge.py'
```

`0` means the bridge image predates the `lab.job` route, so **no** job
submission can reach Hatchet — a the workflow host image rebuild, nothing on the agent host
(`docs/agent-jobs-plan.md` §13 item 8). Then: `systemctl status agent-rc-worker`
and `journalctl -u agent-rc-worker -n 50`, both on the agent host.

## The other tier, and when to offer it

There are two ways to run something on the agent host and they are **not**
interchangeable:

| | `lab-job` | `lab-task` |
|---|---|---|
| where it runs | its own worktree, `/home/agent/jobs/<id>` on branch `job/<id>` | the **shared** checkout `/home/agent/src/workspace` |
| budget, queue, watch | yes | none |
| needs the the workflow host bridge | yes | no |
| options | `-w`, `-m`, `-e` | `--model`, `--effort`, `--timeout`, `--cwd`, `-f` |

Prefer `lab-job`. Reach for `lab-task` only when the user wants the shared
checkout on purpose, or when the bridge is down — and say which you used.

`lab-task` also has `follow <id>`, `resume <id> "..."` and `raw <id>`, which
`lab-job` does not. And because both tiers share one executor, **`lab-task log
<id>` works on a job-tier id too** — the transcript lands in the same place.

So when the job tier is blocked, `lab-task "..."` still works. **Offer it; do
not switch to it silently.** A job the user expected to be isolated running in
the shared checkout — beside whatever an RC session has uncommitted there — is
the kind of surprise that costs someone's afternoon. Say which tier you used.

## Never resubmit on failure without being asked

Each submission is a real agent with `--dangerously-skip-permissions` on a
2-core box. If something fails, report it and stop.

## If the CLIs are not on PATH

`lab-job` and `lab-task` are single files with no dependencies:
`~/.local/bin/`, `/usr/local/bin/`, or `lab/agent/` in a workspace-repo checkout,
runnable in place. `lab-job` needs the ingress bearer (it says where it looked
if it cannot find one); `lab-task` needs the ssh key to the agent host.

## Related

- `lab/agent/README.md` — the operator view of the whole tier.
- `docs/agent-jobs-plan.md` — why Hatchet watches rather than executes.
- `docs/job-policy.tsv` — the budgets, and the file to edit to change one.
- Use the **lab-rc** skill instead when the user wants a session to drive
  themselves rather than work done unattended.
