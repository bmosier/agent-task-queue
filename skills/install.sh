#!/usr/bin/env bash
#
# Install the lab skills into a user's Claude Code config, so `/lab-rc` and
# `/lab-task` work in EVERY session on this machine -- including one started in
# an unrelated directory, which is the whole point.
#
#   ./install.sh                 install for the current user
#   SKILLS_USER=agent ./install.sh   install for another user (run as root)
#
# Personal skills live at <config>/skills/<name>/SKILL.md. A skill in the repo's
# own .claude/skills/ would only exist while you are standing in the repo, which
# is exactly the case these are for.
#
# ⚠️ NOT INTO <config>/skills/synced/. That directory belongs to Claude Code's
# account-level skill sync (`tengu_claudeai_skills_sync_enabled`), which owns its
# contents and will happily remove anything it did not put there. Personal skills
# sit BESIDE it, one directory up.
#
# Copies rather than symlinks: a symlink into a git worktree breaks the moment
# the worktree is pruned, and these have to work on machines that have no
# checkout at all.
set -euo pipefail

SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if [[ -n "${SKILLS_USER:-}" ]]; then
  HOME_DIR=$(getent passwd "$SKILLS_USER" | cut -d: -f6)
  [[ -n "$HOME_DIR" ]] || { echo "no such user: $SKILLS_USER" >&2; exit 1; }
else
  SKILLS_USER="$(id -un)"
  HOME_DIR="$HOME"
fi

DEST="${CLAUDE_CONFIG_DIR:-$HOME_DIR/.claude}/skills"

install -d -m755 "$DEST"
n=0
for skill in "$SRC"/*/; do
  name="$(basename "$skill")"
  [[ -f "$skill/SKILL.md" ]] || continue
  install -d -m755 "$DEST/$name"
  install -m644 "$skill/SKILL.md" "$DEST/$name/SKILL.md"
  echo "installed  $DEST/$name/SKILL.md"
  n=$((n + 1))
done

# Ownership matters when root installs for somebody else: Claude Code reads
# these as the session's user, and a root-owned tree under ~agent is readable
# but is a surprise waiting to happen the first time the skill needs editing.
if [[ "$(id -u)" -eq 0 ]]; then
  chown -R "$SKILLS_USER" "$DEST"
fi

echo "==> ${n} skill(s) for ${SKILLS_USER} in ${DEST}"
echo "    they are available in every session on this machine, in any directory."
echo "    Claude Code picks up a new skill on the next session start."
