#!/usr/bin/env bash
#
# Ship the lab-rc worker to the agent host and install it. Run from the workstation.
#
#   ./lab/agent/rc/deploy.sh
#
# ⚠️ THIS RSYNCS PYTHON SOURCE TO A HOST, which functions/README.md explicitly
# refuses to do for the workflow host -- "the source is not rsynced to the workflow host ... that would
# give the container two versions of the truth and make 'what is actually
# running' unanswerable."
#
# The rule is right and does not apply here, for one reason: the workflow host runs a
# CI-built image, so the image IS the answer to "what is running". 119 runs
# native Python under systemd; there is no image, so there is no second version
# of the truth for a checkout to disagree with. The rsync is the only delivery
# mechanism, and `git rev-parse` is stamped into the deploy event so the
# question stays answerable.

set -euo pipefail

AGENT_HOST="${AGENT_HOST:-agent.example.internal}"
KEY="${KEY:-$HOME/.ssh/id_ed25519}"
REMOTE="${REMOTE:-/opt/rc-worker}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "${SCRIPT_DIR}/../../.." && pwd)"
SSH=(ssh -i "$KEY" -o BatchMode=yes -o ConnectTimeout=10 "root@${AGENT_HOST}")

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror\033[0m %s\n' "$*" >&2; exit 1; }

LAB_PUBLISH_REPO="$REPO"; export LAB_PUBLISH_REPO
# shellcheck source=../../lab-publish
. "${REPO}/lab/lab-publish" 2>/dev/null || lab_publish() { :; }
type lab_publish_payload >/dev/null 2>&1 || lab_publish_payload() { echo '{}'; }
DEPLOY_START=$SECONDS
DOWNTIME=""
finish() {
  local rc=$?; local state; state=$([ $rc -eq 0 ] && echo finished || echo failed)
  lab_publish "lab.deploy.rc-worker.${state}" \
    "$(lab_publish_payload rc-worker "$state" "\"rc\":${rc},\"duration_s\":$((SECONDS - DEPLOY_START))${DOWNTIME:+,$DOWNTIME}")"
}
trap finish EXIT

"${SSH[@]}" true 2>/dev/null || die "cannot ssh to root@${AGENT_HOST} with ${KEY}"

# ⚠️ install.sh restarts agent-rc-worker, and that ENDS EVERY LIVE SESSION (README,
# "Traps"). So ask 119 what is live and put it in the started event:
# fn/deploy_notice on the workflow host turns that into a Pushover via Hatchet, naming what
# is about to end. A failure to count is sent as no list ("could not count"),
# never as an empty one -- an empty list says nothing will drop.
LIVE=$("${SSH[@]}" 'runuser -u agent -- bash -lc "claude agents --json" 2>/dev/null' 2>/dev/null \
  | python3 -c 'import json, sys
d = json.load(sys.stdin)
d = d if isinstance(d, list) else d.get("agents", [])
# Only background sessions carry an id; the lab-claude tmux session does not,
# and it is not in this unit'"'"'s cgroup, so the restart does not touch it.
print(json.dumps([{"id": a["id"], "name": a.get("name", "")} for a in d if a.get("id")]))' 2>/dev/null) || LIVE=""
# `claude agents` keeps listing a DEAD session as "blocked" (README), so the list
# alone over-reports: on 2026-09-30 it named three sessions and none had a
# process. What a restart can actually end is a `claude` process in this unit's
# cgroup -- none there means nothing ends, whatever the list says. One or more
# and the whole list is sent, since a process cannot be tied to its id from here.
# An unreadable cgroup prints nothing rather than 0, so it cannot claim "none".
RUNNING=$("${SSH[@]}" 'f=/sys/fs/cgroup/system.slice/agent-rc-worker.service/cgroup.procs; [ -r "$f" ] && xargs -r ps -o comm= -p < "$f" | grep -cx claude' 2>/dev/null) || true
[ "$RUNNING" = "0" ] && [ -n "$LIVE" ] && LIVE="[]"
# Long enough for ingress -> NATS -> bridge -> Hatchet -> Pushover, measured in
# seconds, with room for a phone to buzz before the session on it drops.
NOTICE_LEAD_S="${NOTICE_LEAD_S:-15}"
LEAD=$([ "$LIVE" = "[]" ] && echo 0 || echo "$NOTICE_LEAD_S")
DOWNTIME="\"downtime\":{\"what\":\"lab-rc\"${LIVE:+,\"sessions\":${LIVE}},\"lead_s\":${LEAD}}"
lab_publish "lab.deploy.rc-worker.started" "$(lab_publish_payload rc-worker started "$DOWNTIME")"
if [ "$LEAD" -gt 0 ]; then
  log "live sessions: ${LIVE:-could not count}"
  log "downtime notice published; waiting ${LEAD}s so it reaches the phone before the restart"
  sleep "$LEAD"
fi

log "syncing the worker to ${AGENT_HOST}:${REMOTE}"
"${SSH[@]}" "install -d -o agent -g agent -m 0755 ${REMOTE}"
# Only what the pool imports. tests/ and compose/ are for the workflow host and would just be
# two more things to wonder about on this box.
rsync -a --delete \
  --exclude 'tests/' --exclude 'compose/' --exclude '__pycache__/' --exclude 'venv/' \
  -e "ssh -i ${KEY} -o BatchMode=yes" \
  "${REPO}/functions/" "root@${AGENT_HOST}:${REMOTE}/"
# AFTER the rsync, not before: that rsync runs --delete against functions/, so
# anything of ours already sitting in ${REMOTE} is removed on every deploy and
# has to be put back here. lab-jobs is in this list rather than in functions/
# because it is an operator command for this box, not something the pool
# imports -- though it does import FROM the pool, which is why it lands beside
# it and runs through its venv.
scp -i "$KEY" -q "${SCRIPT_DIR}/install.sh" "${SCRIPT_DIR}/agent-rc-worker.service" \
  "${SCRIPT_DIR}/lab-jobs" "${SCRIPT_DIR}/lab-coverage" "${SCRIPT_DIR}/jobs-page.py" \
  "${SCRIPT_DIR}/lab-jobs-page.service" "${SCRIPT_DIR}/README.md" \
  "${SCRIPT_DIR}/jobsmoke" \
  "root@${AGENT_HOST}:${REMOTE}/"
"${SSH[@]}" "chown -R agent:agent ${REMOTE}"

log "installing"
BEFORE_PID=$("${SSH[@]}" 'systemctl show agent-rc-worker -p MainPID --value' 2>/dev/null || echo "?")
# shellcheck disable=SC2029
"${SSH[@]}" "bash ${REMOTE}/install.sh"
# A "back up" that is not true is worse than none: the code is only live if the
# process is new. Fails the deploy -- and so pages "deploy FAILED" -- otherwise.
AFTER_PID=$("${SSH[@]}" 'systemctl is-active --quiet agent-rc-worker && systemctl show agent-rc-worker -p MainPID --value' 2>/dev/null || echo "")
[ -n "$AFTER_PID" ] && [ "$AFTER_PID" != "0" ] && [ "$AFTER_PID" != "$BEFORE_PID" ] \
  || die "agent-rc-worker did not come back as a new process (pid ${BEFORE_PID} -> ${AFTER_PID:-not active}); the new code is NOT running"
log "agent-rc-worker restarted: pid ${BEFORE_PID} -> ${AFTER_PID}"
log "done -- logs: ssh root@${AGENT_HOST} 'journalctl -u agent-rc-worker -f'"
