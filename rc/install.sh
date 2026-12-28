#!/usr/bin/env bash
#
# Install the lab-rc worker pool. Runs as root ON the agent host. Idempotent.
#
#   ssh -i ~/.ssh/id_ed25519 root@agent.example.internal 'bash /opt/rc-worker/install.sh'
#
# Normally invoked by ../rc/deploy.sh from the workstation, which rsyncs the
# source here first.
#
# ⚠️ IT WILL NOT WRITE A PVE OR PBS TOKEN, and that is not an omission. See the
# README: this pool exists alongside the the workflow host pool precisely because it holds a
# different, smaller set of credentials.

set -euo pipefail

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "must run as root"
SRC="${SRC:-/opt/rc-worker}"
[[ -f "${SRC}/rc_worker.py" ]] || die "${SRC}/rc_worker.py missing -- run deploy.sh from the workstation first"

id agent >/dev/null 2>&1 || die "no 'agent' user -- run lab/agent/deploy.sh first"
command -v python3 >/dev/null || die "python3 not found"

# `sudo` is NOT installed on the agent host (Debian 13, minimal) and this is where the
# first deploy died: every drop-to-agent call returned nothing, `command -v`
# came back empty, and the script reported "the agent user has no 'claude' on
# PATH" -- a missing-sudo failure wearing a missing-Claude costume. runuser is
# util-linux and always present; sudo stays as the fallback for a host with it.
if command -v runuser >/dev/null 2>&1; then
  as_agent() { runuser -u agent -- "$@"; }
elif command -v sudo >/dev/null 2>&1; then
  as_agent() { sudo -u agent "$@"; }
else
  die "neither runuser nor sudo on this host -- cannot drop to the agent user"
fi

# Claude Code has to be present AND logged in. A worker that starts fine and
# then fails every provision with "Not logged in" is the failure mode the agent
# queue already documents; catch it here instead.
CLAUDE_BIN="$(as_agent bash -lc 'command -v claude' 2>/dev/null || true)"
[[ -n "$CLAUDE_BIN" ]] || die "the agent user has no 'claude' on PATH -- run lab/agent/deploy.sh"
log "claude: ${CLAUDE_BIN} ($(as_agent "$CLAUDE_BIN" --version 2>/dev/null || echo '?'))"
as_agent test -s /home/agent/.claude/.credentials.json \
  || as_agent test -d /home/agent/.claude \
  || die "the agent user has no Claude Code state -- run /login inside lab-claude first"

# --- the systemd user manager, and linger --------------------------------
#
# ⚠️ THE TRAP THAT DOES NOT ANNOUNCE ITSELF. workflows/job_admit starts each
# job as a transient *user* unit:
#
#   systemd-run --user --unit=lab-job-<id> --collect -- .../agent-runner <id>
#
# systemd then owns the process, so a job survives the worker restarting and
# gets its own journal. But an `agent` user with no login session has no user
# manager at all -- and without linger the manager exits with the LAST login
# session and takes every running job with it. From the outside that is jobs
# dying at random, correlated with nothing. docs/agent-jobs-plan.md §4 and §13
# trap 5.
#
# Enabled here rather than in lab/agent/install.sh because this is the half
# that launches user units; the queue's own drain never needs it.

AGENT_UID="$(id -u agent)"
if loginctl show-user agent --property=Linger 2>/dev/null | grep -q 'Linger=yes'; then
  log "linger already enabled for agent (uid ${AGENT_UID})"
else
  log "enabling linger for agent -- without it every detached job dies with the last session"
  loginctl enable-linger agent
fi

# The manager is started asynchronously, so /run/user/<uid> is not there the
# instant enable-linger returns.
for _ in $(seq 1 20); do
  [[ -d "/run/user/${AGENT_UID}" ]] && break
  sleep 0.5
done
[[ -d "/run/user/${AGENT_UID}" ]] || die "/run/user/${AGENT_UID} never appeared after
  'loginctl enable-linger agent'. Nothing can launch a job without it -- check
  'systemctl status user@${AGENT_UID}.service' before going further."

# And prove the bus is actually reachable as that user, which is a different
# question from the directory existing: a system unit with User=agent inherits
# neither XDG_RUNTIME_DIR nor DBUS_SESSION_BUS_ADDRESS, so `systemd-run --user`
# cannot find the manager even when it is running. The drop-in below supplies
# both; this is the check that they are the right values.
if as_agent env "XDG_RUNTIME_DIR=/run/user/${AGENT_UID}" \
   "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${AGENT_UID}/bus" \
   systemctl --user list-units --no-legend --plain 'lab-job-*.service' >/dev/null 2>&1; then
  log "agent's systemd user manager answers on its bus"
else
  die "agent's systemd user manager is not answering on
  unix:path=/run/user/${AGENT_UID}/bus. job_admit cannot start anything until it does."
fi

# --- the job worktrees ---------------------------------------------------
#
# One `git worktree add` per job lands here (docs/agent-jobs-plan.md §7).
# Deliberately NOT under a checkout's .claude/worktrees: that is Claude Code's
# own namespace, its cleanup asks a human at session exit, and a headless job
# has no human. See functions/labfn/jobs.py for the whole argument.
install -d -o agent -g agent -m 0755 /home/agent/jobs

# Every `repo` cell in docs/job-policy.tsv must exist ON THIS HOST or the
# submission is refused -- plan §13 trap 3, which is the same trap that made the
# first RC deploy refuse every request because two rc-policy.tsv paths had never
# been created. Warn rather than die: the policy file is read at runtime from
# Gitea and may legitimately name a repo that is about to be cloned.
for repo_path in /home/agent/src/workspace; do
  if [[ -d "${repo_path}/.git" ]]; then
    log "job repo ${repo_path}: $(as_agent git -C "${repo_path}" rev-parse --short HEAD 2>/dev/null || echo '?')"
  else
    log "WARNING ${repo_path} is not a git checkout -- every job naming it will be refused"
  fi
done

log "building the venv"
install -d -o agent -g agent -m 0755 "${SRC}/venv" 2>/dev/null || true
as_agent python3 -m venv "${SRC}/venv" 2>/dev/null || true
# The SAME requirements.txt the the workflow host image is built from -- one file, both ends,
# no drift. It pulls in two packages this pool never imports (cryptography for
# cert_expiry_watch, dnspython for dns_health); that costs a few seconds of
# install and buys a single pinned dependency set.
as_agent "${SRC}/venv/bin/pip" install --quiet --upgrade pip
as_agent "${SRC}/venv/bin/pip" install --quiet -r "${SRC}/requirements.txt"

install -d -m 0750 -o root -g agent /etc/lab-rc
if [[ ! -f /etc/lab-rc/rc.env ]]; then
  # Seeded from what 119 already holds. /etc/agent/agent.conf carries the
  # ingress bearer and the Pushover pair (lab/agent/README.md); the Hatchet
  # token and the `rc` NATS password have to be filled in by hand, because
  # neither exists on this host yet.
  {
    echo "TZ=America/Los_Angeles"
    echo "LABFN_SOURCE=lab-rc"
    echo "HATCHET_WORKER_NAME=lab-rc"
    echo "HATCHET_CLIENT_TLS_STRATEGY=none"
    echo "NATS_URL=nats://functions.example.internal:4222"
    echo "NATS_USER=rc"
    echo "NATS_PASSWORD=CHANGE_ME       # lab/nats/compose/.env NATS_RC_PASSWORD"
    echo "HATCHET_CLIENT_TOKEN=CHANGE_ME # lab/hatchet/mint-token.sh on the workstation"
    grep -hE '^(INGRESS_TOKEN|PUSHOVER_APP_TOKEN|PUSHOVER_USER_KEY|GITEA_TOKEN)=' \
      /etc/agent/agent.conf 2>/dev/null || true
  } > /etc/lab-rc/rc.env
  chmod 0640 /etc/lab-rc/rc.env
  chgrp agent /etc/lab-rc/rc.env
  log "wrote /etc/lab-rc/rc.env -- TWO values still say CHANGE_ME"
else
  log "kept existing /etc/lab-rc/rc.env"
fi

if grep -qE '^(PVE|PBS)_TOKEN' /etc/lab-rc/rc.env 2>/dev/null; then
  die "/etc/lab-rc/rc.env carries a PVE or PBS token. Remove it -- this pool is
  separate from the the workflow host pool BECAUSE it does not hold those, and an env that
  has them has merged the two trust boundaries this design keeps apart."
fi

install -m 0644 "${SRC}/agent-rc-worker.service" /etc/systemd/system/agent-rc-worker.service

# --- lab-jobs -------------------------------------------------------------
#
# Reads the job ledger out of LAB_KV, so it needs nats-py and the lab's NATS
# credentials -- both of which live with the pool and nowhere else on this box.
# Hence a shim rather than a script on PATH: the venv's interpreter and
# /etc/lab-rc/rc.env are host facts, the same two the drop-in below exists for.
#
# Sourced with `set -a` rather than read by systemd, because this is not a
# unit. The shell strips the trailing `# ...` comments in rc.env on the way,
# which is one fewer thing to be surprised by than systemd's handling of them.
if [[ -f "${SRC}/lab-jobs" ]]; then
  chmod 0755 "${SRC}/lab-jobs"
  cat > /usr/local/bin/lab-jobs <<EOF
#!/bin/sh
# Written by lab/agent/rc/install.sh -- do not edit by hand.
set -a
. /etc/lab-rc/rc.env
set +a
exec ${SRC}/venv/bin/python ${SRC}/lab-jobs "\$@"
EOF
  chmod 0755 /usr/local/bin/lab-jobs
  log "lab-jobs installed -- queued, running and recent jobs from the ledger"
else
  log "WARNING ${SRC}/lab-jobs missing -- deploy.sh should have copied it"
fi

# --- lab-coverage ---------------------------------------------------------
#
# The guest-coverage matrix out of LAB_KV (docs/guest-coverage-plan.md §5.3).
# Same shim, same reasons as lab-jobs above.
if [[ -f "${SRC}/lab-coverage" ]]; then
  chmod 0755 "${SRC}/lab-coverage"
  cat > /usr/local/bin/lab-coverage <<EOF
#!/bin/sh
# Written by lab/agent/rc/install.sh -- do not edit by hand.
set -a
. /etc/lab-rc/rc.env
set +a
exec ${SRC}/venv/bin/python ${SRC}/lab-coverage "\$@"
EOF
  chmod 0755 /usr/local/bin/lab-coverage
  log "lab-coverage installed -- every guest against every per-guest policy"
else
  log "WARNING ${SRC}/lab-coverage missing -- deploy.sh should have copied it"
fi

# --- the status page ------------------------------------------------------
#
# jobs.example.internal (docs/agent-jobs-plan.md §10). Its own unit, not a thread in
# the worker: a page that renders the ledger must not be able to take the thing
# that WRITES the ledger down with it, and a worker restart must not blank the
# dashboard.
if [[ -f "${SRC}/jobs-page.py" ]]; then
  chmod 0755 "${SRC}/jobs-page.py"
  install -m 0644 "${SRC}/lab-jobs-page.service" /etc/systemd/system/lab-jobs-page.service
  systemctl daemon-reload
  systemctl enable --now lab-jobs-page >/dev/null 2>&1 || true
  systemctl restart lab-jobs-page
  sleep 2
  if curl -fsS --max-time 5 -o /dev/null http://127.0.0.1:8098/healthz; then
    log "jobs page healthy on 8098 -- Caddy proxies jobs.example.internal to it"
  else
    log "WARNING the jobs page is not answering on 8098:"
    systemctl --no-pager --lines=10 status lab-jobs-page || true
  fi
else
  log "WARNING ${SRC}/jobs-page.py missing -- deploy.sh should have copied it"
fi

# ⚠️ THE ABSOLUTE PATH TO `claude`, AS A DROP-IN.
#
# labfn/rc.py falls back to bare "claude", and a systemd service gets a minimal
# PATH -- /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin -- which
# does not include ~agent/.local/bin where the installer puts it. So every
# provision died on:
#
#   FileNotFoundError: [Errno 2] No such file or directory: 'claude'
#
# after the policy read had already succeeded. This script has known the right
# path since line 42 and used to only log it; now it writes it down. A drop-in
# rather than a hardcoded path in the unit, so a host that installs Claude Code
# somewhere else still gets a correct value. Same PATH-in-a-non-login-context
# trap as `runuser -u agent -- claude` needing `bash -lc`.
install -d -m 0755 /etc/systemd/system/agent-rc-worker.service.d
cat > /etc/systemd/system/agent-rc-worker.service.d/10-claude-bin.conf <<EOF
# Written by lab/agent/rc/install.sh -- do not edit by hand.
[Service]
Environment=CLAUDE_BIN=${CLAUDE_BIN}
# ⚠️ THE OTHER HALF OF THE LINGER STORY, and it is not optional.
#
# This is a SYSTEM unit with User=agent, which inherits neither of these. Without
# them \`systemd-run --user\` in labfn/jobs.py cannot find agent's session bus and
# every job fails to launch -- with "Failed to connect to bus", which names the
# bus and not the missing variable. The uid is a host fact, which is why it is
# written here by the installer rather than hardcoded in the unit.
Environment=XDG_RUNTIME_DIR=/run/user/${AGENT_UID}
Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${AGENT_UID}/bus
Environment=AGENT_JOBS=/home/agent/jobs
Environment=AGENT_QUEUE=/var/lib/agent/queue
Environment=AGENT_RUNNER=/usr/local/lib/agent/agent-runner
EOF
chmod 0644 /etc/systemd/system/agent-rc-worker.service.d/10-claude-bin.conf
log "CLAUDE_BIN pinned to ${CLAUDE_BIN}; user bus pinned to /run/user/${AGENT_UID}"

systemctl daemon-reload

if grep -q 'CHANGE_ME' /etc/lab-rc/rc.env; then
  log "NOT starting: fill in the CHANGE_ME values first, then:"
  echo "    systemctl enable --now agent-rc-worker"
else
  # restart, not `enable --now`: --now only STARTS a stopped unit, so from
  # 2026-09-16 to 2026-09-30 every deploy put new code on disk and left the old
  # code running. Found when a deploy's "back up" notice arrived and the PID had
  # not changed. This ends every live session (README, "Traps") -- deploy.sh
  # pages first, then checks the PID moved.
  systemctl enable agent-rc-worker
  systemctl restart agent-rc-worker
  sleep 3
  systemctl --no-pager --lines=15 status agent-rc-worker || true
fi

cat <<'NOTE'

Next:
  1. docs/rc-policy.tsv lists the workspaces that may be provisioned. Every
     `path` in it must EXIST ON THIS HOST or the request is refused.
     docs/job-policy.tsv does the same for jobs, with `repo` instead of `path`.
  2. Request a session: lab-rc "have a look at the drift findings"
  3. Watch it:          journalctl -u agent-rc-worker -f

Jobs, which this pool also runs since 2026-09-20:
  lab-task needs the ingress front door before it can queue through Hatchet --
  that is the next phase. Until then, publish a submission by hand:

    curl -fsS -X POST https://hook.example.internal/publish/lab.job.$(date -u +%Y%m%dT%H%M%SZ)-test.submitted \
      -H "Authorization: Bearer $INGRESS_TOKEN" -H 'Content-Type: application/json' \
      -d '{"workspace":"workspace-repo","prompt":"print the git sha and stop","submitted_by":"me"}'

  A job's own journal:  runuser -u agent -- systemctl --user status lab-job-<id>
  Its worktree:         /home/agent/jobs/<id>  (kept if it has uncommitted work)
NOTE
