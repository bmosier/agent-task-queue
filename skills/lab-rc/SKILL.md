---
name: lab-rc
description: Request a Claude Code Remote Control session in the homenet lab, so it appears on the user's phone. Use when the user asks for an RC session, a session on their phone, to "pick this up on mobile", or says /lab-rc. Works from any directory on any lab machine — it does not need the workspace-repo repo.
allowed-tools: Bash, Read
---

# lab-rc — a session on your phone

`lab-rc` **publishes one event and returns.** It does not start anything
locally. The `lab-rc` worker pool on the agent host decides whether to provision, and
the session — if it happens — dials out to Anthropic and appears in the user's
account, on the phone and at `https://claude.ai/code/<bridge id>`.

That split is the design: requesting is cheap and safe from anywhere, and the
thing that can spend quota lives on one host with a budget in front of it.

## Do this

```bash
lab-rc "look at the drift findings"           # workspace: workspace-repo
lab-rc -w scratch "quick question about NATS"
lab-rc -m opus -e max "rewrite the ingress auth"
lab-rc list                                   # live sessions, the box's own view
```

Pass the user's own words as the reason. It goes in the notification and is the
only thing they will see on the phone before opening the session — "look at why
gatus is flapping" is useful, "session" is not.

Report the request id and workspace back. Then stop: the session arrives by
itself and there is nothing to poll.

## Model and effort are defaults, not ceilings

`-m/--model` takes `opus`, `sonnet`, `fable` or a full model name.
`-e/--effort` takes `low`, `medium`, `high`, `xhigh` or `max`. Both override
the workspace's row in `docs/rc-policy.tsv` for that one session — default-deny
governs *which workspaces may be provisioned*, never how hard the model thinks
once one is. Pass them when the user asks for them; otherwise leave the policy
default alone rather than picking for them.

An invalid effort is rejected locally, before anything is published.

## Workspaces

Default is `workspace-repo`. Use `-w scratch` for a question that has nothing to do
with the lab. Anything else must have a row in `docs/rc-policy.tsv` — a
workspace with no row **cannot** be provisioned and the request is refused and
reported. If the user names a workspace you do not recognise, submit it anyway
and let the policy refuse it; do not guess a substitute.

## What "over budget" means, and why it is not an error

Within `max_concurrent` / `max_per_day` the session provisions immediately.
Above it, the user gets a notification with **APPROVE** and **DENY** links and
the request waits — up to twelve hours — for a tap. Both are the system working.
Say which one happened if the output says, and do not resubmit.

## Never retry a failed request without being asked

A second request is a second session, and sessions cost quota and scroll past on
the phone. If it fails, report the error and stop.

## If `lab-rc` is not on PATH

It is one file with no dependencies. In order:

1. `~/.local/bin/lab-rc` or `/usr/local/bin/lab-rc` — installed by
   `lab/agent/deploy.sh` on the workstation, hypervisor-01 and the agent host. **Prefer the
   installed copy over one in a checkout**: a feature branch's copy can be
   behind main and missing options this file documents.
2. `lab/agent/lab-rc` in a workspace-repo checkout, runnable in place.
3. If neither exists, it is a `curl` to the ingress and you can do it by hand —
   but read `lab/agent/lab-rc` first rather than reconstructing the payload from
   memory, because the request id is also half of the approve/deny URL.

## The one failure that is about this machine, not the lab

```
error  no INGRESS_TOKEN found. Looked in $LAB_EVENTS_CONF, ~/.lab-events.conf,
       /etc/agent/agent.conf, /etc/lab-rc/rc.env and functions/compose/.env
```

The machine has no bearer for the ingress. Nothing was published. That is a
setup problem on this host — say so plainly rather than reporting it as the lab
being down, and do not go hunting for the token in other people's files.

## One known wrinkle

`lab-rc list` runs `claude agents --json`, and on the agent host `claude` lives in
`~agent/.local/bin`. From a **non-login** shell — which is what a tool call
usually gets — that is not on PATH and you get `claude: command not found`. It
is a PATH problem, not a missing install. Use `bash -lc 'claude agents'` and say
so; do not report the agent tier as broken.

## Related

- `lab/agent/rc/README.md` — the operator view, the budget, and the traps.
- `docs/rc-sessions-plan.md` — why this shape.
- Use the **lab-task** skill instead when the user wants work done unattended
  rather than a session to drive themselves.
