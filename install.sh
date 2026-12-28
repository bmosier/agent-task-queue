#!/usr/bin/env bash
#
# Install the agent task queue. Runs INSIDE the agent host, as root, pushed and
# invoked by ./deploy.sh. Idempotent, safe to re-run.
#
# This is the fire-and-forget half of the box. lab/install/claude-code.sh built
# the interactive half -- ssh in, attach tmux, watch it work. That half needs
# you present at the start. This one does not: a job file lands in the inbox, a
# systemd path unit notices, and the outcome arrives on your phone.
#
# See README.md for the trust boundary, which is the part worth reading before
# the part that installs files.

set -euo pipefail

log() { printf '\033[1;34m  ==>\033[0m %s\n' "$*"; }

SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
QUEUE=/var/lib/agent/queue
LIB=/usr/local/lib/agent
AGENT_USER=agent
AGENT_HOME=/home/agent

# --- the lab CA ----------------------------------------------------------
#
# Without this, the event-spine notification leg fails: hook.example.internal is
# served by Caddy's internal CA and curl rejects it. Fetched over plain HTTP on
# purpose -- a box cannot fetch a trust anchor over a connection that requires
# already trusting it, which is why cert.example.internal is the one deliberately
# unencrypted site in the lab. See docs/caddy.md.

if [[ ! -f /usr/local/share/ca-certificates/caddy-root.crt ]]; then
  log "installing the lab CA root"
  curl -fsS http://cert.example.internal/caddy-root.crt \
    -o /usr/local/share/ca-certificates/caddy-root.crt
  chmod 0644 /usr/local/share/ca-certificates/caddy-root.crt
  update-ca-certificates >/dev/null
fi

# --- dependencies --------------------------------------------------------
# jq does the job parsing, the status extraction and the transcript rendering,
# so it is not optional here the way it is in smartd-notify.sh.

if ! command -v jq >/dev/null || ! command -v flock >/dev/null; then
  log "installing jq / util-linux"
  export DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 LC_ALL=C.UTF-8
  apt-get update -qq
  apt-get install -y -qq jq util-linux curl >/dev/null
fi

# --- the agent user ------------------------------------------------------
#
# Claude Code refuses --dangerously-skip-permissions when euid is 0:
#
#   --dangerously-skip-permissions cannot be used with root/sudo privileges
#
# Every LXC in this lab is root-only by convention (docs/access.md -- `operator`
# does not exist on containers), so the queue needs a user made for it. That is
# the proximate reason; the better one is that the isolation boundary here is
# the container, and nothing the agent does inside it needs uid 0.
#
# The INTERACTIVE half moves too. `lab-claude` su's to this user, so there is
# one ~/.claude, one OAuth login and one checkout instead of a root set and an
# agent set that drift. Migrating an existing box means moving root's key and
# checkout across, which is what the block below does -- once, idempotently.

if ! id -u "$AGENT_USER" >/dev/null 2>&1; then
  log "creating the $AGENT_USER user"
  useradd --create-home --home-dir "$AGENT_HOME" --shell /bin/bash "$AGENT_USER"
fi

# Migration from the root-owned layout that lab/install/claude-code.sh built
# before the queue existed. Moves rather than copies: two checkouts and two
# copies of a private key are how you end up debugging the wrong one.
if [[ -f /root/.ssh/id_ed25519 && ! -f "$AGENT_HOME/.ssh/id_ed25519" ]]; then
  log "moving the container's ssh identity to $AGENT_USER"
  install -d -m700 -o "$AGENT_USER" -g "$AGENT_USER" "$AGENT_HOME/.ssh"
  for f in id_ed25519 id_ed25519.pub config known_hosts; do
    [[ -f "/root/.ssh/$f" ]] && mv "/root/.ssh/$f" "$AGENT_HOME/.ssh/$f"
  done
  chown -R "$AGENT_USER:$AGENT_USER" "$AGENT_HOME/.ssh"
  chmod 600 "$AGENT_HOME/.ssh/id_ed25519"
fi

if [[ -d /root/src/workspace-repo && ! -d "$AGENT_HOME/src/workspace-repo" ]]; then
  log "moving the checkout to $AGENT_HOME/src"
  install -d -o "$AGENT_USER" -g "$AGENT_USER" "$AGENT_HOME/src"
  mv /root/src/workspace-repo "$AGENT_HOME/src/workspace-repo"
  chown -R "$AGENT_USER:$AGENT_USER" "$AGENT_HOME/src"
fi
install -d -o "$AGENT_USER" -g "$AGENT_USER" "$AGENT_HOME/src"

# --- the agent's ssh identity -------------------------------------------
#
# A key of this container's own, NOT a copy of the workstation's
# id_ed25519. Copying that private key here would silently hand anything
# running in this container root on every guest and on hypervisor-01. Generated
# locally and authorized by hand, target by target, so the blast radius is a
# decision somebody made rather than a default. README.md records what is
# granted; today that is Gitea and nothing else.

if [[ ! -f "$AGENT_HOME/.ssh/id_ed25519" ]]; then
  log "generating this container's own ssh key"
  install -d -m700 -o "$AGENT_USER" -g "$AGENT_USER" "$AGENT_HOME/.ssh"
  su - "$AGENT_USER" -c \
    "ssh-keygen -t ed25519 -N '' -C 'agent@$(hostname)' -f ~/.ssh/id_ed25519" >/dev/null
fi

if [[ ! -f "$AGENT_HOME/.ssh/config" ]]; then
  cat >"$AGENT_HOME/.ssh/config" <<'EOF'
Host git.example.internal git.example.internal
  User gitea
  Port 22
  IdentityFile ~/.ssh/id_ed25519
EOF
  chown "$AGENT_USER:$AGENT_USER" "$AGENT_HOME/.ssh/config"
  chmod 600 "$AGENT_HOME/.ssh/config"
fi

# Gitea's host key, scanned once. Without it the clone below dies on "Host key
# verification failed" -- which reads like an auth problem, isn't, and hides
# the real blocker (the key not being authorized yet). Scanned rather than
# pinned because this is a bootstrap on a LAN we control.
if ! su - "$AGENT_USER" -c "ssh-keygen -F git.example.internal" >/dev/null 2>&1; then
  log "trusting gitea's host key"
  su - "$AGENT_USER" -c \
    "ssh-keyscan -H git.example.internal git.example.internal >> ~/.ssh/known_hosts" 2>/dev/null
fi

if [[ ! -d "$AGENT_HOME/src/workspace-repo/.git" ]]; then
  log "cloning workspace-repo from gitea"
  su - "$AGENT_USER" -c \
    "git clone -q gitea@git.example.internal:operator/workspace-repo.git ~/src/workspace-repo" \
    || { log "clone failed -- authorize this key in Gitea, then re-run deploy.sh:"
         sed 's/^/       /' "$AGENT_HOME/.ssh/id_ed25519.pub" 2>/dev/null || true; }
fi

# Claude Code is a per-user install (~/.local/bin, self-updating). root's copy
# is left alone but is now unused -- the queue and lab-claude both run as
# $AGENT_USER, so this is the one that matters.
if [[ ! -x "$AGENT_HOME/.local/bin/claude" ]]; then
  log "installing Claude Code for $AGENT_USER"
  su - "$AGENT_USER" -c 'curl -fsSL https://claude.ai/install.sh | bash' >/dev/null
fi
log "claude: $(su - "$AGENT_USER" -c '~/.local/bin/claude --version' 2>&1)"

# tmux config: /etc/tmux.conf is written by lab/install/claude-code.sh at
# provision time and applies to any user. The per-user copy is only for boxes
# provisioned before that moved, where it still sits in /root.
if [[ ! -f "$AGENT_HOME/.tmux.conf" && ! -f /etc/tmux.conf && -f /root/.tmux.conf ]]; then
  cp /root/.tmux.conf "$AGENT_HOME/.tmux.conf"
  chown "$AGENT_USER:$AGENT_USER" "$AGENT_HOME/.tmux.conf"
fi

su - "$AGENT_USER" -c '
  git config --global --get user.email >/dev/null 2>&1 || {
    git config --global user.email "agent@home.arpa"
    git config --global user.name  "lab agent"
  }
  git config --global --add safe.directory "*"'

# --- the statusline ------------------------------------------------------
#
# Cosmetic, but the useful kind. An interactive session here otherwise looks
# identical to one on the workstation -- same repo, same model, same branch --
# and the only tell that you are about to edit 119's checkout instead of your
# own is the shell prompt scrolled off the top. The CLAUDE_AGENT tag renders as
# 【LAB-AGENT】 at the head of the line so there is no doubt.
#
# The pane badges that go with this on the workstation are deliberately NOT
# installed here. They are OSC escape codes that need `allow-passthrough` in
# tmux and survive exactly one tmux layer -- which ssh-into-lab-claude has
# already spent. The statusline needs neither: Claude Code draws it inside its
# own TUI as plain ANSI, so it survives ssh and tmux fine. See README.md.

log "installing the statusline for $AGENT_USER"
[[ -d "$AGENT_HOME/.claude" ]] || \
  install -d -m755 -o "$AGENT_USER" -g "$AGENT_USER" "$AGENT_HOME/.claude"
install -m755 -o "$AGENT_USER" -g "$AGENT_USER" \
  "$SRC/statusline.sh" "$AGENT_HOME/.claude/statusline.sh"

# Merge, never overwrite: settings.json carries the theme, and on a box that
# has seen use it may carry more. A bad jq run leaves the old file in place.
if [[ ! -s "$AGENT_HOME/.claude/settings.json" ]]; then
  echo '{}' | install -m644 -o "$AGENT_USER" -g "$AGENT_USER" \
    /dev/stdin "$AGENT_HOME/.claude/settings.json"
fi
sl_tmp="$(mktemp)"
if jq --arg cmd "$AGENT_HOME/.claude/statusline.sh" \
      '. + {statusLine: {type: "command", command: $cmd, padding: 0}}' \
      "$AGENT_HOME/.claude/settings.json" >"$sl_tmp" && [[ -s "$sl_tmp" ]]; then
  install -m644 -o "$AGENT_USER" -g "$AGENT_USER" \
    "$sl_tmp" "$AGENT_HOME/.claude/settings.json"
else
  log "WARNING could not merge statusLine into settings.json -- left as it was"
fi
rm -f "$sl_tmp"

# --- the lab skills ------------------------------------------------------
#
# `/lab-rc` and `/lab-task` in every session this box runs, in any directory.
#
# This is the install that matters most, and not because 119 is where people
# type. It is where REMOTE CONTROL SESSIONS RUN: a session driven from a phone
# is a Claude Code process here, under this user, usually standing in a
# workspace that is not the workspace-repo checkout. A skill installed at the
# user level is the only kind that reaches it -- a repo's own .claude/skills/
# exists only while you are standing in that repo, which is exactly the case
# these are for.
#
# Unlike an MCP server (agent-jobs-plan §11 phase 2), a skill needs no trust
# dialog, so it cannot park an unattended session on a prompt nobody can answer.
# That is why this half ships first.
if [[ -d "$SRC/skills" ]]; then
  log "installing the lab skills for $AGENT_USER"
  SKILLS_USER="$AGENT_USER" bash "$SRC/skills/install.sh" | while read -r l; do
    log "  $l"
  done
else
  log "WARNING no skills/ in $SRC -- /lab-rc and /lab-task will not be available"
fi

# .bashrc rather than .profile, and the early-return guard Debian ships at the
# top of it is doing real work here: queued jobs run under systemd with no TUI
# and no use for the tag, and they never source this. Every tmux pane is
# interactive and does.
if ! grep -q CLAUDE_AGENT "$AGENT_HOME/.bashrc" 2>/dev/null; then
  log "tagging interactive sessions as lab-agent"
  cat >>"$AGENT_HOME/.bashrc" <<'EOF'

# Claude Code: tag the statusline so an ssh session is obviously NOT the Mac.
export CLAUDE_AGENT="${CLAUDE_AGENT:-lab-agent}"
EOF
  chown "$AGENT_USER:$AGENT_USER" "$AGENT_HOME/.bashrc"
fi

# lab-claude moves with it. Same reconnect semantics as before -- attach if the
# session exists, create it otherwise -- but as $AGENT_USER, so the /login you
# do inside it is the one the queue uses.
log "updating the lab-claude wrapper to run as $AGENT_USER"
cat >/usr/local/bin/lab-claude <<EOF
#!/usr/bin/env bash
# Attach to the persistent Claude Code session, creating it if needed.
#   lab-claude              -- session "claude", in ~/src/workspace-repo
#   lab-claude <name>       -- a second, independent session
#
# Runs as $AGENT_USER, not root: Claude Code refuses to skip permissions as
# root, and this way the interactive session and the queued jobs share one
# ~/.claude and one checkout. See lab/agent/README.md.
set -euo pipefail
session="\${1:-claude}"
exec su - $AGENT_USER -c "
  export PATH=\\\$HOME/.local/bin:\\\$PATH
  workdir=\\\$HOME/src/workspace-repo
  [ -d \\\$workdir ] || workdir=\\\$HOME
  exec tmux new-session -A -s '\$session' -c \\\$workdir"
EOF
chmod 0755 /usr/local/bin/lab-claude

# --- layout --------------------------------------------------------------

log "creating $QUEUE"
install -d -m750 -o "$AGENT_USER" -g "$AGENT_USER" "$QUEUE"
install -d -m700 -o "$AGENT_USER" -g "$AGENT_USER" \
  "$QUEUE/inbox" "$QUEUE/running" "$QUEUE/done"
# root:agent, not root:root. The conf file inside is 0640 root:agent, but group
# read on a file is worthless without execute on the directory holding it --
# which presents as a "Permission denied" from `.` that looks like the file's
# mode is wrong when it isn't.
install -d -m750 -o root -g "$AGENT_USER" /etc/agent
install -d -m755 "$LIB"

# Transcripts are the only thing here that grows without bound: a busy week is
# a few hundred MB of stream-json on a 32G rootfs. 30 days is long enough to
# answer "what did it do last month" and short enough to never think about.
cat >/etc/tmpfiles.d/agent-queue.conf <<EOF
d $QUEUE          0750 $AGENT_USER $AGENT_USER -
d $QUEUE/inbox    0700 $AGENT_USER $AGENT_USER -
d $QUEUE/running  0700 $AGENT_USER $AGENT_USER -
d $QUEUE/done     0700 $AGENT_USER $AGENT_USER 30d
EOF

log "installing agent-runner, render.jq, agent-submit, lab-task, lab-rc"
install -m755 "$SRC/agent-runner"    "$LIB/agent-runner"
install -m644 "$SRC/render.jq"       "$LIB/render.jq"
install -m755 "$SRC/agent-submit.py" "$LIB/agent-submit.py"
install -m755 "$SRC/lab-task"        /usr/local/bin/lab-task
# lab-rc belongs on this box too, and not only on the workstation. It is how the
# phone path works: `ssh lab-agent` over Tailscale SSH, then `lab-rc "…"`. It
# also finds the bearer here without any help, in /etc/agent/agent.conf, which
# the Mac has no equivalent of.
install -m755 "$SRC/lab-rc"          /usr/local/bin/lab-rc

# --- the notify credentials ---------------------------------------------
#
# deploy.sh seeds this from the copies already on hypervisor-01. It is NOT created
# here and NOT generated: this container's ssh key is authorized on Gitea and
# nowhere else (README.md, "Access"), so it cannot go and fetch them itself,
# and inventing new ones would mean a second Pushover app and a second ingress
# bearer for no benefit.
if [[ ! -s /etc/agent/agent.conf ]]; then
  install -m640 /dev/null /etc/agent/agent.conf
  log "NOTE /etc/agent/agent.conf is empty -- runs will work, notifications will not"
  log "     deploy.sh seeds it; run it from the Mac if you installed by hand"
fi
# 0640 root:agent, not 0600 root: the runner reads it as $AGENT_USER. Which
# means a task can read it too -- the agent can page your phone and publish to
# the event spine. That is the documented blast radius, not an oversight; see
# README.md, "What the agent can reach".
chown "root:$AGENT_USER" /etc/agent/agent.conf
chmod 0640 /etc/agent/agent.conf

# --- systemd -------------------------------------------------------------

log "installing systemd units"
install -m644 "$SRC/systemd/agent-queue.service"  /etc/systemd/system/
install -m644 "$SRC/systemd/agent-queue.path"     /etc/systemd/system/
install -m644 "$SRC/systemd/agent-submit.service" /etc/systemd/system/
systemctl daemon-reload
systemd-tmpfiles --create /etc/tmpfiles.d/agent-queue.conf >/dev/null 2>&1 || true

# Enable the PATH unit, not the service. Enabling the service would run a drain
# at every boot whether or not anything is queued; the path unit starts it only
# when there is work, and re-arms when it finishes.
systemctl enable --now agent-queue.path >/dev/null
log "agent-queue.path: $(systemctl is-active agent-queue.path)"

# A drain now, in case anything was queued while the units were being replaced.
systemctl start agent-queue.service --no-block 2>/dev/null || true

# --- the tailnet submit form --------------------------------------------
#
# The form listens on loopback and is published by `tailscale serve`, which
# terminates TLS with the tailnet cert and answers only tailnet devices. That
# is the entire access control, so the serve step is conditional on the node
# actually being logged in -- publishing a job-queueing form is not something
# to do speculatively.

systemctl enable --now agent-submit.service >/dev/null 2>&1 || true
log "agent-submit.service: $(systemctl is-active agent-submit.service)"

if command -v tailscale >/dev/null 2>&1 && tailscale status >/dev/null 2>&1; then
  if tailscale serve status 2>/dev/null | grep -q '127.0.0.1:8099'; then
    log "tailscale serve already publishing the form"
  else
    log "publishing the form on the tailnet"
    tailscale serve --bg --https=443 http://127.0.0.1:8099 >/dev/null 2>&1 \
      || log "tailscale serve failed -- run it by hand once the node is up"
  fi
  log "form: $(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // "?"' | sed 's/\.$//')"
else
  log "tailscale not logged in yet -- form is loopback-only for now"
  log "  after 'tailscale up': tailscale serve --bg --https=443 http://127.0.0.1:8099"
fi

cat <<'EOF'

  Queue installed.

    lab-task "some task"      queue it
    lab-task list             see the queue
    lab-task log <id>         read the transcript

  Still needs a human: Claude Code's login is a browser OAuth flow and cannot
  be scripted. Until it is done, every queued job will fail with
  "OAuth session expired" and tell you so on your phone.

      ssh -i ~/.ssh/id_ed25519 root@agent.example.internal
      lab-claude
      /login

EOF
