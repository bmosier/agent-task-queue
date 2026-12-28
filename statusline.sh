#!/usr/bin/env bash
# Claude Code statusline — agent-aware rich.
#
#   【ARR】 ◆ Opus 5 │ arr │ ⎇ agent/arr* │ ▓▓▓▓▓▓░░ 68% │ $1.42
#
# Claude Code pipes a JSON blob in on stdin and renders whatever we print.
# Every field degrades to nothing if it is missing, so a schema change in a
# future release drops one segment rather than breaking the line.
set -uo pipefail

# /opt/homebrew/bin for macOS, /usr/local/bin + /usr/bin for Debian — this file
# is deployed verbatim to the agent host, so it must work on both.
PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
input=$(cat)
j() { printf '%s' "$input" | jq -r "$1" 2>/dev/null; }

model=$(j '.model.display_name // .model.id // ""')
cwd=$(j '.workspace.current_dir // .cwd // ""')
cost=$(j '.cost.total_cost_usd // 0')
transcript=$(j '.transcript_path // ""')
[ -n "$cwd" ] || cwd="$PWD"

# ── colors ────────────────────────────────────────────────────────────────
c()   { printf '\033[38;5;%sm' "$1"; }
dim() { printf '\033[2m'; }
b()   { printf '\033[1m'; }
r()   { printf '\033[0m'; }
SEP="$(dim)$(c 244)│$(r)"

out=""

# ── agent label, stable color per agent name ──────────────────────────────
agent="${CLAUDE_AGENT:-}"
if [ -n "$agent" ]; then
  palette=(39 208 213 154 220 170 45 203)
  h=$(printf '%s' "$agent" | cksum | cut -d' ' -f1)
  ac=${palette[$(( h % ${#palette[@]} ))]}
  up=$(printf '%s' "$agent" | tr '[:lower:]' '[:upper:]')
  out="$(b)$(c "$ac")【${up}】$(r) "
fi

# ── model ─────────────────────────────────────────────────────────────────
[ -n "$model" ] && out="${out}$(c 117)◆$(r) $(c 117)${model}$(r) ${SEP} "

# ── directory ─────────────────────────────────────────────────────────────
out="${out}$(b)$(basename "$cwd")$(r)"

# ── git branch + dirty marker ─────────────────────────────────────────────
if branch=$(git -C "$cwd" rev-parse --abbrev-ref HEAD 2>/dev/null); then
  dirty=""
  [ -n "$(git -C "$cwd" status --porcelain --untracked-files=no 2>/dev/null | head -1)" ] && dirty="*"
  out="${out} ${SEP} $(c 176)⎇ ${branch}$(c 203)${dirty}$(r)"
fi

# ── context gauge ─────────────────────────────────────────────────────────
# The last assistant turn's usage tells us how full the window is:
# input + cache_creation + cache_read is everything resident in context.
window="${CLAUDE_CONTEXT_WINDOW:-200000}"
if [ -n "$transcript" ] && [ -f "$transcript" ]; then
  used=$(tail -n 400 "$transcript" 2>/dev/null \
    | grep -a '"cache_read_input_tokens"' | tail -1 \
    | jq -r '(.message.usage // {})
             | ((.input_tokens // 0)
              + (.cache_creation_input_tokens // 0)
              + (.cache_read_input_tokens // 0))' 2>/dev/null)
  if [ -n "$used" ] && [ "$used" -gt 0 ] 2>/dev/null; then
    left=$(( 100 - (used * 100 / window) ))
    [ "$left" -lt 0 ] && left=0
    filled=$(( (left * 8 + 50) / 100 ))
    if   [ "$left" -ge 50 ]; then bc=41
    elif [ "$left" -ge 20 ]; then bc=214
    else                          bc=203
    fi
    bar=""
    i=0; while [ "$i" -lt 8 ]; do
      if [ "$i" -lt "$filled" ]; then bar="${bar}▓"; else bar="${bar}░"; fi
      i=$(( i + 1 ))
    done
    out="${out} ${SEP} $(c $bc)${bar} ${left}%$(r)"
  fi
fi

# ── session cost ──────────────────────────────────────────────────────────
if [ -n "$cost" ] && [ "$cost" != "0" ] && [ "$cost" != "null" ]; then
  out="${out} ${SEP} $(dim)\$$(printf '%.2f' "$cost" 2>/dev/null || printf '%s' "$cost")$(r)"
fi

printf '%s' "$out"
