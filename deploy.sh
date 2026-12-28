#!/usr/bin/env bash
#
# Workstation-side wrapper: rsync this directory to the agent host and run install.sh
# there.
#
#   ./deploy.sh
#
# Unlike lab/registry-cache/deploy.sh and friends, this syncs STRAIGHT TO THE
# CONTAINER rather than to hypervisor-01. Those scripts go via the host because
# their install.sh needs `pct` to create or reconfigure a guest. This one only
# writes files inside an LXC that already exists, so the hop through the
# hypervisor would buy nothing.
#
# It also seeds /etc/agent/agent.conf, which is the one thing 119 cannot do for
# itself: its ssh key is authorized on Gitea and nowhere else, so it has no way
# to read the credentials that already exist on hypervisor-01. This script has
# id_ed25519 and can reach both, so the copy happens here -- host to host,
# never through a file on the Mac.

set -euo pipefail

AGENT_HOST="${AGENT_HOST:-agent.example.internal}"
PVE_HOST="${PVE_HOST:-hypervisor-01}"
REMOTE_DIR="${REMOTE_DIR:-/root/lab/agent}"
KEY="${KEY:-$HOME/.ssh/id_ed25519}"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SSH=(ssh -i "$KEY" -o BatchMode=yes -o ConnectTimeout=10)

echo "==> syncing agent/ to root@${AGENT_HOST}:${REMOTE_DIR}"
# rsync creates the leaf directory but not its parents, and /root/lab does not
# exist on a container that has only ever been provisioned, not deployed to.
"${SSH[@]}" "root@${AGENT_HOST}" "mkdir -p ${REMOTE_DIR}"
rsync -a --delete -e "ssh -i ${KEY} -o BatchMode=yes" \
  --exclude='*.conf' \
  "${SCRIPT_DIR}/" "root@${AGENT_HOST}:${REMOTE_DIR}/"

# --- seed the notification credentials -----------------------------------
#
# Two files on hypervisor-01, concatenated and filtered to the three variables the
# runner actually reads, then written 0600 on the agent host. Piped host-to-host: the
# values pass through this shell's memory and are never written to the Mac's
# disk, never echoed, and never end up in a scrollback.
#
# Refuses to overwrite. Rotating a credential out from under a running service
# is a deliberate act -- same rule as lab/gen-env.sh. Delete the file on the agent host
# and re-run to replace it.

if "${SSH[@]}" "root@${AGENT_HOST}" 'test -s /etc/agent/agent.conf'; then
  echo "==> /etc/agent/agent.conf already populated -- leaving it alone"
else
  echo "==> seeding /etc/agent/agent.conf from ${PVE_HOST}"
  if "${SSH[@]}" "root@${PVE_HOST}" \
       'cat /etc/lab-events.conf /etc/nut/alerts.conf 2>/dev/null |
        grep -E "^(INGRESS_TOKEN|PUSHOVER_APP_TOKEN|PUSHOVER_USER_KEY)=" || true' \
     | "${SSH[@]}" "root@${AGENT_HOST}" \
       'install -d -m700 /etc/agent && install -m600 /dev/stdin /etc/agent/agent.conf'
  then
    n=$("${SSH[@]}" "root@${AGENT_HOST}" 'grep -c "=" /etc/agent/agent.conf || true')
    echo "    wrote ${n} credential line(s)"
    [[ "${n:-0}" -ge 3 ]] || echo "    WARNING expected 3 (INGRESS_TOKEN, PUSHOVER_APP_TOKEN, PUSHOVER_USER_KEY)"
  else
    echo "    WARNING seeding failed -- runs will work, notifications will not"
  fi
fi

echo "==> running install.sh on ${AGENT_HOST}"
"${SSH[@]}" "root@${AGENT_HOST}" "bash ${REMOTE_DIR}/install.sh"

# --- the client on this machine ------------------------------------------

DEST="${LAB_TASK_DEST:-$HOME/.local/bin}"
# Both clients, not just the queue one. `lab-rc` shipped in this directory from
# the day rc/ was built and was installed nowhere -- the CLI existed, the repo
# documented it, and typing it got "command not found".
if [[ -d "$DEST" ]]; then
  for client in lab-task lab-rc lab-job; do
    install -m755 "${SCRIPT_DIR}/${client}" "${DEST}/${client}"
    echo "==> installed ${client} to ${DEST}/${client}"
  done
else
  echo "==> ${DEST} does not exist; copy lab-task, lab-rc and lab-job onto your PATH by hand"
fi

# --- lab-rc on hypervisor-01 -------------------------------------------------
#
# Requesting a session is a curl to the ingress, and hypervisor-01 already holds the
# bearer at /etc/lab-events.conf -- which is ALREADY in lab-rc's search path. So
# this needs no config, no token and no new credential: one file.
#
# It earns its place because hypervisor-01 is where you already are when something is
# wrong. `pct`, `qm`, the vzdump log and the hookscript all live there, and
# wanting a session on your phone about whatever you just found is the common
# case. `lab-rc list` ssh's to the agent host from here; hypervisor-01 holds id_ed25519 at
# /home/operator/.ssh/, which is why find_key searches that path as well as $HOME --
# the usual login on hypervisor-01 is root, whose $HOME is not where the key is.
echo "==> installing lab-rc and lab-job on ${PVE_HOST}"
if "${SSH[@]}" "root@${PVE_HOST}" 'test -r /etc/lab-events.conf'; then
  # lab-job for the same reason and with the same zero configuration: both are
  # a curl to the ingress and the bearer is already there. Finding something
  # wrong on hypervisor-01 and wanting a JOB to go fix it is as common as wanting a
  # session to look at it.
  for client in lab-rc lab-job; do
    scp -i "$KEY" -q "${SCRIPT_DIR}/${client}" "root@${PVE_HOST}:/usr/local/bin/${client}"
    "${SSH[@]}" "root@${PVE_HOST}" "chmod 755 /usr/local/bin/${client}"
    echo "    ${client} -> ${PVE_HOST}:/usr/local/bin/${client}"
  done
else
  echo "    WARNING no /etc/lab-events.conf on ${PVE_HOST}; lab-rc and lab-job would find no bearer"
fi

# statusline.sh runs on both ends -- 119 gets it from install.sh, this machine
# gets it here -- so it lives once in the repo and is copied twice. Two
# hand-maintained copies of the same script is how you end up debugging the one
# you did not edit.
#
# The file only; settings.json is left alone. Wiring it is a one-time
# `statusLine` entry, and a lab deploy has no business rewriting the
# workstation's Claude Code config on every run.
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
if [[ -d "$CLAUDE_DIR" ]]; then
  install -m755 "${SCRIPT_DIR}/statusline.sh" "${CLAUDE_DIR}/statusline.sh"
  echo "==> installed statusline.sh to ${CLAUDE_DIR}/statusline.sh"
else
  echo "==> ${CLAUDE_DIR} does not exist; skipping the workstation statusline"
fi

# --- the lab skills on this machine --------------------------------------
#
# `/lab-rc` and `/lab-task` in every session on the workstation, in any
# directory -- which is the point of them. 119 gets its own copy from
# install.sh above, because that is where RC sessions actually run.
#
# Skills, not settings: this writes <config>/skills/<name>/SKILL.md and touches
# nothing else. Same rule as the statusline two blocks up -- a lab deploy has no
# business rewriting the workstation's Claude Code config on every run.
if [[ -d "$CLAUDE_DIR" ]]; then
  bash "${SCRIPT_DIR}/skills/install.sh"
else
  echo "==> ${CLAUDE_DIR} does not exist; skipping the workstation skills"
fi
